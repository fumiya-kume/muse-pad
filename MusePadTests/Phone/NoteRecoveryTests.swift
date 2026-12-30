import XCTest
@testable import MusePad

final class NoteRecoveryTests: XCTestCase {
    private func note(_ text: String = "A local message") -> NearbyNote {
        NearbyNote(id: UUID(), text: text, source: "test.helper")
    }

    func testWithdrawingReissuedReceiptHidesOnlyTheMatchingCardWithoutExtendingIt() throws {
        let now = ContinuousClock.now
        let date = Date.now
        var receiver = NoteRecovery()
        let scope = receiver.connected(date: date, at: now)
        receiver.disconnected(date: date, at: now)
        XCTAssertEqual(receiver.connected(date: date, at: now), scope)
        var original = note()
        original.created = date
        original.recovery = scope
        receiver.published(original)
        var reissued = original
        reissued.id = UUID()
        XCTAssertEqual(receiver.check(reissued, date: date, at: now), .duplicate)
        let identifier = try XCTUnwrap(receiver.originalID(for: reissued))
        XCTAssertEqual(identifier, original.id)
        let card = PhoneNotice(companion: original, time: date)
        let other = PhoneNotice(companion: note("Another card"), time: date.addingTimeInterval(1))
        var banners = PhoneBannerStack()
        banners.show(card, now: date)
        banners.show(other, now: other.time)
        banners.acknowledge(reissued.id, for: identifier)
        XCTAssertEqual(banners.cards, [card, other])
        var expired = banners
        expired.expire(date.addingTimeInterval(8))
        XCTAssertEqual(expired.cards, [other])
        banners.remove(reissued.id)
        XCTAssertEqual(banners.cards, [other])
        XCTAssertEqual(banners, expired)
        banners.show(card, now: other.time)
        banners.remove(reissued.id)
        XCTAssertEqual(banners.cards, [other, card])
        banners.clear()
        XCTAssertEqual(banners, PhoneBannerStack())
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
    @MainActor func testInitiallyEmptyObserverWaitsForTheSameLiveCallAfterForegroundReturn() throws {
        for owner: String? in ["owner", nil] {
            for path in ["immediate", "callback", "snapshot", "different", "ended", "late", "permission", "disconnect"] {
                let source = RegistrationFixture()
                source.record?.owner = owner
                let (bus, phone) = source.make(owner: owner)
                let foreground = bus.conditions
                var away = foreground
                away.foreground = false
                var x = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
                let old = try XCTUnwrap(source.changed)
                source.current = [x]
                old(x)
                x.connected = true
                source.current = [x]
                old(x)
                let connected = try XCTUnwrap(phone.calls.card?.connectedSince)
                let recorded = phone.archive.history.calls
                phone.dismissCall(x.id)
                bus.update(away)
                source.current = path == "immediate" ? [x] : []
                bus.update(foreground)
                let current = try XCTUnwrap(source.changed)
                let start = ContinuousClock.now
                if path != "immediate" {
                    XCTAssertTrue(phone.calls.hasPendingReturns)
                    XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible || phone.callInProgress)
                    old(x)
                    current(x)
                    phone.reconcileObservedCalls(at: start)
                    XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible || phone.callInProgress)
                    XCTAssertEqual(phone.archive.history.calls, recorded)
                    if path == "ended" {
                        var terminal = x
                        terminal.ended = true
                        current(terminal)
                        XCTAssertFalse(phone.calls.hasPendingReturns)
                        source.current = [x]
                        current(x)
                        XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
                        XCTAssertTrue(phone.archive.history.calls.first?.ended == true)
                        continue
                    }
                    if path == "permission" {
                        phone.enterSettings()
                        phone.saveCalls(false)
                        phone.saveCalls(true)
                        phone.leaveSettings()
                        XCTAssertFalse(phone.calls.hasPendingReturns)
                    }
                    if path == "disconnect" {
                        phone.enterSettings()
                        phone.disconnect()
                        phone.leaveSettings()
                        XCTAssertFalse(phone.calls.hasPendingReturns)
                    }
                    if path == "different" { x.id = UUID() }
                    x.held = true
                    source.current = [x]
                    if path == "callback" || path == "permission" || path == "disconnect" {
                        var stale = x
                        stale.held = false
                        current(stale)
                    } else {
                        phone.reconcileObservedCalls(at: start.advanced(by: .seconds(path == "late" ? 9 : 1)))
                    }
                    XCTAssertEqual(phone.calls.active.first?.event.held, true)
                }
                XCTAssertTrue(bus.phoneBusy && phone.callInProgress)
                XCTAssertEqual(phone.calls.active.first?.id, x.id)
                if ["different", "late", "permission", "disconnect"].contains(path) {
                    XCTAssertNil(phone.calls.active.first?.connectedSince)
                    XCTAssertTrue(bus.phoneCardVisible)
                } else {
                    XCTAssertEqual(phone.calls.active.first?.connectedSince, connected)
                    XCTAssertFalse(bus.phoneCardVisible)
                    XCTAssertEqual(phone.archive.history.calls, recorded)
                }
            }
        }
    }

    @MainActor func testClearedCallCannotReappearThroughAnEmptyObserverAfterLockOrOwnerSwitch() throws {
        for boundary in ["lock", "owner", "eraseWhileWaiting", "forgetWhileWaiting", "eraseAfterExpiry"] {
            let source = RegistrationFixture()
            let (bus, phone) = source.make()
            var foreground = bus.conditions
            var away = foreground
            away.foreground = false
            var x = PhoneObservation(id: UUID(), outgoing: false, connected: true, held: false, ended: false)
            source.current = [x]
            source.changed?(x)
            phone.dismissCall(x.id)
            phone.enterSettings()
            if boundary == "lock" { phone.eraseHistory(.calls) }
            phone.leaveSettings()
            if boundary == "lock" { bus.link.vaultAccess = .locked }
            bus.update(away)
            source.current = []
            if boundary == "lock" { bus.link.vaultAccess = .ready }
            if boundary == "owner" {
                foreground.owner = "next"
                bus.link.owner = foreground.owner
                source.record = PhoneArchive(owner: foreground.owner)
                source.record?.preferences.savesCalls = true
            }
            bus.update(foreground)
            if boundary == "eraseWhileWaiting" || boundary == "forgetWhileWaiting" || boundary == "eraseAfterExpiry" {
                XCTAssertTrue(phone.calls.hasPendingReturns)
                if boundary == "eraseAfterExpiry" {
                    phone.reconcileObservedCalls(at: ContinuousClock.now.advanced(by: .seconds(9)))
                    XCTAssertFalse(phone.calls.hasPendingReturns)
                }
                phone.enterSettings()
                if boundary == "forgetWhileWaiting" { phone.forget() }
                else { phone.eraseHistory(.calls) }
                phone.leaveSettings()
            }
            XCTAssertFalse(phone.calls.hasPendingReturns)
            let current = try XCTUnwrap(source.changed)
            current(x)
            XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
            source.current = [x]
            current(x)
            XCTAssertTrue(bus.phoneBusy)
            XCTAssertFalse(bus.phoneCardVisible)
            XCTAssertTrue(phone.archive.history.calls.isEmpty)
            x.ended = true
            source.current = []
            current(x)
            XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
            XCTAssertTrue(phone.archive.history.calls.isEmpty)
            let fresh = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
            source.current = [fresh]
            current(fresh)
            XCTAssertTrue(bus.phoneBusy && bus.phoneCardVisible)
            XCTAssertEqual(phone.archive.history.calls.map(\.id), boundary == "forgetWhileWaiting" ? [] : [fresh.id])
        }
    }

    @MainActor func testScheduledSnapshotRestoresOnlyAudioPriorityForAnExcludedCall() async throws {
        // Exercise the actual one-second watch, including its start and
        // teardown, without a delegate callback for the returning call.
        var rooms: [(path: String, source: RegistrationFixture, bus: RoomBus, phone: MusePhone, x: PhoneObservation)] = []
        var interruptions = [String: Int]()
        for path in ["lock", "owner", "eraseWhileWaiting", "forgetWhileWaiting"] {
            let source = RegistrationFixture()
            let (bus, phone) = source.make()
            var foreground = bus.conditions
            var away = foreground
            away.foreground = false
            var x = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
            source.current = [x]
            source.changed?(x)
            x.connected = true
            source.current = [x]
            source.changed?(x)
            XCTAssertNotNil(phone.calls.card?.connectedSince)
            phone.dismissCall(x.id)
            if path == "lock" {
                phone.enterSettings()
                phone.eraseHistory(.calls)
                phone.leaveSettings()
                bus.link.vaultAccess = .locked
            }
            bus.update(away)
            source.current = []
            if path == "lock" { bus.link.vaultAccess = .ready }
            if path == "owner" {
                foreground.owner = "replacement"
                bus.link.owner = foreground.owner
                source.record = PhoneArchive(owner: foreground.owner)
                source.record?.preferences.savesCalls = true
            }
            bus.update(foreground)
            if path == "eraseWhileWaiting" || path == "forgetWhileWaiting" {
                phone.enterSettings()
                if path == "eraseWhileWaiting" { phone.eraseHistory(.calls) }
                else { phone.forget() }
                phone.leaveSettings()
            }
            XCTAssertTrue(phone.usable, path)
            XCTAssertFalse(phone.calls.hasPendingReturns || bus.phoneBusy || bus.phoneCardVisible, path)
            XCTAssertTrue(phone.archive.history.calls.isEmpty, path)
            bus.enforcePhonePriority = { interruptions[path, default: 0] += 1 }
            x.held = true
            source.current = [x]
            rooms.append((path, source, bus, phone, x))
        }
        let limit = ContinuousClock.now.advanced(by: .seconds(4))
        while rooms.contains(where: { !$0.bus.phoneBusy }) && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(25))
        }
        for room in rooms {
            let phone = room.phone
            XCTAssertTrue(room.bus.phoneBusy && phone.callInProgress, room.path)
            XCTAssertEqual(phone.calls.active.first?.event, room.x, room.path)
            XCTAssertNil(phone.calls.active.first?.connectedSince, room.path)
            XCTAssertFalse(room.bus.phoneCardVisible, room.path)
            XCTAssertNil(phone.calls.card, room.path)
            XCTAssertTrue(phone.archive.history.calls.isEmpty, room.path)
            phone.reconcileObservedCalls(at: .now)
            XCTAssertEqual(interruptions[room.path], 1, room.path)
            var ended = room.x
            ended.ended = true
            room.source.current = [ended]
            phone.reconcileObservedCalls(at: .now)
            XCTAssertFalse(room.bus.phoneBusy || room.bus.phoneCardVisible, room.path)
            XCTAssertTrue(phone.archive.history.calls.isEmpty, room.path)
            XCTAssertTrue(room.source.record?.history.calls.isEmpty == true, room.path)
        }
    }

    @MainActor func testRepeatedEmptyRestoresDoNotRenewTheAudioCheckOrReviveAnEndedCall() {
        for ended in [false, true] {
            let source = RegistrationFixture()
            let (bus, phone) = source.make()
            let foreground = bus.conditions
            var away = foreground
            away.foreground = false
            let x = PhoneObservation(id: UUID(), outgoing: true, connected: true, held: false, ended: false)
            source.current = [x]
            source.changed?(x)
            phone.dismissCall(x.id)
            phone.enterSettings()
            phone.eraseHistory(.calls)
            phone.leaveSettings()
            bus.link.vaultAccess = .locked
            bus.update(away)
            source.current = []
            bus.link.vaultAccess = .ready
            bus.update(foreground)
            if ended {
                var terminal = x
                terminal.ended = true
                source.current = [terminal]
                phone.reconcileObservedCalls(at: .now)
                source.current = []
            } else {
                phone.reconcileObservedCalls(at: ContinuousClock.now.advanced(by: .seconds(9)))
            }
            XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
            bus.update(away)
            bus.update(foreground)
            source.current = [x]
            phone.reconcileObservedCalls(at: .now)
            XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
            XCTAssertTrue(phone.archive.history.calls.isEmpty)
            source.changed?(x)
            XCTAssertEqual(bus.phoneBusy, !ended)
            XCTAssertFalse(bus.phoneCardVisible)
            XCTAssertTrue(phone.archive.history.calls.isEmpty)
        }
    }

    @MainActor func testLockDuringAnAlreadyMissingCallKeepsTheOriginalSnapshotDeadline() {
        for (leaveFirst, onTime) in [(false, false), (true, false), (false, true), (true, true)] {
            let source = RegistrationFixture()
            let (bus, phone) = source.make()
            let foreground = bus.conditions
            var away = foreground
            away.foreground = false
            let x = PhoneObservation(id: UUID(), outgoing: false, connected: true, held: false, ended: false)
            source.current = [x]
            source.changed?(x)
            phone.dismissCall(x.id)
            phone.enterSettings()
            phone.eraseHistory(.calls)
            phone.leaveSettings()
            source.current = []
            let missing = ContinuousClock.now
            phone.reconcileObservedCalls(at: missing)
            XCTAssertTrue(bus.phoneBusy)
            let deadline = missing.advanced(by: .seconds(8))
            for attempt in 1...2 {
                if leaveFirst { bus.update(away) }
                bus.link.vaultAccess = .locked
                if !leaveFirst { bus.update(away) }
                bus.link.vaultAccess = .ready
                bus.update(foreground)
                XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
                if attempt == 1 { phone.reconcileObservedCalls(at: deadline) }
            }
            source.current = [x]
            phone.reconcileObservedCalls(at: onTime ? deadline : deadline.advanced(by: .nanoseconds(1)))
            XCTAssertEqual(bus.phoneBusy, onTime)
            XCTAssertFalse(bus.phoneCardVisible)
            source.changed?(x)
            XCTAssertTrue(bus.phoneBusy)
            XCTAssertFalse(bus.phoneCardVisible)
            XCTAssertTrue(phone.archive.history.calls.isEmpty)
        }
    }

    @MainActor func testRepeatedDeparturesCannotRenewCallOrNoteRecoveryInAVerifiedLocalRoom() throws {
        let source = RegistrationFixture()
        var archive = try XCTUnwrap(source.record)
        archive.owner = nil
        let revision = UUID()
        let start = ContinuousClock.now
        let date = Date.now
        var calls = ObservedCalls()
        var window = ObservationWindow()
        var notes = NoteRecovery()
        let scope = notes.connected(date: date, at: start)
        let x = PhoneObservation(id: UUID(), outgoing: true, connected: false, held: false, ended: false)
        calls.receive(x, now: date)
        calls.dismiss(x.id)
        window.observe(x, at: start)
        let first = try XCTUnwrap(PhoneInterruption(archive: archive, registration: revision, calls: calls,
                                                   window: window, notes: notes, date: date, at: start))
        let empty = try XCTUnwrap(first.resume(archive: archive, registration: revision, snapshot: [],
                                               at: start.advanced(by: .seconds(6))))
        XCTAssertFalse(empty.calls.busy)
        XCTAssertTrue(empty.calls.hasPendingReturns && empty.window.monitoring)
        let repeated = try XCTUnwrap(PhoneInterruption(archive: archive, registration: revision, calls: empty.calls,
            window: empty.window, notes: empty.notes, date: date.addingTimeInterval(7), at: start.advanced(by: .seconds(7))))
        let before = try XCTUnwrap(repeated.resume(archive: archive, registration: revision, snapshot: [x],
                                                   at: start.advanced(by: .seconds(8))))
        XCTAssertTrue(before.calls.hasPendingReturns && before.window.monitoring)
        var after = try XCTUnwrap(repeated.resume(archive: archive, registration: revision, snapshot: [x],
                                                 at: start.advanced(by: .seconds(9))))
        XCTAssertFalse(after.calls.hasPendingReturns || after.window.monitoring || after.calls.busy)
        XCTAssertFalse(after.calls.receive(x, now: date))
        XCTAssertTrue(after.calls.receive(x, now: date, confirmedActive: true))
        XCTAssertEqual(after.calls.card?.id, x.id)
        var onTime = after.notes
        let end = start.advanced(by: .seconds(120))
        let wall = date.addingTimeInterval(120)
        let permission = onTime.connected(date: wall, at: end)
        XCTAssertEqual(permission, scope)
        var helper = NoteOutbox()
        helper.interrupted(scope: scope, at: start)
        XCTAssertTrue(helper.queue(note(), date: date.addingTimeInterval(5), at: start.advanced(by: .seconds(5))))
        let queued = try XCTUnwrap(helper.next(scope: permission, at: end))
        XCTAssertEqual(onTime.check(queued, date: wall, at: end), .accept)
        XCTAssertNotEqual(after.notes.connected(date: date.addingTimeInterval(121),
                                                at: start.advanced(by: .seconds(121))), scope)
        XCTAssertNil(repeated.resume(archive: archive, registration: UUID(), snapshot: [x],
                                     at: start.advanced(by: .seconds(8))))
        archive.owner = "paired"
        XCTAssertNil(repeated.resume(archive: archive, registration: revision, snapshot: [x],
                                     at: start.advanced(by: .seconds(8))))
    }

    @MainActor func testShortForegroundLossRechecksCallsAndKeepsStartDismissalAndExpiry() throws {
        for cover in ["visible", "hidden", "expired", "different", "missing"] {
            let source = RegistrationFixture()
            let (bus, phone) = source.make()
            let foreground = bus.conditions
            var away = foreground
            away.foreground = false
            var event = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
            let old = try XCTUnwrap(source.changed)
            source.current = [event]
            old(event)
            event.connected = true
            source.current = [event]
            old(event)
            let connected = try XCTUnwrap(phone.calls.card?.connectedSince)
            let recorded = phone.archive.history.calls
            if cover == "hidden" { phone.dismissCall(event.id) }
            if cover == "expired" { phone.reconcileObservedCalls(at: .now.advanced(by: .seconds(14_400))) }
            bus.update(away)
            XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible || phone.loaded)
            XCTAssertTrue(phone.calls.active.isEmpty && phone.archive.history.calls.isEmpty)
            XCTAssertNil(source.changed)
            var ended = event
            ended.ended = true
            old(ended)
            if cover == "different" { event.id = UUID() }
            event.held = true
            source.current = cover == "missing" ? [] : [event]
            bus.update(foreground)
            old(ended)
            XCTAssertEqual(bus.phoneBusy, cover != "missing")
            XCTAssertEqual(bus.phoneCardVisible, cover == "visible" || cover == "different")
            XCTAssertEqual(phone.calls.active.first?.id, source.current.first?.id)
            if cover == "different" || cover == "missing" {
                XCTAssertNil(phone.calls.active.first?.connectedSince)
            } else {
                XCTAssertEqual(phone.calls.active.first?.connectedSince, connected)
                XCTAssertEqual(phone.calls.active.first?.event.held, true)
            }
            if cover != "different" { XCTAssertEqual(phone.archive.history.calls, recorded) }
        }
    }

    @MainActor func testForegroundReturnDoesNotResetARingingDeadlineOrCarryDetailsAcrossALock() throws {
        for locked in [false, true] {
            let source = RegistrationFixture()
            let (bus, phone) = source.make()
            let foreground = bus.conditions
            var away = foreground
            away.foreground = false
            let event = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
            source.current = [event]
            source.changed?(event)
            let history = phone.archive.history.calls
            XCTAssertTrue(bus.phoneCardVisible)
            phone.reconcileObservedCalls(at: .now.advanced(by: .seconds(180)))
            XCTAssertFalse(bus.phoneCardVisible)
            XCTAssertTrue(bus.phoneBusy)
            bus.update(away)
            if locked {
                source.protectedData = false
                bus.update(foreground)
                XCTAssertFalse(phone.loaded || bus.phoneCardVisible || bus.phoneBusy)
                bus.update(away)
                source.protectedData = true
            }
            bus.update(foreground)
            XCTAssertTrue(bus.phoneBusy)
            XCTAssertFalse(bus.phoneCardVisible)
            var ended = event
            ended.ended = true
            source.current = []
            source.changed?(ended)
            XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
            if locked { XCTAssertEqual(phone.archive.history.calls, history) }
            else { XCTAssertTrue(phone.archive.history.calls.first?.ended == true) }
        }
    }

    @MainActor func testShortInterruptionBindsNoteAndCallContinuityToTheOriginalOwnerPeerAndPermissions() throws {
        let source = RegistrationFixture()
        let archive = try XCTUnwrap(source.record)
        let revision = UUID()
        let start = ContinuousClock.now
        let date = Date.now
        let ring = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
        var calls = ObservedCalls()
        calls.receive(ring, now: date)
        var window = ObservationWindow()
        window.observe(ring, at: start.advanced(by: .seconds(-175)))
        var receiver = NoteRecovery()
        let scope = receiver.connected(date: date, at: start)
        let pause = try XCTUnwrap(PhoneInterruption(archive: archive, registration: revision, calls: calls,
                                                   window: window, notes: receiver, date: date, at: start))
        let returning = start.advanced(by: .seconds(8))
        let short = try XCTUnwrap(pause.resume(archive: archive, registration: revision, snapshot: [ring], at: returning))
        XCTAssertFalse(short.calls.busy)
        XCTAssertTrue(short.calls.needsConfirmation(ring.id))
        XCTAssertTrue(short.window.expired(ring.id, at: returning))
        var different = ring
        different.outgoing = true
        let unrelated = try XCTUnwrap(pause.resume(archive: archive, registration: revision,
                                                    snapshot: [different], at: returning))
        XCTAssertTrue(unrelated.calls.trackedIDs.isEmpty)
        XCTAssertFalse(unrelated.window.monitoring)

        var sender = NoteOutbox()
        sender.interrupted(scope: scope, at: start)
        let deleted = note("Deleted")
        XCTAssertTrue(sender.queue(deleted, date: date, at: start))
        XCTAssertTrue(sender.queue(note(), date: date.addingTimeInterval(5), at: start.advanced(by: .seconds(5))))
        sender.remove(deleted.id)
        let later = start.advanced(by: .seconds(90))
        var restored = try XCTUnwrap(pause.resume(archive: archive, registration: revision, snapshot: [ring], at: later))
        XCTAssertTrue(restored.calls.trackedIDs.isEmpty)
        XCTAssertFalse(restored.window.monitoring)
        let wall = date.addingTimeInterval(90)
        let requested = restored.notes.connected(date: wall, at: later)
        XCTAssertEqual(requested, scope)
        let candidate = try XCTUnwrap(sender.next(scope: requested, at: later))
        XCTAssertNotEqual(candidate.id, deleted.id)
        XCTAssertEqual(restored.notes.check(candidate, date: wall, at: later), .accept)
        XCTAssertNil(pause.resume(archive: archive, registration: UUID(), snapshot: [ring], at: returning))
        XCTAssertNil(pause.resume(archive: archive, registration: revision, snapshot: [ring],
                                  at: start.advanced(by: .seconds(121))))
        var replacements: [PhoneArchive] = []
        var changed = archive
        changed.owner = "another"
        replacements.append(changed)
        changed = archive
        changed.trust = PhoneTrust(identity: .init(key: Data(repeating: 7, count: 32)),
                                   routingHint: try XCTUnwrap(archive.trust?.routingHint), lastProof: date)
        replacements.append(changed)
        changed = archive
        changed.forgetPhone()
        replacements.append(changed)
        changed = archive
        changed.preferences.receivesNotes = false
        replacements.append(changed)
        changed = archive
        changed.preferences.mutedSources.insert(candidate.source)
        replacements.append(changed)
        changed = archive
        changed.preferences.reads.notifications = .blocked
        replacements.append(changed)
        for state in replacements {
            XCTAssertNil(pause.resume(archive: state, registration: revision, snapshot: [ring], at: returning))
        }
    }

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

