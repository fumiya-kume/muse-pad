#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

/// No actual storage, Contacts, CallKit, microphone, speech or network calls.
@MainActor private final class RegistrationFixture: PhoneCallSource {
    var record: PhoneArchive?
    var current = [PhoneObservation]()
    var changed: ((PhoneObservation) -> Void)?
    var loads = 0
    var saves = 0
    var erases = 0
    var starts = 0
    var permissionChecks = 0
    var fetches = 0
    var protectedData = true
    var failLoad = false
    var delayFetch = false

    init() {
        let now = Date.now.addingTimeInterval(-30)
        var saved = PhoneArchive(owner: "owner")
        saved.preferences.selectedContacts = ["selection"]
        saved.preferences.savesCalls = true
        saved.preferences.receivesNotes = true
        saved.preferences.spokenDecisions = true
        saved.preferences.reads = .init(notifications: .ongoing, calls: .ongoing, contacts: .ongoing)
        saved.trust = PhoneTrust(identity: .init(key: Data(count: 32)), routingHint: UUID(), lastProof: now)
        saved.history.record(.init(id: UUID(), time: now, title: "Sample", message: "local", bundleID: "unit"), now: now)
        saved.history.record(.init(id: UUID(), outgoing: true, connected: false, held: false, ended: true), now: now)
        record = saved
    }

    func start(_ changed: @escaping (PhoneObservation) -> Void) {
        starts += 1
        self.changed = changed
    }

    func stop() { changed = nil }

    func make(_ access: LinkVaultAccess = .ready, owner: String? = "owner") -> (RoomBus, MusePhone) {
        let bus = RoomBus()
        bus.link.owner = owner
        bus.link.status = owner == nil ? .unpaired : .ready
        bus.link.selectionID = UUID()
        bus.link.vaultAccess = access
        let device = PhoneDevice(calls: self, load: {
            self.loads += 1
            if self.failLoad { throw RoomFailure("Test read failure") }
            return self.record
        }, save: { self.saves += 1; self.record = $0 },
           erase: { self.erases += 1; self.record = nil },
           protectedData: { self.protectedData }, foreground: { true },
           contacts: { self.permissionChecks += 1; return .limited }, fetch: { ids in
            self.fetches += 1
            let end = ContinuousClock.now.advanced(by: .seconds(2))
            while self.delayFetch && ContinuousClock.now < end { await Task.yield() }
            guard ids == ["selection"] else { return [] }
            return [PhonePerson(identifier: "selection", name: "Sample", numbers: [
                .init(number: "+12025550100", kind: .mobile)])]
        })
        let phone = MusePhone(bus, device: device)
        bus.update(RoomConditions(foreground: true, authorized: true, linked: owner != nil,
                                  ready: owner != nil, owner: owner))
        return (bus, phone)
    }
}

@MainActor private final class RegistrationSpeech: PhoneVoiceListener {
    var stopped = false
    var answer: PhoneVoiceInput.Callback?
    func append(_ frame: [Int16]) {}
    func stop() { stopped = true }
}

final class PhoneRegistrationTests: XCTestCase {
    @MainActor private func waitFor(_ check: () -> Bool) async {
        let end = ContinuousClock.now.advanced(by: .seconds(2))
        while !check() && ContinuousClock.now < end { await Task.yield() }
        XCTAssertTrue(check())
    }

    @MainActor private func assertClosed(_ phone: MusePhone, _ bus: RoomBus) {
        XCTAssertFalse(phone.loaded || phone.usable || phone.canConfigure || phone.settingsVisible)
        XCTAssertEqual(phone.archive, PhoneArchive())
        XCTAssertNil(phone.review)
        XCTAssertNil(phone.operationID)
        XCTAssertNil(phone.voiceEvent)
        XCTAssertNil(phone.choosing)
        XCTAssertTrue(phone.directory.isEmpty)
        XCTAssertTrue(phone.banners.cards.isEmpty)
        XCTAssertNil(phone.calls.card)
        XCTAssertNil(phone.ending)
        XCTAssertNil(phone.endedAt)
        XCTAssertFalse(phone.calls.busy || phone.radio.running || phone.radio.verified)
        XCTAssertFalse(bus.presenceAllowed || bus.trustedDevicePresent || bus.phoneBusy)
        XCTAssertFalse(bus.phoneCardVisible || bus.phonePromptVisible)
    }

    @MainActor func testUnverifiedStartupDoesNotMountOrEraseEvenWithAnOwnerStillPresent() async throws {
        for access in [LinkVaultAccess.checking, .locked, .corrupt] {
            let source = RegistrationFixture()
            let saved = try XCTUnwrap(source.record)
            let (bus, phone) = source.make(access)
            phone.enterSettings()
            phone.recover(erase: true)
            PhonePriority.apply(saved, liveProof: true, busy: true, to: bus)
            assertClosed(phone, bus)
            XCTAssertEqual(source.loads + source.saves + source.erases + source.starts + source.permissionChecks, 0)
            XCTAssertEqual(source.record, saved)
            bus.link.status = .unavailable
            bus.link.vaultAccess = .ready
            await Task.yield()
            assertClosed(phone, bus)
            XCTAssertEqual(source.loads, 0)
            bus.link.status = .offline
            await waitFor { phone.usable }
            XCTAssertTrue(bus.presenceAllowed)
            XCTAssertFalse(bus.trustedDevicePresent)
            XCTAssertEqual(phone.archive, saved)
            XCTAssertEqual(source.loads, 1)
            XCTAssertEqual(source.starts, 1)
            XCTAssertNil(phone.operationID)
        }
    }

