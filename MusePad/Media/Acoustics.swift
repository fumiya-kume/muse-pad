import Foundation

/// A time series of normalized spectral envelopes. The phase, pitch waveform and
/// absolute amplitude are discarded. These descriptors still require protection.
struct SoundShape: Codable, Equatable {
    let frames: [[Float]]
    static let width = 12
    var valid: Bool {
        (9...63).contains(frames.count) && frames.allSatisfy { frame in
            frame.count == Self.width && frame.allSatisfy { $0.isFinite && abs($0) <= 1.001 }
        }
    }

    init(frames: [[Float]]) { self.frames = frames }
    init(pcm: [Int16]) {
        var analyzer = EnvelopeStream()
        for i in stride(from: 0, to: pcm.count, by: 480) where i + 480 <= pcm.count {
            analyzer.add(Array(pcm[i..<(i + 480)]))
        }
        self.init(frames: analyzer.frames)
    }

    /// Constrained time alignment. For a rolling observation we allow unused
    /// material at the beginning, but matching must reach the current frame.
    func distance(to observation: SoundShape) -> Float {
        let n = frames.count
        let m = observation.frames.count
        let slack = max(2, n / 4)
        guard n > 0, m >= n - slack else { return .infinity }
        let lower = max(0, m - n - slack)
        let upper = min(m, m - n + slack)
        var last = [Float](repeating: .infinity, count: m + 1)
        for j in lower...upper { last[j] = Float(abs(m - j - n)) * 0.035 }
        var row = [Float](repeating: .infinity, count: m + 1)
        for i in 1...n {
            let start = max(1, m - n + i - slack)
            let end = min(m, m - n + i + slack)
            if start > end { return .infinity }
            row[start - 1] = .infinity
            let reference = frames[i - 1]
            for j in start...end {
                let sample = observation.frames[j - 1]
                var d: Float = 0
                for band in 0..<Self.width {
                    let difference = sample[band] - reference[band]
                    d += difference * difference
                }
                let insertion = row[j - 1] + 0.065
                let deletion = last[j] + 0.065
                row[j] = min(last[j - 1], insertion, deletion) + min(1, d * 0.5)
            }
            if end < m { row[end + 1] = .infinity }
            swap(&last, &row)
        }
        return last[m] / Float(n)
    }
}

struct EnvelopeStream {
    private(set) var frames = [[Float]]()
    private var first: [Float]?
    private static let window: [Double] = (0..<240).map {
        0.54 - 0.46 * cos(2 * Double.pi * Double($0) / 239)
    }
    private static let bins: [Double] = (0..<24).map {
        let value = Double($0) / 23
        let frequency = 700 * (pow(1 + 4_900.0 / 700, value) - 1) + 110
        return 2 * cos(2 * .pi * frequency / 12_000)
    }
    private static let projections: [[Double]] = (1...SoundShape.width).map { i in
        (0..<24).map { j in cos(Double.pi * Double(i) * (Double(j) + 0.5) / 24) }
    }

    mutating func add(_ pcm: [Int16]) {
        guard pcm.count == 480 else { return }
        var frame = [Double](repeating: 0, count: 240)
        var previous = 0.0
        for i in frame.indices {
            let x = (Double(pcm[i * 2]) + Double(pcm[i * 2 + 1])) * 0.5
            frame[i] = (x - 0.95 * previous) * Self.window[i]
            previous = x
        }
        let power = Self.bins.map { factor -> Double in
            var back = 0.0, prior = 0.0
            for x in frame {
                let next = x + factor * prior - back
                back = prior
                prior = next
            }
            return max(0, back * back + prior * prior - factor * prior * back)
        }
        let floor = (power.max() ?? 0) * 0.0008 + 1
        let band = power.map { log($0 + floor) }
        var shape = [Float]()
        for filter in Self.projections {
            var coefficient = 0.0
            for j in filter.indices { coefficient += filter[j] * band[j] }
            shape.append(Float(coefficient))
        }
        if let prior = first {
            for i in shape.indices { shape[i] += prior[i] }
            let norm = max(1, shape.reduce(Float.zero) { $0 + $1 * $1 }.squareRoot())
            frames.append(shape.map { $0 / norm })
            if frames.count > 80 { frames.removeFirst() }
            first = nil
        } else {
            first = shape
        }
    }
}

struct LocalWakeProfile: Equatable, Codable {
    let label: WakeLabel
    let examples: [SoundShape]
    let contrasts: [SoundShape]
    private let limit: Float
    var valid: Bool {
        WakeLabel(label.phrase, reading: label.reading) == label &&
        examples.count == 10 && contrasts.count == 5 &&
        (examples + contrasts).allSatisfy(\.valid) &&
        limit.isFinite && (0.10...0.48).contains(limit)
    }

    init(label: WakeLabel, examples: [SoundShape], contrasts: [SoundShape]) {
        self.label = label
        self.examples = examples
        self.contrasts = contrasts
        let scores: [Float] = examples.indices.map { i in
            let distances = examples.indices.filter { $0 != i }.map {
                examples[$0].distance(to: examples[i])
            }
            return Self.nearest(distances)
        }
        let impostors = contrasts.map { shape in
            Self.nearest(examples.map { $0.distance(to: shape) })
        }
        let ordinary = scores.sorted().dropFirst(7).first ?? 0
        let upper = (impostors.min() ?? 1) * 0.90
        limit = max(0.10, min(0.48, upper, ordinary * 1.16 + 0.05))
    }

    private static func nearest(_ distances: [Float]) -> Float {
        let best = distances.sorted().prefix(2)
        return best.count == 2 ? best.reduce(0, +) / 2 : .infinity
    }

    func detects(_ shape: SoundShape, sensitivity: WakeSensitivity) -> Bool {
        let bias: Float = sensitivity == .low ? 0.82 : sensitivity == .high ? 1.14 : 1
        let score = Self.nearest(examples.map { $0.distance(to: shape) })
        guard score.isFinite && score <= limit * bias else { return false }
        let other = contrasts.map { $0.distance(to: shape) }.min() ?? .infinity
        return score + 0.015 < other * min(1, bias)
    }
}

/// Streaming practice and standby share the same feature extraction and decision.
/// This type never retains an input buffer between calls.
struct OfflineListener {
    static let quietTailBlocks = 4
    let profile: LocalWakeProfile
    let sensitivity: WakeSensitivity
    private var stream = EnvelopeStream()
    private var count = 0
    private var quiet = 0

    init(profile: LocalWakeProfile, sensitivity: WakeSensitivity) {
        self.profile = profile
        self.sensitivity = sensitivity
    }

    mutating func feed(_ samples: [Int16]) -> Bool {
        let active = VoicePCM.rms(samples) >= 100
        quiet = active ? 0 : quiet + 1
        if quiet > 15 {
            count = 0
            stream = EnvelopeStream()
            return false
        }
        if count == 0 && !active { return false }
        stream.add(samples)
        count += 1
        guard count >= 16, quiet <= Self.quietTailBlocks, count % 4 == 0 || quiet == 1 else { return false }
        let current = SoundShape(frames: stream.frames)
        if profile.detects(current, sensitivity: sensitivity) {
            stream = EnvelopeStream()
            count = 0
            return true
        }
        return false
    }
}
