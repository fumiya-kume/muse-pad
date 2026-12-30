#if os(iOS)
import XCTest
import Foundation
@testable import MusePad

final class LinkAccountTests: XCTestCase {
    private func synthetic() throws -> (LinkAccount, String) {
        let account = try LinkAccount(provision: ["ssid": "", "password": "", "token_type": "device",
            "access_token": UUID().uuidString, "refresh_token": "prefix:" + UUID().uuidString],
            node: LinkIdentity().node)
        return (account, "mgst_" + LinkWire.url64(LinkWire.randomBytes(32)))
    }

    func testSinglePeerAndNotificationBackpressure() throws {
        var peer = LinkPeer()
        let a = UUID(), b = UUID()
        XCTAssertTrue(peer.bind(a, subscription: false))
        let bytes = Data(repeating: 78, count: 30)
        let packets = try LinkFragments.split(bytes, maximum: 20)
        XCTAssertNil(peer.add(packets[0], from: a))
        XCTAssertFalse(peer.bind(b, subscription: true))
        XCTAssertNil(peer.add(packets[1], from: b))
        XCTAssertEqual(peer.add(packets[1], from: a), bytes)
        try peer.enqueue(bytes, maximum: 20)
        XCTAssertTrue(peer.bind(a, subscription: true))
        XCTAssertEqual(peer.queue, packets)
        XCTAssertFalse(peer.drop(b))
        XCTAssertEqual(peer.queue.first, packets.first)
        XCTAssertTrue(peer.offer { _ in true })
        XCTAssertTrue(peer.drop(a))
        XCTAssertTrue(peer.queue.isEmpty)
        XCTAssertTrue(peer.bind(b, subscription: true))
    }

    func testRedirectRestrictions() throws {
        let (account, sdk) = try synthetic()
        var request = try LinkAPI().request(.rotate(sdk), for: account)
        request.setValue("unused", forHTTPHeaderField: "Proxy-Authorization")
        let redirects = LinkRedirects(request)
        let same = try XCTUnwrap(URL(string: account.api + "/other"))
        XCTAssertNil(redirects.follow(URL(string: LinkRules.alternate), status: 307))
        XCTAssertNil(redirects.follow(same, status: 302))
        for _ in 1...5 {
            let kept = try XCTUnwrap(redirects.follow(same, status: 308))
            XCTAssertEqual(kept.httpMethod, "POST")
            XCTAssertTrue(kept.httpBody == request.httpBody)
            XCTAssertNil(kept.value(forHTTPHeaderField: "Proxy-Authorization"))
            XCTAssertTrue(kept.value(forHTTPHeaderField: "Authorization") == account.refreshAuthorization)
        }
        XCTAssertNil(redirects.follow(same, status: 307))
    }

    @MainActor func testRecoverOnceAndPreserveBinding() async throws {
        let (account, sdk) = try synthetic()
        var discoveries = 0
        var rotations = 0
        var stored = LinkVault.Entry(installation: UUID(), sdk: sdk, account: account)
        let api = LinkAPI { request in
            if request.url?.path == "/fetch_vms" {
                discoveries += 1
                if discoveries == 1 { throw LinkFailure.http(401, nil) }
                return ["vm_list": [["vm_id": "testing", "vm_url": "https://example.invalid",
                                     "vm_auth_token": UUID().uuidString]]]
            }
            rotations += 1
            XCTAssertNotNil(stored.account?.rotation)
            return ["access_token": UUID().uuidString, "refresh_token": UUID().uuidString]
        }
        let authority = LinkAuthority(entry: stored, api: api) { stored = $0 }
        let vm = try await authority.discover()
        XCTAssertEqual(vm.id, "testing")
        XCTAssertEqual(discoveries, 2)
        XCTAssertEqual(rotations, 1)
        XCTAssertNil(stored.account?.rotation)
        XCTAssertEqual(stored.account?.boundVM, "testing")
        XCTAssertFalse(stored.account?.refresh == account.refresh)
    }

    @MainActor func testWakeThrottleSurvivesFailedRequestAndForegroundRestoration() async throws {
        let (account, sdk) = try synthetic()
        var stored = LinkVault.Entry(installation: UUID(), sdk: sdk, account: account)
        stored.account?.boundVM = "fixture"
        var time = Date(timeIntervalSince1970: 1_770_000_010)
        var sends = 0
        let api = LinkAPI { request in
            XCTAssertEqual(request.url?.path, "/vm/wake")
            XCTAssertEqual(stored.account?.lastWake, time)
            sends += 1
            throw LinkFailure.http(502, nil)
        }
        let prior = LinkAuthority(entry: stored, api: api, now: { time }, uptime: { time.timeIntervalSince1970 }) { stored = $0 }
        await prior.wakeIfNeeded("fixture")
        XCTAssertEqual(sends, 1)
        prior.invalidate()
        let restored = try JSONDecoder().decode(LinkVault.Entry.self, from: JSONEncoder().encode(stored))
        let next = LinkAuthority(entry: restored, api: api, now: { time }, uptime: { time.timeIntervalSince1970 }) { stored = $0 }
        time.addTimeInterval(29)
        await next.wakeIfNeeded("fixture")
        XCTAssertEqual(sends, 1)
        time.addTimeInterval(1)
        await next.wakeIfNeeded("other")
        XCTAssertEqual(sends, 1)
        await next.wakeIfNeeded("fixture")
        XCTAssertEqual(sends, 2)
        next.invalidate()
        time.addTimeInterval(31)
        let locked = LinkAuthority(entry: stored, api: api, now: { time }, uptime: { time.timeIntervalSince1970 }) { _ in throw LinkFailure.locked }
        await locked.wakeIfNeeded("fixture")
        XCTAssertEqual(sends, 2)
    }

    @MainActor func testInterruptedRotationCannotReplayOnRestart() async throws {
        let (account, sdk) = try synthetic()
        var stored = LinkVault.Entry(installation: UUID(), sdk: sdk, account: account)
        var attempts = 0
        let api = LinkAPI { _ in attempts += 1; throw LinkFailure.timeout }
        let authority = LinkAuthority(entry: stored, api: api) { stored = $0 }
        do { try await authority.rotate(); XCTFail() } catch {}
        XCTAssertNotNil(stored.account?.rotation)
        let restart = LinkAuthority(entry: stored, api: api) { stored = $0 }
        do { try await restart.rotate(); XCTFail() } catch LinkFailure.retryAfter(let delay) {
            XCTAssertGreaterThan(delay, 290)
        }
        XCTAssertEqual(attempts, 1)
        restart.invalidate()
        do { _ = try await restart.discover(); XCTFail() } catch LinkFailure.closed {}
    }
}
#endif
