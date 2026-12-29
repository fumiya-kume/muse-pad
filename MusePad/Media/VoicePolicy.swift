import Foundation

enum AnswerWait: String, Codable, CaseIterable {
    case short, standard, long
    func seconds(first: Bool, question: Bool) -> Double {
        if first { return self == .long ? 14 : 7 }
        switch self {
        case .short: return question ? 20 : 10
        case .standard: return question ? 30 : 15
        case .long: return question ? 60 : 30
        }
    }
}

struct CallClock {
    enum Outcome: Equatable { case waiting(Int?), finish }
    let started: Double
    let preset: AnswerWait
    private(set) var first = true
    private(set) var question = false
    private var idleStart: Double?
    private var speechSamples = 0
    private struct Answer {
        let id: String
        var question: Bool
    }
    private var answers = [Answer]()

    init(now: Double, preset: AnswerWait) {
        started = now
        self.preset = preset
    }

    mutating func activity(reply: String? = nil) {
        answers.removeAll(keepingCapacity: true)
        first = false
        question = reply.map(SpokenText.questionEnding) ?? false
        idleStart = nil
    }

    /// Keep only ordering and question metadata for this turn. Correcting
    /// an older row cannot override a later answer. Removing a written duplicate
    /// restores the actual last ending without starting a new interval.
    mutating func caption(_ edit: ConversationLog.ReplyEdit) {
        if let index = answers.firstIndex(where: { $0.id == edit.id }) {
            guard edit.correction else { return }
            guard let text = edit.text else {
                answers.remove(at: index)
                question = answers.last?.question ?? false
                return
            }
            answers[index].question = SpokenText.questionEnding(text)
            guard index == answers.count - 1 else { return }
        } else {
            guard let text = edit.text, !edit.correction else { return }
            answers.append(Answer(id: edit.id, question: SpokenText.questionEnding(text)))
            if answers.count > 128 { answers.removeFirst() }
        }
        first = false
        question = answers.last?.question ?? false
        idleStart = nil
    }

    /// A transcript arriving behind a final answer describes speech that
    /// already occurred. It cannot replace the answer's question deadline.
    mutating func ownerTranscript(beforeFinalAnswer: Bool) {
        if !beforeFinalAnswer { activity() }
    }

    /// Audio can arrive before or after a caption. It establishes a real
    /// reply without erasing a question classification from that same turn.
    mutating func replyAudio(audible: Bool) {
        guard audible else { return }
        first = false
        idleStart = nil
    }

    /// Timing only. This function never filters microphone data.
    mutating func meter(level: Double, samples: Int) {
        if level < 120 { speechSamples = 0; return }
        speechSamples += samples
        if speechSamples >= 1_920 { activity() }
    }

    mutating func check(now: Double, available: Bool, busy: Bool) -> Outcome {
        let age = now - started
        if age >= 1_920 || (age >= 1_800 && !busy) { return .finish }
        guard available && !busy else {
            idleStart = nil
            speechSamples = 0
            return .waiting(nil)
        }
        if idleStart == nil { idleStart = now }
        let seconds = preset.seconds(first: first, question: question)
        let remaining = seconds - (now - (idleStart ?? now))
        if remaining <= 0 { return .finish }
        return .waiting(remaining <= 5 ? Int(ceil(remaining)) : nil)
    }
}

/// Compare an input buffer's conservative capture time, never its later
/// callback time, to a cue or playback boundary. Account for a possible
/// partially converted 20 ms block from the preceding hardware buffer.
struct CaptureBoundary {
    private var cutoff = 0.0
    mutating func discard(before instant: Double) { cutoff = max(cutoff, instant) }
    func permits(start: Double) -> Bool { start.isFinite && start >= cutoff }

    static func firstBlock(delivered: Double, duration: Double, inputLatency: Double,
                           hardware: Double?) -> Double {
        let estimate = delivered - duration - PlaybackGate.latency(inputLatency)
        let source = hardware.flatMap { $0.isFinite ? $0 : nil } ?? estimate
        return min(source, estimate) - 0.020
    }
}

/// All times use one local monotonic clock. Retiring a superseded playback
/// epoch cannot reopen the microphone during a newer reply.
struct PlaybackGate {
    private(set) var queuedSamples = 0
    private(set) var audibleSamples = 0
    private(set) var epoch = 0
    private(set) var releaseTime = 0.0
    var held = false
    var video = false
    var inputLatency = 0.0
    var outputLatency = 0.0

