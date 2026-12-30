import Foundation
import XCTest
@testable import MusePad

final class BrowserPolicyTests: XCTestCase {
    func testUnchangedDecodedAddressKeepsExactEncodedDestination() throws {
        let examples = [
            ("a%2Fb?q=x%26y%3Dz%23one#c%3Fd", "a/b?q=x&y=z#one#c?d"),
            ("%E5%BA%AD%3F1?q=50%25%20%2B%20%252F", "庭?1?q=50% + %2F"),
            ("a%2Fb", "a/b"), ("a/b", "a/b")
        ]
        let base = "https://reader.example/"
        for (encoded, decoded) in examples {
            let original = try XCTUnwrap(URL(string: base + encoded))
            let entry = BrowserAddress.Edit(location: original)
            XCTAssertEqual(entry.display, base + decoded)
            XCTAssertEqual(entry.destination(entry.display)?.absoluteString, base + encoded)
        }
    }

    func testAddressEditingKeepsURLAndSearchPolicyForOriginalAndChangedText() throws {
        let original = try XCTUnwrap(URL(string: "https://reader.example/a%2Fb"))
        let entry = BrowserAddress.Edit(location: original)
        for input in ["https://reader.example/a/b?q=x&y", "/目次", "花园", "尋找 花園", "Blue & green",
                      "http://reader.example/b", "", "file:///book", "https://name@reader.example"] {
            XCTAssertEqual(entry.destination(input), BrowserAddress.destination(input), input)
        }
        let empty = BrowserAddress.Edit(location: nil)
        XCTAssertEqual(empty.display, "")
        XCTAssertEqual(empty.destination(""), BrowserAddress.home)
        for input in ["file:///book", "https://reader.example/%0d", "https://name@reader.example"] {
            let unsafe = BrowserAddress.Edit(location: try XCTUnwrap(URL(string: input)))
            XCTAssertNil(unsafe.destination(unsafe.display))
        }
        let plain = BrowserAddress.Edit(location: try XCTUnwrap(URL(string: "http://reader.example/a%2Fb")))
        XCTAssertEqual(plain.destination(plain.display)?.absoluteString, original.absoluteString)
    }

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
        XCTAssertEqual(BrowserAddress.destination("http://reader.example")?.scheme, "https")
    }

    func testHTTPUpgradesBeforeOpeningAndNeverBecomesAFallback() throws {
        let entered = "HTTP://reader.example:80/庭?topic=a%26b#part"
        let encrypted = try XCTUnwrap(BrowserAddress.destination(entered))
        XCTAssertEqual(encrypted.scheme, "https")
        XCTAssertNil(encrypted.port)
        XCTAssertEqual(encrypted.path, "/庭")
        XCTAssertEqual(URLComponents(url: encrypted, resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "topic", value: "a&b")])
        XCTAssertEqual(encrypted.fragment, "part")
        XCTAssertEqual(BrowserAddress.destination("http://reader.example:8443/book")?.port, 8443)
        let plain = try XCTUnwrap(URL(string: entered))
        func route(activated: Bool = true, method: String = "GET", main: Bool = true,
                   target: Bool? = true, download: Bool = false) -> BrowserNavigationPlan {
            BrowserNavigationPlan(url: plain, activated: activated, method: method, mainSource: main,
                                  mainTarget: target, download: download)
        }
        XCTAssertEqual(route(), .open(encrypted))
        XCTAssertEqual(route(target: nil), .child(encrypted))
        XCTAssertEqual(route(activated: false), .deny)
        XCTAssertEqual(route(activated: false, target: nil), .deny)
        XCTAssertEqual(route(method: "POST"), .deny)
        XCTAssertEqual(route(main: false), .deny)
        XCTAssertEqual(route(target: false), .deny)
        XCTAssertEqual(route(download: true), .deny)
        XCTAssertFalse(BrowserAddress.permits(plain))
        XCTAssertFalse(BrowserAddress.permits(plain, from: encrypted))
        XCTAssertTrue(BrowserAddress.permits(encrypted))
        XCTAssertNil(BrowserAddress.destination("http://owner@reader.example/path"))
        XCTAssertNil(BrowserAddress.secureDestination(URL(string: "file:///book")))
        let items = BrowserPrivacy.items([["tag": "a", "label": "庭", "on_screen": true,
                                           "href": "http://reader.example/book?chapter=one"]])
        XCTAssertEqual(items.first?["href"] as? String, "https://reader.example/book")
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

    func testChinesePrivateLabelsAreExcludedInBothScriptsRegardlessOfAppLanguage() throws {
        for label in ["密码", "密碼", "验证码", "驗證碼", "确认码", "確認碼", "认证码", "認證碼",
                      "动态码", "動態碼", "校验码", "校驗碼", "安全码", "安全碼", "登入口令", "密鑰",
                      "手机号码", "手機號碼", "电子邮件", "電子郵件", "信用卡号", "信用卡號", "姓名"] {
            XCTAssertTrue(BrowserPrivacy.sensitive(label), label)
            XCTAssertEqual(BrowserPrivacy.line("Garden " + label), "", label)
            let candidate = ["tag": "input", "label": label, "type": "text", "on_screen": true] as [String: Any]
            XCTAssertTrue(BrowserPrivacy.items([candidate]).isEmpty, label)
            let destination = try XCTUnwrap(BrowserAddress.destination("/garden/" + label))
            XCTAssertEqual(BrowserPrivacy.address(destination), "https://muse.ai/", label)
        }
        XCTAssertEqual(BrowserPrivacy.line("花园里的小鸟"), "花园里的小鸟")
        XCTAssertEqual(BrowserPrivacy.line("花園裡的小鳥"), "花園裡的小鳥")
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

    func testReviewAndQueuedDeliveryExpireAtTheFirstClockBoundary() {
        let start = ContinuousClock.now
        let date = Date(timeIntervalSinceReferenceDate: 650_000)
        let validity = BrowserReviewWindow(date: date, now: start)
        let before = start.advanced(by: .milliseconds(34_999))
        let end = start.advanced(by: .seconds(35))
        let rewound = date.addingTimeInterval(-3600)
        XCTAssertEqual(validity.remaining(date: date, now: start), 35)
        XCTAssertTrue(validity.current(date: date.addingTimeInterval(34.999), now: before))
        XCTAssertEqual(validity.remaining(date: rewound, now: before), 1)
        XCTAssertFalse(validity.current(date: rewound, now: end))
        XCTAssertEqual(validity.remaining(date: rewound, now: end), 0)
        XCTAssertFalse(validity.current(date: date.addingTimeInterval(35), now: start))
        XCTAssertEqual(validity.remaining(date: date.addingTimeInterval(35), now: start), 0)
        XCTAssertEqual(validity.remaining(date: date.addingTimeInterval(32), now: start), 3)
    }

    func testTakeoverAndExpiryInvalidateControlWithoutAutomaticHandback() {
        let start = ContinuousClock.now
        var access = BrowserAccess(now: start)
        XCTAssertEqual(access.controller, .person)
        XCTAssertFalse(access.sharing)
        access.share(control: true, now: start)
        let first = access.lease
        XCTAssertTrue(access.sharing && access.allowsChanges)
        XCTAssertEqual(access.controller, .person)
        XCTAssertEqual(access.expiration(now: start.advanced(by: .seconds(46)), deciding: false), .none)
        XCTAssertTrue(access.beginControl(now: start))
        XCTAssertEqual(access.controller, .muse)
        XCTAssertEqual(access.lease, first)
        XCTAssertEqual(access.expiration(now: start.advanced(by: .seconds(44)), deciding: false), .none)
        access.activity(muse: true, now: start.advanced(by: .seconds(44)))
        XCTAssertEqual(access.expiration(now: start.advanced(by: .seconds(88)), deciding: false), .none)
        XCTAssertEqual(access.expiration(now: start.advanced(by: .seconds(89)), deciding: false), .takeBack)
        access.takeBack(stopSharing: false, now: start)
        XCTAssertNotEqual(access.lease, first)
        XCTAssertTrue(access.sharing)
        XCTAssertTrue(access.allowsChanges)
        XCTAssertEqual(access.controller, .person)
        access.activity(muse: true, now: start)
        XCTAssertEqual(access.controller, .person)
        XCTAssertEqual(access.expiration(now: start.advanced(by: .seconds(900)), deciding: true), .none)
        XCTAssertEqual(access.expiration(now: start.advanced(by: .seconds(900)), deciding: false), .close)
        access.takeBack(stopSharing: true)
        XCTAssertFalse(access.sharing)
        XCTAssertFalse(access.beginControl())
        access.share(control: false)
        XCTAssertTrue(access.sharing)
        XCTAssertFalse(access.beginControl())
    }

    func testPlaybackKeepsBrowserOpenWithoutRetainingRemoteTouches() {
        let start = ContinuousClock.now
        var access = BrowserAccess(now: start)
        access.share(control: true, now: start)
        XCTAssertTrue(access.beginControl(now: start))
        access.playback(true, now: start)
        XCTAssertEqual(access.expiration(now: start.advanced(by: .seconds(45)), deciding: false), .takeBack)
        access.takeBack(stopSharing: false, now: start.advanced(by: .seconds(45)))
        XCTAssertEqual(access.expiration(now: start.advanced(by: .seconds(3600)), deciding: false), .none)
        XCTAssertTrue(access.playing && access.sharing && access.allowsChanges)
        let end = start.advanced(by: .seconds(3601))
        access.playback(false, now: end)
        access.playback(false, now: end.advanced(by: .seconds(300)))
        XCTAssertEqual(access.expiration(now: end.advanced(by: .seconds(899)), deciding: false), .none)
        XCTAssertEqual(access.expiration(now: end.advanced(by: .seconds(900)), deciding: false), .close)
        XCTAssertEqual(access.expiration(now: end.advanced(by: .seconds(900)), deciding: true), .none)
    }

    func testOnlyTheOldestChildIsDiscardedWhenOpeningAFourth() {
        var parents = BrowserParents<Int>()
        XCTAssertNil(parents.push(0))
        XCTAssertNil(parents.push(1))
        XCTAssertNil(parents.push(2))
        XCTAssertEqual(parents.push(3), 1)
        XCTAssertEqual(parents.pages, [0, 2, 3])
        XCTAssertEqual(parents.pop(), 3)
        XCTAssertEqual(parents.pop(), 2)
        XCTAssertEqual(parents.pop(), 0)
        XCTAssertNil(parents.pop())
    }

    func testProcessRecoveryCoalescesAndOnlyReturnsToHome() {
        var recovery = BrowserRecovery()
        var now = ContinuousClock.now
        for delay in [2, 4, 8, 16, 32, 64, 128, 256, 512, 600, 600] {
            recovery.stopped(now: now)
            recovery.stopped(now: now.advanced(by: .seconds(1)))
            XCTAssertNil(recovery.destination(now: now.advanced(by: .seconds(delay - 1))))
            now = now.advanced(by: .seconds(delay))
            XCTAssertEqual(recovery.destination(now: now), BrowserAddress.home)
            XCTAssertNil(recovery.destination(now: now))
            recovery.loaded(now: now)
            now = now.advanced(by: .seconds(1))
        }
        now = now.advanced(by: .seconds(1800))
        recovery.stopped(now: now)
        XCTAssertEqual(recovery.due, now.advanced(by: .seconds(2)))
        recovery.cancel()
        XCTAssertNil(recovery.destination(now: now.advanced(by: .seconds(600))))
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
