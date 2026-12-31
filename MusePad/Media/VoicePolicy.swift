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
        if now >= started + 1_920 || (now >= started + 1_800 && !busy) { return .finish }
        guard available && !busy else {
            idleStart = nil
            speechSamples = 0
            return .waiting(nil)
        }
        let idleSince = idleStart ?? now
        idleStart = idleSince
        let seconds = preset.seconds(first: first, question: question)
        // Add each whole-second offset directly to the origin. Subtracting
        // timestamps or counting back from a rounded deadline can shift a tick.
        if now >= idleSince + seconds { return .finish }
        for tick in 1...5 where now >= idleSince + (seconds - Double(tick)) {
            return .waiting(tick)
        }
        return .waiting(nil)
    }
}

/// Compare an input buffer's conservative capture time, never its later
/// callback time, to a cue or playback boundary. Account for a possible
/// partially converted 20 ms block from the preceding hardware buffer.
struct CaptureBoundary {
    private var cutoff = 0.0
    private var sentenceGap = 0.0
    mutating func discard(before instant: Double) { cutoff = max(cutoff, instant) }

    // A delayed audio buffer still belongs to the interval in which it
    // was captured. A tap ends the gap, never the actual hardware tail.
    mutating func heardReply(release: Double, gap: Double) {
        discard(before: release)
        sentenceGap = max(sentenceGap, gap)
    }
    mutating func interruptReply(at now: Double, release: Double) {
        discard(before: max(now, release))
        sentenceGap = 0
    }
    func permits(start: Double) -> Bool { start.isFinite && start >= max(cutoff, sentenceGap) }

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
        enqueue(samples: samples, audibleCount: audible ? samples : 0)
    }
    mutating func enqueue(samples: Int, audibleCount: Int) -> Int? {
        guard (1...96_000).contains(samples), queuedSamples <= 120_000 - samples,
              (0...samples).contains(audibleCount) else { return nil }
        queuedSamples += samples
        audibleSamples += audibleCount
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
        return ["？", "?", "ですか", "ますか", "しょうか", "吗", "嗎", "呢", "好不好", "是不是"].contains { text.hasSuffix($0) }
    }
    static func question(_ source: String) -> Bool {
        let folded = normalized(source)
        let words = folded.split { !$0.isLetter }
        return ["?", "何", "教えて", "について", "いつ", "なぜ", "誰", "どうして", "どこ", "説明", "什么", "什麼", "为什么", "為什麼",
                "怎么", "怎麼", "哪些", "哪个", "哪個", "如何", "是否", "告诉我", "告訴我", "吗", "嗎"]
            .contains { folded.contains($0) } ||
            words.contains { ["why", "tell", "about", "what", "where", "how", "when", "who"].contains(String($0)) }
    }

    // Check the original transcript before key() strips punctuation.
    // Keep apostrophes within words such as “that's” and “let’s”.
    private static func containsQuotation(_ source: String) -> Bool {
        for index in source.indices {
            let mark = source[index]
            if "「」『』｢｣“”„‟\"＂«»‹›〝〞〟".contains(mark) { return true }
            if "'’‘＇".contains(mark) {
                let next = source.index(after: index)
                guard index != source.startIndex, next != source.endIndex,
                      source[source.index(before: index)].isLetter, source[next].isLetter else { return true }
            }
        }
        return false
    }

    static func permitsShortcut(_ source: String) -> Bool {
        !containsQuotation(source) && !question(source) && !questionEnding(source)
    }

    static func goodbye(_ source: String, first: Bool) -> Bool {
        guard !containsQuotation(source), !source.contains("?"), !source.contains("？") else { return false }
        let body = key(source).replacingOccurrences(of: "ー", with: "")
        guard !body.isEmpty, body.count <= 28 else { return false }
        var terms = ["終わり", "おわり", "終了して", "通話終了", "おしまい", "切って", "きって",
                     "ばいばい", "さようなら", "さよなら", "じゃあね", "じゃね", "またね",
                     "bye", "goodbye", "hangup", "endcall", "thatsall", "endthecall",
                     "再见", "再見", "拜拜", "结束通话", "結束通話", "挂断", "掛斷", "挂电话", "掛電話",
                     "挂断电话", "掛斷電話", "请挂断", "請掛斷", "请结束通话", "請結束通話",
                     "结束对话", "結束對話", "结束聊天", "結束聊天", "下次聊", "先这样", "先這樣"]
        if first {
            terms += ["もういい", "大丈夫", "だいじょうぶ", "何でもない", "なんでもない",
                      "きゃんせる", "やめて", "間違えた", "cancel", "nevermind", "nothing", "stop", "算了", "没事", "沒事", "取消", "不用了"]
        }
        for term in terms {
            for suffix in ["", "ください", "です", "ね", "くださいね", "please"] {
                if body == term + suffix || body == term + term + suffix { return true }
            }
        }
        return false
    }

    static func acceptsInvitation(_ source: String) -> Bool {
        InvitationAnswer.classify(source) == .yes
    }
}