extension NoteRecoveryTests {
    func testAnExpiredFirstNoteDoesNotConsumeOrBlockTheNextAuthorizedReceipt() throws {
        let wall = Date(timeIntervalSinceReferenceDate: 800_000)
        let start = ContinuousClock.now
        let resumed = start.advanced(by: .seconds(85))
        let date = wall.addingTimeInterval(85)
        var receiver = NoteRecovery()
        let permission = receiver.connected(date: wall, at: start)
        receiver.disconnected(date: wall, at: start)
        var sender = NoteOutbox()
        sender.interrupted(scope: permission, at: start)
        let first = note("Before the break"), second = note("During the break")
        XCTAssertTrue(sender.queue(first, date: wall.addingTimeInterval(-6), at: start))
        XCTAssertTrue(sender.queue(second, date: wall.addingTimeInterval(5), at: start.advanced(by: .seconds(5))))
        let scope = receiver.connected(date: date, at: resumed)
        XCTAssertEqual(scope, permission)
        // Decode the existing poll shape with no new acknowledgement fields.
        let original: [String: Any] = ["a": true, "b": true, "s": scope.uuidString]
        let bytes = try JSONSerialization.data(withJSONObject: original)
        let poll = try JSONDecoder().decode(NearbyFrame.self, from: bytes)
        XCTAssertEqual(sender.settle(poll, at: resumed), .waiting)
        let outside = try XCTUnwrap(sender.next(scope: poll.noteScope, at: resumed))
        XCTAssertEqual(outside.id, first.id)
        XCTAssertEqual(receiver.check(outside, date: date, at: resumed), .ignore)
        var clock = NotePollInterval()
        let next = clock.next(after: outside, requested: permission, received: false)
        XCTAssertEqual(next, .milliseconds(100))
        // A preceding helper may repeat the item. Do not confirm it to
        // dislodge it and do not accelerate a repeated non-receipt.
        XCTAssertEqual(clock.next(after: outside, requested: permission, received: false), NearbyWire.interval)
        let following = resumed.advanced(by: next)
        XCTAssertEqual(sender.settle(poll, at: following), .noReceipt)
        XCTAssertEqual(sender.unconfirmed, 1)
        XCTAssertEqual(sender.confirmed, 0)
        XCTAssertEqual(sender.notes.map(\.id), [second.id])

        let good = try XCTUnwrap(sender.next(scope: poll.noteScope, at: following))
        XCTAssertEqual(receiver.check(good, date: date, at: following), .accept)
        // Merely checking eligibility never marks the note as stored.
        XCTAssertEqual(receiver.check(good, date: date, at: following), .accept)
        receiver.published(good)
        XCTAssertEqual(receiver.check(good, date: date, at: following), .duplicate)
        var redelivered = good
        redelivered.id = UUID()
        XCTAssertEqual(receiver.check(redelivered, date: date, at: following), .duplicate)
        var altered = good
        altered.text = "Different text"
        XCTAssertEqual(receiver.check(altered, date: date, at: following), .ignore)
        var receipt = poll
        receipt.receipt = second.id
        XCTAssertEqual(sender.settle(receipt, at: following), .received(second.id))
        XCTAssertTrue(sender.notes.isEmpty)
        XCTAssertEqual(sender.settle(receipt, at: following), .waiting)
        XCTAssertEqual(sender.confirmed, 1)
        XCTAssertEqual(sender.unconfirmed, 1)
    }

