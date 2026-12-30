#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

/// No radio, service or registration store is attached. The page, review
/// and final admission use the same objects as the installed app.
@MainActor private final class PairingJourney {
    let suite: String
    let defaults: UserDefaults
    let room: RoomController
    let identity = LinkIdentity()
    var bus: RoomBus { room.bus }
    var gate: LinkPairingAccess { bus.pairingAccess }
    var credentials: LinkPairingAccess.Binding { .init(identity: identity, sdk: "sample") }
    var page = UUID()
    var attempt: UUID?
    var stops = [UUID]()
    var writes = 0

    init() throws {
        let name = "PairingAccess." + UUID().uuidString
        let values = try XCTUnwrap(UserDefaults(suiteName: name))
        suite = name
        defaults = values
        room = RoomController(defaults: values, installFeatures: { _, _ in })
        room.foreground = true
        bus.passcodeSet = false
        bus.link.vaultAccess = .ready
        bus.link.tokenSuffix = "test"
        bus.memo = "Local sample"
        bus.offlineContents = { .memo }
        bus.startPairing = { [weak self] approval in
            guard let self else { throw LinkFailure.closed }
            self.attempt = try self.gate.start(approval, binding: self.credentials, bus: self.bus)
            self.bus.link.status = .enrolling
        }
        gate.onStop = { [weak self] id, reason in
            guard let self else { return }
            self.stops.append(id)
            self.bus.link.pairingDetail = reason
            self.bus.link.status = .unpaired
            self.gate.ended(id)
        }
    }

    func close() {
        room.phaseChanged(.background, protectedData: true)
        defaults.removePersistentDomain(forName: suite)
    }

    func display(_ target: RoomOverlay) {
        if room.overlay == nil { room.present(target) }
        if room.overlay == .unlock { room.unlocked = true }
        room.sync()
        page = UUID()
        room.showPairingPage(page, session: room.accessSession)
    }

    func start() async throws -> UUID {
        let review = PairingReview()
        XCTAssertTrue(review.request(in: bus))
        let choice = try XCTUnwrap(review.id)
        try await review.confirm(choice, in: bus, eraseApproved: true)
        return try XCTUnwrap(attempt)
    }

    func vmSucceeded(_ id: UUID) throws {
        try gate.commit(id, binding: credentials, bus: bus) {
            writes += 1
            bus.memo = ""
            bus.link.owner = "synthetic"
            bus.link.status = .reconnecting
        }
    }
}

final class PairingAccessTests: XCTestCase {
    @MainActor func testClosingSetupBeforeDisappearInvalidatesEvenImmediateSuccess() async throws {
        for mode in ["cancel", "drag", "stop", "background", "lock", "secondWindow"] {
            let journey = try PairingJourney()
            defer { journey.close() }
            journey.display(.setup)
            let old = try await journey.start()
            let stale = journey.page
            switch mode {
            case "cancel": journey.room.closeOverlay()
            case "drag": journey.room.overlay = nil
            case "stop": journey.bus.stopPairing()
            case "background": journey.room.phaseChanged(.background, protectedData: true)
            case "lock": journey.room.phaseChanged(.inactive, protectedData: false)
            default:
                journey.room.attachWindow(UUID())
                journey.room.attachWindow(UUID())
            }
            // No SwiftUI change callback or onDisappear has run here.
            XCTAssertThrowsError(try journey.vmSucceeded(old), mode)
            XCTAssertEqual(journey.writes, 0)
            XCTAssertEqual(journey.bus.memo, "Local sample")
            XCTAssertEqual(journey.stops, [old])
            XCTAssertNotNil(journey.bus.link.pairingDetail)
            journey.room.foreground = true
            journey.display(.setup)
            let fresh = try await journey.start()
            XCTAssertNotEqual(fresh, old)
            journey.room.leavePairingPage(stale)
            journey.gate.ended(old)
            XCTAssertThrowsError(try journey.vmSucceeded(old))
            try journey.vmSucceeded(fresh)
            XCTAssertEqual(journey.writes, 1)
        }
    }

    @MainActor func testSettingsBackAndReopenRejectOldConfirmationAndVMResultWithoutClosingParent() async throws {
        for protected in [false, true] {
            let journey = try PairingJourney()
            defer { journey.close() }
            journey.bus.passcodeSet = protected
            journey.display(.settings)
            let session = journey.room.accessSession
            let pending = PairingReview()
            XCTAssertTrue(pending.request(in: journey.bus))
            let old = try XCTUnwrap(pending.id)
            journey.room.leavePairingPage(journey.page)
            journey.display(.settings)
            do {
                try await pending.confirm(old, in: journey.bus, eraseApproved: true)
                XCTFail("A new page cannot approve the previous alert")
            } catch is CancellationError {}
            XCTAssertNil(journey.attempt)
            let first = try await journey.start()
            let formerPage = journey.page
            let transition = PairingTransition(room: journey.room, page: formerPage, session: session).observer()
            transition.leaving() // UIKit begins the pop before SwiftUI dismisses the child.
            XCTAssertEqual(journey.room.accessSession, session)
            XCTAssertEqual(journey.room.overlay, protected ? .unlock : .settings)
            XCTAssertThrowsError(try journey.vmSucceeded(first))
            journey.display(.settings)
            let second = try await journey.start()
            journey.room.leavePairingPage(formerPage)
            XCTAssertThrowsError(try journey.vmSucceeded(first))
            try journey.vmSucceeded(second)
            XCTAssertEqual(journey.stops, [first])
            XCTAssertEqual(journey.writes, 1)
        }
    }

