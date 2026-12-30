import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// The .mrwake reader only consumes typed JSON and raw little-endian float32
/// arrays. A parse does not make the model eligible to listen.
struct TrainerModel {
    private struct Block: Decodable {
        let name: String
        let count: Int

        init(from decoder: Decoder) throws {
            var pair = try decoder.unkeyedContainer()
            name = try pair.decode(String.self)
            count = try pair.decode(Int.self)
            guard pair.isAtEnd else { throw TrainerIssue.malformed }
        }
    }

    private struct Thresholds: Decodable {
        let low: Double
        let normal: Double
        let high: Double
        private enum CodingKeys: String, CodingKey {
            case low, high
            case normal = "default"
        }
    }

    private struct Header: Decodable {
        let version: Int
        let steps: Int
        let size: Int
        let hidden: Int
        let in_a_row: Int
        let phrase: String
        let reading: String
        let sample_sha256: String
        let trainer: String
        let extractor: String
        let thresholds: Thresholds
        let blocks: [Block]
    }

    private static let dimension = TrainerFeatures.width * TrainerFeatures.steps
    private let mean: [Double]
    private let scale: [Double]
    private let w1: [Double]
    private let b1: [Double]
    private let w2: [Double]
    private let b2: Double
    private let thresholds: Thresholds
    let inARow: Int
    let sampleDigest: String

    init(_ data: Data, label: WakeLabel) throws {
        guard (14...1_000_000).contains(data.count),
              data.starts(with: "MRWAKE1\n".utf8) else { throw TrainerIssue.malformed }
        let length = data.withUnsafeBytes { bytes in
            Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
        }
        guard (2...16_384).contains(length), 12 + length <= data.count else {
            throw TrainerIssue.malformed
        }
        let json = Data(data.dropFirst(12).prefix(length))
        guard let header = TrainerJSON.decode(Header.self, from: json, members: 15) else {
            throw TrainerIssue.malformed
        }
        guard header.version == 1, header.trainer == TrainerPreflight.version,
              header.extractor == TrainerPreflight.extractor else { throw TrainerIssue.unsupported }
        guard TrainerFeatures.verified else { throw TrainerIssue.unavailable }
        guard WakeLabel(label.phrase, reading: label.reading) == label,
              header.phrase.utf8.elementsEqual(label.phrase.utf8),
              header.reading.utf8.elementsEqual(label.reading.utf8) else { throw TrainerIssue.phrase }
        let limits = header.thresholds
        guard header.steps == TrainerFeatures.steps, header.size == TrainerFeatures.width,
              (1...256).contains(header.hidden), (1...10).contains(header.in_a_row),
              [limits.low, limits.normal, limits.high].allSatisfy({ $0.isFinite && (0.3...1.0).contains($0) }),
              limits.high <= limits.normal, limits.normal <= limits.low,
              header.sample_sha256.utf8.count == 64,
              header.sample_sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw TrainerIssue.malformed }
        let expected = ["mean": Self.dimension, "scale": Self.dimension,
                        "w1": Self.dimension * header.hidden, "b1": header.hidden,
                        "w2": header.hidden, "b2": 1]
        guard header.blocks.count == expected.count,
              data.count == 12 + length + expected.values.reduce(0, +) * 4 else {
            throw TrainerIssue.malformed
        }
        var decoded = [String: [Double]]()
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var cursor = 12 + length
            for block in header.blocks {
                guard expected[block.name] == block.count, decoded[block.name] == nil else {
                    throw TrainerIssue.malformed
                }
                var values = [Double]()
                values.reserveCapacity(block.count)
                for _ in 0..<block.count {
                    let bits = raw.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                    let value = Float(bitPattern: UInt32(littleEndian: bits))
                    guard value.isFinite else { throw TrainerIssue.malformed }
                    values.append(Double(value))
                    cursor += 4
                }
                decoded[block.name] = values
            }
        }
        guard let mean = decoded["mean"], let scale = decoded["scale"], scale.allSatisfy({ $0 > 0 }),
              let w1 = decoded["w1"], let b1 = decoded["b1"], let w2 = decoded["w2"],
              let b2 = decoded["b2"]?.first else { throw TrainerIssue.malformed }
        self.mean = mean
        self.scale = scale
        self.w1 = w1
        self.b1 = b1
        self.w2 = w2
        self.b2 = b2
        thresholds = limits
        inARow = header.in_a_row
        sampleDigest = header.sample_sha256
    }

    func threshold(_ sensitivity: WakeSensitivity) -> Double {
        switch sensitivity {
        case .low: return thresholds.low
        case .normal: return thresholds.normal
        case .high: return thresholds.high
        }
    }

    /// Chronological (oldest first), row-major weights, ReLU and logistic output.
    func score(_ features: [Double]) -> Double? {
        guard features.count == Self.dimension else { return nil }
        var normalized = [Double]()
        normalized.reserveCapacity(Self.dimension)
        for i in features.indices {
            let value = (features[i] - mean[i]) / scale[i]
            guard value.isFinite else { return nil }
            normalized.append(value)
        }
        var output = b2
        for unit in b1.indices {
            var projection = b1[unit]
            let start = unit * Self.dimension
            for i in normalized.indices { projection += w1[start + i] * normalized[i] }
            guard projection.isFinite else { return nil }
            output += max(0, projection) * w2[unit]
        }
        guard output.isFinite else { return nil }
        return 1 / (1 + exp(-max(-50, min(50, output))))
    }
}

