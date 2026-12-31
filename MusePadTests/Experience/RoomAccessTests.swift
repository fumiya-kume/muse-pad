#if os(iOS)
import Combine
import SwiftUI
import XCTest
@testable import MusePad

final class RoomAccessTests: XCTestCase {
    /// Exercise the real room, sheet and decision lifecycle without mounting
    /// an account, spawning foreground services or prompting for permissions.
    @MainActor private func makeRoom(defaults: UserDefaults = .standard) -> RoomController {
        let room = RoomController(defaults: defaults, installFeatures: { _, _ in })
        let bus = room.bus
        bus.link.owner = "local-fixture"
        bus.link.status = .ready
        bus.link.vaultAccess = .ready
        room.foreground = true
        bus.passcodeSet = false
        PhonePriority.apply(PhoneArchive(owner: bus.link.owner), liveProof: false, busy: false, to: bus)
        room.sync()
        return room
    }

    @MainActor private func request(_ room: RoomController) async throws -> (UUID, Task<Bool, Never>) {
        let confirm = try XCTUnwrap(room.bus.confirmChat)
        let task = Task { await confirm("Example", "Fixture") }
        for _ in 0..<100 {
            if let id = room.approval?.id { return (id, task) }
            await Task.yield()
        }
        task.cancel()
        throw RoomFailure("The expected consent sheet did not open")
    }

    @MainActor func testInterruptionsDiscardPendingApprovalAndCannotAnswerANewRequest() async throws {
        enum Interrupt: CaseIterable { case inactive, background, locked, dataLost, owner, hidden }
        for event in Interrupt.allCases {
            let room = makeRoom()
            defer { room.phaseChanged(.background) }
            let (oldID, answer) = try await request(room)
            XCTAssertEqual(room.overlay, .consent)
            XCTAssertTrue(room.bus.conditions.pendingDecision)
            let session = room.accessSession
            switch event {
            case .inactive: room.phaseChanged(.inactive, protectedData: true)
            case .background: room.phaseChanged(.background, protectedData: true)
            case .locked: room.phaseChanged(.active, protectedData: false)
            case .dataLost: room.protectionLost()
            case .owner:
                room.bus.link.owner = "different"
                room.sync()
            case .hidden:
                room.overlay = nil
                room.resolveApproval(true, id: oldID)
            }
            XCTAssertNotEqual(room.accessSession, session)
            XCTAssertNil(room.approval)
            XCTAssertNil(room.overlay)
            XCTAssertFalse(room.unlocked)
            if !room.foreground { XCTAssertFalse(room.bus.conditions.authorized) }
            let accepted = await answer.value
            XCTAssertFalse(accepted)

            room.bus.link.owner = "local-fixture"
            room.phaseChanged(.active, protectedData: true)
            room.bus.passcodeSet = false
            XCTAssertNil(room.approval)
            let (currentID, current) = try await request(room)
            XCTAssertNotEqual(oldID, currentID)
            room.resolveApproval(true, id: oldID)
            XCTAssertEqual(room.approval?.id, currentID)
            room.resolveApproval(true, id: currentID)
            room.resolveApproval(false, id: currentID)
            let approved = await current.value
            XCTAssertTrue(approved)
        }
    }

