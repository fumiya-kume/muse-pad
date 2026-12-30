import Foundation
import CoreFoundation

enum AudioInput {
    static func integer(_ input: Any?) -> Int? {
        guard let numeric = input as? NSNumber, CFGetTypeID(numeric) != CFBooleanGetTypeID() else { return nil }
        return Int(exactly: numeric.doubleValue)
    }
    static func bool(_ input: Any?) -> Bool? {
        guard let value = input as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }
    static func path(_ input: String) throws -> String {
        let raw = input.trimmingCharacters(in: .whitespaces)
        let path = String(raw.drop(while: { $0 == "/" }))
        let disallowed = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\\:?#%"))
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !raw.hasPrefix("//"), (1...255).contains(path.utf8.count),
              path.rangeOfCharacter(from: disallowed) == nil,
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
        else { throw RoomFailure("Invalid workspace audio path.") }
        return path
    }
}

enum SpokenAction: String, Codable, CaseIterable {
    case next = "media.next", previous = "media.previous"
    case play = "media.play", pause = "media.pause", restart = "media.restart"
    case queue = "media.show_queue", show = "widget.show", hide = "widget.hide"
    case louder = "audio.volume_up", quieter = "audio.volume_down"
    case brighter = "display.brightness_up", dimmer = "display.brightness_down"
    case volume = "audio.set_volume", brightness = "display.set_brightness"

    var transport: Bool { [.next, .previous, .play, .pause, .restart].contains(self) }

    func level(current: Int, small: Bool) -> Int {
        let screen = self == .brighter || self == .dimmer
        let change = small ? 10 : (screen ? 25 : 20)
        let rising = self == .brighter || self == .louder
        return max(screen ? 1 : 0, min(100, current + (rising ? change : -change)))
    }

    var example: String { example(in: .current) }

    func example(in language: CabinLanguage) -> String {
        switch self {
        case .next: return language.select("Skip this song", "次の曲にして", "下一首", "下一首")
        case .previous: return language.select("Go back a track", "前の曲にして", "上一首", "上一首")
        case .play: return language.select("Resume music", "曲をかけて", "播放音乐", "播放音樂")
        case .pause: return language.select("Pause the music", "音楽を止めて", "暂停音乐", "暫停音樂")
        case .restart: return language.select("Start over", "最初から", "从头播放", "從頭播放")
        case .queue: return language.select("Open the playlist", "再生リストを見せて", "显示播放列表", "顯示播放佇列")
        case .show: return language.select("Show my widget", "ウィジェットを開いて", "显示卡片", "顯示卡片")
        case .hide: return language.select("Hide the widget", "ウィジェットをしまって", "收起卡片", "收起卡片")
        case .louder: return language.select("Turn the volume up", "ボリュームを上げて", "调高音量", "調高音量")
        case .quieter: return language.select("Turn the volume down", "音量を下げて", "调低音量", "調低音量")
        case .brighter: return language.select("Brighten the screen", "画面を明るくして", "调高屏幕亮度", "調高螢幕亮度")
        case .dimmer: return language.select("Dim the screen", "画面を暗くして", "调低屏幕亮度", "調低螢幕亮度")
        case .volume: return language.select("Set MusePad volume", "MusePad の音量を指定", "设置 MusePad 音量", "設定 MusePad 音量")
        case .brightness: return language.select("Set brightness", "画面の明るさを指定", "设置屏幕亮度", "設定螢幕亮度")
        }
    }
}

struct QuickStep: Codable, Equatable {
    let action: SpokenAction
    var small: Bool?
    var name: String?
    var seconds: Int?
    var percent: Int?

    var object: [String: Any] {
        var p = [String: Any]()
        p["small"] = small
        p["name"] = name
        p["seconds"] = seconds
        p["percent"] = percent
        return ["command": action.rawValue, "params": p]
    }