/// The ready signal opens the answer window. Processing and recent speech
/// can protect an in-flight reply only up to six seconds past that window.
struct InvitationWindow {
    private(set) var due: Double?
    private(set) var retries = 0
    private var lastSpeech: Double?
    private var processing = false

    mutating func ready(at time: Double) {
        due = time + 15
        lastSpeech = nil
        processing = false
    }

    mutating func speech(at time: Double) {
        guard let due, time < due else { return }
        lastSpeech = time
    }

    mutating func work(_ pending: Bool, at time: Double) {
        guard let due, time < due else { return }
        processing = pending
    }

    var end: Double? {
        guard let due else { return nil }
        let recent = lastSpeech.map { due - $0 <= 2.5 } ?? false
        return due + (recent || processing ? 6 : 0)
    }

    func expired(at time: Double) -> Bool { end.map { time >= $0 } ?? false }

    mutating func retry(at time: Double) -> Bool {
        guard retries < 2, !expired(at: time) else { return false }
        retries += 1
        ready(at: time)
        return true
    }
}

/// For invitations only. Never grant permissions or dial a number from this result.
enum InvitationAnswer: Equatable {
    case yes, no, unclear

    static func classify(_ source: String) -> Self {
        let text = SpokenText.normalized(source).trimmingCharacters(in: .whitespacesAndNewlines)
        let key = SpokenText.key(text)
        guard !key.isEmpty, text.first?.isLetter == true else { return .unclear }
        if let answer = chinese(text, key: key) { return answer }
        // Keep English contractions in one token without merging separate
        // words such as "can travel" into a negative answer.
        let words = text.filter { $0 != "'" && $0 != "’" }
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let first = words.first ?? ""
        if key.contains("はいかいいえ") || key.contains("はいといいえ") || key.contains("はいとかいいえ") ||
            key.contains("どっち") || key.contains("わからない") || key.contains("分からない") ||
            key.hasPrefix("うーん") || key.contains("かもしれ") ||
            key.hasPrefix("noproblem") || key.hasPrefix("notsure") ||
            (words.contains("yes") && words.contains("or")) { return .unclear }

        let response = words.joined(separator: " ")
        let englishYes = ["yes", "okay", "ok", "sure", "yeah"].contains(first)
        if englishPostponement(words.dropFirst(englishYes ? 1 : 0)) { return .no }
        if ["wont talk", "will not talk", "wont take the call", "will not take the call",
            "wont answer", "will not answer", "wont chat", "will not chat", "dont call",
            "do not call", "call me tomorrow", "leave me alone", "talk another time",
            "call me back", "call back", "call another time", "another time please",
            "talk tomorrow", "call tomorrow", "do this tomorrow", "lets postpone", "please postpone",
            "talk later", "chat later", "call later", "do this later", "another day",
            "lets reschedule", "please reschedule", "cant answer", "cannot answer",
            "cant talk", "cannot talk", "cant take", "cannot take", "cant speak", "cannot speak",
            "dont have time", "do not have time", "no time", "not available", "bad time",
            "not a good time", "not right now", "not today", "some other time", "please dont",
            "i need a minute", "give me a minute", "hold on", "not at the moment"]
            .contains(where: response.contains) { return .no }

        let starts = ["おねがいします", "お願いします", "だいじょうぶ", "大丈夫",
                      "おっけー", "おっけい", "いいよ", "良いよ", "どうぞ", "了解", "はい", "うん"]
        let opening = starts.first(where: text.hasPrefix)
        let body = String(key.dropFirst(opening?.count ?? (englishYes ? first.count : 0)))
        if japanesePostponement(body) { return .no }
        let declines = ["ううん", "いいえ", "今はいい", "いまはいい", "今は無理", "今はむり",
                        "話せない", "あとで", "後で", "あとにして", "また今度", "またこんど",
                        "待って", "まって", "忙しい", "いそがしい", "やめて", "やめよう",
                        "むりです", "無理です", "断る", "辞退", "遠慮します", "結構です",
                        "後にして", "今日はちょっと",
                        "きょうはちょっと", "またの機会に", "別の機会に",
                        "話せません", "話ができません", "はなせません", "はなせない", "通話できません",
                        "時間がない", "時間がありません", "時間ない", "手が離せ", "立て込んで",
                        "出られません", "出れません", "受けられません", "断ります", "お断り", "おことわり",
                        "後ほど", "のちほど", "かけ直して", "かけなおして", "掛け直して",
                        "またにして", "見送ります", "延期して", "延期します", "都合が悪い",
                        "忙しくて", "少し時間をください", "今は困る", "お待ちください", "後回しにして"]
        if declines.contains(where: key.hasPrefix) || ["いや", "嫌", "やだ", "だめ", "無理", "むり"].contains(key) ||
            ["no", "nope", "decline", "later", "wait", "busy"].contains(first) ||
            ["notnow", "notrightnow", "pleasedont", "maybelater", "icanttalk", "pleasewait",
             "いいけど忙しい", "また後で", "またあとで", "ちょっと待って"].contains(where: key.hasPrefix) {
            return .no
        }
        if englishYes {
            let tail = words.dropFirst()
            if tail.isEmpty { return text.contains("?") ? .unclear : .yes }
            let follow = tail.joined(separator: "")
            let asking = ["what", "whats", "when", "where", "which", "how", "why", "who", "will", "is",
                          "could", "can", "would", "does", "do", "are", "did"].contains(tail.first ?? "")
            if tail.contains(where: { ["busy", "wait", "decline", "postpone", "reschedule"].contains($0) }) ||
                (!asking && tail.contains("later") && (tail.count < 4 || tail.contains("but"))) ||
                declines.contains(where: follow.contains) ||
                key.contains("notnow") || key.contains("canttalk") || key.contains("nothanks") { return .no }
            if tail.contains(where: { ["cant", "couldnt", "wouldnt", "wont"].contains($0) }) ||
                ["dontwant", "donotwant", "rathernot", "ratherwouldnt", "changedmymind", "nevermind",
                 "nothank"].contains(where: key.contains) { return .no }
            if tail.contains(where: { ["maybe", "perhaps", "possibly", "unsure", "or", "if", "no", "not", "never",
                                       "but", "unless", "doubt", "don", "dont", "cannot", "uncertain", "undecided",
                                       "hesitant", "depends", "might", "havent"].contains($0) }) ||
                ["letmethink", "letmedecide", "needtothink", "thinkaboutit", "havetothink",
                 "ineedtime", "ineedmoretime", "givemeamoment", "canwewait", "imthinking", "needtodecide",
                 "timetodecide", "timetothink", "secondtothink", "secondtodecide", "makeupmymind"]
                    .contains(where: follow.contains) ||
                text.dropFirst(first.count).drop(while: { $0.isWhitespace }).first == "?" { return .unclear }
            let requests = ["tell", "show", "check", "help", "explain", "remind", "play", "read",
                            "find", "bring", "look", "start", "listen", "go", "let", "lets", "give",
                            "open", "continue", "talk", "speak", "please", "thanks", "thank", "okay"]
            let statements = ["i can ", "i want ", "i would like ", "i need ", "id like ", "im ready",
                              "im listening", "im here", "i am ready", "i am listening", "we can "]
            let continuation = tail.joined(separator: " ")
            if asking || requests.contains(tail.first ?? "") ||
                statements.contains(where: continuation.hasPrefix) || japaneseRequest(follow) ||
                chineseRequest(follow) { return .yes }
            return .unclear
        }

        guard let prefix = opening else { return .unclear }
        let rest = String(text.dropFirst(prefix.count))
        let tail = body
        if tail.isEmpty { return text.contains("?") ? .unclear : .yes }
        if declines.contains(where: tail.contains) || ["無理", "やだ", "いらない", "要らない", "不要",
            "やっぱりやめ", "やめます", "やめとく", "しないで", "今はちょっと", "いまはちょっと",
            "話したくない", "出られない", "できない", "できません", "だめ"].contains(where: tail.contains) { return .no }
        if ["たら", "ならば", "かも", "迷って", "迷う", "良ければ", "よければ", "もしかしたら",
            "気が向", "まだ決め", "そうだな", "微妙", "保留", "やっぱり", "ちょっと考え",
            "どうしよう", "どうかな", "考え中", "考えさせて", "決めかね", "決めてない",
            "決められ", "わかりません", "分かりません", "迷い中", "どうだろう"]
            .contains(where: tail.contains) { return .unclear }
        if ["かな", "だっけ", "とか", "かどうか", "たぶん", "多分", "でも", "だけど",
            "けど", "と言", "って", "とは", "ですか", "なら", "じゃない"].contains(where: tail.hasPrefix) {
            return .unclear
        }
        // Punctuation is inserted by speech recognition. It is not evidence
        // that an unknown or hesitant continuation was an affirmative.
        if rest.drop(while: { $0.isWhitespace }).first == "?" { return .unclear }
        let follow = ["どうした", "どうしま", "どうぞ", "なに", "何", "教えて", "おしえて",
                      "いいよ", "お願い", "おねがい", "聞かせて", "きかせて",
                      "話して", "聞いて", "話そう", "相談が", "今から話せます", "今から相談が", "早速"]
        if tail == "です" || follow.contains(where: tail.hasPrefix) { return .yes }
        let separated = rest.first?.isWhitespace == true || rest.first?.isPunctuation == true
        let subject = ["今日", "きょう", "明日", "あした", "来週", "来月", "明後日", "予定", "天気",
                       "今の", "今から", "いまから", "次の"]
        guard separated || subject.contains(where: tail.hasPrefix) else { return .unclear }
        return japaneseRequest(tail) ? .yes : .unclear
    }
}