/// Holds only an enrollment that passed local replay or a previously approved,
/// byte-for-byte intact protected copy. The digest checks accidental corruption.
/// Owner authentication and the local Change decision belong to the caller.
struct TrainedWakeProfile {
    let digest: Data
    fileprivate let model: TrainerModel

    private init(model: TrainerModel, digest: Data) {
        self.model = model
        self.digest = digest
    }

    static func restore(_ data: Data, label: WakeLabel, digest: Data) throws -> TrainedWakeProfile {
        #if canImport(CryptoKit)
        guard data.count <= 1_000_000, digest.count == 32,
              Data(SHA256.hash(data: data)) == digest else { throw TrainerIssue.damaged }
        return TrainedWakeProfile(model: try TrainerModel(data, label: label), digest: digest)
        #else
        throw TrainerIssue.unavailable
        #endif
    }

    static func validated(_ data: Data, label: WakeLabel,
                          recordings: [Data]) throws -> TrainedWakeProfile {
        #if canImport(CryptoKit)
        let model = try TrainerModel(data, label: label)
        var sampleHash = SHA256()
        var waves = [Data]()
        try TrainerArchive.forEachWave(recordings) { _, wave in
            sampleHash.update(data: wave)
            waves.append(wave)
        }
        let digest = sampleHash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == model.sampleDigest else { throw TrainerIssue.enrollment }
        try replay(waves, with: model)
        return TrainedWakeProfile(model: model, digest: Data(SHA256.hash(data: data)))
        #else
        throw TrainerIssue.unavailable
        #endif
    }