    static func latency(_ x: Double) -> Double {
        x.isFinite ? max(0, min(x, 2)) : 0
    }
    static func cueRelease(now: Double, duration: Double, outputLatency: Double) -> Double {
        now + max(0.50, duration + latency(outputLatency) + 0.07)
    }
    var tail: Double {
        (video ? 0.3 : 0.2 + Self.latency(outputLatency)) + Self.latency(inputLatency)
    }
    func permits(_ now: Double) -> Bool {
        !held && audibleSamples == 0 && now >= releaseTime
    }

    mutating func enqueue(samples: Int, audible: Bool) -> Int? {
        guard (1...96_000).contains(samples), queuedSamples <= 120_000 - samples else { return nil }
        queuedSamples += samples
        if audible { audibleSamples += samples }
        return epoch
    }
    mutating func played(samples: Int, audible: Bool, epoch id: Int, now: Double) {
        guard id == epoch else { return }
        queuedSamples = max(0, queuedSamples - samples)
        if audible {
            audibleSamples = max(0, audibleSamples - samples)
            releaseTime = max(releaseTime, now + tail)
        }
    }
    mutating func flush(now: Double) {
        if audibleSamples > 0 { releaseTime = max(releaseTime, now + tail) }
        audibleSamples = 0
        queuedSamples = 0
        epoch &+= 1
    }
}

/// The trainer emits one score per four 20 ms blocks. Only this final analysis
/// interval can overlap the first word in uninterrupted speech. Never retain
/// previous score intervals, or release the interval on silence or a pause.
struct TrainedWakeInterval {
    private var recent = [[Int16]]()

    mutating func observe(_ frame: [Int16]) {
        guard frame.count == 480 else { recent.removeAll(); return }
        if recent.count == 4 { recent.removeFirst() }
        recent.append(frame)
    }
    mutating func matched() -> WakeBridge {
        defer { recent.removeAll() }
        return WakeBridge(lastInterval: recent)
    }
}

/// Armed only after a match. Never reaches into arbitrary pre-match samples.
/// Retain some lead around a detected pause to protect quiet initial consonants.
struct WakeBridge {
    enum Decision: Equatable { case waiting, speech, cue }
    private var buffered: [[Int16]] = []
    private var quiet = 0
    private var active = 0
    private var pause = false
    private var shortRequest = false
    private var age = 0
    private(set) var decision = Decision.waiting
    private var interval = [[Int16]]()
    init() {}
    fileprivate init(lastInterval: [[Int16]]) {
        interval = lastInterval
        quiet = interval.reversed().prefix(while: { VoicePCM.rms($0) < 120 }).count
    }

    /// Only exact, timing-confirmed post-phrase frames may be replayed.
    /// Inspect the entire history before considering a cue. At most 280 ms
    /// of existing quiet contributes to the 700 ms live silence deadline.
    init(history: [[Int16]], afterPhrase blocks: Int) {
        guard (1...64).contains(blocks), history.count >= blocks else { return }
        for frame in history.suffix(blocks) { inspect(frame, replaying: true) }
        quiet = min(14, quiet)
        age = min(14, age)
    }

    mutating func add(_ block: [Int16]) {
        inspect(block, replaying: false)
    }

    private mutating func inspect(_ block: [Int16], replaying: Bool) {
        guard block.count == 480 && decision != .cue else { return }
        if buffered.count < 50 { buffered.append(block) }
        guard decision == .waiting else { return }
        age += 1
        if VoicePCM.rms(block) >= 120 {
            active += 1
            quiet = 0
            if active >= 4 { shortRequest = true }
            if active >= (pause ? 4 : 20) {
                if !pause && age <= 25 && !interval.isEmpty {
                    // Include the overlapping interval only after at least
                    // 400 ms of continuous request audio confirms a handoff.
                    buffered = Array((interval + buffered).prefix(50))
                }
                interval.removeAll()
                decision = .speech
            }
        } else {
            active = 0
            quiet += 1
            if quiet >= 6 {
                pause = true
                interval.removeAll()
                // A short word may finish before the continuous 400 ms
                // threshold. Keep it when a 120 ms pause confirms its end.
                if shortRequest {
                    decision = .speech
                    return
                }
                if buffered.count > 7 { buffered.removeFirst(buffered.count - 7) }
            }
            if !replaying && quiet >= 35 { decision = .cue; buffered.removeAll() }
        }
        if !replaying && decision == .waiting && age >= 50 {
            // A noisy or softly spoken onset should never get a cue over it.
            interval.removeAll()
            decision = .speech
        }
    }
    mutating func take() -> [[Int16]] {
        defer { buffered.removeAll() }
        return decision == .speech ? buffered : []
    }
}

