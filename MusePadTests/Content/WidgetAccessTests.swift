import XCTest
@testable import MusePad

final class WidgetAccessTests: XCTestCase {
    func testLegacyListUsesExactSameHostPolicyAsArray() throws {
        let eight = (1...8).map { "data\($0).example.org" }
        let list = eight + ["DATA3.EXAMPLE.ORG.", "https://data4.example.org/path"]
        XCTAssertEqual(try WidgetHost.parse(list), eight)
        XCTAssertEqual(try WidgetHost.parse(list.joined(separator: ", ")), eight)
        for bad in ["extra.example.org", "local", "host.local", "*.example.org", "", "bad@a.example.org"] {
            let invalid = list + [bad]
            XCTAssertThrowsError(try WidgetHost.parse(invalid))
            XCTAssertThrowsError(try WidgetHost.parse(invalid.joined(separator: ",")))
        }
        XCTAssertThrowsError(try WidgetHost.parse(["a.example.org,b.example.org"]))
        XCTAssertThrowsError(try WidgetHost.parse("a.example.org,,b.example.org"))
        var grant = WidgetAccess(requesting: eight)
        XCTAssertThrowsError(try grant.decide(.remember, hosts: [eight[0], "other.example.org"],
                                             revision: grant.revision))
        XCTAssertTrue(grant.allowed.isEmpty)
    }

    func testHostControls() throws {
        XCTAssertEqual(try WidgetHost.parse(["Cloud.Example.org.", "https://cloud.example.org/data"]), ["cloud.example.org"])
        let invalid = ["*", "*.example.org", "bare", ".example.org", "d..example.org",
                       "evil-.org", "-bad.org", "bad_.org", "printer.local", "dev.internal", "box.lan",
                       "dev.home.arpa", "thing.localhost", "https://@example.org/", "https://example.org:bad",
                       "https://%65xample.org/", "[::]", "0", "4.3", "0x10.0x10"]
        for item in invalid { XCTAssertThrowsError(try WidgetHost.canonical(item)) }
        XCTAssertThrowsError(try WidgetHost.parse((1...9).map { "item\($0).example.org" }))
        XCTAssertFalse(WidgetHost.internetAddress([0, 0, 0, 0]))
        XCTAssertFalse(WidgetHost.internetAddress([UInt8](repeating: 0, count: 16)))
        XCTAssertFalse(WidgetHost.internetAddress([UInt8](repeating: 255, count: 16)))
        for first in [10, 127, 224] as [UInt8] {
            XCTAssertFalse(WidgetHost.internetAddress([first, 0, 0, 0]))
        }
    }

    func testExactDestinationAndNoOtherProtocols() throws {
        let host = ["news.example.org"]
        let accepted = try WidgetDestination("https://news.example.org/now?lang=ja", allowed: host)
        XCTAssertEqual(accepted.target, "/now?lang=ja")
        XCTAssertThrowsError(try WidgetDestination("https://news.example.org/now", allowed: []))
        for item in ["http://news.example.org/", "wss://news.example.org/", "file:///chart",
                     "https://news.example.org:444/", "https://news.example.org.example.org/",
                     "https://sub.news.example.org/", "https://news.example.org@elsewhere.example.org/",
                     "https://news.example.org/\n", "https://news.example.org/#end"] {
            XCTAssertThrowsError(try WidgetDestination(item, allowed: host))
        }
    }

    func testIndependentPromptsAndRevisionScope() throws {
        let hosts = ["a.example.org", "b.example.org", "c.example.org"]
        var a = WidgetAccess(requesting: hosts)
        var b = WidgetAccess(requesting: hosts)
        let first = a.revision
        try a.decide(.revision, hosts: [hosts[0]], revision: first)
        try a.decide(.remember, hosts: [hosts[1]], revision: first)
        try a.decide(.decline, hosts: [hosts[2]], revision: first)
        try b.decide(.decline, hosts: hosts, revision: b.revision)
        XCTAssertEqual(a.allowed.count, 2)
        XCTAssertTrue(b.allowed.isEmpty)
        XCTAssertThrowsError(try b.decide(.remember, hosts: hosts, revision: first))
        let reopened = try JSONDecoder().decode(WidgetAccess.self, from: JSONEncoder().encode(a))
        XCTAssertEqual(reopened, a)
        var replaced = WidgetAccess(requesting: hosts, replacing: reopened)
        XCTAssertEqual(replaced.pending, [hosts[0]])
        XCTAssertEqual(replaced.allowed, [hosts[1]])
        XCTAssertEqual(replaced.denied, [hosts[2]])
        XCTAssertThrowsError(try replaced.decide(.remember, hosts: hosts, revision: first))
        try replaced.decide(.decline, hosts: [hosts[1]], revision: replaced.revision)
        XCTAssertTrue(replaced.allowed.isEmpty)
        let changed = WidgetAccess(requesting: [hosts[0]], replacing: replaced)
        XCTAssertTrue(changed.choices.isEmpty)
    }
}
