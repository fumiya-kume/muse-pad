import Foundation

enum SpaceInput {
    static let mib = 1_048_576
    static let imageFormats = ["png", "jpg", "jpeg", "webp"]
    static let movieFormats = ["mp4", "m4v", "3gp"]
    static let unsupported = RoomFailure("Unsupported file format")
    static let tooLarge = RoomFailure("File too large")

    // The paired channel receives one fixed, path-free explanation. The
    // import screen uses the same instructions in the owner's language.
    static let unsupportedMovie = RoomFailure("Unsupported movie format. " + movieAdvice(in: .english))

    static func movieAdvice(in language: CabinLanguage) -> String {
        language.select(
            "MusePad cannot import WebM. In the original app, export an H.264 MP4, then import the new file. Renaming a file does not convert it.",
            "MusePadではWebMを読み込めません。動画を作成したアプリでH.264のMP4として書き出し直し、新しいファイルを読み込んでください。ファイル名や拡張子を変えるだけでは変換できません。",
            "MusePad 无法导入 WebM。请在制作视频的应用中将视频重新导出为 H.264 编码的 MP4，再导入新文件。仅更改文件名或扩展名无法转换格式。",
            "MusePad 無法匯入 WebM。請在製作影片的 App 中將影片重新輸出為 H.264 編碼的 MP4，再匯入新檔案。只更改檔名或副檔名無法轉換格式。")
    }

    static func name(_ value: Any?) throws -> String {
        let word = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard (1...32).contains(word.utf8.count),
              word.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || $0 == 95 || $0 == 45 }) else {
            throw RoomFailure("Invalid name")
        }
        return word.lowercased()
    }

    static func action(_ value: Any?) throws -> String {
        let raw = try name(value)
        let suffix = raw.hasSuffix("-night") ? "-night" : ""
        let stem = String(raw.dropLast(suffix.count))
        let aliases = ["connecting": "connect", "waking": "connect", "listening": "listen",
                       "thinking": "think", "working": "think", "speaking": "speak", "sleeping": "sleep"]
        return (aliases[stem] ?? stem) + suffix
    }

    static func memo(_ input: String) -> String {
        let lines = input.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\t", with: " ")
        let clean = lines.unicodeScalars.filter {
            $0 == "\n" || ($0.properties.generalCategory != .control && !$0.properties.isBidiControl)
        }
        let text = String(String.UnicodeScalarView(clean)).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.prefix(200))
    }

    static func words(_ input: Any?) throws -> [String] {
        guard let values = input as? [String] else { throw RoomFailure("Expected words array") }
        var output: [String] = []
        for value in values {
            let word = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if (1...16).contains(word.count), !output.contains(word) {
                output.append(word)
                if output.count == 5 { break }
            }
        }
        return output
    }

    static func string(_ input: Any?) throws -> String {
        guard let text = input as? String else { throw RoomFailure("Missing or invalid text") }
        return text
    }

    static func option(_ value: Any?, _ choices: [String]) throws -> String {
        guard let value else { return choices[0] }
        guard let word = value as? String, choices.contains(word) else { throw RoomFailure("Invalid option") }
        return word
    }

    static func duration(_ fields: RoomCommand.Object, call: Bool) throws -> Int {
        let seconds = LinkWire.integer(fields["seconds"])
        let minutes = LinkWire.integer(fields["minutes"])
        guard fields["seconds"] == nil || seconds != nil,
              fields["minutes"] == nil || minutes != nil else { throw RoomFailure("Expected whole duration") }
        if let seconds { return min(600, max(5, seconds)) }
        if let minutes { return min(720, max(1, minutes)) * 60 }
        return call ? 30 : 600
    }

    static func suffix(_ path: String) throws -> String {
        guard let file = try? LinkPaths.file(path) else { throw RoomFailure("Invalid workspace path") }
        return (file as NSString).pathExtension.lowercased()
    }

    static func limit(for ext: String, widget: Bool, action: Bool = false) throws -> Int {
        if !action, imageFormats.contains(ext) { return (widget ? 4 : 8) * mib }
        if widget {
            if ext == "zip" { return 4 * mib }
            if ["htm", "html"].contains(ext) { return 2 * mib }
        } else if ext == "webm" {
            throw unsupportedMovie
        } else if movieFormats.contains(ext) { return 24 * mib }
        throw unsupported
    }

    static func checkSize(_ data: Data, max length: Int) throws {
        guard !data.isEmpty else { throw RoomFailure("Empty file") }
        guard data.count <= length else { throw tooLarge }
    }

    static func validateJSON(_ bytes: Data) throws {
        try checkSize(bytes, max: 256 * 1024)
        guard String(data: bytes, encoding: .utf8) != nil,
              let result = try? JSONSerialization.jsonObject(with: bytes),
              result is [String: Any] || result is [Any] else {
            throw RoomFailure("Expected a JSON object or array")
        }
    }

    static func validateHTML(_ bytes: Data) throws {
        guard let page = String(data: bytes, encoding: .utf8), !page.contains("\0"),
              page.range(of: #"<[a-zA-Z][a-zA-Z0-9-]*(?:\s|/?>)"#, options: .regularExpression) != nil else {
            throw RoomFailure("Invalid HTML page")
        }
    }
}

struct CardLayout: Codable, Equatable {
    let side: String
    let size: String

    init(_ fields: RoomCommand.Object) throws {
        side = try SpaceInput.option(fields["side"], ["left", "right"])
        size = try SpaceInput.option(fields["size"], ["card", "full"])
    }

    static let width = 448
    var height: Int { size == "card" ? 280 : 360 }
    var canvas: String { "\(Self.width)x\(height)" }
}

struct SpacePixels: Codable, Equatable {
    static let displayLimit = 4_096
    let width: Int
    let height: Int

    init(_ width: Int, _ height: Int, panorama: Bool, movie: Bool = false) throws {
        guard width > 0, height > 0 else { throw RoomFailure("Invalid dimensions") }
        // Compare before multiplying. Even an invalid header that names
        // two machine-sized dimensions must be safe to inspect.
        let budget = movie ? 32_000_000 : 40_000_000
        guard width <= budget / height, max(width, height) <= 16_384 else { throw SpaceInput.tooLarge }
        self.width = width
        self.height = height
        if panorama, ![2.0, 3.0].contains(where: { abs(ratio - $0) <= 0.030001 }) {
            throw RoomFailure("Expected a 2:1 or 3:1 panorama")
        }
    }

    /// Decoded property lists bypass the validating initializer.
    func safeForDisplay(panorama: Bool) -> Bool {
        (try? SpacePixels(width, height, panorama: panorama)) != nil
    }

    var ratio: Double { Double(width) / Double(height) }

    func crops(in layout: CardLayout) -> Bool {
        abs(ratio - Double(CardLayout.width) / Double(layout.height)) > 0.03
    }

    static func showsMotion(_ frames: [[UInt8]]) -> Bool {
        guard frames.count == 3, let first = frames.first, !first.isEmpty,
              frames.allSatisfy({ $0.count == first.count }) else { return false }
        for left in 0..<2 {
            for right in (left + 1)...2 {
                var delta = 0
                for i in first.indices {
                    delta += abs(Int(frames[left][i]) - Int(frames[right][i]))
                }
                if Double(delta) >= 0.4 * Double(first.count) { return true }
            }
        }
        return false
    }
}
