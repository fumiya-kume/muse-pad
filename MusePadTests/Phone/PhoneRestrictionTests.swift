#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

/// Recreating the service reads only the fixture's archive and serialized
/// receipt, as a fresh process would. All phone and storage sources are inert.
final class PhoneRestrictionTests: XCTestCase {
    @MainActor private func assertPaused(_ phone: MusePhone, _ bus: RoomBus) {
        XCTAssertTrue(phone.damaged)
        XCTAssertFalse(phone.loaded || phone.usable || phone.canConfigure)
        XCTAssertFalse(bus.presenceAllowed || bus.trustedDevicePresent)
        XCTAssertFalse(bus.phoneCardVisible || bus.phonePromptVisible || phone.radio.running)
        XCTAssertNil(phone.archive.trust)
        XCTAssertNil(phone.operationID)
        XCTAssertNil(phone.review)
        XCTAssertTrue(phone.archive.history.calls.isEmpty && phone.archive.history.notices.isEmpty)
        XCTAssertTrue(phone.archive.preferences.selectedContacts.isEmpty && phone.directory.isEmpty)
    }

    @MainActor func testDisablingRetriesStopsOnlyThePendingAutomaticAttemptAndKeepsLocalWork() throws {
        for automatic in [true, false] {
            for required in [true, false] {
                let source = RegistrationFixture()
                source.record?.preferences.recordsEnvironment = false
                source.record?.preferences.requiresPhone = required
                let (bus, phone) = source.make()
                phone.enterSettings()
                defer { phone.leaveSettings(); bus.update(RoomConditions()) }
                XCTAssertTrue(phone.commit { $0.preferences.autoConnect = true })
                var expected = try XCTUnwrap(source.record)
                expected.preferences.autoConnect = false
                var stale = try XCTUnwrap(expected.trust)
                stale.lastProof = stale.lastProof.addingTimeInterval(300)
                let window = PhoneSearchWindow(automatic: automatic, at: .now)
                XCTAssertTrue(phone.radio.reserveSearch(window, saved: expected.trust))
                phone.choose(.once)
                let picker = try XCTUnwrap(phone.choosing)
                let epoch = phone.epoch

                phone.setAutoConnect(false)

                XCTAssertEqual(phone.radio.running, !automatic)
                if automatic {
                    XCTAssertNil(phone.radio.deadline)
                    XCTAssertNil(phone.radio.search)
                } else {
                    XCTAssertEqual(phone.radio.deadline, window.displayDeadline)
                    XCTAssertEqual(phone.radio.search?.deadline, window.deadline)
                }
                XCTAssertFalse(phone.radio.admit(stale))
                XCTAssertEqual(bus.presenceAllowed, !required)
                XCTAssertFalse(bus.trustedDevicePresent)
                XCTAssertEqual(phone.epoch, epoch)
                XCTAssertEqual(phone.choosing?.id, picker.id)
                XCTAssertEqual(phone.archive, expected)
                XCTAssertEqual(source.record, expected)
                XCTAssertNil(source.restriction)
                XCTAssertTrue(source.handoffs.isEmpty)
            }
        }
    }

    @MainActor func testWithdrawingAutomaticSearchKeepsAnIndependentLightMeterScan() async throws {
        let source = RegistrationFixture()
        source.record?.preferences.recordsEnvironment = false
        let (bus, phone) = source.make()
        phone.enterSettings()
        defer { phone.leaveSettings(); bus.update(RoomConditions()) }
        XCTAssertTrue(phone.commit { $0.preferences.autoConnect = true })
        let trust = try XCTUnwrap(phone.archive.trust)
        XCTAssertTrue(phone.radio.reserveSearch(.init(automatic: true, at: .now), saved: trust))
        let meter = phone.environment.meter
        let first = MeterOption(id: UUID(), advertised: "Desk one")
        let second = MeterOption(id: UUID(), advertised: "Desk two")
        meter.discover = { [weak phone] permitted, found in
            let phone = try XCTUnwrap(phone)
            found(first)
            phone.setAutoConnect(false)
            XCTAssertTrue(permitted())
            found(second)
        }
        meter.setFilter("Desk", in: phone)
        meter.scan(phone)
        let end = ContinuousClock.now.advanced(by: .seconds(2))
        while meter.scanning && ContinuousClock.now < end { await Task.yield() }
        XCTAssertFalse(meter.scanning || phone.radio.running)
        XCTAssertEqual(meter.filter, "Desk")
        XCTAssertEqual(meter.options, [first, second])
        XCTAssertNil(meter.failure)
        XCTAssertNil(source.record?.lightSensor)
        XCTAssertEqual(source.record?.trust, trust)
        XCTAssertEqual(source.record?.preferences.autoConnect, false)
    }