    static func parse(_ fields: [String: Any], widgets: Set<String>) throws -> QuickStep {
        let bad = RoomFailure("Use a supported shortcut with valid parameters.")
        guard Set(fields.keys).isSubset(of: ["command", "params"]),
              let command = fields["command"] as? String, let action = SpokenAction(rawValue: command),
              let params = (fields["params"] ?? [String: Any]()) as? [String: Any] else { throw bad }
        var result = QuickStep(action: action)
        switch action {
        case .volume, .brightness:
            guard params.count == 1, let p = AudioInput.integer(params["percent"]),
                  (0...100).contains(p) else { throw bad }
            result.percent = p
        case .louder, .quieter, .brighter, .dimmer:
            if !params.isEmpty {
                guard params.count == 1, let b = AudioInput.bool(params["small"]) else { throw bad }
                result.small = b
            }
        case .show:
            guard Set(params.keys).isSubset(of: ["name", "seconds"]),
                  let name = params["name"] as? String,
                  name == "music_player" || widgets.contains(name) else { throw bad }
            result.name = name
            if params["seconds"] != nil {
                guard let s = AudioInput.integer(params["seconds"]) else { throw bad }
                result.seconds = min(43_200, max(5, s))
            }
        default:
            guard params.isEmpty else { throw bad }
        }
        return result
    }
}

struct SavedQuick: Codable, Equatable {
    let phrase: String
    let steps: [QuickStep]
    // Missing on earlier records, which were enabled by default.
    var disabled: Bool?
    var object: [String: Any] { ["phrase": phrase, "steps": steps.map(\.object)] }
}

struct QuickBook: Codable, Equatable {
    var enabled = true
    var disabled: Set<SpokenAction> = []
    var disabledWidgets: Set<String> = []
    private(set) var saved = [SavedQuick]()

    private typealias Request = (key: String, body: String, words: ArraySlice<Substring>)

    // Identify whole English words before compacting the request. A
    // connected label such as "newsplease" or "muse-pad" is one name.
    private static func request(_ phrase: String) -> Request {
        var words = SpokenText.normalized(phrase).split {
            !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_"
        }[...]
        if (words.first == "hey" && words.dropFirst().first == "muse") ||
            ((words.first == "ねえ" || words.first == "へい") && words.dropFirst().first == "みゅーず") {
            words = words.dropFirst(2)
        } else if let first = words.first, ["heymuse", "muse", "ねえみゅーず", "へいみゅーず", "みゅーず"].contains(String(first)) {
            words = words.dropFirst()
        }
        // Preserve the earlier identity used by stored restrictions. Parse
        // the spoken words separately so an English verb following a CJK
        // greeting still has a real token boundary.
        let stored = compact(words)
        var joined: String?
        if let greeting = joinedWake.first(where: { stored.key.hasPrefix($0) }),
           hasWakeBoundary(greeting, words: stored.words) {
            if stored.words.first == greeting[...] {
                words = words[stored.words.dropFirst().startIndex...]
            } else if stored.words.count >= 2, stored.words.prefix(2).joined(separator: "") == greeting {
                words = words[stored.words.dropFirst(2).startIndex...]
            } else {
                joined = greeting
            }
        }
        if words.first == "请" || words.first == "請" { words = words.dropFirst() }
        // Strip politeness only after identifying the verb and its subject.
        // For example, in "你好 Muse, Show Please" the last word is a name.
        var command = compact(words, preserveNames: true, joined: joined)
        if let joined, command.key.hasPrefix(joined) { command.key.removeFirst(joined.count) }
        if command.key.hasPrefix("请") || command.key.hasPrefix("請") { command.key.removeFirst() }
        return (stored.key, command.key, command.words)
    }

    private static let englishVerbs = ["show", "open", "hide", "close"]
    private static let showVerbs = ["show", "open", "显示", "顯示", "打开", "打開", "展示", "查看"]
    private static let hideVerbs = ["hide", "close", "收起", "隐藏", "隱藏", "关闭", "關閉"]

    private static func compact(_ input: ArraySlice<Substring>, preserveNames: Bool = false, joined: String? = nil)
        -> (key: String, words: ArraySlice<Substring>) {
        var words = input
        if words.first == "please" {
            let rest = words.dropFirst()
            let subject = preserveNames && [SpokenAction.show, .hide].contains { action in
                japaneseSubject(compactKey(rest), for: action) == ""
            }
            if !subject { words = rest }
        }
        if words.last == "please", let first = words.first {
            var verb = String(first)
            if let joined, verb.hasPrefix(joined) { verb.removeFirst(joined.count) }
            if preserveNames && (verb.hasPrefix("请") || verb.hasPrefix("請")) { verb.removeFirst() }
            let onlyName = words.count == 2 && (englishVerbs.contains(verb) ||
                (preserveNames && (showVerbs.contains(verb) || hideVerbs.contains(verb))))
            if !onlyName { words = words.dropLast() }
        }
        return (compactKey(words), words)
    }

