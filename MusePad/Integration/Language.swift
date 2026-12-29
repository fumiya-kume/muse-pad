import Foundation

func cabinText(_ english: String, _ japanese: String) -> String {
    let language = Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first
    return language?.lowercased().hasPrefix("ja") == true ? japanese : english
}
