import Foundation
import XCTest
@testable import MusePad

final class LinkWireTests: XCTestCase {
    func testCanonicalTokenAndTypes() throws {
        let body = LinkWire.url64(LinkWire.randomBytes(32))
        let token = "mgst_" + body
        XCTAssertTrue(LinkRules.acceptSDK(" \n" + token + "\t") == token)
        XCTAssertNil(LinkRules.acceptSDK(String(token.dropLast()) + "B"))
        XCTAssertNil(LinkRules.acceptSDK(String(token.dropLast())))
        XCTAssertNil(LinkRules.acceptSDK("mgst_\n" + String(body.dropFirst())))
        XCTAssertNil(LinkRules.acceptSDK(String(repeating: "a", count: 48)))
        XCTAssertNil(LinkWire.integer(true))
        XCTAssertNil(LinkWire.integer(0.6))
        XCTAssertNil(LinkWire.bool(1))
        XCTAssertEqual(LinkWire.bool(false), false)
        XCTAssertEqual(LinkWire.integer(0), 0)
        XCTAssertThrowsError(try LinkWire.binary(body + "="))
    }

    func testIdentityAndFragments() throws {
        let device = LinkIdentity()
        XCTAssertEqual(device.mac.split(separator: ":").count, 6)
        XCTAssertEqual(try XCTUnwrap(UInt8(device.mac.prefix(2), radix: 16)) & 3, 2)
        XCTAssertEqual(device.name.count, 16)
        let info = device.discovery(online: true)
        XCTAssertEqual(info["node_id"] as? String, device.node)
        XCTAssertNil(info["wifi"])
        XCTAssertNil(info["firmware_version"])
        XCTAssertEqual(LinkWire.integer(info["pairing_protocol"]), 5)
        var assembly = LinkFragments()
        let source = Data(repeating: 49, count: 55)
        let packets = try LinkFragments.split(source, maximum: 20)
        XCTAssertEqual(packets.map(\.count), [20, 20, 20, 7])
        XCTAssertEqual(packets.compactMap { assembly.consume($0) }, [source])
        XCTAssertNil(assembly.consume(packets[0]))
        XCTAssertNil(assembly.consume(packets[2]))
        XCTAssertNil(assembly.consume(packets[1]))
        XCTAssertNil(assembly.consume(Data([254, 0])))
        XCTAssertNil(assembly.consume(Data([254, 0, 0, 50])))
        XCTAssertNil(assembly.consume(Data([254, 0, 2, 5])))
        XCTAssertNil(assembly.consume(Data([254, 1, 3, 5])))
        XCTAssertEqual(assembly.consume(source), source)
        XCTAssertThrowsError(try LinkFragments.split(Data(count: 8193), maximum: 512))
        XCTAssertThrowsError(try LinkFragments.split(Data(count: 8192), maximum: 20))
        XCTAssertEqual(try LinkFragments.split(Data(count: 8192), maximum: 512).first?.count, 160)
    }

    func testVMSelectionAndStrictOrigin() throws {
        let stub: LinkObject = ["vm_url": "https://fallback.invalid", "vm_name": "decoy",
                                "vm_auth_token": UUID().uuidString]
        var explicit = stub
        explicit["vm_id"] = "studio-02"
        explicit["default"] = true
        let result: LinkObject = ["vm_list": [["vm_name": "missing"], stub, explicit]]
        XCTAssertEqual(try LinkVM.select(result, preferred: nil, bound: nil).id, "studio-02")
        XCTAssertEqual(try LinkVM.select(result, preferred: "fallback", bound: nil).id, "fallback")
        XCTAssertEqual(try LinkVM.select(result, preferred: "fallback", bound: "studio-02").id, "studio-02")
        XCTAssertThrowsError(try LinkVM.select(result, preferred: "fallback", bound: "decoy"))
        let url = try LinkRules.socketURL(vm: "a-b?c&d=1%", media: true)
        XCTAssertEqual(url.query, "vm_id=a-b%3Fc%26d%3D1%25&app_id=hatch-web")
        XCTAssertTrue(LinkRules.sameOrigin(url, url))
        let foreign = try XCTUnwrap(URL(string: "wss://elsewhere.invalid"))
        XCTAssertFalse(LinkRules.sameOrigin(foreign, url))
        let port = try XCTUnwrap(URL(string: "wss://hatch.metaaivm.com:444"))
        XCTAssertFalse(LinkRules.sameOrigin(port, url))
    }