    @MainActor func testDisablingRetriesDuringACallDoesNotReleasePriorityOrPresenceRequirement() throws {
        let source = RegistrationFixture()
        source.record?.preferences.requiresPhone = true
        source.record?.preferences.recordsEnvironment = false
        let (bus, phone) = source.make()
        defer { phone.leaveSettings(); bus.update(RoomConditions()) }
        XCTAssertTrue(phone.commit { $0.preferences.autoConnect = true })
        let call = PhoneObservation(id: UUID(), outgoing: false, connected: true, held: false, ended: false)
        let changed = try XCTUnwrap(source.changed)
        changed(call)
        phone.dismissCall(call.id)
        phone.enterSettings()
        XCTAssertTrue(phone.callInProgress && phone.canReduceAccess)
        phone.setAutoConnect(false)
        phone.setAutoConnect(true)
        XCTAssertTrue(phone.callInProgress && bus.phoneBusy)
        XCTAssertFalse(phone.canConfigure || phone.radio.running || bus.presenceAllowed || bus.trustedDevicePresent)
        XCTAssertTrue(phone.archive.preferences.requiresPhone)
        XCTAssertEqual(source.record?.preferences.autoConnect, false)
    }

    @MainActor func testStoppingVerificationTurnsOffRetriesAndFailedSavesStillRequireRecovery() throws {
        for explicitStop in [true, false] {
            for failSave in [true, false] {
                let source = RegistrationFixture()
                source.record?.preferences.requiresPhone = true
                source.record?.preferences.recordsEnvironment = false
                let (bus, phone) = source.make()
                phone.enterSettings()
                defer { phone.leaveSettings(); bus.update(RoomConditions()) }
                XCTAssertTrue(phone.commit { $0.preferences.autoConnect = true })
                var expected = try XCTUnwrap(source.record)
                expected.preferences.autoConnect = false
                XCTAssertTrue(phone.radio.reserveSearch(.init(automatic: !explicitStop, at: .now), saved: expected.trust))
                source.failSave = failSave
                if explicitStop { phone.disconnect() }
                else { phone.setAutoConnect(false) }
                if failSave {
                    assertPaused(phone, bus)
                    XCTAssertNotNil(source.restriction)
                    XCTAssertEqual(source.record?.preferences.autoConnect, true)
                    source.failSave = false
                    phone.recover(erase: false)
                }
                XCTAssertTrue(phone.usable)
                XCTAssertFalse(phone.radio.running || bus.presenceAllowed || bus.trustedDevicePresent)
                XCTAssertEqual(phone.archive, expected)
                XCTAssertEqual(source.record, expected)
                XCTAssertNil(source.restriction)
            }
        }
    }

