import Foundation
import XCTest
@testable import MusePad

final class ReleaseNotesTests: XCTestCase {
    private func catalog(_ body: String) throws -> PublishedBuild {
        func release(_ tag: String, _ text: String, draft: Bool) -> [String: Any] {
            [
                "tag_name": tag, "published_at": "2026-02-20T02:11:00Z",
                "draft": draft, "prerelease": false, "html_url": ReleaseCatalog.page + "/tag/" + tag,
                "body": text
            ]
        }
        let data = try JSONSerialization.data(withJSONObject: [
            release("v2.0", "## [ja]\n未公開", draft: true),
            release("v1.0", body, draft: false)
        ])
        let versions = try ReleaseCatalog.parse(data)
        XCTAssertEqual(versions.map(\.id), ["1.0.0"])
        return try XCTUnwrap(versions.first)
    }

    func testPublisherSectionsFollowTheSelectedLanguageForDisplayAndHistory() throws {
        let rows: [(CabinLanguage, String)] = [
            (.english, "A. Updates"), (.japanese, "B. 更新内容"),
            (.simplified, "C. 更新说明"), (.traditional, "D. 更新說明")
        ]
        let body = rows.map { "## [\($0.0.rawValue)]\n\($0.1)" }.joined(separator: "\r\n")
        let build = try catalog(body)
        for (language, expected) in rows {
            let parts = build.notes.parts(in: language)
            XCTAssertEqual(parts.count, 1)
            XCTAssertEqual(parts.first?.original, false)
            XCTAssertEqual(parts.first?.text.trimmingCharacters(in: .newlines), expected)
            XCTAssertEqual(build.notes.changes(in: language), [expected])
            if language == .current { XCTAssertEqual(build.changes, [expected]) }
        }
    }

    func testScriptBeatsTerritoryAndSharedParagraphsRemainMarkedOriginal() {
        let body = """
        Shared preface.
        ## zh-Hant-CN
        新功能
        ### 小節
        繁體
        ## zh-Hans-TW
        简体
        ## References
        Shared link text.
        """
        let notes = ReleaseNotes(body)
        XCTAssertEqual(notes.parts(in: .traditional).map(\.original), [true, false, true])
        XCTAssertEqual(notes.changes(in: .traditional),
                       ["Shared preface.", "新功能", "### 小節", "繁體", "## References", "Shared link text."])
        XCTAssertEqual(notes.changes(in: .simplified),
                       ["Shared preface.", "简体", "## References", "Shared link text."])
        for missing: CabinLanguage in [.english, .japanese] {
            XCTAssertEqual(notes.parts(in: missing), [.init(text: body, original: true)])
        }
        let regional = ReleaseNotes("## zh-CN\n开\n## zh-TW\n開")
        XCTAssertEqual(regional.changes(in: .traditional), ["開"])
        XCTAssertEqual(regional.changes(in: .simplified), ["开"])
    }

    func testUntranslatedSourceSurvivesTheCatalogWithoutLengthLineOrWhitespaceLoss() throws {
        let detail = String(repeating: "長い原文.", count: 300)
        let source = "  Header  \r\n\r\n" + (1...25).map { "\($0)\t" + detail }.joined(separator: "\n") + "\n"
        let version = try catalog(source)
        for language in CabinLanguage.allCases {
            let original = try XCTUnwrap(version.notes.parts(in: language).first)
            XCTAssertTrue(original.original)
            XCTAssertEqual(Data(original.text.utf8), Data(source.utf8))
            XCTAssertEqual(version.notes.changes(in: language).last, "25\t" + detail)
        }
        XCTAssertTrue(ReleaseNotes(" \n").parts(in: .english).isEmpty)
    }

    func testLanguageHeadingsInCodeAndEmptyTranslationsNeverDisplaceSource() {
        let code = "~~~text\n## [ja]\nA\n~~~\n"
        let source = "## English\n" + code + "## 日本語\n \n"
        let notes = ReleaseNotes(source)
        XCTAssertEqual(notes.parts(in: .japanese), [.init(text: source, original: true)])
        XCTAssertEqual(notes.parts(in: .english), [.init(text: code, original: false)])
        let named = ReleaseNotes("## 简体中文\n中文简体\n## 繁體中文\n中文繁體\n## 日本語\n日本語")
        XCTAssertEqual(named.changes(in: .traditional), ["中文繁體"])
        XCTAssertEqual(named.changes(in: .simplified), ["中文简体"])
        XCTAssertEqual(named.changes(in: .japanese), ["日本語"])
    }
}