    @MainActor func testSecondWindowCannotDuplicateApprovalOrDriveFirstWindowAfterDetaching() async throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background) }
        let first = UUID(), other = UUID()
        room.attachWindow(first)
        let (id, answer) = try await request(room)
        room.attachWindow(first)
        XCTAssertEqual(room.approval?.id, id)
        room.attachWindow(other)
        XCTAssertEqual(room.displayWindow, first)
        XCTAssertNil(room.approval)
        XCTAssertNil(room.overlay)
        room.resolveApproval(true, id: id)
        let accepted = await answer.value
        XCTAssertFalse(accepted)
        room.detachWindow(other)
        XCTAssertTrue(room.foreground)
        XCTAssertEqual(room.displayWindow, first)
        room.present(.settings)
        room.detachWindow(first)
        XCTAssertNil(room.displayWindow)
        XCTAssertFalse(room.foreground)
        XCTAssertNil(room.overlay)
        room.attachWindow(other)
        XCTAssertEqual(room.displayWindow, other)
        XCTAssertFalse(room.bus.conditions.foreground)
    }

    @MainActor func testUnreadableRegistrationBlocksPersonalRoutesWithoutErasingTheRoom() async throws {
        for access in [LinkVaultAccess.checking, .locked, .corrupt] {
            let room = makeRoom()
            defer { room.phaseChanged(.background) }
            let bus = room.bus
            bus.memo = "Saved only here"
            bus.widgets = [RoomWidget(id: "calendar", name: "calendar")]
            var writes = 0, resets = 0
            bus.saveMemo = { _ in writes += 1 }
            bus.onReset { resets += 1 }
            XCTAssertTrue(bus.showWidget("calendar", 60))
            room.present(.memo)
            let draft = try XCTUnwrap(room.memoAccess)
            bus.link.vaultAccess = access
            room.sync()
            XCTAssertFalse(room.registrationAvailable)
            XCTAssertFalse(bus.conditions.ready)
            XCTAssertNil(room.overlay)
            XCTAssertNil(bus.selectedWidget)
            XCTAssertNil(room.temporary)
            XCTAssertNil(room.memoAccess)
            XCTAssertNil(room.draftDestination)
            XCTAssertFalse(room.currentConditions().permitsConversation(existing: false))
            for route in [RoomOverlay.settings, .setup, .memo, .nextChat, .consent, .updates, .unlock] {
                XCTAssertEqual(room.destination(for: route), .settings)
            }
            room.present(.memo)
            XCTAssertNil(room.overlay)
            bus.passcodeSet = true
            bus.trustedDevicePresent = true
            room.present(.settings)
            XCTAssertEqual(room.overlay, .unlock)
            XCTAssertFalse(room.settingsAllowed)
            room.unlocked = true
            XCTAssertEqual(room.destination(for: .unlock), .settings)
            room.closeOverlay()
            bus.link.vaultAccess = .ready
            room.sync()
            room.present(.memo)
            XCTAssertEqual(room.destination(for: .memo), .memo)
            XCTAssertNotEqual(room.memoAccess, draft)
            do {
                try await room.saveMemo("Old edit", for: draft)
                XCTFail("An earlier editor saved into a new session")
            } catch { XCTAssertTrue(error is CancellationError) }
            XCTAssertEqual(writes, 0)
            XCTAssertEqual(resets, 0)
            XCTAssertEqual(bus.memo, "Saved only here")
        }
    }

    @MainActor func testDiscardOwnerClearsTheNoticeBeforeAnotherRoomCanAppear() {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        bus.notify("First room notice")
        XCTAssertEqual(room.toast, "First room notice")
        bus.discardOwner()
        XCTAssertNil(room.toast)
        bus.link.owner = "second-fixture"
        XCTAssertTrue(room.registrationAvailable)
        room.sync()
        XCTAssertNil(room.toast)
        bus.notify("Second room notice")
        room.sync()
        XCTAssertEqual(room.toast, "Second room notice")
        bus.discardOwner()
        XCTAssertNil(room.toast)
    }

    @MainActor func testOfflineEditCannotMoveToAPairedOwnerEvenBeforeTheSheetDismisses() async throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background) }
        room.bus.link.owner = nil
        room.bus.link.status = .unpaired
        room.bus.memo = "Offline"
        var writes = [String]()
        room.bus.saveMemo = { writes.append($0) }
        room.present(.memo)
        let offline = try XCTUnwrap(room.memoAccess)
        room.bus.link.owner = "new"
        XCTAssertFalse(room.registrationAvailable)
        XCTAssertNil(room.memoAccess)
        do {
            try await room.saveMemo("Offline edit", for: offline)
            XCTFail("An offline editor wrote into a paired room")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(writes.isEmpty)
        room.closeOverlay()
        room.bus.link.status = .ready
        XCTAssertTrue(room.registrationAvailable)
        room.present(.memo)
        let fresh = try XCTUnwrap(room.memoAccess)
        try await room.saveMemo("New", for: fresh)
        XCTAssertEqual(writes, ["New"])
        XCTAssertNil(room.overlay)
    }

    @MainActor func testManualRestSurvivesPhoneOverlayAndLockUntilOwnerWakes() {
        let room = makeRoom()
        defer { room.phaseChanged(.background) }
        room.sleep(manual: true)
        room.bus.phoneCardVisible = true
        room.bus.phoneBusy = true
        room.sync()
        XCTAssertTrue(room.bus.conditions.manualRest)
        room.protectionLost()
        XCTAssertFalse(room.bus.conditions.foreground)
        room.phaseChanged(.active, protectedData: true)
        room.bus.phoneCardVisible = false
        room.bus.phoneBusy = false
        room.sync()
        XCTAssertEqual(room.resting, .manual)
        XCTAssertTrue(room.restingCoverVisible)
        XCTAssertFalse(room.bus.conditions.permitsConversation(existing: false))
        room.wake()
        XCTAssertEqual(room.resting, .awake)
        XCTAssertFalse(room.bus.conditions.manualRest)
    }

    @MainActor func testTrainingHandoffRequiresTheActualAuthorizedSettingsDestination() {
        let room = makeRoom()
        defer { room.phaseChanged(.background) }
        let bus = room.bus
        bus.passcodeSet = true
        room.present(.settings)
        XCTAssertEqual(room.overlay, .unlock)
        XCTAssertFalse(bus.leaveTrainingSettings())
        room.unlocked = true
        room.sync()
        XCTAssertEqual(room.destination(for: .unlock), .settings)
        XCTAssertTrue(bus.leaveTrainingSettings())
        XCTAssertNil(room.overlay)
        XCTAssertFalse(room.unlocked)
        XCTAssertFalse(bus.conditions.modal)
        XCTAssertFalse(bus.conditions.authorized)
        room.present(.nextChat)
        room.unlocked = true
        XCTAssertFalse(bus.leaveTrainingSettings())
        room.closeOverlay()
        bus.passcodeSet = false
        room.present(.settings)
        XCTAssertTrue(bus.leaveTrainingSettings())
        room.present(.settings)
        bus.link.vaultAccess = .locked
        XCTAssertFalse(bus.leaveTrainingSettings())
    }
}
#endif

#if os(iOS)
extension RoomAccessTests {
    @MainActor func testPINIsSpecificToTheDisplayedQuestionAcrossReplacementAndWithdrawal() async throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background) }
        let bus = room.bus
        bus.passcodeSet = true
        let authorize = try XCTUnwrap(bus.authorizeQuestion)
        let first = OwnerQuestion(id: UUID(), kind: .widget, title: "First", message: "First panel",
                                  action: "Allow once") { true }
        var sameRequest = true
        let second = OwnerQuestion(id: UUID(), kind: .widget, title: "Other", message: "Other panel",
                                   action: "Remember") { sameRequest }
        let old = Task { @MainActor in await authorize(first) }
        defer { old.cancel() }
        for _ in 0..<100 where room.approval == nil { await Task.yield() }
        let field = try XCTUnwrap(room.unlockTarget)
        let competing = await authorize(second)
        XCTAssertFalse(competing)
        XCTAssertEqual(room.approval?.question?.id, first.id)
        bus.retireQuestion(second.id)
        XCTAssertEqual(room.unlockTarget, field)
        bus.retireQuestion(first.id)
        let retired = await old.value
        XCTAssertFalse(retired)
        XCTAssertNil(room.approval)
        let current = Task { @MainActor in await authorize(second) }
        defer { current.cancel() }
        for _ in 0..<100 where room.approval == nil { await Task.yield() }
        let next = try XCTUnwrap(room.unlockTarget)
        XCTAssertFalse(room.acceptUnlock(field))
        XCTAssertFalse(room.unlocked)
        sameRequest = false
        XCTAssertFalse(room.acceptUnlock(next))
        room.sync()
        let result = await current.value
        XCTAssertFalse(result)
        XCTAssertNil(room.approval)
        XCTAssertFalse(room.unlocked)
    }
}
#endif

