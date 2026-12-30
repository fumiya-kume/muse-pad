import Foundation

enum WakeSensitivity: String, Codable, CaseIterable {
    case low, normal, high
    init(saved: String?) { self = Self(rawValue: saved ?? "") ?? .normal }
}

struct WakeLabel: Equatable, Codable {
    let phrase: String
    let reading: String

    init?(_ name: String, reading input: String) {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...20).contains(label.count),
              label.rangeOfCharacter(from: .controlCharacters.union(.init(charactersIn: "<>|"))) == nil
        else { return nil }
        let pronunciation = input.replacingOccurrences(of: "　", with: " ")
            .split(separator: " ").joined(separator: " ")
        let letters = pronunciation.unicodeScalars.filter { $0 != " " }
        let small = CharacterSet(charactersIn: "ぁぃぅぇぉゃゅょゎァィゥェォャュョヮ")
        guard letters.count <= 48,
              letters.allSatisfy({ (0x3041...0x3096).contains($0.value) ||
                  (0x30a1...0x30fa).contains($0.value) || $0 == "ー" }),
              (4...12).contains(letters.filter { !small.contains($0) }.count)
        else { return nil }
        phrase = label
        reading = pronunciation
    }
}

enum PracticeStage: Int, CaseIterable {
    case near, far, contrast, checkNear, checkFar, checkContrast
    var count: Int {
        switch self {
        case .near, .far, .contrast: return 5
        case .checkNear, .checkFar: return 2
        case .checkContrast: return 3
        }
    }
    var isTrial: Bool { rawValue >= Self.checkNear.rawValue }
    var isPositive: Bool { self != .contrast && self != .checkContrast }
}

struct TrialScore: Equatable {
    private(set) var near = 0
    private(set) var far = 0
    private(set) var falseAlarms = 0

    mutating func count(_ match: Bool, at stage: PracticeStage) {
        guard match else { return }
        switch stage {
        case .checkNear: near += 1
        case .checkFar: far += 1
        case .checkContrast: falseAlarms += 1
        default: break
        }
    }
    var passes: Bool { near + far >= 3 && min(near, far) >= 1 && falseAlarms == 0 }
}

/// Analyze exact 20 ms blocks of signed 24 kHz PCM. No file or network sink exists.
struct VoiceSample {
    enum Rejection: Error { case short, long, clipped }
    enum Outcome {
        case waiting
        case rejected(Rejection)
        case accepted([Int16])
    }

    private var noise = 40.0
    private var surveyed = 0
    private var onset = 0
    private var quiet = 0
    private var pcm = [Int16]()
    private var talking = false

    var detecting: Bool { talking }
    var noiseReference: Double { noise }

    /// A short cue-to-speech gap can contain no useful quiet blocks. Accept an
    /// independently surveyed reference without treating its next block as the
    /// entire ambient estimate.
    mutating func calibrate(ambient: Double) {
        guard !talking, ambient.isFinite else { return }
        noise = min(1_500, max(40, ambient))
        surveyed = 6
    }

    mutating func measureNoise(_ samples: [Int16]) {
        let level = VoicePCM.rms(samples)
        let weight = 1.0 / Double(min(surveyed + 1, 20))
        noise = min(1_500, max(40, noise + (level - noise) * weight))
        surveyed += 1
    }

    mutating func append(_ samples: [Int16]) -> Outcome {
        guard samples.count == 480 else { return .waiting }
        let level = VoicePCM.rms(samples)
        if !talking {
            if level >= noise * 3 {
                onset += 1
                pcm += samples
            } else {
                onset = 0
                pcm.removeAll(keepingCapacity: true)
                measureNoise(samples)
            }
            if onset >= 3 { talking = true }
            return .waiting
        }
        pcm += samples
        quiet = level < noise * 1.8 ? quiet + 1 : 0
        let core = pcm.count - quiet * samples.count
        if core > 60_000 { return .rejected(.long) }
        guard quiet >= 23 else { return .waiting }
        guard core >= 8_400 else { return .rejected(.short) }
        pcm.removeLast(quiet * samples.count)
        let clips = pcm.reduce(into: 0) { if abs(Int($1)) >= 32_600 { $0 += 1 } }
        return clips * 200 > core ? .rejected(.clipped) : .accepted(pcm)
    }
}

struct LocalPractice {
    let label: WakeLabel
    private(set) var stage: PracticeStage = .near
    private(set) var position = 0
    private(set) var score = TrialScore()
    private(set) var lastCorrect: Bool?
    private(set) var finished = false
    private var positives: [SoundShape] = []
    private var negatives: [SoundShape] = []
    private var candidate: LocalWakeProfile?
    var usable: LocalWakeProfile? { finished && score.passes ? candidate : nil }

    init(label: WakeLabel) { self.label = label }

    /// Exercise the same streaming trigger used in standby, including early
    /// false matches on a partial word. No event can leave practice mode.
    mutating func submitRecording(_ samples: [Int16], sensitivity: WakeSensitivity) {
        let shape = SoundShape(pcm: samples)
        guard stage.isTrial, let candidate else { submit(shape); return }
        var detector = OfflineListener(profile: candidate, sensitivity: sensitivity)
        var matched = false
        for i in stride(from: 0, to: samples.count, by: 480) where i + 480 <= samples.count {
            if detector.feed(Array(samples[i..<(i + 480)])) { matched = true; break }
        }
        if !matched {
            let quiet = [Int16](repeating: 0, count: 480)
            for _ in 0..<OfflineListener.quietTailBlocks {
                if detector.feed(quiet) { matched = true; break }
            }
        }
        submit(shape, streamingMatch: matched)
    }

    mutating func submit(_ shape: SoundShape, streamingMatch: Bool? = nil) {
        guard !finished, shape.valid else { return }
        if stage.isTrial {
            guard let profile = candidate else { return }
            let matched = streamingMatch ?? profile.detects(shape, sensitivity: .normal)
            score.count(matched, at: stage)
            lastCorrect = matched == stage.isPositive
        } else if stage.isPositive {
            positives.append(shape)
        } else {
            negatives.append(shape)
        }
        position += 1
        guard position == stage.count else { return }
        if stage == .contrast {
            candidate = LocalWakeProfile(label: label, examples: positives, contrasts: negatives)
            positives.removeAll()
            negatives.removeAll()
        }
        if let next = PracticeStage(rawValue: stage.rawValue + 1) {
            stage = next
            position = 0
        } else {
            finished = true
        }
    }

    mutating func retryCheck() {
        guard candidate != nil else { return }
        score = TrialScore()
        stage = .checkNear
        position = 0
        lastCorrect = nil
        finished = false
    }
}