/// A button press is consumed once and held for Link to release the listener.
struct InvitationHandoff {
    enum Step { case wait, open, expired, inactive }
    private var deadline: Double?

    init(at time: Double) { deadline = time + 8.25 }

    mutating func next(at time: Double, closing: Bool) -> Step {
        guard let deadline else { return .inactive }
        if time >= deadline {
            self.deadline = nil
            return .expired
        }
        guard !closing else { return .wait }
        self.deadline = nil
        return .open
    }
}

struct WakeReloadSchedule {
    private(set) var next: Double?

    mutating func failed(at time: Double) {
        next = time + (next == nil ? 5 : 60)
    }

    mutating func clear() { next = nil }
    func due(at time: Double) -> Bool { next.map { time >= $0 } ?? false }
}

/// Approximate the end of already scheduled PCM on the device clock. Queue
/// one short lead before a burst, never one before each audio packet.
struct ReplyLead {
    private var expectedEnd: Double?

    mutating func append(samples: Int, at time: Double) -> Int {
        let initial = expectedEnd.map { time - $0 > 0.35 } ?? true
        let prefix = initial ? 1_440 : 0
        expectedEnd = max(time, expectedEnd ?? time) + Double(samples + prefix) / 24_000
        return prefix
    }

    mutating func reset() { expectedEnd = nil }
}