    func testProvisionAndAtomicReplacement() throws {
        var fields: LinkObject = ["ssid": "", "password": "", "token_type": "device",
                                  "access_token": UUID().uuidString, "refresh_token": "a:b:" + UUID().uuidString,
                                  "api_url": LinkRules.alternate, "preferred_vm_id": "not valid"]
        var account = try LinkAccount(provision: fields, node: LinkIdentity().node)
        XCTAssertNil(account.preferred)
        XCTAssertEqual(account.api, LinkRules.primary)
        XCTAssertEqual(account.refreshAuthorization.components(separatedBy: ":").count, 2)
        let original = account.access
        XCTAssertThrowsError(try account.commitRefresh(["access_token": UUID().uuidString], now: Date()))
        XCTAssertTrue(account.access == original)
        try account.commitRefresh(["payload": ["access_token": UUID().uuidString,
                                                "refresh_token": UUID().uuidString]], now: Date())
        XCTAssertFalse(account.access == original)
        for name in ["api_url", "api_url_v2", "noise_host"] {
            var copy = fields
            copy[name] = "https://other.invalid"
            XCTAssertThrowsError(try LinkAccount(provision: copy, node: "unused"))
        }
        fields["access_token"] = "x\n"
        XCTAssertThrowsError(try LinkAccount(provision: fields, node: "unused"))
    }

    private func moment(_ date: Date) -> LinkInstant {
        LinkInstant(wall: date, elapsed: date.timeIntervalSince1970)
    }

    func testWakeReservationSurvivesRefreshAndKeepsAccountsSeparate() throws {
        let fields: LinkObject = ["ssid": "", "password": "", "token_type": "device",
                                  "access_token": UUID().uuidString, "refresh_token": UUID().uuidString]
        let time = Date(timeIntervalSince1970: 1_770_000_000)
        var account = try LinkAccount(provision: fields, node: "test")
        account.boundVM = "test"
        XCTAssertTrue(account.reserveWake("test", at: moment(time)))
        try account.commitRefresh(["access_token": UUID().uuidString, "refresh_token": UUID().uuidString],
                                  now: time.addingTimeInterval(1))
        var resumed = try JSONDecoder().decode(LinkAccount.self, from: JSONEncoder().encode(account))
        XCTAssertFalse(resumed.reserveWake("test", at: moment(time.addingTimeInterval(29.999))))
        XCTAssertFalse(resumed.reserveWake("wrong", at: moment(time.addingTimeInterval(30))))
        XCTAssertTrue(resumed.reserveWake("test", at: moment(time.addingTimeInterval(30))))
        var replacement = try LinkAccount(provision: fields, node: "other")
        replacement.boundVM = "test"
        XCTAssertTrue(replacement.reserveWake("test", at: moment(time)))
    }

    func testReconnectLimits() {
        var state = LinkBackoff()
        XCTAssertEqual(state.delay(for: nil, vm: nil, retry: nil, uptime: 0, jitter: 1), 2)
        XCTAssertEqual(state.delay(for: 401, vm: "test", retry: nil, uptime: 0, jitter: 1), 4)
        XCTAssertEqual(state.delay(for: 401, vm: "test", retry: nil, uptime: 0, jitter: 1), 30)
        XCTAssertEqual(state.delay(for: 503, vm: "test", retry: 10000, uptime: 0), 3600)
        XCTAssertEqual(state.delay(for: nil, vm: "test", retry: nil, uptime: 30), 1)
    }
}