    @MainActor func testDeclineAndTimeoutCannotReopenOngoingReadEvenAfterFailedManualRetry() async throws {
        for refusal in [PhoneAnswer.declined, .timeout] {
            let source = RegistrationFixture()
            let (bus, phone) = source.make()
            bus.passcodeSet = true
            var notice: String?
            bus.notify = { notice = $0 }
            let original = try XCTUnwrap(source.record)
            source.failSave = true
            let pending = Task { @MainActor in try await phone.perform(.notifications(limit: 1)) }
            defer { pending.cancel() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while phone.review == nil && ContinuousClock.now < deadline { await Task.yield() }
            let question = try XCTUnwrap(phone.review)
            XCTAssertTrue(question.locked)
            if refusal == .declined { phone.answer(.declined, id: question.id) }
            else { phone.finish(.timeout) }
            do { _ = try await pending.value; XCTFail("An unsuccessful refusal returned a payload") }
            catch { XCTAssertTrue(error is RoomFailure) }
            assertPaused(phone, bus)
            XCTAssertNotNil(phone.restrictionRecovery)
            XCTAssertEqual(notice, phone.restrictionRecovery)
            XCTAssertEqual(source.record, original)
            XCTAssertNotNil(source.restriction)
            phone.enterSettings()
            phone.recover(erase: false)
            assertPaused(phone, bus)
            XCTAssertEqual(source.starts, 1)
            source.failSave = false
            phone.recover(erase: false)
            var expected = original
            expected.preferences.reads.notifications = .blocked
            XCTAssertEqual(phone.archive, expected)
            XCTAssertEqual(source.record, expected)
            XCTAssertTrue(phone.usable && bus.presenceAllowed)
            XCTAssertNil(source.restriction)
            XCTAssertNil(phone.restrictionRecovery)
            XCTAssertNotNil(phone.feedback)
            phone.leaveSettings()
        }
    }

    @MainActor func testForgettingRequiredPeerSurvivesFailedBackgroundRestoreAndKeepsOtherData() throws {
        let source = RegistrationFixture()
        source.record?.preferences.requiresPhone = true
        source.record?.preferences.knownSources = ["unit"]
        source.record?.preferences.reads.contacts = .blocked
        let (bus, phone) = source.make()
        let foreground = bus.conditions
        bus.passcodeSet = true
        XCTAssertTrue(phone.commit {
            $0.preferences.allowOwnerAccess = true
            $0.preferences.autoConnect = true
        })
        let original = try XCTUnwrap(source.record)
        phone.enterSettings()
        source.failSave = true
        phone.forget()
        assertPaused(phone, bus)
        XCTAssertNotNil(source.restriction)
        bus.update(RoomConditions())
        bus.update(foreground)
        assertPaused(phone, bus)
        XCTAssertEqual(source.record, original)
        source.failSave = false
        bus.update(RoomConditions())
        bus.update(foreground)
        XCTAssertTrue(phone.usable)
        XCTAssertNil(phone.archive.trust)
        XCTAssertTrue(phone.archive.preferences.requiresPhone)
        XCTAssertFalse(bus.presenceAllowed || bus.trustedDevicePresent)
        XCTAssertFalse(phone.archive.preferences.allowOwnerAccess || phone.archive.preferences.autoConnect)
        XCTAssertFalse(phone.archive.preferences.receivesNotes)
        XCTAssertTrue(phone.archive.history.notices.isEmpty && phone.archive.preferences.knownSources.isEmpty)
        XCTAssertEqual(phone.archive.preferences.reads.contacts, .blocked)
        XCTAssertEqual(phone.archive.preferences.reads.calls, .ask)
        XCTAssertEqual(phone.archive.preferences.reads.notifications, .ask)
        XCTAssertFalse(original.history.calls.isEmpty)
        XCTAssertTrue(phone.archive.history.calls.isEmpty)
        XCTAssertFalse(phone.archive.preferences.savesCalls)
        XCTAssertEqual(phone.archive.preferences.selectedContacts, original.preferences.selectedContacts)
        XCTAssertNil(source.restriction)
        XCTAssertEqual(source.erases, 0)
    }

    @MainActor func testColdStartAppliesCallDeletionBeforeObservingTheSameHiddenCall() throws {
        let source = RegistrationFixture()
        var call = PhoneObservation(id: UUID(), outgoing: false, connected: true, held: false, ended: false)
        let oldCallback: (PhoneObservation) -> Void
        do {
            let (bus, phone) = source.make()
            oldCallback = try XCTUnwrap(source.changed)
            oldCallback(call)
            phone.dismissCall(call.id)
            phone.enterSettings()
            XCTAssertTrue(phone.canReduceAccess && phone.callInProgress)
            source.failSave = true
            phone.eraseHistory(.calls)
            assertPaused(phone, bus)
            XCTAssertNil(source.changed)
            XCTAssertEqual(source.record?.history.calls.count, 2)
            XCTAssertNotNil(source.restriction)
        }
        source.failSave = false
        source.current = [call]
        let (bus, phone) = source.make()
        XCTAssertTrue(phone.usable && bus.phoneBusy)
        XCTAssertFalse(bus.phoneCardVisible)
        XCTAssertEqual(source.record?.history.calls.count, 0)
        XCTAssertEqual(source.record?.history.notices.count, 1)
        XCTAssertTrue(phone.archive.preferences.savesCalls)
        call.ended = true
        oldCallback(call)
        XCTAssertTrue(bus.phoneBusy)
        source.changed?(call)
        source.changed?(call)
        XCTAssertFalse(bus.phoneBusy)
        XCTAssertEqual(source.record?.history.calls.count, 0)
        XCTAssertNil(source.restriction)
        XCTAssertEqual(source.erases, 0)
    }

    @MainActor func testFailedRemovalCancelsQueuedContactAndColdStartCannotReadUntilReapplied() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        let queued = try await phone.perform(.contacts(query: "Sample"))
        defer { queued.finish() }
        XCTAssertTrue(queued.authorized)
        phone.enterSettings()
        source.failSave = true
        phone.unselect("selection")
        assertPaused(phone, bus)
        XCTAssertFalse(queued.authorized)
        bus.update(RoomConditions())
        let (cold, restored) = source.make()
        assertPaused(restored, cold)
        XCTAssertEqual(source.starts, 1)
        XCTAssertEqual(source.fetches, 1)
        source.failSave = false
        restored.enterSettings()
        restored.recover(erase: false)
        XCTAssertTrue(restored.usable)
        XCTAssertTrue(restored.archive.preferences.selectedContacts.isEmpty)
        XCTAssertEqual(restored.archive.preferences.reads.contacts, .ask)
        XCTAssertEqual(restored.archive.preferences.reads.notifications, .ongoing)
        XCTAssertFalse(queued.authorized)
        let checked = await queued.revalidate?()
        XCTAssertEqual(checked, false)
        XCTAssertEqual(source.fetches, 1)
        XCTAssertNil(source.restriction)
        XCTAssertEqual(source.erases, 0)
    }

