import Foundation

/// Both apps follow the system's per-app language choice. An explicit
/// script takes precedence over a conflicting territory on a language tag.
enum CabinLanguage: String, CaseIterable {
    case english = "en"
    case japanese = "ja"
    case simplified = "zh-Hans"
    case traditional = "zh-Hant"

    static var current: Self {
        resolve(Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first ?? "en")
    }

    static func resolve(_ identifier: String) -> Self {
        let tags = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
        switch tags.first {
        case "ja": return .japanese
        case "zh":
            let parts = tags.dropFirst().prefix { $0.count > 1 }
            for tag in parts {
                if tag == "hant" { return .traditional }
                if tag == "hans" { return .simplified }
            }
            return parts.contains(where: { $0 == "tw" || $0 == "hk" || $0 == "mo" }) ? .traditional : .simplified
        default: return .english
        }
    }

    func select(_ english: String, _ japanese: String, _ simplified: String, _ traditional: String) -> String {
        switch self {
        case .english: return english
        case .japanese: return japanese
        case .simplified: return simplified
        case .traditional: return traditional
        }
    }
}

func cabinText(_ english: String, _ japanese: String, _ simplified: String, _ traditional: String) -> String {
    CabinLanguage.current.select(english, japanese, simplified, traditional)
}

extension CabinLanguage {
    func byteCount(_ count: Int) -> String {
        let number = count.formatted()
        return select(number + (count == 1 ? " byte" : " bytes"), number + "バイト",
                      number + " 字节", number + " 位元組")
    }
}