    func testAChangedPermissionInterruptedPollOrMissingSaveNeverConfirmsANote() throws {
        let now = ContinuousClock.now
        let date = Date(timeIntervalSinceReferenceDate: 800_000)
        let scope = UUID()
        var sent = NoteOutbox()
        sent.interrupted(scope: scope, at: now)
        let one = note("First"), two = note("Second")
        XCTAssertTrue(sent.queue(one, date: date, at: now))
        XCTAssertTrue(sent.queue(two, date: date, at: now))
        XCTAssertEqual(sent.next(scope: scope, at: now)?.id, one.id)
        let consent = NearbyFrame(accepted: true, acceptsNotes: true, noteScope: scope)

        for update in [NearbyFrame(accepted: true), NearbyFrame(accepted: false),
                       NearbyFrame(accepted: true, acceptsNotes: true),
                       NearbyFrame(accepted: true, acceptsNotes: true, noteScope: UUID())] {
            var stopped = sent
            XCTAssertEqual(stopped.settle(update, at: now), .stopped)
            XCTAssertNil(stopped.next(scope: scope, at: now))
            XCTAssertTrue(stopped.notes.isEmpty)
            XCTAssertEqual(stopped.confirmed, 0)
        }

        var failedSave = sent
        var unrelated = consent
        unrelated.receipt = two.id
        XCTAssertEqual(failedSave.settle(unrelated, at: now), .noReceipt)
        XCTAssertEqual(failedSave.confirmed, 0)
        XCTAssertEqual(failedSave.unconfirmed, 1)
        XCTAssertEqual(failedSave.notes.map(\.id), [two.id])
        XCTAssertEqual(failedSave.settle(unrelated, at: now), .waiting)
        XCTAssertEqual(failedSave.notes.map(\.id), [two.id])

        var interrupted = sent
        interrupted.interrupted(scope: scope, at: now)
        var late = consent
        late.receipt = one.id
        XCTAssertEqual(interrupted.settle(late, at: now), .waiting)
        XCTAssertTrue(interrupted.notes.isEmpty)
        XCTAssertEqual(interrupted.confirmed, 0)
        var expired = sent
        XCTAssertEqual(expired.settle(consent, at: now.advanced(by: .seconds(15))), .expired)
        XCTAssertTrue(expired.notes.isEmpty)
        XCTAssertEqual(expired.confirmed, 0)
    }