    @MainActor func testServiceOutageKeepsTheSamePhoneSettingsObserverAndLocalAdmission() {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        phone.enterSettings()
        defer { phone.leaveSettings() }
        let original = phone.archive
        let epoch = phone.epoch
        let reads = source.loads
        let starts = source.starts
        let writes = source.saves
        XCTAssertTrue(phone.canConfigure)
        for status in [LinkStatus.serviceUnavailable, .reconnecting, .serviceUnavailable, .offline, .ready] {
            bus.link.status = status
            var state = bus.conditions
            state.ready = status == .ready
            bus.update(state)
            XCTAssertTrue(phone.usable && phone.canConfigure && phone.settingsVisible)
            XCTAssertEqual(phone.epoch, epoch)
            XCTAssertEqual(phone.archive, original)
            XCTAssertTrue(bus.presenceAllowed)
            XCTAssertEqual(source.loads, reads)
            XCTAssertEqual(source.starts, starts)
            XCTAssertEqual(source.saves, writes)
            XCTAssertEqual(source.erases, 0)
        }
        bus.link.status = .unavailable
        assertClosed(phone, bus)
        XCTAssertEqual(source.record, original)
        XCTAssertEqual(source.erases, 0)
    }

    @MainActor func testTemporaryFailureInvalidatesEveryQueuedScopeEvenOnImmediateRecovery() async throws {
        let reads: [PhoneOperation] = [.notifications(limit: 1), .calls(kind: nil, query: nil, limit: 1),
                                       .contacts(query: "Sample")]
        for access in [LinkVaultAccess.checking, .locked, .corrupt] {
            for request in reads {
                let source = RegistrationFixture()
                let (bus, phone) = source.make()
                var stops = 0
                bus.enforcePhonePriority = { stops += 1 }
                let saved = phone.archive
                let ticket = try await phone.perform(request)
                XCTAssertTrue(ticket.authorized)
                bus.trustedDevicePresent = true
                bus.link.vaultAccess = access
                assertClosed(phone, bus)
                XCTAssertFalse(ticket.authorized)
                XCTAssertNil(source.changed)
                XCTAssertFalse(phone.commit { $0.history.eraseNotices() })
                bus.link.vaultAccess = .ready
                await waitFor { phone.usable }
                XCTAssertEqual(stops, 1)
                XCTAssertEqual(phone.archive, saved)
                XCTAssertFalse(ticket.authorized)
                if let revalidate = ticket.revalidate {
                    let allowed = await revalidate()
                    XCTAssertFalse(allowed)
                    XCTAssertEqual(source.fetches, 1)
                }
                let next = try await phone.perform(request)
                ticket.finish()
                XCTAssertTrue(next.authorized)
                next.finish()
                XCTAssertNil(phone.operationID)
                XCTAssertEqual(source.saves + source.erases, 0)
                XCTAssertEqual(source.record, saved)
            }
        }
    }

