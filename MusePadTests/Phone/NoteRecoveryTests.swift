import XCTest
@testable import MusePad

final class NoteRecoveryTests: XCTestCase {
    private func note(_ text: String = "A local message") -> NearbyNote {
        NearbyNote(id: UUID(), text: text, source: "test.helper")
    }

    func testNewPermissionOrLongAbsenceCannotResumePriorNotes() throws {
        let date = Date.now
        let start = ContinuousClock.now
        let scope = UUID()
        var queue = NoteOutbox()
        XCTAssertFalse(queue.queue(note(), date: date, at: start))
        queue.interrupted(scope: scope, at: start)
        XCTAssertTrue(queue.queue(note(), date: date, at: start))
        var wrong = queue
        XCTAssertNil(wrong.next(scope: UUID(), at: start))
        XCTAssertTrue(wrong.notes.isEmpty)
        var denied = queue
        XCTAssertNil(denied.next(scope: nil, at: start))
        XCTAssertTrue(denied.notes.isEmpty)
        var expired = queue
        XCTAssertNil(expired.next(scope: scope, at: start.advanced(by: .seconds(121))))
        let item = try XCTUnwrap(queue.next(scope: scope, at: start.advanced(by: .seconds(120))))
        var receiver = NoteRecovery()
        XCTAssertNotEqual(receiver.connected(date: date, at: start), scope)
        XCTAssertEqual(receiver.check(item, date: date, at: start), .ignore)
        let old = receiver.connected(date: date, at: start)
        receiver.disconnected(date: date, at: start)
        let late = receiver.connected(date: date.addingTimeInterval(121), at: start.advanced(by: .seconds(121)))
        XCTAssertNotEqual(late, old)
        XCTAssertNil(queue.next(scope: scope, at: start.advanced(by: .seconds(135))))
    }

    func testRecoveryWindowDeduplicatesChangedIDsAndRejectsSilentDeletedAndOldNotes() throws {
        let date = Date.now
        let start = ContinuousClock.now
        let resume = start.advanced(by: .seconds(90))
        let returned = date.addingTimeInterval(90)
        var receiver = NoteRecovery()
        let permission = receiver.connected(date: date, at: start)
        receiver.disconnected(date: date, at: start)
        var queue = NoteOutbox()
        queue.interrupted(scope: permission, at: start)
        var silent = note()
        silent.silent = true
        XCTAssertFalse(queue.queue(silent, date: date, at: start))
        let deleted = note("removed before sending")
        XCTAssertTrue(queue.queue(deleted, date: date, at: start))
        let fresh = note()
        XCTAssertTrue(queue.queue(fresh, date: date.addingTimeInterval(-5), at: start))
        queue.remove(deleted.id)
        let same = receiver.connected(date: returned, at: resume)
        XCTAssertEqual(permission, same)
        let pending = try XCTUnwrap(queue.next(scope: same, at: resume))
        XCTAssertEqual(pending.id, fresh.id)
        XCTAssertEqual(receiver.check(pending, date: returned, at: resume), .accept)
        receiver.published(pending)
        var repeatNote = pending
        repeatNote.id = UUID()
        XCTAssertEqual(receiver.check(repeatNote, date: returned, at: resume), .duplicate)
        repeatNote.text = "other"
        repeatNote.created = returned.addingTimeInterval(5)
        XCTAssertEqual(receiver.check(repeatNote, date: returned, at: resume), .accept)
        repeatNote.silent = true
        XCTAssertEqual(receiver.check(repeatNote, date: returned, at: resume), .ignore)
        repeatNote.silent = nil
        repeatNote.created = date.addingTimeInterval(-6)
        XCTAssertEqual(receiver.check(repeatNote, date: returned, at: resume), .ignore)
        repeatNote.created = returned.addingTimeInterval(6)
        XCTAssertEqual(receiver.check(repeatNote, date: returned, at: resume), .ignore)
        repeatNote.created = returned
        XCTAssertEqual(receiver.check(repeatNote, date: returned, at: resume.advanced(by: .seconds(15))), .ignore)
        receiver.withdraw(repeatNote.id)
        XCTAssertEqual(receiver.check(repeatNote, date: returned, at: resume), .ignore)
        XCTAssertEqual(receiver.check(note("sent after reconnect"), date: returned, at: resume), .accept)
    }

