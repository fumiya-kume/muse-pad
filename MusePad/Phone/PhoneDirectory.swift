import Foundation

/// A call destination is never assembled from arbitrary text by stripping out
/// unknown characters. Only display punctuation and full-width forms are safe.
struct PhoneDestination: Hashable, Sendable {
    let number: String

    init?(_ raw: String) {
        guard let value = Self.lexicalNumber(raw) else { return nil }
        let digits = String(value.drop(while: { $0 == "+" }))
        guard (3...15).contains(digits.count),
              !Self.protectedNumber(digits) else { return nil }
        self.number = value
    }

    var url: URL? { URL(string: "tel:" + number) }

    private static func lexicalNumber(_ raw: String) -> String? {
        guard raw.utf8.count <= 256 else { return nil }
        var result = ""
        var opened = false
        var countAtOpen = 0
        var started = false
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 48...57: result.unicodeScalars.append(scalar)
            case 0xFF10...0xFF19: result += String(scalar.value - 0xFF10)
            case 0x20, 0x3000, 0xA0, 0x2009, 0x202F: continue
            case 43, 0xFF0B:
                guard !started else { return nil }
                result = "+"
            case 40, 0xFF08:
                guard !opened else { return nil }
                opened = true
                countAtOpen = result.count
            case 41, 0xFF09:
                guard opened, result.count > countAtOpen else { return nil }
                opened = false
            case 45, 0xFF0D, 0x2010...0x2015, 0x2212, 46, 0xFF0E:
                guard result.last?.isNumber == true else { return nil }
            default: return nil
            }
            started = true
        }
        guard !opened, result.last?.isNumber == true else { return nil }
        return result
    }

    private static func protectedNumber(_ digits: String) -> Bool {
        // Emergency and public safety short codes. Account for a typed trunk,
        // international prefix or country code, including the Japanese CLIR codes.
        let codes: Set<String> = [
            "000", "100", "101", "102", "103", "104", "105", "106", "107", "108", "109",
            "110", "111", "112", "113", "114", "115", "116", "117", "118", "119",
            "120", "122", "123", "124", "125", "127", "128", "129", "130", "131",
            "132", "133", "140", "144", "150", "155", "156", "158", "159", "166",
            "190", "191", "192", "193", "194", "195", "197", "198", "199", "211",
            "311", "511", "611", "711", "811", "911", "912", "913", "919", "933",
            "988", "990", "991", "992", "993", "994", "995", "996", "997", "998", "999",
            "189", "1122", "9110", "9111", "1717", "7119", "8000", "116000", "116117"
        ]
        let trimmed = String(digits.drop(while: { $0 == "0" }))
        if trimmed.isEmpty || codes.contains(digits) || codes.contains(trimmed) { return true }
        // A short number ending in a protected code may have a country prefix.
        if trimmed.count <= 6 && codes.contains(String(trimmed.suffix(3))) { return true }
        for prefix in ["011", "184", "186", "81", "1", "44", "61", "64"] where digits.hasPrefix(prefix) {
            let local = digits.dropFirst(prefix.count).drop(while: { $0 == "0" })
            if local.isEmpty || codes.contains(String(local)) { return true }
        }
        return false
    }

    static func keys(_ raw: String) -> Set<String> {
        guard let number = lexicalNumber(raw) else { return [] }
        let digits = String(number.drop(while: { $0 == "+" }))
        if number.hasPrefix("+81") && digits.count >= 9 {
            let trunk = String(digits.dropFirst(2).drop(while: { $0 == "0" }))
            return ["0" + trunk, "81" + trunk, digits]
        }
        if number.hasPrefix("0") && !number.hasPrefix("00") && digits.count >= 8 {
            return [digits, "81" + digits.dropFirst()]
        }
        return [digits]
    }

    static func matches(_ value: String, query: String) -> Bool {
        let keys = self.keys(value)
        return self.keys(query).contains { query in
            keys.contains { $0 == query || (query.count >= 4 && $0.contains(query)) }
        }
    }

    static func looksNumeric(_ text: String) -> Bool {
        !text.contains(where: { $0.isLetter }) || text.contains(where: { "*#＋+＃＊".contains($0) })
    }
}

enum PhoneText {
    static func validQuery(_ input: String) -> String? {
        guard input.utf8.count <= 320 else { return nil }
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 40,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        return value
    }

    static func nameKey(_ value: String) -> String {
        let source = value.folding(options: [.widthInsensitive, .caseInsensitive],
                                   locale: Locale(identifier: "ja_JP")).precomposedStringWithCanonicalMapping
        var key = ""
        for scalar in source.unicodeScalars {
            if (0x30A1...0x30F6).contains(scalar.value), let kana = Unicode.Scalar(scalar.value - 0x60) {
                key.unicodeScalars.append(kana)
            } else if CharacterSet.alphanumerics.contains(scalar) {
                key.unicodeScalars.append(scalar)
            }
        }
        for ending in ["さん", "さま", "様", "ちゃん", "くん", "君", "氏", "先生", "殿"] {
            if key.hasSuffix(ending), key.count > ending.count {
                key.removeLast(ending.count)
                break
            }
        }
        return key
    }

    /// Bound by encoded bytes and end only on a grapheme boundary.
    static func capped(_ text: String, bytes: Int = 500) -> String {
        var result = ""
        var remaining = bytes
        for character in text {
            let width = character.utf8.count
            guard width <= remaining else { break }
            remaining -= width
            result.append(character)
        }
        return result
    }
}

struct PhonePerson: Equatable, Sendable {
    enum Label: String, Sendable { case mobile, home, work, other }
    struct Line: Equatable, Hashable, Sendable {
        var number: String
        var kind: Label
    }
    let identifier: String
    var name: String
    var reading: String?
    var numbers: [Line]

    func matches(_ query: String) -> Bool {
        if PhoneDestination.looksNumeric(query) {
            return numbers.contains { PhoneDestination.matches($0.number, query: query) }
        }
        let key = PhoneText.nameKey(query)
        return !key.isEmpty && [name, reading ?? ""].contains { PhoneText.nameKey($0).contains(key) }
    }

    /// A numeric query never discloses the other numbers of a matching person.
    static func search(_ query: String, authorized: Set<String>, among people: [PhonePerson]) -> [PhonePerson] {
        guard let query = PhoneText.validQuery(query) else { return [] }
        return people.compactMap { person in
            guard authorized.contains(person.identifier), person.matches(query) else { return nil }
            var match = person
            if PhoneDestination.looksNumeric(query) {
                match.numbers.removeAll { !PhoneDestination.matches($0.number, query: query) }
            }
            return match
        }
    }
}

struct PhoneChoice: Equatable, Identifiable, Sendable {
    let contact: String?
    let name: String
    let destination: PhoneDestination
    let kind: PhonePerson.Label
    var id: String { (contact ?? "") + "|" + destination.number }

    init(destination: PhoneDestination) {
        self.contact = nil
        self.name = ""
        self.destination = destination
        self.kind = .other
    }

    init?(person: PhonePerson, line: PhonePerson.Line) {
        guard let safe = PhoneDestination(line.number) else { return nil }
        contact = person.identifier
        name = person.name
        destination = safe
        kind = line.kind
    }

    static func options(_ people: [PhonePerson]) -> [PhoneChoice] {
        var seen = Set<String>()
        var choices = [PhoneChoice]()
        for person in people {
            for line in person.numbers {
                if let item = PhoneChoice(person: person, line: line), seen.insert(item.id).inserted {
                    choices.append(item)
                }
            }
        }
        return choices
    }
}