private extension InvitationAnswer {
    // Only the requested action can defer the invitation. A date mentioned
    // in a question about a future retry is part of that question.
    static func englishPostponement(_ words: ArraySlice<String>) -> Bool {
        var request = words.joined(separator: " ")
        for filler in ["but ", "please ", "would you mind ", "could you ", "can you ", "would you ",
                       "could we ", "can we ", "lets ", "we can ", "please "] where request.hasPrefix(filler) {
            request.removeFirst(filler.count)
        }
        if request.hasSuffix(" please") { request.removeLast(" please".count) }
        if ["give me a second", "give me a few seconds", "give me a sec", "give me a moment",
            "just a second", "just a moment", "one second"].contains(request) { return true }
        let times = ["later", "tomorrow", "tonight", "after", "seconds", "minute", "minutes", "hour", "hours",
                     "week", "month", "weekend", "evening", "afternoon", "instead"]
        guard words.contains(where: times.contains) else { return false }
        if ["talk about ", "speak about ", "chat about "].contains(where: request.hasPrefix) { return false }
        return ["call me", "calling me", "call again", "ring me", "try me", "reach me", "try again",
                "try calling", "contact me", "get back to me", "phone me", "talk", "speak", "chat",
                "do it", "do this", "take this call", "make it"].contains { request.hasPrefix($0 + " ") }
    }