    @MainActor func testCallObserverRetiresAndCannotAttributeOldCallsToANewSession() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        let old = try XCTUnwrap(source.changed)
        let ring = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
        old(ring)
        XCTAssertTrue(bus.phoneBusy && bus.phoneCardVisible)
        let last = source.record
        let writes = source.saves
        bus.link.vaultAccess = .locked
        assertClosed(phone, bus)
        XCTAssertNil(source.changed)
        var ended = ring
        ended.ended = true
        old(ended)
        XCTAssertEqual(source.record, last)
        source.current = [ring]
        bus.link.vaultAccess = .ready
        await waitFor { phone.usable }
        XCTAssertTrue(bus.phoneBusy)
        XCTAssertFalse(bus.phoneCardVisible)
        old(ended)
        XCTAssertTrue(bus.phoneBusy)
        source.changed?(ended)
        XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
        XCTAssertEqual(source.saves, writes)
        XCTAssertEqual(source.record, last)
        var fresh = ring
        fresh.id = UUID()
        source.changed?(fresh)
        XCTAssertTrue(bus.phoneBusy && bus.phoneCardVisible)
        XCTAssertEqual(source.saves, writes + 1)
    }

    @MainActor func testSuspendedDirectoryAndContactPickerCannotCrossOwners() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        phone.enterSettings()
        await waitFor { phone.directory.count == 1 }
        source.delayFetch = true
        phone.refreshDirectory()
        await waitFor { source.fetches == 2 }
        let chooser = PhoneSelection(purpose: .lookup)
        phone.choosing = chooser
        let selected = try XCTUnwrap(phone.directory.first)
        let saved = source.record
        let old = try XCTUnwrap(source.changed)
        bus.link.vaultAccess = .corrupt
        assertClosed(phone, bus)
        source.delayFetch = false
        phone.picked(selected, selection: chooser)
        phone.recover(erase: true)
        XCTAssertEqual(source.record, saved)
        XCTAssertEqual(source.erases, 0)
        bus.link.owner = "replacement"
        bus.link.vaultAccess = .ready
        await Task.yield()
        assertClosed(phone, bus)
        XCTAssertEqual(source.erases, 0)
        var next = bus.conditions
        next.owner = "replacement"
        bus.update(next)
        XCTAssertTrue(phone.usable)
        XCTAssertEqual(phone.archive, PhoneArchive(owner: "replacement"))
        XCTAssertEqual(source.erases, 1)
        XCTAssertNil(source.record)
        old(.init(id: UUID(), outgoing: false, connected: false, held: false, ended: false))
        await Task.yield()
        XCTAssertTrue(phone.directory.isEmpty)
        XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
        XCTAssertFalse(phone.settingsVisible)
        XCTAssertEqual(source.fetches, 2)
    }

    @MainActor func testPendingDecisionAndLateVoiceApprovalAreDiscardedWithoutGrantingOrBlocking() async throws {
        let source = RegistrationFixture()
        source.record?.preferences.reads.notifications = .ask
        let saved = source.record
        let (bus, phone) = source.make()
        let speech = RegistrationSpeech()
        let input = PhoneVoiceInput { callback in speech.answer = callback; return speech }
        defer { input.cancel() }
        input.readiness = { .ready }
        bus.phoneVoiceInput = input
        bus.media.phase = .listen
        bus.link.activeChat = "Main"
        let request = Task { @MainActor in try await phone.perform(.notifications(limit: 1)) }
        defer { request.cancel() }
        await waitFor { phone.review != nil }
        let decision = try XCTUnwrap(phone.review)
        XCTAssertTrue(bus.phonePromptVisible)
        XCTAssertEqual(phone.voiceEvent, .waiting)
        var approvals = 0
        input.begin(decision.id, permitted: { true }) { event in
            if event == .answer(.yes) { approvals += 1 }
        }
        input.route([Int16](repeating: 0, count: 480))
        let late = try XCTUnwrap(speech.answer)
        bus.link.vaultAccess = .checking
        assertClosed(phone, bus)
        XCTAssertTrue(speech.stopped)
        bus.link.vaultAccess = .ready
        await waitFor { phone.usable }
        late(.answer(.yes))
        phone.answer(.ongoing, id: decision.id)
        XCTAssertEqual(approvals, 0)
        XCTAssertEqual(phone.archive.preferences.reads.notifications, .ask)
        XCTAssertEqual(source.record, saved)
        XCTAssertEqual(source.saves + source.erases, 0)
        if phone.review != nil { request.cancel() }
        do { _ = try await request.value; XCTFail("A stale prompt disclosed a result") }
        catch { XCTAssertTrue(error is RoomFailure) }
    }

    @MainActor func testProtectedDataLossAndReadFailureAreRecoverableWithoutDestroyingOwnerData() async throws {
        let source = RegistrationFixture()
        let saved = source.record
        let (bus, phone) = source.make()
        let state = bus.conditions
        phone.enterSettings()
        let pending = PhoneSelection(purpose: .once)
        phone.choosing = pending
        source.protectedData = false
        bus.update(RoomConditions())
        assertClosed(phone, bus)
        bus.update(state)
        assertClosed(phone, bus)
        XCTAssertEqual(source.loads, 1)
        source.protectedData = true
        source.failLoad = true
        bus.update(RoomConditions())
        bus.update(state)
        XCTAssertTrue(phone.damaged)
        XCTAssertFalse(phone.usable || bus.presenceAllowed)
        XCTAssertNil(source.changed)
        XCTAssertEqual(source.record, saved)
        XCTAssertEqual(source.erases, 0)
        source.failLoad = false
        phone.enterSettings()
        phone.recover(erase: false)
        XCTAssertTrue(phone.usable)
        XCTAssertEqual(phone.archive, saved)
        XCTAssertTrue(bus.presenceAllowed)
        XCTAssertEqual(source.erases, 0)
        XCTAssertEqual(source.starts, 2)
        phone.leaveSettings()
    }

    @MainActor func testVerifiedUnpairedRoomStillSupportsLocalPhoneSettings() async {
        let source = RegistrationFixture()
        source.record = nil
        let (bus, phone) = source.make(.checking, owner: nil)
        assertClosed(phone, bus)
        bus.link.vaultAccess = .ready
        await waitFor { phone.usable }
        XCTAssertNil(phone.archive.owner)
        XCTAssertTrue(bus.presenceAllowed)
        phone.enterSettings()
        XCTAssertTrue(phone.canConfigure)
        phone.saveCalls(true)
        XCTAssertEqual(source.record?.preferences.savesCalls, true)
        XCTAssertFalse(bus.trustedDevicePresent)
        bus.discardOwner()
        assertClosed(phone, bus)
        XCTAssertNil(source.record)
        XCTAssertEqual(source.erases, 1)
        XCTAssertNil(source.changed)
    }
}
#endif