    @MainActor func testNarrowingActionsRecoverIndividuallyWithoutDeletingOtherScopes() throws {
        enum Change: CaseIterable { case save, notes, mute, voice, read, clear, systemRevocation, owner, reconnect }
        for change in Change.allCases {
            let source = RegistrationFixture()
            source.record?.preferences.knownSources = ["unit"]
            let (bus, phone) = source.make()
            if change == .owner {
                bus.passcodeSet = true
                XCTAssertTrue(phone.commit { $0.preferences.allowOwnerAccess = true })
            }
            if change == .reconnect { XCTAssertTrue(phone.commit { $0.preferences.autoConnect = true }) }
            var expected = try XCTUnwrap(source.record)
            phone.enterSettings()
            source.failSave = true
            switch change {
            case .save:
                phone.saveCalls(false)
                expected.preferences.savesCalls = false
            case .notes:
                phone.enableNotes(false)
                expected.preferences.receivesNotes = false
            case .mute:
                phone.allowSource("unit", enabled: false)
                expected.preferences.mutedSources.insert("unit")
            case .voice:
                phone.setSpokenDecisions(false)
                expected.preferences.spokenDecisions = false
            case .read:
                phone.allowPrompts(.calls, enabled: false)
                expected.preferences.reads.calls = .blocked
            case .clear:
                phone.eraseHistory(.notifications)
                expected.history.eraseNotices()
            case .systemRevocation:
                source.contactAccess = .denied
                phone.contactsChanged()
                source.contactAccess = .limited
                expected.preferences.selectedContacts = []
                expected.preferences.reads.contacts = .ask
            case .owner:
                phone.setOwnerAccess(false)
                expected.preferences.allowOwnerAccess = false
            case .reconnect:
                phone.setAutoConnect(false)
                expected.preferences.autoConnect = false
            }
            assertPaused(phone, bus)
            let marker = try XCTUnwrap(source.restriction)
            let text = String(decoding: marker, as: UTF8.self)
            XCTAssertFalse(text.contains("Sample") || text.contains("local") || text.contains("+12025550100"))
            source.failSave = false
            phone.recover(erase: false)
            XCTAssertTrue(phone.usable)
            XCTAssertEqual(source.record, expected)
            XCTAssertEqual(phone.archive, expected)
            XCTAssertNil(source.restriction)
            XCTAssertEqual(source.erases, 0)
            phone.leaveSettings()
        }
    }

    @MainActor func testUndurableChangeStillBlocksAndRetriesInMemoryOrOnBackground() throws {
        for background in [false, true] {
            let source = RegistrationFixture()
            let (bus, phone) = source.make()
            phone.enterSettings()
            source.failSave = true
            source.failRestrictionWrite = true
            phone.saveCalls(false)
            assertPaused(phone, bus)
            XCTAssertNotNil(phone.restrictionRecovery)
            XCTAssertNil(source.restriction)
            XCTAssertEqual(source.record?.preferences.savesCalls, true)
            if background {
                source.failRestrictionWrite = false
                bus.update(RoomConditions())
                XCTAssertNotNil(source.restriction)
                source.failSave = false
                let (coldBus, cold) = source.make()
                XCTAssertTrue(cold.usable && coldBus.presenceAllowed)
                XCTAssertFalse(cold.archive.preferences.savesCalls)
            } else {
                source.failSave = false
                phone.recover(erase: false)
                XCTAssertTrue(phone.usable)
                XCTAssertFalse(phone.archive.preferences.savesCalls)
            }
            XCTAssertNil(source.restriction)
            XCTAssertEqual(source.record?.preferences.savesCalls, false)
            XCTAssertEqual(source.record?.history.calls.count, 1)
        }
    }