    private static func compactKey(_ words: ArraySlice<Substring>) -> String {
        var text = words.joined(separator: "").filter { $0.isLetter || $0.isNumber }
        for prefix in ["へいみゅーず", "ねえみゅーず"] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
            break
        }
        for suffix in ["お願いします", "おねがいします", "くださいね", "ください", "お願い"] {
            if text.hasSuffix(suffix) { text.removeLast(suffix.count); break }
        }
        return text
    }

    // Intent length uses the same request body as built-in commands.
    // Persisted restrictions still include the original compact spelling.
    static func key(_ phrase: String) -> String { spokenKey(request(phrase)) }

    private static let mixedWake = ["你好muse", "嘿muse", "ねえmuse", "へいmuse"]
    private static let englishWake = ["heymuse", "muse"]
    private static let joinedWake = ["你好缪斯", "你好繆斯", "嘿缪斯", "嘿繆斯", "缪斯", "繆斯"] + mixedWake + englishWake

    private static func startsWithKanaOrHan(_ text: Substring) -> Bool {
        guard let first = text.unicodeScalars.first else { return false }
        switch first.value {
        case 0x3040...0x30ff, 0x3400...0x4dbf, 0x4e00...0x9fff, 0xf900...0xfaff, 0x20000...0x323af: return true
        default: return false
        }
    }

    private static func hasWakeBoundary(_ prefix: String, words: ArraySlice<Substring>) -> Bool {
        guard prefix.hasSuffix("muse") else { return true }
        // “Hey Muse次” crosses scripts. “MusePad”, “muse-pad” and
        // “heymusenext” each contain a single owner-chosen word.
        guard let word = words.prefix(2).first(where: { $0.contains("muse") }),
              let end = word.range(of: "muse")?.upperBound else { return false }
        return end == word.endIndex || startsWithKanaOrHan(word[end...])
    }

    // Keep the old compact spelling and its actual spoken form. Neither
    // contains "/", so a new stop cannot collide with a prior unmarked key
    // or with the older /word and /wake suffixes.
    static func revocationKey(_ phrase: String) -> String { revocationKeys(phrase).current }

    static func revocationKeys(_ phrase: String) -> (current: String, previous: String, legacy: String) {
        let request = Self.request(phrase)
        let compact = request.key
        let mixed = mixedWake.contains { compact.hasPrefix($0) } || englishWake.contains {
            compact.hasPrefix($0) && startsWithKanaOrHan(compact.dropFirst($0.count))
        }
        let previous = mixed ? compact + (request.body == compact ? "/word" : "/wake") : compact
        return ("/" + compact + "/" + spokenKey(request), previous, compact)
    }

    private static func japaneseSubject(_ request: String, for action: SpokenAction) -> String? {
        let endings = action == .show ? ["見せて", "出して", "開いて", "表示して"] : ["しまって", "閉じて", "消して", "隠して"]
        guard let end = endings.first(where: { request.hasSuffix($0) }) else { return nil }
        var subject = String(request.dropLast(end.count))
        if subject.hasSuffix("を") { subject.removeLast() }
        return subject
    }

    private static func spokenKey(_ request: Request) -> String {
        let wake = "みゅーず"
        return request.key.hasPrefix(wake) ? String(request.key.dropFirst(wake.count)) : request.body
    }

    // A joined prefix can belong to a card or to one of its spoken names.
    private static func namesCard(_ key: String, widget: (String) -> String?) -> Bool {
        if widget(key) != nil { return true }
        for action in [SpokenAction.show, .hide] {
            guard let subject = japaneseSubject(key, for: action) else { continue }
            if !subject.isEmpty, widget(subject) != nil { return true }
            let suffix = "のうぃじぇっと"
            if subject.hasSuffix(suffix), subject.count > suffix.count,
               widget(String(subject.dropLast(suffix.count))) != nil { return true }
        }
        return false
    }

    private func savedIndex(_ request: Request, widget: (String) -> String?) throws -> Int? {
        let spoken = Self.spokenKey(request)
        var candidate: Int?
        var ambiguous = false
        for i in saved.indices {
            let existing = Self.request(saved[i].phrase)
            guard Self.spokenKey(existing) == spoken else { continue }
            if existing.key == request.key { return i }
            guard !spoken.isEmpty,
                  request.key == spoken || !Self.namesCard(request.key, widget: widget),
                  existing.key == spoken || !Self.namesCard(existing.key, widget: widget) else { continue }
            if candidate != nil { ambiguous = true }
            candidate = i
        }
        // Older books may contain several forms. Only an exact key can
        // choose between them, including when one of them is disabled.
        guard !ambiguous else { throw RoomFailure("Use the exact saved phrase.") }
        return candidate
    }

    mutating func register(_ phrase: String, rules: [[String: Any]], widgets: Set<String>,
                           widget: (String) -> String? = { _ in nil }) throws -> SavedQuick {
        let display = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = Self.request(display)
        guard !Self.spokenKey(request).isEmpty,
              display.count <= 24, display.rangeOfCharacter(from: .controlCharacters) == nil,
              (1...5).contains(rules.count) else { throw RoomFailure("Choose a short phrase and 1 to 5 steps.") }
        let steps = try rules.map { try QuickStep.parse($0, widgets: widgets) }
        if let i = try savedIndex(request, widget: { key in
            widget(key) ?? widgets.first { SpokenText.key($0) == key }
        }) {
            // An alias replacement must not look like a deletion followed by
            // an addition to the durable revocation log if saving fails.
            let previous = saved[i]
            let name = Self.request(previous.phrase).key == request.key ? display : previous.phrase
            saved[i] = SavedQuick(phrase: name, steps: steps, disabled: previous.disabled)
            return saved[i]
        }
        guard saved.count < 100 else { throw RoomFailure("Remove a saved phrase first.") }
        let new = SavedQuick(phrase: display, steps: steps)
        saved.append(new)
        return new
    }
    mutating func setEnabled(_ value: Bool, phrase: String) {
        guard let index = saved.firstIndex(where: { $0.phrase == phrase }) else { return }
        saved[index].disabled = value ? nil : true
    }

    mutating func remove(_ phrase: String, widget: (String) -> String? = { _ in nil }) throws -> String {
        guard let i = try savedIndex(Self.request(phrase), widget: widget) else {
            throw RoomFailure("No matching saved phrase.")
        }
        return saved.remove(at: i).phrase
    }

    func match(_ phrase: String, widget: (String) -> String?) -> [QuickStep]? {
        resolveShortcut(phrase, widget: widget)?.steps
    }

    func resolveShortcut(_ phrase: String, widget: (String) -> String?) -> (steps: [QuickStep], saved: Bool)? {
        // Questions and quoted commands must remain ordinary conversation
        // even if their punctuation-free text matches a saved phrase.
        guard enabled, SpokenText.permitsShortcut(phrase) else { return nil }
        let request = Self.request(phrase)
        let spoken = Self.spokenKey(request)
        guard !spoken.isEmpty else { return nil }
        do {
            if let i = try savedIndex(request, widget: widget) {
                return saved[i].disabled == true ? nil : (saved[i].steps, true)
            }
        } catch { return nil }
        // A bare card name such as “ミューズ次” must not become a transport
        // command after a different saved request was ruled out above.
        if request.key != spoken, widget(request.key) != nil { return nil }
        guard let steps = builtIn(request, widget: widget) else { return nil }
        return (steps, false)
    }

    private func builtIn(_ request: Request, widget: (String) -> String?) -> [QuickStep]? {
        let key = request.key
        let words = request.words
        guard Self.spokenKey(request).count <= 24 else { return nil }
        var body = request.body
        if let result = chineseAction(body) {
            guard !disabled.contains(result.action) else { return nil }
            return [result]
        }
        // Keep a joined Japanese name for the first lookup. Only fall
        // back to the shorter request if the full name was not found.
        let namedRequest = key
        // In "show habit a bit", only the separate words are a softener.
        var plain = [Substring]()
        for word in words {
            if (word == "little" || word == "bit") && plain.last == "a" {
                plain.removeLast()
            } else { plain.append(word) }
        }
        let englishSoftener = plain.count < words.count
        if englishSoftener { body = Self.request(plain.joined(separator: " ")).key }
        if body.hasPrefix("みゅーず") { body.removeFirst("みゅーず".count) }
        let soft = ["少し", "ちょっと", "すこし"]
        let small = englishSoftener || soft.contains { key.contains($0) }
        for filler in soft + ["一旦", "いったん"] {
            body = body.replacingOccurrences(of: filler, with: "")
        }
        let patterns: [(SpokenAction, [String])] = [
            (.next, ["次", "つぎ", "次の曲", "次の曲にして", "次にして", "曲を飛ばして", "曲飛ばして", "すきっぷ",
                     "skip", "next", "nextsong", "nexttrack", "skipthissong", "skiptrack", "skipthesong"]),
            (.previous, ["ひとつ前", "前の曲", "前の曲にして", "前に戻して", "previous", "previoussong", "previoustrack", "gobackatrack"]),
            (.play, ["曲をかけて", "曲かけて", "音楽をかけて", "音楽かけて", "音楽を再生", "音楽を再生して", "ぷれいみゅーじっく", "再生", "再生して",
                     "play", "playmusic", "playthemusic", "resume", "resumemusic", "resumethemusic"]),
            (.pause, ["音楽止めて", "音楽を止めて", "曲を止めて", "とめて", "止めて", "一時停止", "一時停止して", "pause", "stop", "pausethemusic", "pausemusic", "stopmusic", "stopthemusic"]),
            (.restart, ["今の曲を頭から", "最初から", "頭から", "曲を最初から", "startover", "restart", "restartthesong"]),
            (.queue, ["再生りすとを見せて", "ぷれいりすとを開いて", "きゅーを見せて", "opentheplaylist", "showthequeue", "openplaylist", "showqueue", "openqueue"]),
            (.louder, ["ぼりゅーむを上げて", "音量を上げて", "音を上げて", "音量上げて", "音を大きくして", "turnthevolumeup", "turnupthevolume", "volumeup", "louder"]),
            (.quieter, ["うるさい", "ぼりゅーむを下げて", "音量を下げて", "音量下げて", "音を下げて", "音を小さくして", "turnthevolumedown", "turndownthevolume", "volumedown", "quieter"]),
            (.brighter, ["明るさを上げて", "画面を明るくして", "明るくして", "brightenthescreen", "brightnessup", "raisethebrightness"]),
            (.dimmer, ["明るさを下げて", "画面を暗くして", "暗くして", "dimthescreen", "brightnessdown", "lowerthebrightness"])
        ]
        if let pair = patterns.first(where: { $0.1.contains(body) }) {
            // A named card can sound like the queue after dropping a
            // modifier. Resolve the intact name before choosing that action.
            if pair.0 == .queue, namedRequest != body,
               let subject = Self.japaneseSubject(namedRequest, for: .show), let target = widget(subject) {
                guard !disabled.contains(.show), !disabledWidgets.contains(target) else { return nil }
                return [QuickStep(action: .show, name: target, seconds: 60)]
            }
            guard !disabled.contains(pair.0) else { return nil }
            // A softener changes the size of a relative adjustment only.
            // Transport and queue commands never carry a "small" parameter.
            let adjusts = [SpokenAction.louder, .quieter, .brighter, .dimmer].contains(pair.0)
            return [QuickStep(action: pair.0, small: adjusts && small ? true : nil)]
        }

        func resolve(_ subject: String) -> String? {
            if let result = widget(subject) { return result }
            if ["音楽", "みゅーじっく", "music", "musicplayer", "音乐", "音樂", "音乐播放器", "音樂播放器"].contains(subject) { return "music_player" }
            return nil
        }
        for action in [SpokenAction.show, .hide] where !disabled.contains(action) {
            let starts = action == .show ? Self.showVerbs : Self.hideVerbs
            // A saved name or alias may itself contain a modifier. Try it
            // intact first. A disabled match must never fall through.
            var subjects = [String]()
            for request in namedRequest == body ? [body] : [namedRequest, body] {
                if let subject = Self.japaneseSubject(request, for: action) {
                    subjects.append(subject)
                    if subject.hasSuffix("のうぃじぇっと") {
                        subjects.append(String(subject.dropLast("のうぃじぇっと".count)))
                    }
                } else if let start = starts.first(where: { verb in
                    guard request.hasPrefix(verb) else { return false }
                    return !Self.englishVerbs.contains(verb) || words.first == verb[...]
                }) {
                    let subject = String(request.dropFirst(start.count))
                    subjects.append(subject)
                    if Self.englishVerbs.contains(start),
                       let article = ["my", "the"].first(where: { subject.hasPrefix($0) && words.dropFirst().first == $0[...] }) {
                        subjects.append(String(subject.dropFirst(article.count)))
                    }
                }
            }
            for subject in subjects where !subject.isEmpty {
                let generic = ["うぃじぇっと", "widget", "widgets", "卡片", "小组件", "小工具", "小元件"].contains(subject)
                let named = resolve(subject)
                if named == nil, generic && action == .hide { return [QuickStep(action: .hide)] }
                guard let target = named ?? (generic ? resolve("") : nil) else { continue }
                guard !disabledWidgets.contains(target) else { return nil }
                return [action == .hide ? QuickStep(action: .hide) : QuickStep(action: .show, name: target, seconds: 60)]
            }
        }
        return nil
    }
}