#if os(iOS)
extension RoomAccessTests {
    @MainActor func testPhoneObservationRevokesSettingsAndBrowserBeforeTheNextDisplayUpdate() async throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background) }
        let bus = room.bus
        bus.passcodeSet = true
        room.present(.settings)
        let original = try XCTUnwrap(room.unlockTarget)
        bus.phoneBusy = true
        XCTAssertNil(room.overlay)
        XCTAssertFalse(room.acceptUnlock(original))
        XCTAssertFalse(room.unlocked)
        bus.phoneBusy = false
        var closed = 0
        bus.closeBrowser = { [weak bus] in closed += 1; bus?.browserVisible = false }
        bus.browserVisible = true
        bus.phoneBusy = true
        bus.phoneCardVisible = true
        XCTAssertFalse(bus.browserVisible)
        XCTAssertEqual(closed, 1)
        bus.phoneCardVisible = false
        bus.phoneBusy = false
        bus.passcodeSet = false
        room.sync()
        let (id, result) = try await request(room)
        bus.phoneBusy = true
        room.resolveApproval(true, id: id)
        let accepted = await result.value
        XCTAssertFalse(accepted)
        XCTAssertNil(room.approval)
        XCTAssertNil(room.overlay)
    }
}
#endif

#if os(iOS)
extension RoomAccessTests {
    @MainActor func testInteractiveDismissalRetiresUnlockBeforeAnimationAndCannotCloseSuccessor() throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background) }
        room.bus.passcodeSet = true
        room.present(.settings)
        let former = RoomReviewTimer.Screen.sheet(room.accessSession)
        let field = try XCTUnwrap(room.unlockTarget)
        XCTAssertTrue(room.acceptUnlock(field))
        XCTAssertTrue(room.settingsAllowed)

        room.overlay = nil
        XCTAssertFalse(room.unlocked)
        XCTAssertFalse(room.settingsAllowed)
        room.present(.settings)
        let next = try XCTUnwrap(room.unlockTarget)
        XCTAssertNotEqual(field, next)
        let deadline = try XCTUnwrap(room.reviewTimer.deadline)
        room.dismissReview(former)
        room.finishDismissal()
        XCTAssertEqual(room.overlay, .unlock)
        XCTAssertEqual(room.unlockTarget, next)
        XCTAssertEqual(room.reviewTimer.deadline, deadline)
        XCTAssertFalse(room.acceptUnlock(field))
        room.dismissReview(.sheet(room.accessSession))
        XCTAssertNil(room.overlay)
        XCTAssertFalse(room.unlocked)
    }

    @MainActor func testSettingsExpiryRetiresTheUnlockAndRequiresNewAuthentication() throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background) }
        room.bus.passcodeSet = true
        room.present(.settings)
        let screen = RoomReviewTimer.Screen.sheet(room.accessSession)
        let initial = try XCTUnwrap(room.unlockTarget)
        XCTAssertTrue(room.acceptUnlock(initial))
        let end = try XCTUnwrap(room.reviewTimer.deadline)
        room.bus.activity()
        room.sync()
        XCTAssertEqual(room.reviewTimer.deadline, end)
        room.expireReview(screen, at: end)
        XCTAssertFalse(room.unlocked)
        XCTAssertNil(room.overlay)
        XCTAssertNil(room.reviewTimer.screen)
        if room.resting != .awake { room.wake() }
        room.present(.settings)
        XCTAssertEqual(room.overlay, .unlock)
        XCTAssertFalse(room.acceptUnlock(initial))
        room.expireReview(screen, at: end.advanced(by: .seconds(1)))
        XCTAssertNotNil(room.unlockTarget)
        XCTAssertFalse(room.unlocked)
    }

    @MainActor func testWidgetInactivityDefersOnlyTheQuestionThatExpired() throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background) }
        let bus = room.bus
        var deferred: [UUID] = []
        bus.deferWidgetQuestion = { [weak bus] id in deferred.append(id); bus?.spokenPromptID = nil }
        let first = UUID(), next = UUID()
        bus.spokenPromptID = first
        room.sync()
        let end = try XCTUnwrap(room.reviewTimer.deadline)
        bus.spokenPromptID = next
        room.sync()
        room.expireReview(.widget(first), at: end)
        XCTAssertTrue(deferred.isEmpty)
        XCTAssertEqual(bus.spokenPromptID, next)
        let expiry = try XCTUnwrap(room.reviewTimer.deadline)
        room.reviewInput(on: .widget(next), at: expiry)
        XCTAssertEqual(deferred, [next])
        XCTAssertNil(bus.spokenPromptID)
        XCTAssertFalse(bus.conditions.pendingDecision)
    }

    @MainActor func testUnansweredChatOverRestKeepsTheOriginalMicrophonePolicy() async throws {
        for manual in [true, false] {
            let room = makeRoom()
            defer { room.phaseChanged(.background) }
            room.sleep(manual: manual)
            let initial = room.bus.conditions
            let (id, task) = try await request(room)
            let limit = try XCTUnwrap(room.approval?.limit)
            XCTAssertTrue(room.bus.conditions.pendingDecision)
            XCTAssertTrue(room.bus.conditions.holdInput)
            XCTAssertEqual(room.bus.conditions.manualRest, manual)
            XCTAssertEqual(room.bus.conditions.autoRest, !manual)
            room.expireApproval(id: id, at: limit)
            room.resolveApproval(true, id: id)
            let sent = await task.value
            XCTAssertFalse(sent)
            XCTAssertNil(room.overlay)
            XCTAssertFalse(room.unlocked)
            XCTAssertTrue(room.restingCoverVisible)
            XCTAssertEqual(room.bus.conditions, initial)
            if manual { XCTAssertFalse(room.bus.conditions.permitsConversation(existing: false)) }
        }
    }
}
#endif

