import Foundation
import XCTest
@testable import MusePad

final class BrowserPolicyTests: XCTestCase {
    func testAddressAndUnicodeSearch() throws {
        XCTAssertEqual(BrowserAddress.destination(nil), BrowserAddress.home)
        XCTAssertEqual(BrowserAddress.destination("   "), BrowserAddress.home)
        let local = try XCTUnwrap(BrowserAddress.destination("/案内/今日"))
        XCTAssertEqual(local.host, "muse.ai")
        XCTAssertEqual(local.path, "/案内/今日")
        let bare = try XCTUnwrap(BrowserAddress.destination("reader.example:8080/庭"))
        XCTAssertEqual(bare.scheme, "https")
        XCTAssertEqual(bare.port, 8080)
        XCTAssertEqual(bare.path, "/庭")
        let query = "白い花 + Blue & green? #1"
        let result = try XCTUnwrap(BrowserAddress.destination(query))
        let parts = try XCTUnwrap(URLComponents(url: result, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.queryItems, [URLQueryItem(name: "q", value: query)])
        XCTAssertTrue(result.absoluteString.contains("%2B"))
        XCTAssertEqual(BrowserAddress.destination("http://reader.example")?.scheme, "http")
    }

    func testNoSchemeHandoffDownloadsOrCredentialedAndMalformedDestinations() throws {
        for invalid in [
            "custom:demo", "javascript:void(0)", "file:///empty", "data:text/plain,preview",
            "//reader.example", "https://name@reader.example", "https://reader.example:0",
            "https://reader.example:65536", "https://reader..example", "https://reader.example/%xx",
            "https://reader.example/%0d", "https://reader.example/\u{202E}help", "/\\reader.example",
            "https://read er.example", "https://reader.example:/", "https://%72eader.example/",
            "https://reader.example/\npath", "https://-reader.example/", "https://reader.example\\other"
        ] {
            XCTAssertNil(BrowserAddress.destination(invalid), invalid)
        }
        let start = try XCTUnwrap(URL(string: "https://reader.example/start"))
        XCTAssertFalse(BrowserAddress.permits(URL(string: "http://reader.example/later"), from: start))
        XCTAssertFalse(BrowserAddress.permits(URL(string: "other:elsewhere"), from: start))
        XCTAssertTrue(BrowserAddress.permits(URL(string: "https://book.example/next"), from: start))
    }

    func testRedactionAcrossTitleLabelsLinksAndCopiedPageFields() throws {
        for value in ["認証コードを表示", "PASSWORD setting", "One-time code", "Cookie details",
                      "ログイン", "credit card", "Email a@b.example", "１２３４５６", "Access token",
                      "https://reader.example/unreviewed", "暗証番号"] {
            XCTAssertEqual(BrowserPrivacy.line(value), "", value)
        }
        XCTAssertEqual(BrowserPrivacy.line("   Garden\n  catalog　　庭  "), "Garden catalog 庭")
        let safe = URL(string: "https://www.reader.example/guide?note=HIDDEN#HIDDEN")
        XCTAssertEqual(BrowserPrivacy.address(safe), "https://www.reader.example/guide")
        let privateRoute = URL(string: "https://reader.example/account/HIDDEN?note=HIDDEN")
        XCTAssertEqual(BrowserPrivacy.address(privateRoute), "https://reader.example/")
        let items = BrowserPrivacy.items([
            ["id": 90, "tag": "a", "label": "開く", "on_screen": true,
             "href": "https://reader.example/guide?note=HIDDEN", "value": "HIDDEN"],
            ["tag": "input", "type": "search", "label": "検索", "on_screen": false,
             "value": "HIDDEN", "unrecognized": "HIDDEN"]
        ])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.first?["id"] as? Int, 1)
        XCTAssertEqual(items.last?["id"] as? Int, 2)
        XCTAssertEqual(items.first?["href"] as? String, "https://reader.example/guide")
        let wire = try JSONSerialization.data(withJSONObject: items)
        XCTAssertFalse(String(decoding: wire, as: UTF8.self).contains("HIDDEN"))
    }