    func testReceiptRequiresUninterruptedPermissionAndASuccessfulPublication() throws {
        let scope = UUID()
        var queued = note()
        queued.recovery = scope
        queued.created = .now
        var writes = 0
        func persist(_ value: NearbyNote) -> Bool { writes += 1; return false }
        XCTAssertEqual(NoteReceipt.review(queued, requested: nil, current: scope, receive: persist), .unauthorized)
        XCTAssertEqual(NoteReceipt.review(queued, requested: scope, current: nil, receive: persist), .unauthorized)
        XCTAssertEqual(NoteReceipt.review(queued, requested: scope, current: UUID(), receive: persist), .unauthorized)
        let newScope = UUID()
        XCTAssertEqual(NoteReceipt.review(queued, requested: newScope, current: newScope, receive: persist), .unauthorized)
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(NoteReceipt.review(queued, requested: scope, current: scope, receive: persist), .unconfirmed)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(NoteReceipt.review(queued, requested: scope, current: scope) { $0 == queued }, .confirmed(queued.id))
        // A normal one-off note has no outage fields and uses the same gate.
        let live = note()
        XCTAssertEqual(NoteReceipt.review(live, requested: scope, current: scope) { $0 == live }, .confirmed(live.id))
        XCTAssertEqual(NoteReceipt.review(live, requested: scope, current: nil, receive: persist), .unauthorized)
        XCTAssertEqual(writes, 1)
    }

