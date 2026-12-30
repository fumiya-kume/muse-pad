import Foundation

extension CabinLanguage {
    var speechIdentifier: String {
        select("en-US", "ja-JP", "zh-CN", "zh-TW")
    }

    var recognitionName: String {
        switch self {
        case .english: return cabinText("English", "英語", "英语", "英語")
        case .japanese: return cabinText("Japanese", "日本語", "日语", "日語")
        case .simplified: return cabinText("Mandarin (China)", "中国語（中国本土）", "普通话（中国大陆）", "國語（中國大陸）")
        case .traditional: return cabinText("Mandarin (Taiwan)", "中国語（台湾）", "普通话（台湾）", "國語（台灣）")
        }
    }

    /// Kana and ASCII are unambiguous. A Han-only phrase can belong to
    /// several languages, so use the selected script without rewriting it.
    func recognitionLanguage(for phrase: String?) -> CabinLanguage {
        guard let phrase, !phrase.isEmpty else { return self }
        if phrase.allSatisfy(\.isASCII) { return .english }
        if phrase.unicodeScalars.contains(where: { (0x3040...0x30ff).contains($0.value) }) { return .japanese }
        if self == .english, phrase.unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) }) {
            return .japanese
        }
        return self
    }

    var defaultWakePhrases: [String] {
        switch self {
        case .english, .japanese: return ["Hey Muse", "ねえミューズ", "ヘイミューズ", "ヘイ Muse", "ねえ Muse"]
        case .simplified: return ["Hey Muse", "你好 Muse", "嘿 Muse", "你好缪斯", "嘿缪斯"]
        case .traditional: return ["Hey Muse", "你好 Muse", "嘿 Muse", "你好繆斯", "嘿繆斯"]
        }
    }
}

extension TrainerLine {
    func prompt(phrase: String, language: CabinLanguage) -> String {
        guard language == .simplified || language == .traditional else {
            return prompt(phrase: phrase, japanese: language == .japanese)
        }
        let simplified = language == .simplified
        let index = (number - 1) % 5
        switch group {
        case .word: return phrase
        case .sentences:
            let requests = simplified
                ? ["现在几点？", "明天天气怎么样？", "播放音乐", "调高音量", "调暗屏幕"]
                : ["現在幾點？", "明天天氣如何？", "播放音樂", "調高音量", "調暗螢幕"]
            return phrase + "，" + requests[index]
        case .talk:
            let lines = simplified
                ? ["一起喝杯茶吧", "今天天气真好", "钥匙放在哪儿了？", "我在下一站下车", "把窗户关上吧"]
                : ["一起喝杯茶吧", "今天天氣真好", "鑰匙放在哪裡了？", "我在下一站下車", "把窗戶關上吧"]
            let line = lines[index]
            guard !SpokenText.key(line).contains(SpokenText.key(phrase)) else {
                return simplified ? "请说一句不含唤醒短语的日常用语" : "請說一句不含喚醒詞的日常用語"
            }
            return line
        }
    }
}
