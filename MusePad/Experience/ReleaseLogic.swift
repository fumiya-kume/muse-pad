import Foundation
import CoreFoundation

struct CabinVersion: Comparable, Hashable {
    let parts: [Int]
    init?(_ text: String) {
        let bare = text.first == "v" ? String(text.dropFirst()) : text
        let fields = bare.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(fields.count), fields.allSatisfy({
            (1...6).contains($0.count) && $0.utf8.allSatisfy { (48...57).contains($0) } &&
                ($0 == "0" || !$0.hasPrefix("0"))
        }) else { return nil }
        parts = fields.compactMap { Int($0) } + Array(repeating: 0, count: 3 - fields.count)
    }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
    var text: String { parts.map(String.init).joined(separator: ".") }
}

struct PublishedBuild: Identifiable, Equatable {
    let version: CabinVersion
    let date: String
    let changes: [String]
    var id: String { version.text }
}

enum ReleaseCatalog {
    static let repository = "fumiya-kume/muse-pad"
    static let page = "https://github.com/" + repository + "/releases"
    static let endpoint = "https://api.github.com/repos/" + repository + "/releases?per_page=100"

    private struct Entry: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let published_at: String?
        let html_url: String
        let body: String?
    }

    static func parse(_ bytes: Data) throws -> [PublishedBuild] {
        guard bytes.count <= 1_048_576 else { throw RoomFailure("Release metadata too large") }
        let entries = try JSONDecoder().decode([Entry].self, from: bytes)
        let time = ISO8601DateFormatter()
        var unique = Set<CabinVersion>()
        var versions = [PublishedBuild]()
        for row in entries where !row.draft && !row.prerelease {
            guard let value = CabinVersion(row.tag_name),
                  row.html_url == page + "/tag/" + row.tag_name,
                  let stamp = row.published_at, time.date(from: stamp) != nil,
                  unique.insert(value).inserted else { continue }
            let notes = (row.body ?? "").split(whereSeparator: { $0.isNewline })
                .map { String($0.prefix(240)).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0.rangeOfCharacter(from: .controlCharacters) == nil }
            versions.append(PublishedBuild(version: value, date: String(stamp.prefix(10)),
                                           changes: Array(notes.prefix(12))))
        }
        if versions.isEmpty && entries.contains(where: { !$0.draft && !$0.prerelease }) {
            throw RoomFailure("No recognized published versions")
        }
        return versions.sorted { $0.version > $1.version }
    }

    static func history(_ versions: [PublishedBuild], exact: String?, since: String?) throws -> [PublishedBuild] {
        var result = versions
        if let since {
            guard let lower = CabinVersion(since), versions.contains(where: { $0.version == lower }) else {
                throw RoomFailure("Unknown release")
            }
            result = result.filter { $0.version > lower }
        }
        if let exact {
            guard let requested = CabinVersion(exact), versions.contains(where: { $0.version == requested }) else {
                throw RoomFailure("Unknown release")
            }
            result = result.filter { $0.version == requested }
        }
        return result
    }
}

enum CabinPercentage {
    static func parse(_ value: Any?) throws -> Int {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue,
              (0...100).contains(number.doubleValue) else { throw RoomFailure("Expected a whole percent from 0 to 100") }
        return number.intValue
    }
    static func level(_ percent: Int) -> Int { min(255, max(1, Int((Double(percent) * 2.55).rounded()))) }
}
