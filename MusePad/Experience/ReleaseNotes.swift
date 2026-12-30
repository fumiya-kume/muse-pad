import Foundation

/// The publisher can place parallel translations in Markdown sections. The
/// app treats every line as plain text, including URLs and example markup.
struct ReleaseNotes: Equatable {
    struct Part: Equatable {
        let text: String
        let original: Bool
    }

    private struct Section: Equatable {
        let language: CabinLanguage?
        let range: Range<String.Index>
    }

    private let source: String
    private let sections: [Section]

    init(_ source: String) {
        self.source = source
        self.sections = Self.scan(source)
    }

    func parts(in language: CabinLanguage) -> [Part] {
        guard !sections.isEmpty else { return [] }
        guard sections.contains(where: { $0.language == language }) else {
            // Never guess a language or substitute another Chinese script.
            // Preserve the complete publication, including its headings.
            return [Part(text: source, original: true)]
        }
        return sections.compactMap { section in
            guard section.language == nil || section.language == language else { return nil }
            let text = String(source[section.range])
            return Part(text: text, original: section.language == nil)
        }
    }

    /// Keep the normal one-line-per-change shape, without silently dropping
    /// long notes. A densely packed publication can share its last row.
    func changes(in language: CabinLanguage) -> [String] {
        parts(in: language).map(\.text).joined(separator: "\n")
            .split(maxSplits: 127, whereSeparator: { $0.isNewline })
            .map(String.init)
    }

    private static func language(_ label: Substring) -> CabinLanguage? {
        var name = label.trimmingCharacters(in: .whitespaces).lowercased()
        if name.hasPrefix("["), name.hasSuffix("]") {
            name = String(name.dropFirst().dropLast())
        }
        switch name {
        case "english": return .english
        case "日本語", "japanese": return .japanese
        case "简体中文", "中文（简体）", "中文(简体)", "simplified chinese", "chinese (simplified)":
            return .simplified
        case "繁體中文", "中文（繁體）", "中文(繁體)", "traditional chinese", "chinese (traditional)":
            return .traditional
        default:
            let tags = name.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "-" || $0 == "_" })
            guard let first = tags.first, ["en", "ja", "zh"].contains(String(first)),
                  tags.count <= 3, tags.dropFirst().allSatisfy({ tag in
                      tag == "hans" || tag == "hant" ||
                          (tag.count == 2 && tag.utf8.allSatisfy { (97...122).contains($0) })
                  }) else { return nil }
            return CabinLanguage.resolve(name)
        }
    }

    private static func scan(_ source: String) -> [Section] {
        var sections: [Section] = []
        var start = source.startIndex
        var current: CabinLanguage?
        var level = 0
        var fence: (marker: Character, length: Int)?
        func finish(_ end: String.Index) {
            let range = start..<end
            if source[range].contains(where: { !$0.isWhitespace }) {
                sections.append(Section(language: current, range: range))
            }
        }
        var cursor = start
        while cursor < source.endIndex {
            let end = source[cursor...].firstIndex(where: { $0.isNewline }) ?? source.endIndex
            let line = source[cursor..<end]
            let next = end == source.endIndex ? end : source.index(after: end)
            defer { cursor = next }
            let spaces = line.prefix(while: { $0 == " " }).count
            guard spaces <= 3 else { continue }
            let content = line.dropFirst(spaces)
            if let marker = content.first, marker == "`" || marker == "~" {
                let count = content.prefix(while: { $0 == marker }).count
                if let open = fence {
                    if marker == open.marker, count >= open.length,
                       content.dropFirst(count).allSatisfy({ $0.isWhitespace }) { fence = nil }
                } else if count >= 3 { fence = (marker, count) }
                continue
            }
            guard fence == nil, content.first == "#" else { continue }
            let depth = content.prefix(while: { $0 == "#" }).count
            let title = content.dropFirst(depth)
            guard depth <= 6, title.first?.isWhitespace == true else { continue }
            let language = Self.language(title)
            if let language {
                finish(cursor)
                current = language
                start = next
                level = depth
            } else if current != nil, depth <= level {
                // Shared sections at the same level belong to every reader.
                finish(cursor)
                current = nil
                start = cursor
            }
        }
        finish(source.endIndex)
        return sections
    }
}