#if os(iOS)
extension RoomAccessTests {
    @MainActor func testRestingRegistrationRecoveryNeedsThePINAndReturnsToManualRest() throws {
        for access in [LinkVaultAccess.locked, .corrupt] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let room = RoomController(defaults: defaults, installFeatures: { _, _ in })
            defer { room.phaseChanged(.background, protectedData: true) }
            room.attachWindow(UUID())
            let bus = room.bus
            bus.link.owner = "resting-owner"
            bus.link.status = .ready
            bus.link.vaultAccess = .ready
            bus.passcodeSet = true
            bus.startCall = { XCTFail("Registration recovery cannot start a call") }
            bus.startPairing = { _ in XCTFail("A retry cannot start enrollment") }
            bus.onReset { XCTFail("A failed read cannot clear local data") }
            room.foreground = true
            room.sync()
            room.sleep(manual: true)
            room.present(.settings)
            XCTAssertNil(room.overlay)
            bus.link.status = .unavailable
            bus.link.vaultAccess = access
            bus.trustedDevicePresent = true
            room.sync()
            room.wake()
            XCTAssertEqual(room.resting, .manual)
            for route in [RoomOverlay.memo, .setup, .wakeSettings, .updates, .nextChat] {
                room.present(route)
                XCTAssertNil(room.overlay)
            }
            room.present(.settings)
            XCTAssertEqual(room.overlay, .unlock)
            XCTAssertFalse(bus.conditions.authorized)
            let cancelled = try XCTUnwrap(room.unlockTarget)
            XCTAssertEqual(cancelled.destination, .registrationRecovery)
            room.closeOverlay()
            room.present(.settings)
            XCTAssertFalse(room.acceptUnlock(cancelled))
            let gate = try XCTUnwrap(room.unlockTarget)
            XCTAssertTrue(room.acceptUnlock(gate))
            room.sync()
            XCTAssertEqual(room.destination(for: .unlock), .registrationRecovery)
            XCTAssertTrue(bus.conditions.authorized && bus.conditions.modal && bus.conditions.manualRest)
            XCTAssertNil(room.memoAccess)
            XCTAssertFalse(bus.conditions.permitsConversation(existing: false))
            bus.reconnect = { [weak bus] in
                bus?.link.vaultAccess = .ready
                bus?.link.status = .ready
            }
            bus.reconnect()
            XCTAssertEqual(room.destination(for: .unlock), .registrationRecovery)
            room.sync()
            XCTAssertNil(room.overlay)
            XCTAssertFalse(room.unlocked)
            XCTAssertFalse(room.acceptUnlock(gate))
            XCTAssertTrue(room.restingCoverVisible)
            XCTAssertTrue(bus.conditions.manualRest)
            XCTAssertFalse(bus.conditions.permitsConversation(existing: false))
            room.wake()
            XCTAssertEqual(room.resting, .awake)
        }
    }

    @MainActor func testRestingRecoveryExpiresAndLatePINCannotOpenRestoredSettings() throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        room.sleep(manual: false)
        bus.link.vaultAccess = .locked
        room.sync()
        room.present(.settings)
        XCTAssertEqual(room.overlay, .registrationRecovery)
        XCTAssertTrue(bus.conditions.autoRest)
        let screen = RoomReviewTimer.Screen.sheet(room.accessSession)
        room.expireReview(screen, at: try XCTUnwrap(room.reviewTimer.deadline))
        XCTAssertNil(room.overlay)
        XCTAssertEqual(room.resting, .automatic)
        bus.passcodeSet = true
        room.present(.settings)
        let gate = try XCTUnwrap(room.unlockTarget)
        bus.link.vaultAccess = .ready
        XCTAssertFalse(room.acceptUnlock(gate))
        room.sync()
        XCTAssertNil(room.overlay)
        XCTAssertFalse(room.unlocked)
        XCTAssertTrue(bus.conditions.autoRest)
    }

    @MainActor private func mountRestRoom(_ defaults: UserDefaults, owner: String? = nil,
                                         access: LinkVaultAccess = .ready, removal: Bool = false) -> RoomController {
        let room = RoomController(defaults: defaults, installFeatures: { _, _ in })
        room.attachWindow(UUID())
        room.bus.link.owner = owner
        room.bus.link.status = owner == nil ? .unpaired : .ready
        room.bus.link.vaultAccess = access
        room.bus.link.removalTicket = removal ? UUID() : nil
        room.foreground = true
        room.sync()
        return room
    }

    @MainActor func testOfflineManualRestSurvivesUnverifiedLaunchUntilAnExplicitWake() throws {
        for access in [LinkVaultAccess.checking, .locked, .corrupt, .ready] {
            let suite = "MusePadTests." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let first = mountRestRoom(defaults)
            first.sleep(manual: true)
            first.phaseChanged(.background, protectedData: false)
            first.wake()
            XCTAssertEqual(first.resting, .manual)

            // Even a readable vault does not authorize a room during removal.
            let restored = mountRestRoom(defaults, access: access, removal: access == .ready)
            XCTAssertFalse(restored.registrationAvailable)
            restored.bus.passcodeSet = true
            restored.present(.settings)
            let recovery = try XCTUnwrap(restored.unlockTarget)
            XCTAssertEqual(recovery.destination, .registrationRecovery)
            XCTAssertTrue(restored.acceptUnlock(recovery))
            XCTAssertEqual(restored.destination(for: .unlock), .registrationRecovery)
            XCTAssertNil(restored.memoAccess)
            restored.bus.link.removalTicket = nil
            restored.bus.link.vaultAccess = .ready
            XCTAssertTrue(restored.ownerRestPending)
            restored.sync()
            XCTAssertFalse(restored.ownerRestPending)
            XCTAssertNil(restored.overlay)
            XCTAssertFalse(restored.unlocked)
            XCTAssertFalse(restored.acceptUnlock(recovery))
            XCTAssertEqual(restored.resting, .manual)
            XCTAssertTrue(restored.bus.conditions.manualRest)

            restored.bus.link.vaultAccess = .locked
            restored.sync()
            restored.wake()
            XCTAssertEqual(restored.resting, .manual)
            restored.bus.link.vaultAccess = .ready
            restored.sync()
            restored.wake()
            XCTAssertEqual(restored.resting, .awake)
            XCTAssertFalse(restored.bus.conditions.manualRest)
            restored.phaseChanged(.background, protectedData: true)
            let next = mountRestRoom(defaults)
            XCTAssertEqual(next.resting, .awake)
            next.phaseChanged(.background, protectedData: true)
        }
    }

    @MainActor func testFirstRegistrationAndRemovalDoNotTransferManualRest() throws {
        let suite = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let room = mountRestRoom(defaults)
        defer { room.phaseChanged(.background, protectedData: true) }
        room.sleep(manual: true)
        // Enrollment can stop without ever establishing an account.
        room.bus.link.status = .enrolling
        room.sync()
        room.bus.link.status = .unpaired
        room.sync()
        XCTAssertEqual(room.resting, .manual)

        // The first verified account can be published in a single update.
        // Even a synthetic owner named like the offline marker is separate.
        var paired = room.bus.link
        paired.status = .reconnecting
        paired.owner = "unpaired"
        room.bus.link = paired
        XCTAssertTrue(room.ownerRestPending)
        room.sync()
        XCTAssertEqual(room.resting, .awake)
        XCTAssertFalse(room.bus.conditions.manualRest)
        room.sleep(manual: true)
        room.bus.discardOwner()
        room.bus.link = RoomLinkState()
        room.sync()
        XCTAssertFalse(room.registrationAvailable)
        room.bus.link.vaultAccess = .ready
        room.sync()
        XCTAssertTrue(room.registrationAvailable)
        XCTAssertEqual(room.resting, .awake)
        XCTAssertFalse(room.bus.conditions.manualRest)
    }

    @MainActor func testColdLaunchDoesNotInheritRestAcrossOfflineAndPairedRooms() throws {
        let changes: [(String?, String?)] = [(nil, "first"), ("first", nil), ("first", "second")]
        for (from, to) in changes {
            let suite = "MusePadTests." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let first = mountRestRoom(defaults, owner: from)
            first.sleep(manual: true)
            first.phaseChanged(.background, protectedData: true)
            let other = mountRestRoom(defaults, owner: to)
            XCTAssertEqual(other.resting, .awake)
            XCTAssertFalse(other.bus.conditions.manualRest)
            other.phaseChanged(.background, protectedData: true)
            let again = mountRestRoom(defaults, owner: from)
            XCTAssertEqual(again.resting, .awake)
            again.phaseChanged(.background, protectedData: true)
        }
    }

    @MainActor func testManualRestRemountsOnlyOnTheVerifiedOriginalRoom() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        @MainActor func mount(_ owner: String, _ access: LinkVaultAccess = .ready) -> RoomController {
            let room = RoomController(defaults: defaults, installFeatures: { _, _ in })
            room.attachWindow(UUID())
            room.bus.link.owner = owner
            room.bus.link.vaultAccess = access
            room.bus.link.status = .ready
            room.foreground = true
            room.sync()
            return room
        }
        let first = mount("first")
        first.sleep(manual: true)
        first.phaseChanged(.background)
        let restored = mount("first", .locked)
        defer { restored.phaseChanged(.background) }
        XCTAssertFalse(restored.bus.conditions.permitsConversation(existing: false))
        restored.bus.passcodeSet = true
        restored.present(.settings)
        let recovery = try XCTUnwrap(restored.unlockTarget)
        XCTAssertTrue(restored.acceptUnlock(recovery))
        XCTAssertEqual(restored.destination(for: .unlock), .registrationRecovery)
        restored.bus.link.vaultAccess = .ready
        XCTAssertEqual(restored.destination(for: .unlock), .registrationRecovery)
        restored.sync()
        XCTAssertNil(restored.overlay)
        XCTAssertFalse(restored.unlocked)
        XCTAssertEqual(restored.resting, .manual)
        XCTAssertFalse(restored.bus.conditions.permitsConversation(existing: false))
        restored.bus.link.vaultAccess = .locked
        restored.sync()
        restored.wake()
        restored.bus.link.vaultAccess = .ready
        restored.sync()
        XCTAssertEqual(restored.resting, .manual)
        let fresh = mount("second")
        defer { fresh.phaseChanged(.background) }
        XCTAssertEqual(fresh.resting, .awake)
        XCTAssertFalse(fresh.bus.conditions.manualRest)
    }
}
#endif