    private static func replay(_ waves: [Data], with model: TrainerModel) throws {
        let quiet = [Double](repeating: 0, count: TrainerFeatures.width * TrainerFeatures.steps)
        guard let silence = model.score(quiet), silence < model.threshold(.high) else {
            throw TrainerIssue.replay
        }
        var hits = [0, 0, 0, 0]
        for (line, wave) in zip(TrainerLine.plan, waves) {
            try Task.checkCancellation()
            let samples = VoicePCM.samples(Data(wave.dropFirst(44)))
            let frames = samples.count / 320
            let limit = model.threshold(line.group == .talk ? .high : .normal)
            var decision = TrainerDecision()
            // The enrollment is trimmed. Only this offline test simulates a
            // quiet room before and just after each clip, never the live path.
            var input = TrainerFeatureStream.offlineReplay()
            for t in 1...(frames + 16) {
                if t.isMultiple(of: 16) { try Task.checkCancellation() }
                let block = t <= frames ? Array(samples[((t - 1) * 320)..<(t * 320)]) :
                    [Int16](repeating: 0, count: 320)
                guard let window = input.append(block) else { continue }
                guard let value = model.score(window) else { throw TrainerIssue.replay }
                if decision.step(score: value, threshold: limit, inARow: model.inARow) {
                    guard line.group != .talk else { throw TrainerIssue.replay }
                    let sufficientlyLate = line.group == .word ? (t * 5 >= frames * 3) : (t >= 12)
                    if sufficientlyLate {
                        let group = (line.group == .word ? 0 : 2) + (line.far ? 1 : 0)
                        hits[group] += 1
                    }
                    break
                }
            }
        }
        guard hits.allSatisfy({ $0 >= 3 }), hits[0] + hits[1] >= 7, hits[2] + hits[3] >= 7
        else { throw TrainerIssue.replay }
    }
}

/// Bounded history of spectra only. The first window requires 76 actual
/// 20 ms frames and another 15 x 80 ms, a total of 2.72 seconds.
struct TrainerFeatureStream {
    private var frames = [[Double]]()
    private var embeddings = [[Double]]()
    private var skip = 0

    fileprivate static func offlineReplay() -> Self {
        var stream = Self()
        stream.frames = Array(repeating: [Double](repeating: 0, count: TrainerFeatures.bandCount),
                              count: TrainerFeatures.frameCount)
        stream.embeddings = Array(repeating: [Double](repeating: 0, count: TrainerFeatures.width),
                                  count: TrainerFeatures.steps)
        stream.skip = 3
        return stream
    }

    mutating func append(_ block: [Int16]) -> [Double]? {
        guard block.count == 320 else { self = Self(); return nil }
        if frames.count == TrainerFeatures.frameCount { frames.removeFirst() }
        frames.append(TrainerFeatures.mel(block))
        guard frames.count == TrainerFeatures.frameCount else { return nil }
        if skip > 0 { skip -= 1; return nil }
        skip = 3
        guard let step = TrainerFeatures.embedding(frames) else { self = Self(); return nil }
        if embeddings.count == TrainerFeatures.steps { embeddings.removeFirst() }
        embeddings.append(step)
        return embeddings.count == TrainerFeatures.steps ? embeddings.flatMap { $0 } : nil
    }
}

struct TrainerDecision {
    private var consecutive = 0
    private var cooldown = 0

    mutating func step(score: Double, threshold: Double, inARow: Int) -> Bool {
        if cooldown > 0 { cooldown -= 1; return false }
        guard score.isFinite, (0.0...1.0).contains(score), (0.3...1.0).contains(threshold),
              (1...10).contains(inARow), score >= threshold else {
            consecutive = 0
            return false
        }
        consecutive += 1
        guard consecutive >= inARow else { return false }
        consecutive = 0
        cooldown = 24 // first eligible score is 25 steps (2 seconds) later
        return true
    }
}

struct TrainedWakeListener {
    private let model: TrainerModel
    private let threshold: Double
    private var stream = TrainerFeatureStream()
    private var decision = TrainerDecision()

    init(profile: TrainedWakeProfile, sensitivity: WakeSensitivity) {
        model = profile.model
        threshold = profile.model.threshold(sensitivity)
    }

    mutating func feed(_ samples: [Int16]) -> Bool {
        guard samples.count == 480 else {
            stream = TrainerFeatureStream()
            decision = TrainerDecision()
            return false
        }
        let block = TrainerFeatures.sample16(samples[...])
        guard let features = stream.append(block) else { return false }
        guard let score = model.score(features) else { decision = TrainerDecision(); return false }
        return decision.step(score: score, threshold: threshold, inARow: model.inARow)
    }
}
