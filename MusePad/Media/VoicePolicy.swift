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

    static func goodbye(_ source: String, first: Bool) -> Bool {
        let body = key(source).replacingOccurrences(of: "ー", with: "")
        guard !body.isEmpty, body.count <= 28, !source.contains("?"), !source.contains("？"),
              source.rangeOfCharacter(from: CharacterSet(charactersIn: "「」『』“”\"")) == nil else { return false }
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
        if ["wont talk", "will not talk", "wont take the call", "will not take the call",
            "wont answer", "will not answer", "wont chat", "will not chat", "dont call",
            "do not call", "call me tomorrow", "try again tomorrow", "talk another time",
            "lets postpone", "lets talk tomorrow"].contains(where: response.contains) { return .no }

        let declines = ["ううん", "いいえ", "今はいい", "いまはいい", "今は無理", "今はむり",
                        "話せない", "あとで", "後で", "あとにして", "また今度", "またこんど",
                        "待って", "まって", "忙しい", "いそがしい", "やめて", "やめよう",
                        "むりです", "無理です", "断る", "辞退", "遠慮します", "結構です",
                        "後にして", "明日にして", "あしたにして", "今度にして", "今日はちょっと",
                        "きょうはちょっと", "またの機会に", "別の機会に"]
        if declines.contains(where: key.hasPrefix) || ["いや", "嫌", "やだ", "だめ", "無理", "むり"].contains(key) ||
            ["no", "nope", "decline", "later", "wait", "busy"].contains(first) ||
            ["notnow", "notrightnow", "pleasedont", "maybelater", "icanttalk", "pleasewait",
             "いいけど忙しい", "また後で", "またあとで", "ちょっと待って"].contains(where: key.hasPrefix) {
            return .no
        }
        if ["yes", "okay", "ok", "sure", "yeah"].contains(first) {
            let tail = words.dropFirst()
            if tail.contains(where: { ["later", "busy", "wait", "decline"].contains($0) }) ||
                key.contains("notnow") || key.contains("canttalk") || key.contains("nothanks") { return .no }
            if tail.contains(where: { ["cant", "couldnt", "wouldnt", "wont"].contains($0) }) ||
                ["dontwant", "donotwant", "rathernot", "ratherwouldnt", "changedmymind", "nevermind",
                 "nothank"].contains(where: key.contains) { return .no }
            if tail.contains(where: { ["maybe", "perhaps", "possibly", "unsure", "or", "if", "no", "not", "never",
                                       "but", "unless", "doubt", "don", "dont", "cannot"].contains($0) }) ||
                (tail.isEmpty && text.contains("?")) { return .unclear }
            return .yes
        }

        let starts = ["おねがいします", "お願いします", "だいじょうぶ", "大丈夫",
                      "おっけー", "おっけい", "いいよ", "良いよ", "どうぞ", "了解", "はい", "うん"]
        guard let prefix = starts.first(where: text.hasPrefix) else { return .unclear }
        let rest = String(text.dropFirst(prefix.count))
        let tail = SpokenText.key(rest)
        if tail.isEmpty { return text.contains("?") ? .unclear : .yes }
        if declines.contains(where: tail.contains) || ["無理", "やだ", "いらない", "要らない", "不要",
            "やっぱりやめ", "やめます", "やめとく", "しないで", "今はちょっと", "いまはちょっと",
            "話したくない", "出られない", "できない", "だめ"].contains(where: tail.contains) { return .no }
        if ["たら", "ならば", "かも", "迷って", "迷う", "良ければ", "よければ", "もしかしたら",
            "気が向", "まだ決め", "そうだな", "微妙", "保留", "やっぱり", "ちょっと考え"]
            .contains(where: tail.contains) { return .unclear }
        if ["かな", "だっけ", "とか", "かどうか", "たぶん", "多分", "でも", "だけど",
            "けど", "と言", "って", "とは", "ですか", "なら", "じゃない"].contains(where: tail.hasPrefix) {
            return .unclear
        }
        // Without a separator accept common follow-ups and avoid words
        // such as うんどう or はいしゃ.
        if rest.first?.isPunctuation == true || rest.first?.isWhitespace == true {
            return rest.first == "?" ? .unclear : .yes
        }
        let follow = ["どうした", "どうしま", "どうぞ", "なに", "何", "教えて", "おしえて",
                      "いいよ", "お願い", "おねがい", "聞かせて", "きかせて",
                      "今日", "きょう", "明日", "あした", "今から", "早速"]
        if tail == "です" || follow.contains(where: tail.hasPrefix) { return .yes }
        return .unclear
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
    static func chinese(_ text: String, key: String) -> Self? {
        func postponed(_ phrase: String) -> Bool {
            if ["晚一点", "晚一點", "晚一点吧", "晚一點吧", "晚一点再", "晚一點再"].contains(phrase) {
                return true
            }
            guard phrase.contains("再") else { return false }
            for time in ["明天", "明日", "今晚", "下午", "晚上", "等下", "晚一点", "晚一點", "过会", "過會"] {
                guard let range = phrase.range(of: time + "再") else { continue }
                let rest = phrase[range.upperBound...]
                if ["联系", "聯繫", "聯絡", "打", "聊", "说", "說", "接", "谈", "談"]
                    .contains(where: { rest.hasPrefix($0) }) { return true }
            }
            return false
        }
        let declines = ["不行", "不要", "不用", "不了", "没空", "沒空", "不接", "不方便", "不想",
                        "没有时间", "沒有時間", "我很忙", "我在忙", "现在忙", "現在忙", "现在不", "現在不",
                        "拒绝", "拒絕", "等一下", "等一等", "等会", "等會", "待会", "待會", "晚点", "晚點",
                        "以后再", "以後再", "稍后", "稍後", "下次", "改天", "先等等", "先别", "先別"]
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
            "不可以嗎", "再想想"].contains(where: tail.hasPrefix) || rest.first == "?" {
            return .unclear
        }
        if postponed(tail) || declines.contains(where: tail.contains) ||
            ["我不", "不可以", "算了", "别打", "別打", "别接", "別接"].contains(where: tail.contains) {
            return .no
        }
        if ["的话", "的話", "和不", "或不", "是不是", "好像", "也许", "也許", "可能", "假如", "如果", "但是",
            "可是", "不过", "不過", "看情况", "看情況", "先看看", "考虑", "考慮", "再说", "再說", "maybe",
            "notnow", "いいえ", "やっぱり", "保留", "等一会", "等一會", "改主意", "再想一", "再想想"]
            .contains(where: tail.contains) ||
            ["不", "否", "看", "no", "wait", "later"].contains(tail) || tail.hasPrefix("但") { return .unclear }
        if rest.first?.isWhitespace == true || rest.first?.isPunctuation == true { return .yes }
        let follow = ["怎么", "怎麼", "什么", "什麼", "请", "請", "说吧", "說吧", "告诉我", "告訴我",
                      "今天", "明天", "现在开始", "現在開始", "开始吧", "開始吧", "你说", "你說",
                      "有什么", "有什麼", "帮我", "幫我", "我想", "我在听", "我在聽"]
        return follow.contains(where: tail.hasPrefix) ? .yes : .unclear
    }
}