    func testBothSidesLimitToFortyAndDirectionIsChecked() throws {
        let now = Date.now
        let instant = ContinuousClock.now
        var receiver = NoteRecovery()
        let scope = receiver.connected(date: now, at: instant)
        receiver.disconnected(date: now, at: instant)
        var queue = NoteOutbox()
        queue.interrupted(scope: scope, at: instant)
        for index in 1...40 {
            XCTAssertTrue(queue.queue(note("Test \(index)"), date: now, at: instant))
        }
        XCTAssertFalse(queue.queue(note("overflow"), date: now, at: instant))
        XCTAssertEqual(receiver.connected(date: now, at: instant), scope)
        let allowed = NearbyFrame(accepted: true, acceptsNotes: true, noteScope: scope)
        XCTAssertTrue(allowed.valid(fromTablet: true))
        XCTAssertFalse(allowed.valid(fromTablet: false))
        XCTAssertFalse(NearbyFrame(accepted: true, noteScope: scope).valid(fromTablet: true))
        for _ in 1...40 {
            let item = try XCTUnwrap(queue.next(scope: scope, at: instant))
            XCTAssertEqual(receiver.check(item, date: now, at: instant), .accept)
            receiver.published(item)
            queue.remove(item.id)
        }
        var another = note("also overflow")
        another.recovery = scope
        XCTAssertFalse(another.valid)
        another.created = now
        XCTAssertEqual(receiver.check(another, date: now, at: instant), .ignore)
    }

    func testObservationWindowRetainsTheSameCardAcrossRouteChangeAndHidesExpiredCards() {
        let date = Date.now
        let start = ContinuousClock.now
        let id = UUID()
        var calls = ObservedCalls()
        var clock = ObservationWindow()
        var call = PhoneObservation(id: id, outgoing: false, connected: false, held: false, ended: false)
        calls.receive(call, now: date)
        clock.observe(call, at: start)
        clock.refresh([], at: start, calls: &calls)
        clock.refresh([], at: start.advanced(by: .seconds(7)), calls: &calls)
        XCTAssertEqual(calls.card?.id, id)
        clock.refresh([id], at: start.advanced(by: .seconds(8)), calls: &calls)
        XCTAssertEqual(calls.card?.id, id)
        call.connected = true
        calls.receive(call, now: date.addingTimeInterval(10))
        clock.observe(call, at: start.advanced(by: .seconds(10)))
        clock.refresh([id], at: start.advanced(by: .seconds(181)), calls: &calls)
        XCTAssertEqual(calls.card?.connectedSince, date.addingTimeInterval(10))
        clock.refresh([id], at: start.advanced(by: .seconds(14_410)), calls: &calls)
        XCTAssertNil(calls.card)
        XCTAssertTrue(calls.busy)
        clock.refresh([], at: start.advanced(by: .seconds(14_411)), calls: &calls)
        clock.refresh([], at: start.advanced(by: .seconds(14_419)), calls: &calls)
        XCTAssertFalse(calls.busy)
        let ringing = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
        calls.receive(ringing, now: date)
        clock.observe(ringing, at: start)
        clock.refresh([ringing.id], at: start.advanced(by: .seconds(180)), calls: &calls)
        XCTAssertNil(calls.card)
        XCTAssertTrue(calls.busy)
    }

    #if os(iOS)
    @MainActor
    func testSilentLossRemovesTheCardWithoutWritingAnEndOrInventingAnotherRing() throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        let event = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
        source.current = [event]
        source.changed?(event)
        let original = try XCTUnwrap(phone.archive.history.calls.first)
        XCTAssertFalse(original.ended)
        let start = ContinuousClock.now
        source.current = []
        phone.reconcileObservedCalls(at: start)
        XCTAssertTrue(bus.phoneBusy)
        source.current = [event]
        phone.reconcileObservedCalls(at: start.advanced(by: .seconds(7)))
        XCTAssertEqual(phone.calls.card?.id, event.id)
        source.current = []
        phone.reconcileObservedCalls(at: start.advanced(by: .seconds(10)))
        phone.reconcileObservedCalls(at: start.advanced(by: .seconds(18)))
        XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
        XCTAssertEqual(phone.archive.history.calls.first, original)
    }

    @MainActor
    func testGlobalStopLeavesSourcesManageableAndForgetErasesBothHistoriesAndPermissions() {
        let source = RegistrationFixture()
        source.record?.preferences.knownSources = ["test.helper"]
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        phone.enterSettings()
        phone.enableNotes(false)
        phone.allowSource("test.helper", enabled: false)
        XCTAssertEqual(phone.archive.preferences.mutedSources, ["test.helper"])
        phone.allowSource("test.helper", enabled: true)
        XCTAssertFalse(phone.archive.preferences.accepts("test.helper"))
        XCTAssertTrue(phone.archive.preferences.mutedSources.isEmpty)
        XCTAssertFalse(phone.radio.mayReceive())
        XCTAssertFalse(phone.radio.receive(note()))
        phone.forget()
        XCTAssertTrue(phone.archive.history.notices.isEmpty && phone.archive.history.calls.isEmpty)
        XCTAssertTrue(phone.archive.preferences.knownSources.isEmpty && phone.archive.preferences.mutedSources.isEmpty)
        XCTAssertEqual(phone.archive.preferences.reads[.calls], .ask)
        XCTAssertEqual(phone.archive.preferences.reads[.notifications], .ask)
        XCTAssertNil(phone.archive.trust)
        phone.leaveSettings()
    }
    #endif
}

