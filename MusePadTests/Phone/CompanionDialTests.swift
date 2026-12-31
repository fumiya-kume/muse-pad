import XCTest
@testable import MusePad

final class CompanionDialTests: XCTestCase {
    private let start = ContinuousClock.now
    private let date = Date(timeIntervalSinceReferenceDate: 1_000_000)
    private let number = "+12025550150"
    private let id = UUID()

    private func packet(_ step: CompanionDialRequest.Step, ms: Int = 30_000) -> CompanionDialRequest {
        CompanionDialRequest(id: id, step: step, milliseconds: ms, number: step == .disclose ? number : nil)
    }

    private func showing() -> CompanionDialInbox {
        var phone = CompanionDialInbox()
        XCTAssertEqual(phone.receive(packet(.offer), anchor: start, at: start), .waiting)
        phone.show(id, at: start)
        XCTAssertEqual(phone.receive(packet(.disclose), anchor: start, at: start), .reviewing)
        XCTAssertEqual(phone.number, number)
        return phone
    }

    func testBothDevicesRequireASeparateChoiceForDisclosureAndForTheFinalRead() throws {
        var phone = CompanionDialInbox()
        var tablet = CompanionDialOffer(created: date, limit: start.advanced(by: .seconds(40)))
        let offer = try XCTUnwrap(tablet.packet(number: number, date: date, at: start))
        XCTAssertEqual(offer.step, .offer)
        XCTAssertNil(offer.number)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(offer)) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["i", "s", "t"])
        XCTAssertEqual(tablet.reply(phone.receive(offer, anchor: start, at: start)), .wait)
        phone.show(UUID(), at: start)
        XCTAssertEqual(phone.state, .waiting)
        phone.show(offer.id, at: start)
        let check = try XCTUnwrap(tablet.packet(number: number, date: date, at: start))
        XCTAssertEqual(check.step, .check)
        XCTAssertNil(check.number)
        XCTAssertEqual(tablet.reply(phone.receive(check, anchor: start, at: start)), .checkNumber)
        XCTAssertEqual(tablet.reply(.reveal), .wait)
        tablet.verified(.checkOpen)
        XCTAssertNil(tablet.packet(number: number, date: date, at: start)?.number)
        tablet.verified(.checkNumber)
        let disclosure = try XCTUnwrap(tablet.packet(number: number, date: date, at: start))
        XCTAssertEqual(disclosure.step, .disclose)
        XCTAssertEqual(disclosure.number, number)
        XCTAssertEqual(tablet.reply(phone.receive(disclosure, anchor: start, at: start)), .wait)
        XCTAssertNil(tablet.packet(number: number, date: date, at: start)?.number)
        XCTAssertNil(phone.consume(offer.id, at: start))
        phone.open(UUID(), at: start)
        XCTAssertEqual(phone.state, .reviewing)
        phone.open(offer.id, at: start)
        XCTAssertNil(phone.consume(offer.id, at: start))
        XCTAssertEqual(tablet.reply(phone.receive(check, anchor: start, at: start)), .checkOpen)
        XCTAssertEqual(tablet.packet(number: number, date: date, at: start)?.step, .check)
        tablet.verified(.checkOpen)
        let release = try XCTUnwrap(tablet.packet(number: number, date: date, at: start))
        XCTAssertNil(release.number)
        XCTAssertEqual(phone.receive(release, anchor: start, at: start), .accepted)
        XCTAssertNil(phone.consume(UUID(), at: start))
        XCTAssertEqual(phone.consume(offer.id, at: start)?.url?.absoluteString, "tel:" + number)
        XCTAssertNil(phone.consume(offer.id, at: start))
        XCTAssertNil(phone.number)
        XCTAssertNil(phone.id)
        XCTAssertNil(tablet.packet(number: number, date: date, at: start))
    }

    func testNoRetriesOrEarlyDeliveryWhenTheOrderOrConnectionChanges() {
        var uninvited = CompanionDialInbox()
        XCTAssertEqual(uninvited.receive(packet(.disclose), anchor: start, at: start), .unavailable)
        XCTAssertEqual(uninvited.receive(packet(.offer), anchor: start, at: start), .waiting)
        XCTAssertEqual(uninvited.receive(packet(.disclose), anchor: start, at: start), .unavailable)
        XCTAssertNil(uninvited.number)
        for event in 0...6 {
            var phone = showing()
            switch event {
            case 0: _ = phone.receive(packet(.disclose), anchor: start, at: start)
            case 1: _ = phone.receive(packet(.release), anchor: start, at: start)
            case 2:
                let other = CompanionDialRequest(id: UUID(), step: .check, milliseconds: 500)
                _ = phone.receive(other, anchor: start, at: start)
            case 3: _ = phone.receive(nil, anchor: start, at: start)
            case 4: phone.cancel(id, declined: true)
            case 5: phone.cancel(id)
            default: XCTAssertFalse(phone.current(id, at: start.advanced(by: .seconds(2))))
            }
            XCTAssertNil(phone.id)
            XCTAssertNil(phone.number)
            phone.open(id, at: start)
            XCTAssertNotEqual(phone.receive(packet(.release), anchor: start, at: start), .accepted)
            XCTAssertNil(phone.consume(id, at: start))
            XCTAssertNotEqual(phone.receive(packet(.offer), anchor: start, at: start), .waiting)
        }
    }

    func testLateFinalReadAndRevocationAfterReleaseBothPreventOpening() {
        for revoked in [false, true] {
            var phone = showing()
            phone.open(id, at: start)
            let later = start.advanced(by: .seconds(1))
            _ = phone.receive(packet(.check), anchor: start, at: later)
            XCTAssertEqual(phone.receive(packet(.release), anchor: later, at: later.advanced(by: .seconds(1))), .accepted)
            if revoked { phone.cancel(id, declined: true) }
            XCTAssertNil(phone.consume(id, at: revoked ? later.advanced(by: .seconds(1)) : later.advanced(by: .seconds(2))))
            XCTAssertEqual(phone.state, revoked ? .declined : .expired)
            XCTAssertNil(phone.number)
        }
    }

    func testOriginalFortySecondsCannotBeRenewedByPollingOrClockChanges() {
        let limit = start.advanced(by: .seconds(40))
        let tablet = CompanionDialOffer(created: date, limit: limit)
        XCTAssertEqual(tablet.remaining(date: date, at: start), 40_000)
        XCTAssertEqual(tablet.remaining(date: date, at: start.advanced(by: .milliseconds(39_500))), 500)
        XCTAssertEqual(tablet.remaining(date: date.addingTimeInterval(39), at: start), 1_000)
        XCTAssertEqual(tablet.remaining(date: date.addingTimeInterval(-1), at: start), 0)
        XCTAssertEqual(tablet.remaining(date: date, at: limit), 0)
        XCTAssertEqual(tablet.remaining(date: date.addingTimeInterval(40), at: start), 0)
        var phone = CompanionDialInbox()
        let delayed = start.advanced(by: .milliseconds(800))
        XCTAssertEqual(phone.receive(packet(.offer, ms: 1_500), anchor: start, at: delayed), .waiting)
        XCTAssertEqual(phone.receive(packet(.check), anchor: delayed, at: delayed), .waiting)
        XCTAssertEqual(phone.deadline, start.advanced(by: .milliseconds(1_500)))
        XCTAssertFalse(phone.current(id, at: start.advanced(by: .milliseconds(1_500))))
        XCTAssertEqual(phone.state, .expired)
        XCTAssertNil(phone.id)
    }

    func testPeerAcceptsOnlyCanonicalDestinationsAndTheExpectedDirection() {
        for rejected in ["", "110", "118", "119", "911", "988", "112", "+81119", "01181110", "184119", "186110",
                         "1840300000000", "1860300000000", "345", "0000000119", "+0123456789", "116117",
                         "03-0000-0000", "＋１２０２５５５０１５０", "tel:" + number, number + "#", number + ";2",
                         number + "\n", number + ",5", "1234567890123456"] {
            XCTAssertNil(PhoneDestination.forCompanion(rejected), rejected)
            var item = packet(.disclose)
            item.number = rejected
            XCTAssertFalse(item.valid)
        }
        XCTAssertTrue(packet(.disclose).valid)
        XCTAssertTrue(packet(.check, ms: 1).valid)
        XCTAssertFalse(packet(.offer, ms: 0).valid)
        XCTAssertFalse(packet(.check, ms: 40_001).valid)
        for step in [CompanionDialRequest.Step.offer, .check, .release] {
            var item = packet(step)
            item.number = number
            XCTAssertFalse(item.valid)
        }
        let poll = NearbyFrame(accepted: true, dialRequest: packet(.offer))
        XCTAssertTrue(poll.valid(fromTablet: true))
        XCTAssertFalse(poll.valid(fromTablet: false))
        XCTAssertFalse(NearbyFrame(accepted: false, dialRequest: packet(.offer)).valid(fromTablet: true))
        let response = NearbyFrame(accepted: true, dialReply: .reveal)
        XCTAssertTrue(response.valid(fromTablet: false))
        XCTAssertFalse(response.valid(fromTablet: true))
        XCTAssertFalse(NearbyFrame(accepted: false, dialReply: .supported).valid(fromTablet: false))
    }

    func testLegacyResponseAndOutOfOrderRepliesConferNoAuthority() throws {
        let old = try JSONDecoder().decode(NearbyFrame.self, from: Data(#"{"a":true,"b":false}"#.utf8))
        XCTAssertTrue(old.valid(fromTablet: true))
        XCTAssertTrue(old.valid(fromTablet: false))
        XCTAssertNil(old.dialReply)
        XCTAssertNil(old.dialRequest)
        var tablet = CompanionDialOffer(created: date, limit: start.advanced(by: .seconds(40)))
        _ = tablet.packet(number: number, date: date, at: start)
        XCTAssertEqual(tablet.reply(old.dialReply), .cancel)
        XCTAssertEqual(tablet.reply(.open), .cancel)
        XCTAssertEqual(tablet.reply(.accepted), .cancel)
        XCTAssertEqual(tablet.reply(.declined), .reject)
        XCTAssertEqual(tablet.reply(.expired), .timeout)
        let choice = PhoneChoice(destination: try XCTUnwrap(PhoneDestination(number)))
        let question = PhoneReview(operation: .call(to: number), choices: [choice], locked: false)
        XCTAssertFalse(question.permits(.companion, id: question.id))
        XCTAssertThrowsError(try PhoneOperation.parse("phone.call", ["to": number, "device": "iPhone"]))
    }

    func testLargestNoteAndAllSeparatePollFieldsFitBLEAndRoundTrip() throws {
        let pause = UUID(), scope = UUID()
        var note = NearbyNote(id: UUID(), text: "a", source: "test.sender", recovery: scope, created: date)
        let room = 351 - (try JSONEncoder().encode(note).count)
        note.text = String(repeating: "a", count: room)
        XCTAssertEqual(try JSONEncoder().encode(note).count, 350)
        XCTAssertTrue(note.valid)
        let frame = NearbyFrame(accepted: true, note: note, pauseScope: pause, callActivity: false, dialReply: .reviewing)
        let poll = NearbyFrame(accepted: true, acceptsNotes: true, receipt: UUID(), noteScope: scope, pauseScope: pause,
                               dialRequest: packet(.disclose, ms: 40_000))
        XCTAssertTrue(frame.valid(fromTablet: false))
        XCTAssertTrue(poll.valid(fromTablet: true))
        for item in [frame, poll] {
            let data = try JSONEncoder().encode(item)
            XCTAssertLessThanOrEqual(data.count + 28, NearbyWire.maximum)
            let pieces = try NearbyWire.split(data, writeLimit: 20)
            var inbox = NearbyWire.Inbox()
            XCTAssertEqual(try pieces.compactMap { try inbox.receive($0) }, [data])
        }
        #if canImport(CryptoKit)
        let a = NearbyHandshake(role: .tablet, saved: nil)
        let b = NearbyHandshake(role: .phone, saved: nil)
        var tablet = try a.accept(b.hello)
        var phone = try b.accept(a.hello)
        XCTAssertEqual(try phone.open(tablet.seal(poll)), poll)
        XCTAssertEqual(try tablet.open(phone.seal(frame)), frame)
        #endif
    }

    #if os(iOS)
    // Exercise the iPad side before the separate, live BLE proof. A missing
    // connection must not be the reason a stale screen or call check fails.
    @MainActor func testCompanionRoutesWaitForCallRecheckDespiteAnEmptyObserver() throws {
        let source = RegistrationFixture()
        let (room, phone) = source.makePhoneRoom()
        let bus = room.bus
        let visible = bus.conditions
        XCTAssertEqual(phone.companionDialOrigin(local: false), .request)
        let call = PhoneObservation(id: UUID(), outgoing: false, connected: true, held: false, ended: false)
        source.current = [call]
        let observe = try XCTUnwrap(source.changed)
        observe(call)
        phone.dismissCall(call.id)
        var away = visible
        away.foreground = false
        bus.update(away)
        source.current = []
        bus.update(visible)
        XCTAssertTrue(phone.calls.hasPendingReturns)
        XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible || phone.callInProgress)
        XCTAssertNil(phone.companionDialOrigin(local: false))

        room.overlay = .settings
        var sheet = visible
        sheet.modal = true
        bus.update(sheet)
        phone.enterSettings(in: room)
        XCTAssertTrue(phone.canConfigure)
        XCTAssertNil(phone.companionDialOrigin(local: true))
        // Removing return metadata must not shorten the system audio check.
        phone.disconnect()
        XCTAssertFalse(phone.calls.hasPendingReturns)
        XCTAssertTrue(phone.awaitingCallCheck)
        XCTAssertNil(phone.companionDialOrigin(local: true))
        phone.reconcileObservedCalls(at: ContinuousClock.now.advanced(by: .seconds(9)))
        XCTAssertFalse(phone.awaitingCallCheck)
        XCTAssertEqual(phone.companionDialOrigin(local: true), .settings(room.accessSession))
        phone.leaveSettings()
        room.overlay = nil
        bus.update(visible)
        XCTAssertEqual(phone.companionDialOrigin(local: false), .request)
        XCTAssertTrue(source.handoffs.isEmpty)
    }

    @MainActor func testCompanionDialCannotOutliveDismissalOrReuseAReopenedSettingsSheet() throws {
        for syncDismissal in [true, false] {
            let source = RegistrationFixture()
            source.record?.owner = nil
            let (room, phone) = source.makePhoneRoom()
            let bus = room.bus
            let visible = bus.conditions
            room.overlay = .settings
            var sheet = visible
            sheet.modal = true
            bus.update(sheet)
            phone.enterSettings(in: room)
            phone.localNumber(number)
            let original = try XCTUnwrap(phone.companionDialOrigin(local: true))
            XCTAssertEqual(original, .settings(room.accessSession))
            XCTAssertNotNil(phone.review)

            // A swipe has cleared the binding. Both published snapshots can
            // still show the previous unprotected settings screen.
            room.overlay = nil
            XCTAssertTrue(phone.settingsVisible && bus.conditions.modal && bus.conditions.authorized)
            XCTAssertNil(phone.companionDialOrigin(local: true))
            if syncDismissal {
                bus.update(visible)
                XCTAssertNil(phone.review)
                XCTAssertTrue(phone.settingsVisible && bus.conditions.authorized)
                XCTAssertNil(phone.companionDialOrigin(local: true))
            }
            room.overlay = .settings
            bus.update(sheet)
            XCTAssertNil(phone.companionDialOrigin(local: true))
            phone.enterSettings(in: room)
            let reopened = try XCTUnwrap(phone.companionDialOrigin(local: true))
            XCTAssertNotEqual(reopened, original)
            XCTAssertNil(phone.review)
            XCTAssertTrue(source.handoffs.isEmpty)
            phone.leaveSettings()
            room.overlay = nil
        }
    }

    @MainActor func testCompanionOriginRequiresTheLiveUnlockedSettingsDestination() throws {
        let source = RegistrationFixture()
        let (room, phone) = source.makePhoneRoom()
        let bus = room.bus
        bus.passcodeSet = true
        room.expectedOverlay = .settings
        room.overlay = .unlock
        let target = try XCTUnwrap(room.unlockTarget)
        XCTAssertTrue(room.acceptUnlock(target))
        var sheet = bus.conditions
        sheet.modal = true
        bus.update(sheet)
        phone.enterSettings(in: room)
        XCTAssertEqual(phone.companionDialOrigin(local: true), .settings(room.accessSession))
        room.unlocked = false
        XCTAssertTrue(bus.conditions.authorized)
        XCTAssertNil(phone.companionDialOrigin(local: true))
        phone.leaveSettings()
        room.overlay = nil

        // The wake page falls back to RoomSettings only without its own view.
        bus.passcodeSet = false
        room.overlay = .wakeSettings
        phone.enterSettings(in: room)
        XCTAssertEqual(phone.companionDialOrigin(local: true), .settings(room.accessSession))
        room.overlay = .updates
        XCTAssertNil(phone.companionDialOrigin(local: true))
        phone.leaveSettings()
        room.overlay = nil
    }

    @MainActor func testSavedIdentityAndOtherPermissionsCannotOfferAnOfflinePhone() throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        phone.enterSettings()
        XCTAssertNotNil(phone.archive.trust)
        XCTAssertTrue(phone.archive.preferences.receivesNotes)
        XCTAssertTrue(phone.archive.preferences.savesCalls)
        let previous = phone.archive.history
        phone.localNumber(number)
        let question = try XCTUnwrap(phone.review)
        let choice = try XCTUnwrap(question.choices.first)
        XCTAssertTrue(phone.available(choice))
        XCTAssertNil(phone.companionOption(choice))
        phone.answer(.companion, id: question.id)
        XCTAssertEqual(phone.review?.id, question.id)
        XCTAssertNil(phone.dialSource)
        XCTAssertNil(phone.radio.nextDial())
        XCTAssertFalse(phone.radio.allowDialWrite(id))
        XCTAssertFalse(phone.radio.authorizeDialRead(id))
        phone.radio.dialProgress(id, .open)
        XCTAssertNil(phone.dialJob)
        XCTAssertTrue(source.handoffs.isEmpty)
        XCTAssertEqual(previous, phone.archive.history)
        phone.answer(.declined, id: question.id)
        phone.leaveSettings()
    }
    #endif
}
