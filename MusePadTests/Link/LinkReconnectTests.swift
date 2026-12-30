import Foundation
import XCTest
@testable import MusePad

final class LinkReconnectTests: XCTestCase {
    func testAnIntentWakesOnlyOneSelectedServiceAndDoesNotRestartAHandshake() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for gateway in [502, 503, 504] {
            var plan = LinkReconnect()
            XCTAssertNil(plan.takeWake(status: gateway, vm: "vm"))
            for _ in 0..<6 {
                XCTAssertFalse(plan.request(running: true, deadline: .distantPast, now: now))
            }
            XCTAssertNil(plan.takeWake(status: 401, vm: "vm"))
            XCTAssertNil(plan.takeWake(status: gateway, vm: nil))
            XCTAssertEqual(plan.takeWake(status: gateway, vm: "vm"), "vm")
            XCTAssertNil(plan.takeWake(status: gateway, vm: "vm"))
            plan.attempt()
            XCTAssertNil(plan.takeWake(status: gateway, vm: "vm"))
        }
    }

    func testAUserCanShortenOrdinaryBackoffWithoutOverridingServerCooldownOrSpinning() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var plan = LinkReconnect()
        plan.wait()
        let deadline = now.addingTimeInterval(300)
        XCTAssertFalse(plan.request(running: true, deadline: deadline, now: now))
        XCTAssertFalse(plan.request(running: true, deadline: deadline, now: deadline.addingTimeInterval(-0.1)))
        XCTAssertTrue(plan.request(running: true, deadline: deadline, now: deadline))
        XCTAssertFalse(plan.request(running: true, deadline: deadline, now: deadline))
        plan.attempt()
        plan.wait()
        XCTAssertFalse(plan.request(running: true, deadline: deadline, now: deadline.addingTimeInterval(1)))
        XCTAssertTrue(plan.request(running: true, deadline: deadline, now: deadline.addingTimeInterval(2)))
        plan = LinkReconnect()
        XCTAssertNil(plan.takeWake(status: 502, vm: "vm"))
        XCTAssertTrue(plan.request(running: false, deadline: .distantPast, now: deadline))
    }
}

#if os(iOS)
extension LinkReconnectTests {
    @MainActor func testOnlyAnIntactAccountAndTheSameSelectedVMCanPublishAServiceOutage() throws {
        var account = try LinkAccount(provision: ["ssid": "", "password": "", "token_type": "device",
            "access_token": UUID().uuidString, "refresh_token": UUID().uuidString], node: LinkIdentity().node)
        account.boundVM = "vm"
        var state = RoomLinkState()
        state.owner = try LinkOwnerStore.scope(account)
        state.status = .reconnecting
        for access in [LinkVaultAccess.checking, .locked, .corrupt] {
            state.vaultAccess = access
            XCTAssertEqual(MuseLink.failureStatus(state, account: account, selected: "vm"), .unavailable)
        }
        state.vaultAccess = .ready
        XCTAssertEqual(MuseLink.failureStatus(state, account: nil, selected: nil), .unavailable)
        XCTAssertEqual(MuseLink.failureStatus(state, account: account, selected: nil), .reconnecting)
        XCTAssertEqual(MuseLink.failureStatus(state, account: account, selected: "vm"), .serviceUnavailable)
        XCTAssertEqual(MuseLink.failureStatus(state, account: account, selected: "changed"), .unavailable)
        state.status = .ready
        XCTAssertEqual(MuseLink.failureStatus(state, account: account, selected: "vm"), .serviceUnavailable)
        state.owner = "new"
        XCTAssertEqual(MuseLink.failureStatus(state, account: account, selected: "vm"), .unavailable)
    }