extension NoteRecoveryTests {
    func testSilentLossAndRealEndHaveDifferentRecoveryRules() throws {
        let start = ContinuousClock.now
        let wall = Date.now
        var calls = ObservedCalls()
        var window = ObservationWindow()
        var call = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
        XCTAssertTrue(calls.receive(call, now: wall))
        call.connected = true
        let connected = wall.addingTimeInterval(3)
        XCTAssertTrue(calls.receive(call, now: connected))
        window.observe(call, at: start.advanced(by: .seconds(3)))
        window.refresh([], at: start.advanced(by: .seconds(5)), calls: &calls)
        window.refresh([], at: start.advanced(by: .seconds(13)), calls: &calls)
        XCTAssertTrue(window.monitoring)
        XCTAssertFalse(calls.busy)
        XCTAssertFalse(calls.receive(call, now: wall.addingTimeInterval(14)))
        XCTAssertTrue(calls.receive(call, now: wall.addingTimeInterval(15), confirmedActive: true))
        XCTAssertTrue(calls.busy)
        XCTAssertEqual(calls.card?.connectedSince, connected)
        call.ended = true
        XCTAssertTrue(calls.receive(call, now: wall.addingTimeInterval(16)))
        window.observe(call, at: start.advanced(by: .seconds(16)))
        XCTAssertFalse(window.monitoring)
        call.ended = false
        XCTAssertFalse(calls.receive(call, now: wall.addingTimeInterval(17), confirmedActive: true))
        XCTAssertFalse(calls.busy)
    }

    func testObservationStopsAtTheOriginalDeadlineForAnAbsentCall() {
        let start = ContinuousClock.now
        for connected in [false, true] {
            var calls = ObservedCalls()
            var window = ObservationWindow()
            let event = PhoneObservation(id: UUID(), outgoing: false, connected: connected, held: false, ended: false)
            calls.receive(event, now: .now)
            window.observe(event, at: start)
            window.refresh([], at: start, calls: &calls)
            window.refresh([], at: start.advanced(by: .seconds(8)), calls: &calls)
            XCTAssertTrue(window.monitoring)
            XCTAssertFalse(calls.busy)
            window.refresh([], at: start.advanced(by: .seconds(connected ? 14_400 : 180)), calls: &calls)
            XCTAssertFalse(window.monitoring)
            XCTAssertFalse(calls.busy)
        }
    }

    #if os(iOS)
    @MainActor func testReturningSnapshotRegainsAudioPriorityWithoutDuplicatingOrRestoringErasedHistory() throws {
        for erase in [false, true] {
            let source = RegistrationFixture()
            let (bus, phone) = source.make()
            var event = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
            source.current = [event]
            source.changed?(event)
            event.connected = true
            source.current = [event]
            source.changed?(event)
            let connected = try XCTUnwrap(phone.calls.card?.connectedSince)
            let first = try XCTUnwrap(phone.archive.history.calls.first)
            let start = ContinuousClock.now
            source.current = []
            phone.reconcileObservedCalls(at: start)
            phone.reconcileObservedCalls(at: start.advanced(by: .seconds(8)))
            XCTAssertFalse(bus.phoneCardVisible || bus.phoneBusy)
            source.changed?(event)
            XCTAssertFalse(bus.phoneCardVisible || bus.phoneBusy)
            if erase {
                phone.enterSettings()
                phone.eraseHistory(.calls)
                phone.leaveSettings()
                XCTAssertTrue(phone.archive.history.calls.isEmpty)
            }
            event.held = true
            source.current = [event]
            if erase {
                var stale = event
                stale.held = false
                source.changed?(stale)
            } else {
                phone.reconcileObservedCalls(at: start.advanced(by: .seconds(9)))
            }
            XCTAssertTrue(bus.phoneBusy && phone.callInProgress)
            XCTAssertTrue(phone.calls.active.first?.event.held == true)
            XCTAssertEqual(bus.phoneCardVisible, !erase)
            XCTAssertEqual(phone.calls.active.first?.connectedSince, connected)
            if erase { XCTAssertTrue(phone.archive.history.calls.isEmpty) }
            else { XCTAssertEqual(phone.archive.history.calls.filter { $0.id == event.id }, [first]) }
            event.ended = true
            source.current = []
            source.changed?(event)
            XCTAssertFalse(bus.phoneBusy)
            event.ended = false
            source.current = [event]
            source.changed?(event)
            XCTAssertFalse(bus.phoneBusy || phone.callInProgress)
            if erase { XCTAssertTrue(phone.archive.history.calls.isEmpty) }
            else { XCTAssertTrue(phone.archive.history.calls.first?.ended == true) }
        }
    }
    #endif
}