#if os(iOS)
extension RoomAccessTests {
    @MainActor func testTimerEndsOnceWithoutAnsweringOrDismissingAQuestionOverRest() async throws {
        for manual in [true, false] {
            for pin in [true, false] {
                for answer in [true, false] {
                    let name = "MusePadTests." + UUID().uuidString
                    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
                    defer { defaults.removePersistentDomain(forName: name) }
                    let room = makeRoom(defaults: defaults)
                    defer { room.phaseChanged(.background, protectedData: true) }
                    room.bus.passcodeSet = pin
                    room.timer.start(at: .now)
                    room.sleep(manual: manual)
                    let initial = room.bus.conditions
                    let (id, result) = try await request(room)
                    let question = try XCTUnwrap(room.approval)
                    let screen = room.accessSession
                    let field = room.unlockTarget
                    let reviewLimit = room.reviewTimer.deadline
                    XCTAssertEqual(field != nil, pin)
                    var reports = 0
                    let observation = room.$expired.sink { if $0 { reports += 1 } }
                    defer { observation.cancel() }

                    // Move the timer end across the present without changing
                    // either of the two clocks protecting this question.
                    var elapsed = CabinTimer()
                    elapsed.start(at: Date.now.addingTimeInterval(-600))
                    room.timer = elapsed
                    room.clockChanged()
                    room.sync()
                    XCTAssertTrue(room.expired)
                    XCTAssertEqual(reports, 1)
                    XCTAssertEqual(room.resting, manual ? .manual : .automatic)
                    XCTAssertEqual(room.overlay, .consent)
                    XCTAssertEqual(room.accessSession, screen)
                    XCTAssertEqual(room.unlockTarget, field)
                    XCTAssertEqual(room.approval?.id, id)
                    XCTAssertEqual(room.approval?.limit, question.limit)
                    XCTAssertEqual(room.approval?.deadline, question.deadline)
                    XCTAssertEqual(room.reviewTimer.deadline, reviewLimit)
                    XCTAssertTrue(room.bus.conditions.pendingDecision && room.bus.conditions.holdInput)
                    XCTAssertFalse(room.unlocked)
                    if answer {
                        if let field { XCTAssertTrue(room.acceptUnlock(field)) }
                        room.answerReview(true, id: id)
                    } else {
                        room.expireApproval(id: id, at: question.limit)
                        if let field { XCTAssertFalse(room.acceptUnlock(field)) }
                        room.answerReview(true, id: id)
                    }
                    let allowed = await result.value
                    XCTAssertEqual(allowed, answer)
                    room.sync()
                    XCTAssertNil(room.approval)
                    XCTAssertNil(room.overlay)
                    XCTAssertFalse(room.unlocked)
                    if !answer {
                        XCTAssertEqual(room.bus.conditions, initial)
                        XCTAssertTrue(room.restingCoverVisible)
                        room.phaseChanged(.inactive, protectedData: true)
                        room.phaseChanged(.active, protectedData: true)
                        XCTAssertEqual(room.resting, manual ? .manual : .automatic)
                    }
                    XCTAssertTrue(room.expired)
                    XCTAssertEqual(room.timer, elapsed)
                    XCTAssertEqual(reports, 1)
                }
            }
        }
    }