    func testClockCorrectionsCannotExtendTwoMinutesOrTheRecoveryBurst() throws {
        let wall = Date(timeIntervalSinceReferenceDate: 800_000)
        let start = ContinuousClock.now
        var disconnected = NoteRecovery()
        let scope = disconnected.connected(date: wall, at: start)
        disconnected.disconnected(date: wall, at: start)
        // An unsuccessful reconnection cannot move the initial loss forward.
        disconnected.disconnected(date: wall.addingTimeInterval(60), at: start.advanced(by: .seconds(60)))
        let end = start.advanced(by: .seconds(120))
        for elapsed in [-5.0, 125.0] {
            var receiver = disconnected
            let corrected = wall.addingTimeInterval(elapsed)
            XCTAssertEqual(receiver.connected(date: corrected, at: end), scope)
            var sample = note()
            sample.created = corrected.addingTimeInterval(5)
            sample.recovery = scope
            let last = end.advanced(by: .milliseconds(14_999))
            XCTAssertEqual(receiver.check(sample, date: corrected.addingTimeInterval(20), at: last), .accept)
            XCTAssertEqual(receiver.check(sample, date: corrected.addingTimeInterval(20.1), at: last), .ignore)
            XCTAssertEqual(receiver.check(sample, date: corrected.addingTimeInterval(-5), at: last), .accept)
            XCTAssertEqual(receiver.check(sample, date: corrected.addingTimeInterval(-5.1), at: last), .ignore)
            XCTAssertEqual(receiver.check(sample, date: corrected, at: end.advanced(by: .seconds(15))), .ignore)
        }
        for elapsed in [-5.1, 125.1] {
            var receiver = disconnected
            XCTAssertNotEqual(receiver.connected(date: wall.addingTimeInterval(elapsed), at: end), scope)
        }
        XCTAssertNotEqual(disconnected.connected(date: wall, at: end.advanced(by: .milliseconds(1))), scope)
    }
}
