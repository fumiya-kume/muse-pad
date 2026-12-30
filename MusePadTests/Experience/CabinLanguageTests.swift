import XCTest
@testable import MusePad

final class CabinLanguageTests: XCTestCase {
    func testScriptOverridesTerritoryAndLocaleExtensionsAreNotLanguageTags() {
        let cases: [(CabinLanguage, [String])] = [
            (.english, ["en", "en-GB", "other", ""]),
            (.japanese, ["ja", "ja-JP", "JA_us"]),
            (.simplified, ["zh-CN", "zh-SG", "zh_Hans_TW", "zh-Hans-HK", "zh-CN-u-rg-twzzzz"]),
            (.traditional, ["zh-TW", "zh-HK", "zh-MO", "zh-Hant-CN", "ZH_hant_CN", "zh-Hant-x-hans"])
        ]
        for (language, identifiers) in cases {
            for identifier in identifiers {
                XCTAssertEqual(CabinLanguage.resolve(identifier), language, identifier)
            }
        }
    }

    func testExactSizeLabelsUseTheSelectedScript() {
        XCTAssertEqual(CabinLanguage.english.byteCount(1), "1 byte")
        XCTAssertEqual(CabinLanguage.english.byteCount(2), "2 bytes")
        XCTAssertEqual(CabinLanguage.japanese.byteCount(2), "2バイト")
        XCTAssertEqual(CabinLanguage.simplified.byteCount(2), "2 字节")
        XCTAssertEqual(CabinLanguage.traditional.byteCount(2), "2 位元組")
    }

    func testSelectionChangesOnlyTheLabelAndPreservesNamesVerbatim() {
        let name = "書架 / 书架 # A"
        for language in CabinLanguage.allCases {
            XCTAssertEqual(language.select("en", "ja", "zh-Hans", "zh-Hant"), language.rawValue)
            XCTAssertEqual(language.select(name, name, name, name), name)
        }
    }
}