    @MainActor func testSuccessBeforeDismissalConsumesOnceAndAllowsFinalNotification() async throws {
        let journey = try PairingJourney()
        defer { journey.close() }
        journey.display(.setup)
        let id = try await journey.start()
        try journey.vmSucceeded(id)
        journey.room.closeOverlay()
        journey.room.leavePairingPage(journey.page)
        journey.bus.stopPairing()
        XCTAssertTrue(journey.stops.isEmpty)
        XCTAssertThrowsError(try journey.vmSucceeded(id))
        XCTAssertEqual(journey.writes, 1)
        XCTAssertEqual(journey.bus.link.owner, "synthetic")
    }

    @MainActor func testOnlyTheInitialBluetoothPromptCanResumeInTheSameAuthorizedPage() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for condition in ["allow", "deny", "timeout", "background", "lock", "back", "passcode",
                          "differentToken", "differentDevice", "contentChanged", "notPermission"] {
            let journey = try PairingJourney()
            defer { journey.close() }
            journey.bus.passcodeSet = condition == "passcode"
            journey.display(.settings)
            let original = try await journey.start()
            journey.room.phaseChanged(.inactive, protectedData: true)
            let deadline = condition == "notPermission" ? nil : now.addingTimeInterval(90)
            journey.gate.interrupt(permissionUntil: deadline, now: now)
            XCTAssertThrowsError(try journey.vmSucceeded(original))
            switch condition {
            case "background": journey.room.phaseChanged(.background, protectedData: true)
            case "lock": journey.room.phaseChanged(.inactive, protectedData: false)
            case "back": journey.room.leavePairingPage(journey.page)
            case "contentChanged": journey.bus.offlineContents = { .media }
            default: break
            }
            journey.room.foreground = true
            journey.room.sync()
            let binding = LinkPairingAccess.Binding(
                identity: condition == "differentDevice" ? LinkIdentity() : journey.identity,
                sdk: condition == "differentToken" ? "different" : "sample")
            func resume() throws -> UUID {
                try journey.gate.resume(binding: binding, bus: journey.bus,
                                        permitted: condition != "deny",
                                        now: now.addingTimeInterval(condition == "timeout" ? 91 : 2))
            }
            if condition == "allow" {
                let id = try resume()
                journey.bus.link.status = .enrolling
                XCTAssertNotEqual(id, original)
                XCTAssertThrowsError(try journey.vmSucceeded(original))
                try journey.vmSucceeded(id)
                XCTAssertEqual(journey.writes, 1)
            } else {
                XCTAssertThrowsError(try resume(), condition)
                XCTAssertEqual(journey.writes, 0)
                XCTAssertEqual(journey.bus.memo, "Local sample")
            }
            XCTAssertFalse(journey.gate.waitingPermission)
            XCTAssertThrowsError(try resume())
        }
    }

    @MainActor func testActualOfflineInventoryRemainsVerifiableThroughAdmission() async throws {
        for memo in ["", "Local memo"] {
            let fixture = RoomFixture(local: true)
            defer { fixture.close() }
            let bus = fixture.bus
            bus.link.tokenSuffix = "demo"
            bus.update(RoomConditions(foreground: true, modal: true, authorized: true))
            if !memo.isEmpty { try fixture.model.pin(memo) }
            let check = PairingReview()
            let binding = LinkPairingAccess.Binding(identity: LinkIdentity(), sdk: "sample")
            let page = UUID()
            bus.pairingAccess.present(page) { true }
            var id: UUID?
            bus.startPairing = { [weak bus] approval in
                guard let bus else { throw LinkFailure.closed }
                id = try bus.pairingAccess.start(approval, binding: binding, bus: bus)
                bus.link.status = .enrolling
            }
            XCTAssertTrue(check.request(in: bus))
            XCTAssertEqual(check.contents, memo.isEmpty ? .empty : .memo)
            let decision = try XCTUnwrap(check.id)
            try await check.confirm(decision, in: bus, eraseApproved: !memo.isEmpty)
            let started = try XCTUnwrap(id)
            XCTAssertEqual(bus.offlineContents(), check.contents)
            var writes = 0
            try bus.pairingAccess.commit(started, binding: binding, bus: bus) { writes += 1 }
            XCTAssertEqual(writes, 1)
            XCTAssertEqual(bus.memo, memo)
        }
    }
}
#endif