    @MainActor func testNotesArrivingDuringSleepingConsentNeitherDismissNorExtendTheQuestion() async throws {
        for manual in [true, false] {
            for notesFirst in [true, false] {
                let room = makeRoom()
                defer { room.phaseChanged(.background) }
                room.bus.passcodeSet = true
                room.sleep(manual: manual)
                let (id, result) = try await request(room)
                let field = try XCTUnwrap(room.unlockTarget)
                let limit = try XCTUnwrap(room.approval?.limit)
                let first = UUID(), second = UUID()
                for ids in [[first], [first, second], [second], [second]] {
                    room.bus.phoneNoticeIDs = ids
                    room.sync()
                    room.sync()
                    XCTAssertEqual(room.approval?.id, id)
                    XCTAssertEqual(room.unlockTarget, field)
                    XCTAssertEqual(room.approval?.limit, limit)
                    XCTAssertTrue(room.bus.conditions.holdInput)
                    XCTAssertEqual(room.bus.conditions.manualRest, manual)
                }
                if notesFirst {
                    room.bus.phoneNoticeIDs = []
                    room.sync()
                    XCTAssertEqual(room.approval?.id, id)
                }
                room.expireApproval(id: id, at: limit)
                room.answerReview(true, id: id)
                let accepted = await result.value
                XCTAssertFalse(accepted)
                XCTAssertFalse(room.acceptUnlock(field))
                XCTAssertFalse(room.unlocked)
                if !notesFirst {
                    XCTAssertEqual(room.resting, manual ? .manual : .awake)
                    room.bus.phoneNoticeIDs = []
                    room.sync()
                }
                XCTAssertEqual(room.resting, manual ? .manual : .automatic)
                XCTAssertFalse(room.bus.conditions.pendingDecision)
                if manual { XCTAssertFalse(room.bus.conditions.permitsConversation(existing: false)) }
            }
        }
    }

    @MainActor func testQuestionDuringTemporaryWakeRecognizesCurrentInputButNeverExpiredOrStaleInput() async throws {
        enum Activity: CaseIterable { case none, earlierScreen, onDeadline, typing, cancel, deny }
        for activity in Activity.allCases {
            let room = makeRoom()
            defer { room.phaseChanged(.background) }
            room.sleep(manual: false)
            room.bus.phoneNoticeIDs = [UUID()]
            room.sync()
            let (id, result) = try await request(room)
            let screen = RoomReviewTimer.Screen.sheet(room.accessSession)
            let limit = try XCTUnwrap(room.approval?.limit)
            room.bus.phoneNoticeIDs = []
            room.sync()
            XCTAssertEqual(room.resting, .awake)
            XCTAssertEqual(room.approval?.id, id)
            switch activity {
            case .none: break
            case .earlierScreen:
                room.reviewInput(on: .sheet(UUID()))
                room.answerReview(true, id: UUID())
            case .onDeadline: room.reviewInput(on: screen, at: limit)
            case .typing: room.reviewInput(on: screen, at: limit.advanced(by: .seconds(-1)))
            case .cancel: room.dismissReview(screen)
            case .deny: room.answerReview(false, id: id)
            }
            room.expireApproval(id: id, at: limit)
            room.sync()
            let sent = await result.value
            XCTAssertFalse(sent)
            XCTAssertNil(room.approval)
            XCTAssertNil(room.overlay)
            let active = [Activity.typing, .cancel, .deny].contains(activity)
            XCTAssertEqual(room.resting, active ? .awake : .automatic)
            XCTAssertFalse(room.unlocked)
        }
    }