    static func japanesePostponement(_ phrase: String) -> Bool {
        for time in ["また", "今度", "明日", "あした", "明後日", "あさって", "来週", "らいしゅう",
                     "来月", "らいげつ", "週末", "今夜", "夕方", "分後", "時間後", "後から", "時に"] {
            guard let delay = phrase.range(of: time) else { continue }
            var rest = phrase[delay.upperBound...]
            for filler in ["の朝", "の夜", "の午後", "の午前", "以降", "頃"] where rest.hasPrefix(filler) {
                rest = rest.dropFirst(filler.count)
            }
            // “来週にしてください” moves this call. “会議を来週にしてください”
            // asks for a change to a different event.
            let lead = phrase[..<delay.lowerBound]
            let introductory = ["また", "では", "じゃあ", "それなら", "通話は", "電話は", "話は",
                                "すみませんが", "ごめん", "悪いけど", "やっぱり", "できれば"]
            if (introductory.contains(String(lead)) || lead.allSatisfy({ $0.isNumber })),
               ["にして", "にしよう", "にしましょう", "にお願い", "でお願い", "におねがい", "でおねがい",
                "に変更", "に延ばし"].contains(where: { rest.hasPrefix($0) }) { return true }
            for filler in ["に", "改めて", "また", "ご", "お"] where rest.hasPrefix(filler) {
                rest = rest.dropFirst(filler.count)
            }
            if ["連絡して", "連絡ください", "電話して", "電話ください", "電話をかけて", "かけて",
                "掛けて", "話そう", "話しましょう"].contains(where: { rest.hasPrefix($0) }) { return true }
        }
        return false
    }

    static func japaneseRequest(_ tail: String) -> Bool {
        ["教えて", "おしえて", "お願い", "おねがい", "聞かせて", "きかせて", "見せて", "確認して",
         "調べて", "探して", "かけて", "開いて", "読んで", "読み上げて", "まとめて", "ください", "くれる", "何時",
         "何が", "どこ", "いつ", "どうなっ", "ありますか", "ですか", "ますか"].contains(where: tail.contains) ||
        ["して", "したい", "知りたい", "聞きたい", "は何", "はなに", "って何", "の予定は", "の天気は"]
            .contains(where: tail.hasSuffix)
    }

    static func chineseRequest(_ tail: String) -> Bool {
        ["告诉我", "告訴我", "帮我", "幫我", "几点", "幾點", "什么时候", "什麼時候", "怎么", "怎麼",
         "天气", "天氣", "在哪", "哪里", "哪裡", "什么", "什麼", "如何", "会下雨", "會下雨", "請問", "请问"]
            .contains(where: tail.contains)
    }