struct FramePacer {
    private var frames = [[Int16]]()
    private var catchUp = false
    private var next = 0.0
    var count: Int { frames.count }

    mutating func add(_ samples: [Int16], buffered: Bool = false) {
        guard samples.count == 480 else { return }
        if buffered { catchUp = true }
        let limit = catchUp ? 52 : 8
        if frames.count == limit { frames.removeFirst() }
        frames.append(samples)
    }
    mutating func discard() {
        frames.removeAll()
        catchUp = false
    }
    mutating func packet(now: Double, silence: Bool = false) -> Data? {
        guard now >= next else { return nil }
        if frames.count <= 2 { catchUp = false }
        // Absorb small scheduling jitter without building drift. Never burst
        // faster than the permitted 3× catch-up rate after a delayed tick.
        next = catchUp ? now + 0.04 / 3.0 : max(now + 0.04 / 3.0, max(next, now - 0.01) + 0.04)
        if silence || frames.isEmpty {
            discard()
            return Data(repeating: 0, count: 1_920)
        }
        var payload = frames.removeFirst()
        if !frames.isEmpty { payload += frames.removeFirst() }
        else { next = now + 0.02 }
        return VoicePCM.bytes(payload)
    }
}

enum SpokenText {
    static func normalized(_ source: String) -> String {
        let folded = source.folding(options: [.widthInsensitive, .caseInsensitive],
                                    locale: Locale(identifier: "ja_JP"))
        let mapped = folded.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
            if (0x30a1...0x30f6).contains(scalar.value) { return Unicode.Scalar(scalar.value - 0x60) }
            return scalar
        }
        return String(String.UnicodeScalarView(mapped))
    }
    static func key(_ source: String) -> String {
        normalized(source).filter { $0.isLetter || $0.isNumber }
    }
    static func questionEnding(_ source: String) -> Bool {
        let endings = CharacterSet(charactersIn: ".。!！、,⋯…’'”\"」』）)】]>〉》")
            .union(.whitespacesAndNewlines)
        let text = source.trimmingCharacters(in: endings)
        return ["？", "?", "ですか", "ますか", "しょうか"].contains { text.hasSuffix($0) }
    }
    static func question(_ source: String) -> Bool {
        let folded = normalized(source)
        let words = folded.split { !$0.isLetter }
        return ["?", "何", "教えて", "について", "いつ", "なぜ", "誰", "どうして", "どこ", "説明"]
            .contains { folded.contains($0) } ||
            words.contains { ["why", "tell", "about", "what", "where", "how", "when", "who"].contains(String($0)) }
    }

    static func goodbye(_ source: String, first: Bool) -> Bool {
        let body = key(source).replacingOccurrences(of: "ー", with: "")
        guard !body.isEmpty, body.count <= 28, !source.contains("?"), !source.contains("？") else { return false }
        var terms = ["終わり", "おわり", "終了して", "通話終了", "おしまい", "切って", "きって",
                     "ばいばい", "さようなら", "さよなら", "じゃあね", "じゃね", "またね",
                     "bye", "goodbye", "hangup", "endcall", "thatsall"]
        if first {
            terms += ["もういい", "大丈夫", "だいじょうぶ", "何でもない", "なんでもない",
                      "きゃんせる", "やめて", "間違えた", "cancel", "nevermind", "nothing", "stop"]
        }
        for term in terms {
            for suffix in ["", "ください", "です", "ね", "くださいね", "please"] {
                if body == term + suffix || body == term + term + suffix { return true }
            }
        }
        return false
    }

    static func acceptsInvitation(_ source: String) -> Bool {
        let text = key(source)
        guard (1...20).contains(text.count) else { return false }
        let yes = ["はい", "うん", "いいよ", "良いよ", "どうぞ", "おっけー", "おっけい",
                   "おねがいします", "お願いします", "了解", "大丈夫", "だいじょうぶ",
                   "yes", "okay", "ok", "sure", "yeah"]
        let follow = ["", "です", "どうしたの", "どうした", "どうぞ", "なに", "何",
                      "何ですか", "どうしましたか", "いいよ", "お願いします", "聞かせて",
                      "whatsup", "goahead", "whatsthematter", "please", "whatisit"]
        return yes.contains { start in follow.contains { text == start + $0 } }
    }
}