    @MainActor func testOldNoticeGestureAndTimedOutWidgetCannotTakeOverAnotherInterruption() throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background) }
        room.sleep(manual: false)
        let bus = room.bus
        bus.phoneNoticeIDs = [UUID()]
        room.sync()
        let past = try XCTUnwrap(room.interruptionInput)
        bus.phoneNoticeIDs = []
        room.sync()
        XCTAssertEqual(room.resting, .automatic)

        bus.phoneNoticeIDs = [UUID()]
        let question = UUID()
        bus.spokenPromptID = question
        bus.deferWidgetQuestion = { [weak bus] id in
            XCTAssertEqual(id, question)
            bus?.spokenPromptID = nil
        }
        room.sync()
        let expiry = try XCTUnwrap(room.reviewTimer.deadline)
        past()
        room.reviewInput(on: .widget(question), at: expiry)
        XCTAssertNil(bus.spokenPromptID)
        XCTAssertEqual(room.resting, .awake)
        bus.phoneNoticeIDs = []
        room.sync()
        XCTAssertEqual(room.resting, .automatic)

        bus.phoneNoticeIDs = [UUID()]
        room.sync()
        let current = try XCTUnwrap(room.interruptionInput)
        current()
        bus.phoneNoticeIDs = []
        room.sync()
        XCTAssertEqual(room.resting, .awake)
    }

    @MainActor func testTemporaryWakeWaitsForLastInterruptionAndRespectsUserInput() {
        for manual in [false, true] {
            let room = makeRoom()
            defer { room.phaseChanged(.background) }
            room.sleep(manual: manual)
            let note = UUID()
            room.bus.phoneNoticeIDs = [note]
            room.sync()
            XCTAssertEqual(room.resting, manual ? .manual : .awake)
            room.bus.phoneCardVisible = true
            room.bus.phoneBusy = true
            room.sync()
            room.bus.phoneNoticeIDs = []
            room.sync()
            XCTAssertEqual(room.resting, manual ? .manual : .awake)
            room.bus.phoneCardVisible = false
            room.bus.phoneBusy = false
            room.sync()
            XCTAssertEqual(room.resting, manual ? .manual : .automatic)
            XCTAssertTrue(room.restingCoverVisible)
            room.bus.phoneNoticeIDs = [UUID()]
            room.sync()
            if manual { room.wake() } else { room.userInput() }
            room.bus.phoneNoticeIDs = []
            room.sync()
            XCTAssertEqual(room.resting, .awake)
        }
    }

    @MainActor func testHiddenRecoveryTapCannotAffectCallOrRepostedAdvice() throws {
        for kind in [RoomAttention.Kind.offline, .service, .suspended] {
            let room = makeRoom()
            defer { room.phaseChanged(.background, protectedData: true) }
            let bus = room.bus
            var retries = 0, starts = 0
            bus.reconnect = { retries += 1 }
            bus.startCall = { starts += 1 }
            bus.link.status = kind == .offline ? .offline : .serviceUnavailable
            bus.link.unavailableSince = Date.now.addingTimeInterval(-180)
            bus.link.suspended = kind == .suspended
            room.sync()
            let previous = try XCTUnwrap(room.attention)
            XCTAssertEqual(previous.kind, kind)
            let sizes = [CGSize(width: 320, height: 694), CGSize(width: 694, height: 320)]
            let reminder = "Separate reminder"
            room.show(reminder)
            for phase in [RoomPhase.connect, .listen, .speak] {
                bus.media.phase = phase
                room.sync()
                XCTAssertTrue(room.rightOccupied)
                XCTAssertNil(room.attention)
                for size in sizes {
                    XCTAssertNil(RoomPaneLayout(size: size, room: room, largeText: true).attentionTop)
                }
                room.performAttention(previous)
                XCTAssertEqual(room.toast, reminder)
                XCTAssertEqual(bus.media.phase, phase)
                XCTAssertEqual(retries, 0)
                XCTAssertNil(room.overlay)
            }
            bus.media.phase = .idle
            room.sync()
            room.finishedActivity(deferred: false)
            let fresh = try XCTUnwrap(room.attention)
            XCTAssertEqual(fresh.kind, kind)
            XCTAssertNotEqual(fresh, previous)
            room.performAttention(previous)
            XCTAssertEqual(room.toast, reminder)
            XCTAssertEqual(retries, 0)
            room.performAttention(fresh)
            XCTAssertEqual(retries, kind == .suspended ? 0 : 1)
            XCTAssertNotNil(room.toast)
            XCTAssertNotEqual(room.toast, reminder)
            for size in sizes {
                let top = try XCTUnwrap(RoomPaneLayout(size: size, room: room, largeText: true).attentionTop)
                let message = try XCTUnwrap(RoomNoticeLayout(size: size, room: room, largeText: true, bold: true).toast)
                XCTAssertGreaterThanOrEqual(message.minY, top + 44)
            }
            room.present(.settings)
            XCTAssertNil(room.attention)
            room.closeOverlay()
            room.show(reminder)
            room.performAttention(fresh)
            XCTAssertEqual(room.toast, reminder)
            XCTAssertEqual(retries, kind == .suspended ? 0 : 1)
            XCTAssertEqual(starts, 0)
        }
    }

    @MainActor func testVisibleRepairStillRequiresUnlockAndNeverStartsPairing() throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        bus.link.owner = nil
        bus.link.status = .damaged
        bus.passcodeSet = true
        bus.startPairing = { _ in XCTFail("Repair does not authorize a new registration") }
        room.sync()
        let repair = try XCTUnwrap(room.attention)
        XCTAssertEqual(repair.kind, .registration)
        bus.phoneCardVisible = true
        room.performAttention(repair)
        XCTAssertNil(room.overlay)
        bus.phoneCardVisible = false
        room.sync()
        room.finishedActivity(deferred: false)
        room.performAttention(repair)
        XCTAssertNil(room.overlay)
        room.performAttention(try XCTUnwrap(room.attention))
        XCTAssertEqual(room.overlay, .unlock)
        XCTAssertEqual(room.expectedOverlay, .setup)
        XCTAssertFalse(room.settingsAllowed)
        XCTAssertEqual(bus.link.status, .damaged)
    }

    @MainActor func testDeferredConversationRetainsOnlyItsOwnVisibleHelpAction() throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        bus.link.status = .serviceUnavailable
        bus.link.suspended = true
        bus.link.awaitingCallEnd = true
        room.sync()
        let standby = try XCTUnwrap(room.attention)
        bus.media.deferringCard = true
        bus.media.phase = .listen
        room.sync()
        XCTAssertNotNil(room.deferredConversation)
        let shown = try XCTUnwrap(room.attention)
        XCTAssertEqual(shown.kind, .suspended)
        XCTAssertTrue(shown.alsoEnding)
        XCTAssertNotNil(RoomPaneLayout(size: CGSize(width: 320, height: 694), room: room,
                                       largeText: true).attentionTop)
        room.performAttention(standby)
        XCTAssertNil(room.toast)
        room.performAttention(shown)
        XCTAssertNotNil(room.toast)
        XCTAssertTrue(bus.media.inCall)
        bus.media.deferringCard = false
        room.sync()
        room.show("Current notice")
        room.performAttention(shown)
        XCTAssertEqual(room.toast, "Current notice")
        XCTAssertTrue(bus.link.awaitingCallEnd)
        XCTAssertTrue(bus.media.inCall)
    }

    @MainActor func testOnlyVisibleCancelCanRetireItsExactCallAcrossARecovery() async throws {
        let suite = "RoomAttention." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let room = RoomController(defaults: defaults, installFeatures: { _, _ in })
        defer {
            room.phaseChanged(.background, protectedData: true)
            defaults.removePersistentDomain(forName: suite)
        }
        let bus = room.bus
        bus.link.owner = "owner"
        bus.link.status = .serviceUnavailable
        bus.link.vaultAccess = .ready
        bus.link.unavailableSince = Date.now.addingTimeInterval(-180)
        room.foreground = true
        bus.passcodeSet = false
        var starts = 0
        bus.startCall = { starts += 1 }
        bus.prepareConversation = { XCTFail("Both requests must be retired before connecting") }
        room.sync()
        room.tapMuse()
        let first = try XCTUnwrap(room.pendingConversation)
        let hidden = try XCTUnwrap(room.attention)
        // The call has taken the strip, even before the scene observer runs.
        bus.media.phase = .connect
        room.performAttention(hidden)
        XCTAssertNotNil(room.pendingConversation)
        room.sync()
        XCTAssertNil(room.pendingConversation)
        await first.value
        bus.media.phase = .idle
        room.sync()
        room.finishedActivity(deferred: false)
        room.tapMuse()
        let second = try XCTUnwrap(room.pendingConversation)
        let cancel = try XCTUnwrap(room.attention)
        let request = try XCTUnwrap(room.preparingConversation)
        XCTAssertEqual(cancel.kind, .preparing(request.id))
        room.performAttention(hidden)
        XCTAssertEqual(room.preparingConversation?.id, request.id)
        // The transport may recover between touch-down and touch-up.
        bus.link.status = .ready
        bus.link.unavailableSince = nil
        room.sync()
        XCTAssertEqual(room.attention?.kind, cancel.kind)
        room.performAttention(cancel)
        XCTAssertNil(room.preparingConversation)
        XCTAssertNil(room.pendingConversation)
        XCTAssertFalse(bus.conditions.preparingConversation)
        await second.value
        XCTAssertEqual(starts, 0)
    }

    @MainActor func testRecoveryNoticesAreBoundToAMomentAndNeverStartACall() throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background) }
        let bus = room.bus
        var attempts = 0, starts = 0
        bus.startCall = { starts += 1 }
        bus.reconnect = { attempts += 1 }
        let start = Date.now.addingTimeInterval(-130)
        bus.link.unavailableSince = start
        bus.link.status = .offline
        XCTAssertNil(room.attention(at: start.addingTimeInterval(119.9)))
        let offline = try XCTUnwrap(room.attention)
        XCTAssertEqual(offline.kind, .offline)
        bus.link.status = .serviceUnavailable
        room.performAttention(offline)
        XCTAssertEqual(attempts, 0)
        room.performAttention(try XCTUnwrap(room.attention))
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(starts, 0)
        bus.link.suspended = true
        bus.link.awaitingCallEnd = true
        XCTAssertEqual(room.attention?.kind, .suspended)
        XCTAssertEqual(room.attention?.alsoEnding, true)
        bus.link.status = .ready
        bus.link.suspended = false
        XCTAssertEqual(room.attention?.kind, .ending)
        bus.link.awaitingCallEnd = false
        bus.media.wakeUnavailable = true
        bus.passcodeSet = true
        room.performAttention(try XCTUnwrap(room.attention))
        XCTAssertEqual(room.overlay, .unlock)
        XCTAssertEqual(room.expectedOverlay, .wakeSettings)
        XCTAssertFalse(room.unlocked)
        XCTAssertEqual(starts, 0)
    }
}
#endif