    @MainActor func testReadbackAndReceiptCleanupFailuresNeverReleaseStaleGrants() throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        phone.enterSettings()
        source.dropSave = true
        phone.allowPrompts(.contacts, enabled: false)
        assertPaused(phone, bus)
        XCTAssertEqual(source.record?.preferences.reads.contacts, .ongoing)
        XCTAssertNotNil(source.restriction)
        source.dropSave = false
        source.failRestrictionClear = true
        phone.recover(erase: false)
        assertPaused(phone, bus)
        XCTAssertEqual(source.record?.preferences.reads.contacts, .blocked)
        XCTAssertNotNil(source.restriction)
        let writes = source.saves
        bus.update(RoomConditions())
        source.failRestrictionRead = true
        let (coldBus, cold) = source.make()
        assertPaused(cold, coldBus)
        source.failRestrictionRead = false
        cold.enterSettings()
        cold.recover(erase: false)
        assertPaused(cold, coldBus)
        source.failRestrictionClear = false
        cold.recover(erase: false)
        XCTAssertTrue(cold.usable)
        XCTAssertEqual(cold.archive.preferences.reads.contacts, .blocked)
        XCTAssertEqual(source.saves, writes)
        XCTAssertNil(source.restriction)
    }

    @MainActor func testRestrictionNeverCarriesToAnotherRegistrationOrSurvivesConfirmedErase() throws {
        for replace in [false, true] {
            let source = RegistrationFixture()
            let (bus, phone) = source.make()
            phone.enterSettings()
            source.failSave = true
            phone.allowPrompts(.calls, enabled: false)
            assertPaused(phone, bus)
            XCTAssertNotNil(source.restriction)
            source.failSave = false
            if replace {
                bus.update(RoomConditions())
                // A replacement snapshot must not inherit the old owner's receipt.
                source.record?.owner = "other"
                let replacement = source.record
                let (otherBus, other) = source.make(owner: "other")
                XCTAssertTrue(other.usable && otherBus.presenceAllowed)
                XCTAssertEqual(other.archive, replacement)
                XCTAssertEqual(other.archive.preferences.reads.calls, .ongoing)
                XCTAssertEqual(source.erases, 0)
            } else {
                for area in RoomBus.OwnerDataArea.allCases where area != .phone {
                    bus.onOwnerErase(area) {}
                }
                XCTAssertEqual(bus.ownerEraseAreas.count, 5)
                bus.discardOwner()
                source.failErase = true
                XCTAssertThrowsError(try bus.eraseOwnerData())
                XCTAssertNotNil(source.restriction)
                source.failErase = false
                try bus.eraseOwnerData()
                XCTAssertNil(source.record)
                XCTAssertNil(phone.restrictionRecovery)
                let (newBus, fresh) = source.make()
                XCTAssertTrue(fresh.usable && newBus.presenceAllowed)
                XCTAssertEqual(fresh.archive, PhoneArchive(owner: "owner"))
            }
            XCTAssertNil(source.restriction)
        }
    }

    @MainActor func testRecoveryCanOnlyNarrowEvenWhenAnEarlierWriteCombinedChanges() throws {
        let source = RegistrationFixture()
        var prior = try XCTUnwrap(source.record)
        prior.preferences.savesCalls = false
        var desired = prior
        desired.preferences.savesCalls = true
        desired.preferences.requiresPhone = true
        desired.preferences.reads.contacts = .ask
        desired.preferences.selectedContacts.insert("new")
        let restriction = try XCTUnwrap(PhoneRestriction(from: prior, to: desired))
        prior.preferences.reads.contacts = .blocked
        try restriction.apply(to: &prior)
        try restriction.apply(to: &prior)
        XCTAssertEqual(prior.preferences.reads.contacts, .blocked)
        XCTAssertFalse(prior.preferences.savesCalls)
        XCTAssertTrue(prior.preferences.requiresPhone)
        XCTAssertEqual(prior.preferences.selectedContacts, ["selection"])
        prior.owner = "different"
        XCTAssertThrowsError(try restriction.apply(to: &prior))
    }
}
#endif