private extension QuickBook {
    func chineseAction(_ text: String) -> QuickStep? {
        switch text {
        case "播放", "播放音乐", "播放音樂", "继续播放", "繼續播放", "恢复播放", "恢復播放", "放音乐", "放音樂":
            return QuickStep(action: .play)
        case "暂停", "暫停", "暂停音乐", "暫停音樂", "暂停播放", "暫停播放", "停止音乐", "停止音樂":
            return QuickStep(action: .pause)
        case "下一首", "下一首歌", "跳过这首歌", "跳過這首歌", "播放下一首": return QuickStep(action: .next)
        case "上一首", "上一首歌", "前一首", "播放上一首": return QuickStep(action: .previous)
        case "从头播放", "從頭播放", "重新播放", "从头开始", "從頭開始", "从头再播", "從頭再播":
            return QuickStep(action: .restart)
        case "播放队列", "播放佇列", "显示播放列表", "顯示播放清單", "顯示播放列表", "显示播放队列",
             "顯示播放佇列", "打开播放列表", "打開播放清單", "打開播放佇列", "打开播放队列",
             "查看播放队列", "查看播放佇列", "显示待播列表", "顯示待播清單":
            return QuickStep(action: .queue)
        default: break
        }
        var body = text
        for prefix in ["把", "将", "將"] where body.hasPrefix(prefix) {
            body.removeFirst()
            break
        }
        let soft = ["一点点", "一點點", "一点", "一點", "稍微", "稍稍", "稍微地"]
        let small = soft.contains(where: body.contains)
        for token in soft { body = body.replacingOccurrences(of: token, with: "") }
        let groups: [(SpokenAction, [String])] = [
            (.louder, ["调高音量", "調高音量", "提高音量", "增大音量", "加大音量", "调大音量", "調大音量",
                       "音量调大", "音量調大", "音量调高", "音量調高", "声音大", "聲音大", "大声", "大聲"]),
            (.quieter, ["调低音量", "調低音量", "降低音量", "减小音量", "減小音量", "调小音量", "調小音量",
                        "音量调低", "音量調低", "音量调小", "音量調小", "声音小", "聲音小", "小声", "小聲"]),
            (.brighter, ["调高屏幕亮度", "調高螢幕亮度", "提高亮度", "调高亮度", "調高亮度", "调亮屏幕", "調亮螢幕",
                         "屏幕调亮", "螢幕調亮", "亮度调高", "亮度調高", "屏幕亮", "螢幕亮"]),
            (.dimmer, ["调低屏幕亮度", "調低螢幕亮度", "降低亮度", "调低亮度", "調低亮度", "调暗屏幕", "調暗螢幕",
                       "屏幕调暗", "螢幕調暗", "亮度调低", "亮度調低", "屏幕暗", "螢幕暗"])
        ]
        guard let action = groups.first(where: { $0.1.contains(body) })?.0 else { return nil }
        return QuickStep(action: action, small: small ? true : nil)
    }
}