#if os(iOS)
extension RoomAccessTests {
    @MainActor func testExplicitTalkRecoveryCanOnlyUseTheUninterruptedDestinationOnce() async throws {
        enum Change: CaseIterable { case same, replaced, changedThread, cancelled, rest }
        for event in Change.allCases {
            let room = makeRoom()
            defer { room.phaseChanged(.background) }
            let bus = room.bus
            var starts = 0, connections = 0
            bus.link.status = .serviceUnavailable
            bus.startCall = { starts += 1 }
            bus.prepareConversation = { [weak bus] in
                connections += 1
                bus?.link.status = .ready
            }
            room.sync()
            room.tapMuse()
            let task = try XCTUnwrap(room.pendingConversation)
            room.tapMuse()
            XCTAssertTrue(bus.conditions.preparingConversation)
            switch event {
            case .same: break
            case .replaced: bus.link.owner = "other"
            case .changedThread: bus.link.selectionID = UUID()
            case .cancelled: room.performAttention(try XCTUnwrap(room.attention))
            case .rest: room.sleep(manual: true)
            }
            await task.value
            XCTAssertEqual(starts, event == .same ? 1 : 0, String(describing: event))
            XCTAssertLessThanOrEqual(connections, 1)
            XCTAssertNil(room.pendingConversation)
            XCTAssertFalse(bus.conditions.preparingConversation)
        }
    }
}
#endif
