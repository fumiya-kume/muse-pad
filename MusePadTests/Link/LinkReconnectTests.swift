import Foundation
import XCTest
@testable import MusePad

final class LinkReconnectTests: XCTestCase {
    func testAnIntentWakesOnlyOneSelectedServiceAndDoesNotRestartAHandshake() {
        let now: TimeInterval = 10_000
        for gateway in [502, 503, 504] {
            var plan = LinkReconnect()
            XCTAssertNil(plan.takeWake(status: gateway, vm: "vm"))
            for _ in 0..<6 {
                XCTAssertFalse(plan.request(running: true, deadline: 0, now: now))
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
        let now: TimeInterval = 10_000
        var plan = LinkReconnect()
        plan.wait()
        let deadline = now + 300
        XCTAssertFalse(plan.request(running: true, deadline: deadline, now: now))
        XCTAssertFalse(plan.request(running: true, deadline: deadline, now: deadline - 0.1))
        XCTAssertTrue(plan.request(running: true, deadline: deadline, now: deadline))
        XCTAssertFalse(plan.request(running: true, deadline: deadline, now: deadline))
        plan.attempt()
        plan.wait()
        XCTAssertFalse(plan.request(running: true, deadline: deadline, now: deadline + 1))
        XCTAssertTrue(plan.request(running: true, deadline: deadline, now: deadline + 2))
        plan = LinkReconnect()
        XCTAssertNil(plan.takeWake(status: 502, vm: "vm"))
        XCTAssertTrue(plan.request(running: false, deadline: 0, now: deadline))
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

    @MainActor func testLongControlRenewalWaitsForIdleCallsApprovalsAndUnchangedCapabilities() {
        let bus = RoomBus()
        bus.link.owner = "owner"
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        let idle = RoomConditions(foreground: true, linked: true, ready: true, owner: "owner")
        bus.update(idle)
        @MainActor func ready() -> Bool { MuseLink.canRenewControl(bus, callsIdle: true) }
        XCTAssertTrue(ready())
        XCTAssertFalse(MuseLink.canRenewControl(bus, callsIdle: false))
        let flags: [WritableKeyPath<RoomConditions, Bool>] = [
            \.inCall, \.preserveCall, \.holdInput, \.pendingDecision, \.preparingConversation, \.phoneBusy, \.modal
        ]
        for key in flags {
            var busy = idle
            busy[keyPath: key] = true
            bus.update(busy)
            XCTAssertFalse(ready())
        }
        var changed = idle
        changed.owner = "other"
        bus.update(changed)
        XCTAssertFalse(ready())
        bus.update(idle)
        bus.link.sending = true
        XCTAssertFalse(ready())
        bus.link.sending = false
        bus.media.announcement = true
        XCTAssertFalse(ready())
        bus.media.announcement = false
        bus.media.invitation = "Offer"
        XCTAssertFalse(ready())
        bus.media.invitation = nil
        bus.availableTraining = { ["wakeword.practice"] }
        XCTAssertFalse(ready())
        bus.availableTraining = { [] }
        XCTAssertTrue(ready())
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
        // A selected service can be unreachable without reporting suspension.
        XCTAssertFalse(bus.link.suspended)
        XCTAssertEqual(bus.conditions.phase, .idle)
        XCTAssertNil(room.attention)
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
            XCTAssertEqual(bus.conditions.phase, .idle)
            if status == .ready { XCTAssertNil(room.toast) }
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

    @MainActor private func pairedVM() throws -> LinkVault.Entry {
        var account = try LinkAccount(provision: ["ssid": "", "password": "", "token_type": "device",
            "access_token": UUID().uuidString, "refresh_token": UUID().uuidString], node: LinkIdentity().node)
        account.boundVM = "chosen"
        account.explicitVM = "chosen"
        return LinkVault.Entry(installation: UUID(), sdk: "mgst_" + LinkWire.url64(LinkWire.randomBytes(32)),
                               account: account)
    }

    #if DEBUG
    @MainActor func testAuthenticatedSuspensionAndOrdinaryFailureGiveDifferentRoomActions() async throws {
        // Use the real room and commands with a private in-memory display
        // and no device verifier, phone, microphone or network service.
        let room = RoomController(preview: .day)
        DisplayCommands.install(in: room.bus)
        defer { room.phaseChanged(.background, protectedData: true) }
        let entry = try pairedVM()
        let account = try XCTUnwrap(entry.account)
        let owner = try LinkOwnerStore.scope(account)
        var paths = [String]()
        let api = LinkAPI { request in
            paths.append(request.url?.path ?? "")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + account.access)
            let sleeping: LinkObject = ["vm_id": "chosen", "vm_state": "SUSPENDED"]
            let sibling: LinkObject = ["vm_id": "other", "vm_state": "SUSPENDED", "default": true]
            let delayed: LinkObject = ["vm_id": "chosen", "vm_state": "DELAYED",
                                       "vm_auth_token": "fixture", "vm_url": "https://chosen.invalid"]
            return ["vm_list": [sibling, paths.count == 1 ? delayed : sleeping]]
        }
        let authority = LinkAuthority(entry: entry, api: api) { _ in XCTFail("No credential change expected") }
        let bus = room.bus
        var retries = 0, starts = 0, sends = 0
        bus.reconnect = { retries += 1 }
        bus.startCall = { starts += 1 }
        bus.sendText = { _ in sends += 1 }
        bus.link.owner = owner
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.media.wakeEnabled = true
        bus.passcodeSet = false
        PhonePriority.apply(PhoneArchive(owner: owner), liveProof: false, busy: false, to: bus)
        room.foreground = true
        room.muted = false
        room.sync()

        let machine = try await authority.discover()
        XCTAssertEqual(machine.id, "chosen")
        XCTAssertFalse(machine.suspended)
        let outage = Date.now.addingTimeInterval(-130)
        let failure = MuseLink.failureStatus(bus.link, account: account, selected: machine.id)
        XCTAssertEqual(failure, .serviceUnavailable)
        bus.link = try XCTUnwrap(MuseLink.serviceState(bus.link, account: account, reporting: failure, at: outage))
        room.sync()
        XCTAssertEqual(bus.conditions.phase, .idle)
        XCTAssertFalse(bus.conditions.ready)
        XCTAssertNil(room.attention(at: outage.addingTimeInterval(119.9)))
        let retry = try XCTUnwrap(room.attention(at: outage.addingTimeInterval(120)))
        XCTAssertEqual(retry.kind, .service)
        room.performAttention(retry)
        XCTAssertEqual(retries, 1)
        XCTAssertNotNil(room.toast)

        let evidence: LinkSuspension
        do {
            _ = try await authority.discover()
            return XCTFail("An explicitly suspended machine has no socket to open")
        } catch let proof as LinkSuspension { evidence = proof }
        XCTAssertEqual(evidence.vm, "chosen")
        let status = MuseLink.failureStatus(bus.link, account: authority.entry.account, selected: evidence.vm)
        XCTAssertEqual(status, .serviceUnavailable)
        XCTAssertNil(MuseLink.serviceState(bus.link, account: account, reporting: status,
                                           suspension: LinkSuspension(vm: "other")))
        XCTAssertNil(MuseLink.serviceState(bus.link, account: try pairedVM().account,
                                           reporting: status, suspension: evidence))
        bus.link = try XCTUnwrap(MuseLink.serviceState(bus.link, account: account, reporting: status,
                                                       suspension: evidence))
        room.sync()
        XCTAssertNil(room.toast)
        room.performAttention(retry)
        XCTAssertNil(room.toast)
        let help = try XCTUnwrap(room.attention)
        XCTAssertEqual(help.kind, .suspended)
        XCTAssertEqual(help.owner, owner)
        room.performAttention(help)
        let explanation = cabinText("Open Muse on your other device to wake the service.",
                                    "別の端末でMuseを開いて、接続先の復帰をお試しください。",
                                    "请在另一台设备上打开 Muse 以唤醒服务。", "請在另一部裝置上開啟 Muse 以喚醒服務。")
        for value in [LinkStatus.serviceUnavailable, .reconnecting, .offline, .reconnecting] {
            bus.link = try XCTUnwrap(MuseLink.serviceState(bus.link, account: account, reporting: value))
            room.sync()
            XCTAssertEqual(bus.conditions.phase, .sleep)
            XCTAssertEqual(room.resting, .awake)
            XCTAssertFalse(bus.conditions.ready)
            XCTAssertFalse(bus.conditions.permitsConversation(existing: false))
            XCTAssertEqual(room.attention?.kind, .suspended)
            XCTAssertEqual(room.toast, explanation)
        }
        let health = try XCTUnwrap(bus.commands["muserooms.health"])
        let report = try await health.run([:])
        XCTAssertEqual(report["wake_word_enabled"] as? Bool, true)
        XCTAssertEqual(report["wake_listening_active"] as? Bool, false)
        XCTAssertNil(report["hardware_mic_muted"])
        XCTAssertEqual(paths, ["/fetch_vms", "/fetch_vms"])

        bus.link = try XCTUnwrap(MuseLink.serviceState(bus.link, account: account, reporting: .ready))
        room.sync()
        XCTAssertTrue(bus.conditions.ready)
        XCTAssertEqual(bus.conditions.phase, .idle)
        XCTAssertFalse(bus.link.suspended)
        XCTAssertNil(bus.link.unavailableSince)
        XCTAssertNil(room.attention)
        room.performAttention(help)
        XCTAssertNil(room.toast)
        XCTAssertEqual(retries, 1)
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(sends, 0)

        // A new outage has its own notice even if the person and VM match.
        let nextOutage = try XCTUnwrap(MuseLink.serviceState(bus.link, account: account, reporting: status,
                                                            suspension: evidence))
        bus.link = nextOutage
        room.sync()
        room.performAttention(help)
        XCTAssertNil(room.toast)
        room.performAttention(try XCTUnwrap(room.attention))
        XCTAssertEqual(room.toast, explanation)
        var preparations = 0
        bus.prepareConversation = { [weak bus] in
            preparations += 1
            let bus = try XCTUnwrap(bus)
            bus.link = try XCTUnwrap(MuseLink.serviceState(bus.link, account: account, reporting: .ready))
        }
        room.tapMuse()
        let task = try XCTUnwrap(room.pendingConversation)
        let intent = try XCTUnwrap(room.preparingConversation)
        XCTAssertEqual(room.attention?.kind, .preparing(intent.id))
        XCTAssertTrue(bus.conditions.preparingConversation)
        room.tapMuse()
        await task.value
        XCTAssertNil(room.pendingConversation)
        XCTAssertNil(room.attention)
        XCTAssertNil(room.toast)
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(retries, 1)
        XCTAssertEqual(sends, 0)

        // A different owner can have the same machine identifier. No advice
        // or delayed tap should carry over, even for the same outage time.
        bus.link = nextOutage
        room.sync()
        let old = try XCTUnwrap(room.attention)
        room.performAttention(old)
        XCTAssertEqual(room.toast, explanation)
        let other = try XCTUnwrap(try pairedVM().account)
        let otherOwner = try LinkOwnerStore.scope(other)
        var otherState = RoomLinkState()
        otherState.vaultAccess = .ready
        otherState.owner = otherOwner
        otherState.status = .reconnecting
        otherState.unavailableSince = nextOutage.unavailableSince
        bus.link = try XCTUnwrap(MuseLink.serviceState(otherState, account: other, reporting: status,
                                                       suspension: LinkSuspension(vm: "chosen")))
        PhonePriority.apply(PhoneArchive(owner: otherOwner), liveProof: false, busy: false, to: bus)
        room.sync()
        XCTAssertNil(room.toast)
        room.performAttention(old)
        XCTAssertNil(room.toast)
        let replacement = try XCTUnwrap(room.attention)
        XCTAssertEqual(replacement.owner, otherOwner)
        room.performAttention(replacement)
        XCTAssertEqual(room.toast, explanation)
        room.show("Unrelated reminder")
        bus.link = try XCTUnwrap(MuseLink.serviceState(bus.link, account: other, reporting: .ready))
        room.sync()
        XCTAssertEqual(room.toast, "Unrelated reminder")
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(sends, 0)
    }

    #endif

    @MainActor func testRetiredDiscoveryCannotPublishSuspensionWithoutSocketMetadata() async throws {
        enum Change: CaseIterable { case invalidated, rotated }
        for change in Change.allCases {
            weak var source: LinkAuthority?
            var paths = [String]()
            let api = LinkAPI { request in
                paths.append(request.url?.path ?? "")
                if request.url?.path == "/device_token/refresh" {
                    return ["access_token": UUID().uuidString, "refresh_token": UUID().uuidString]
                }
                let current = try XCTUnwrap(source)
                switch change {
                case .invalidated: await MainActor.run { current.invalidate() }
                case .rotated: try await current.rotate()
                }
                return ["vm_list": [["vm_id": "chosen", "vm_state": "SUSPENDED"]]]
            }
            let authority = LinkAuthority(entry: try pairedVM(), api: api) { _ in }
            source = authority
            do {
                _ = try await authority.discover()
                XCTFail("Old discovery must be retired before status selection")
            } catch LinkFailure.closed {}
            XCTAssertEqual(paths, change == .invalidated ? ["/fetch_vms"] : ["/fetch_vms", "/device_token/refresh"])
        }
    }
}
#endif