    static func chinese(_ text: String, key: String) -> Self? {
        func postponed(_ phrase: String) -> Bool {
            if ["晚一点", "晚一點", "晚一点吧", "晚一點吧", "晚一点再", "晚一點再",
                "晚点", "晚點", "晚点吧", "晚點吧"].contains(phrase) {
                return true
            }
            let action = phrase.drop(while: { $0 == "请" || $0 == "請" })
            if ["稍等", "稍等一下", "稍等片刻", "稍等一会", "稍等一會", "稍等一会儿", "稍等一會兒"]
                .contains(String(action)) { return true }
            guard phrase.contains("再") else { return false }
            for time in ["明天", "明日", "明早", "明晚", "下周", "下週", "下星期", "下个月", "下個月",
                         "周末", "週末", "今晚", "下午", "晚上", "等下", "晚一点", "晚一點", "过会", "過會",
                         "晚点", "晚點", "分钟后", "分鐘後", "小时后", "小時後", "午后", "午後"] {
                guard let range = phrase.range(of: time + "再") else { continue }
                let lead = phrase[..<range.lowerBound]
                if ["告诉我", "告訴我", "帮我查", "幫我查", "请问", "請問"]
                    .contains(where: { lead.contains($0) }) { continue }
                let rest = phrase[range.upperBound...]
                if ["联系", "联络", "聯繫", "聯絡", "打", "聊", "说", "說", "接", "谈", "談", "试", "試", "给我打", "給我打"]
                    .contains(where: { rest.hasPrefix($0) }) { return true }
            }
            return false
        }
        let declines = ["不行", "不要", "不用", "不了", "没空", "沒空", "不接", "不方便", "不想",
                        "没有时间", "沒有時間", "我很忙", "我在忙", "现在忙", "現在忙", "现在不", "現在不",
                        "拒绝", "拒絕", "等一下", "等一等", "等会", "等會", "待会", "待會", "请等我", "請等我",
                        "以后再", "以後再", "稍后", "稍後", "下次", "改天", "先等等", "先别", "先別",
                        "没时间", "沒時間", "没有空", "沒有空", "接不了", "不能接", "不能说话", "不能說話",
                        "没法接", "沒法接", "没办法接", "沒辦法接", "改日", "先不接", "再打给我", "再打給我",
                        "明天打", "回头再", "回頭再", "过一会再", "過一會再", "挂了", "掛了"]
        if ["不", "否", "算了", "等等"].contains(key) || declines.contains(where: key.hasPrefix) ||
            postponed(key) { return .no }
        let starts = ["没问题", "沒問題", "我愿意", "我願意", "我接受", "可以的", "可以", "好的",
                      "好啊", "好呀", "好吧", "好", "是的", "是", "行啊", "行", "嗯嗯", "嗯", "接听", "接聽"]
        guard let start = starts.first(where: text.hasPrefix) else { return nil }
        let rest = String(text.dropFirst(start.count))
        let tail = SpokenText.key(rest)
        if tail.isEmpty { return text.contains("?") ? .unclear : .yes }
        if ["吗", "嗎", "么", "麼", "呢", "的意思", "还是", "還是", "或者", "是指", "不确定", "不確定",
            "不知道", "不一定", "说不准", "說不準", "想想", "可以吗", "可以嗎", "好不好", "不可以吗",
            "不可以嗎", "再想想"].contains(where: tail.hasPrefix) ||
            rest.drop(while: { $0.isWhitespace }).first == "?" {
            return .unclear
        }
        if ["不确定", "不確定", "不太确定", "不太確定", "不知道", "不一定"].contains(where: tail.contains) {
            return .unclear
        }
        if postponed(tail) || declines.contains(where: tail.contains) ||
            ["不可以", "算了", "别打", "別打", "别接", "別接"].contains(where: tail.contains) {
            return .no
        }
        if ["的话", "的話", "和不", "或不", "是不是", "好像", "也许", "也許", "可能", "假如", "如果", "但是",
            "可是", "不过", "不過", "看情况", "看情況", "先看看", "考虑", "考慮", "再说", "再說", "maybe",
            "notnow", "いいえ", "やっぱり", "保留", "等一会", "等一會", "改主意", "再想一", "想想",
            "想清楚再",
            "没决定", "沒決定", "没想好", "沒想好", "犹豫", "猶豫", "说不好", "說不好", "在想", "看一看"]
            .contains(where: tail.contains) ||
            ["我想一想", "我想一下", "请让我想", "請讓我想", "但"].contains(where: tail.hasPrefix) ||
            ["不", "否", "看", "no", "wait", "later"].contains(tail) { return .unclear }
        if tail.contains("我不") { return .no }
        let follow = ["怎么", "怎麼", "什么", "什麼", "请", "請", "说吧", "說吧", "告诉我", "告訴我",
                      "现在开始", "現在開始", "开始吧", "開始吧", "你说", "你說",
                      "有什么", "有什麼", "帮我", "幫我", "我想", "我在听", "我在聽"]
        if follow.contains(where: tail.hasPrefix) { return .yes }
        let separated = rest.first?.isWhitespace == true || rest.first?.isPunctuation == true
        let subject = ["今天", "明天", "下周", "下週", "现在", "現在", "几点", "幾點", "晚一点", "晚一點"]
        guard separated || subject.contains(where: tail.hasPrefix) else { return .unclear }
        return chineseRequest(tail) ? .yes : .unclear
    }
}