    @MainActor func testRegistrationConsentMatrixProtectsBothAStaleOwnerAndAnEmptyScope() {
        for access in [LinkVaultAccess.checking, .locked, .corrupt, .ready] {
            for status in [LinkStatus.unpaired, .enrolling, .damaged, .unavailable, .reconnecting,
                           .offline, .serviceUnavailable, .ready] {
                for owner in [nil, "", "owner"] as [String?] {
                    var state = RoomLinkState()
                    state.owner = owner
                    state.status = status
                    state.vaultAccess = access
                    let local = owner == nil && [.unpaired, .enrolling, .damaged].contains(status)
                    let paired = owner == "owner" && [.ready, .reconnecting, .offline, .serviceUnavailable].contains(status)
                    let open = access == .ready && (local || paired)
                    XCTAssertEqual(state.registrationVerified, open)
                    XCTAssertEqual(PhoneRegistration(state), open ? .verified(owner) : .unavailable)
                    XCTAssertEqual(state.verifiedMediaOwner, open ? owner : nil)
                    XCTAssertEqual(state.waitingForService, open && paired && status != .ready)
                }
            }
        }
    }

    @MainActor func testRoomTapRequestsRecoveryOnlyForThePresentOwnerAndNeverQueuesAudio() throws {
        // No application features are installed. All actions are counters.
        let suite = "LinkReconnect." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let room = RoomController(defaults: defaults, installFeatures: { _, _ in })
        defer {
            room.phaseChanged(.background, protectedData: true)
            defaults.removePersistentDomain(forName: suite)
        }
        let bus = room.bus
        bus.link.owner = "owner"
        bus.link.status = .ready
        bus.link.vaultAccess = .ready
        bus.passcodeSet = false
        room.foreground = true
        room.muted = false
        var starts = 0, retries = 0, resets = 0
        bus.reconnect = { retries += 1 }
        bus.startCall = { starts += 1 }
        bus.onReset { resets += 1 }
        var archive = PhoneArchive(owner: "owner")
        PhonePriority.apply(archive, liveProof: false, busy: false, to: bus)
        room.sync()
        bus.link.status = .serviceUnavailable
        room.sync()
        XCTAssertTrue(room.registrationAvailable)
        XCTAssertTrue(bus.presenceAllowed)
        XCTAssertFalse(bus.conditions.ready)
        XCTAssertEqual(bus.conditions.phase, .sleep)
        XCTAssertEqual(bus.link.status.caption, cabinText("Muse unavailable", "Museに接続できません", "无法连接 Muse", "無法連線至 Muse"))
        room.tapMuse()
        XCTAssertEqual(retries, 1)
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(room.toast, cabinText("Reconnecting. Tap again when ready.",
                                            "再接続中です。接続後にもう一度タップしてください。",
                  "正在重新连接，请在连接后再次点按。", "正在重新連線，請在連線後再點一次。"))
        room.present(.settings)
        XCTAssertEqual(room.overlay, .settings)
        let settings = room.accessSession
        for status in [LinkStatus.reconnecting, .serviceUnavailable, .offline, .reconnecting, .ready] {
            bus.link.status = status
            room.sync()
            XCTAssertEqual(room.accessSession, settings)
            XCTAssertEqual(room.overlay, .settings)
            XCTAssertEqual(starts, 0)
            XCTAssertEqual(retries, 1)
        }
        room.closeOverlay()
        room.sync()
        room.tapMuse()
        XCTAssertEqual(starts, 1)

        bus.link.status = .serviceUnavailable
        archive.preferences.requiresPhone = true
        archive.preferences.allowOwnerAccess = true
        archive.trust = PhoneTrust(identity: .init(key: Data(count: 32)), routingHint: UUID(), lastProof: .now)
        bus.passcodeSet = true
        PhonePriority.apply(archive, liveProof: false, busy: false, to: bus)
        room.sync()
        room.tapMuse()
        XCTAssertFalse(room.settingsAllowed)
        XCTAssertEqual(retries, 1)
        PhonePriority.apply(archive, liveProof: true, busy: false, to: bus)
        room.sync()
        XCTAssertTrue(room.settingsAllowed)
        room.tapMuse()
        XCTAssertEqual(retries, 2)
        bus.link.status = .offline
        room.sync()
        room.tapMuse()
        XCTAssertEqual(retries, 2)
        bus.link.status = .unavailable
        room.sync()
        XCTAssertFalse(room.registrationAvailable)
        XCTAssertFalse(room.settingsAllowed)
        room.tapMuse()
        XCTAssertEqual(retries, 2)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(resets, 0)
    }
}
#endif