    func testPaginationCountsSanitizedCharactersWithoutSplittingGraphemes() throws {
        let values = ["花🌸", "password HIDDEN", "  木    air  "]
        let result = try BrowserExcerpt(["from": 1, "max_chars": 1]).fields(values)
        XCTAssertEqual(result["text"] as? String, "🌸\n木 air")
        XCTAssertEqual(result["text_length"] as? Int, "花🌸\n木 air".count)
        XCTAssertEqual(result["text_from"] as? Int, 1)
        let afterEnd = try BrowserExcerpt(["from": Int.max]).fields(values)
        XCTAssertEqual(afterEnd["text"] as? String, "")
        XCTAssertEqual(afterEnd["text_from"] as? Int, "花🌸\n木 air".count)
        XCTAssertEqual(try BrowserExcerpt([:]).limit, 3000)
        XCTAssertEqual(try BrowserExcerpt(["max_chars": 12]).limit, 200)
        XCTAssertEqual(try BrowserExcerpt(["max_chars": 9000]).limit, 8000)
        XCTAssertEqual(try BrowserExcerpt([:], compact: true).limit, 1200)
        XCTAssertThrowsError(try BrowserExcerpt(["from": -1]))
        XCTAssertThrowsError(try BrowserExcerpt(["max_chars": true]))
        XCTAssertThrowsError(try BrowserExcerpt.target(1.3))
        XCTAssertThrowsError(try BrowserExcerpt.target(0))
        XCTAssertThrowsError(try BrowserExcerpt.target(81))
        XCTAssertThrowsError(try BrowserExcerpt.target(true))
        XCTAssertEqual(try BrowserExcerpt.target(80), 80)
    }

    func testTakeoverAndExpiryInvalidateControlWithoutAutomaticHandback() {
        let start = ContinuousClock.now
        var access = BrowserAccess(now: start)
        XCTAssertEqual(access.controller, .person)
        XCTAssertFalse(access.sharing)
        access.share(control: true, now: start)
        let first = access.lease
        XCTAssertEqual(access.expiration(now: start.advanced(by: .seconds(44)), deciding: false), .none)
        access.activity(muse: true, now: start.advanced(by: .seconds(44)))
        XCTAssertEqual(access.expiration(now: start.advanced(by: .seconds(88)), deciding: false), .none)
        XCTAssertEqual(access.expiration(now: start.advanced(by: .seconds(89)), deciding: false), .takeBack)
        access.takeBack(stopSharing: false, now: start)
        XCTAssertNotEqual(access.lease, first)
        XCTAssertTrue(access.sharing)
        XCTAssertEqual(access.controller, .person)
        access.activity(muse: true, now: start)
        XCTAssertEqual(access.controller, .person)
        XCTAssertEqual(access.expiration(now: start.advanced(by: .seconds(900)), deciding: true), .none)
        XCTAssertEqual(access.expiration(now: start.advanced(by: .seconds(900)), deciding: false), .close)
        access.takeBack(stopSharing: true)
        XCTAssertFalse(access.sharing)
    }

    func testInterruptedErasureCannotReattachAFormerStore() throws {
        var ledger = BrowserProfiles()
        let guest = ledger.select(owner: nil)
        XCTAssertEqual(ledger.select(owner: nil), guest)
        let first = ledger.select(owner: "workspace-A")
        XCTAssertNotEqual(first, guest)
        let persisted = try JSONEncoder().encode(ledger)
        var restored = try JSONDecoder().decode(BrowserProfiles.self, from: persisted)
        XCTAssertEqual(restored.select(owner: "workspace-A"), first)
        let second = restored.select(owner: "workspace-B")
        XCTAssertNotEqual(first, second)
        restored.retire()
        XCTAssertEqual(restored.retired, [guest, first, second])
        let next = restored.select(owner: "workspace-B")
        XCTAssertNotEqual(next, second)
        restored.erased(first)
        XCTAssertEqual(restored.retired, [guest, second])
        XCTAssertEqual(restored.select(owner: "workspace-B"), next)
    }
}
