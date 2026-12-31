import XCTest
@testable import MusePad

final class CompanionPhoneSelectionTests: XCTestCase {
    private let start = ContinuousClock.now
    private let date = Date(timeIntervalSinceReferenceDate: 2_000_000)
    private let id = UUID()
    private let number = "+12025550175"
    private let other = "+12025550179"

    private func packet(_ step: CompanionDialRequest.Step, ms: Int = 30_000) -> CompanionDialRequest {
        CompanionDialRequest(id: id, step: step, milliseconds: ms)
    }

    private func tablet() -> CompanionDialOffer {
        CompanionDialOffer(created: date, limit: start.advanced(by: .seconds(40)), picksNumber: true)
    }

    private func preview() -> CompanionDialInbox {
        var phone = CompanionDialInbox()
        XCTAssertEqual(phone.receive(packet(.pick), anchor: start, at: start), .waiting)
        phone.beginPicking(id, at: start)
        phone.pick(id, number: number, at: start)
        XCTAssertEqual(phone.picking, .preview)
        return phone
    }

    func testPickerCancellationBetweenPollsClearsThePeerBeforeAnotherExplicitRequest() throws {
        var path = PhoneDialPolls()
        var phone = preview()
        phone.share(id, number: number, at: start)
        XCTAssertTrue(path.begin(packet(.pick)))
        XCTAssertTrue(path.begin(packet(.check)))
        XCTAssertEqual(path.retire(UUID(), transferring: false), .idle)
        XCTAssertEqual(path.retire(id, transferring: false), .withdraw)
        var second = tablet()
        let requested = CompanionDialRequest(id: second.id, step: .pick, milliseconds: 39_000)
        // A new offer at this point used to replace the old one in transit.
        var occupied = phone
        XCTAssertEqual(occupied.receive(requested, anchor: start, at: start), .unavailable)
        XCTAssertFalse(path.begin(requested))
        XCTAssertFalse(path.confirm(.supported))
        XCTAssertTrue(path.begin(nil))
        XCTAssertNil(path.current)
        XCTAssertNil(path.picker)
        for stale in [CompanionDialReply.waiting, .selected, .accepted, .declined, .unavailable] {
            XCTAssertFalse(path.confirm(stale))
            XCTAssertFalse(path.begin(requested))
        }
        XCTAssertTrue(path.confirm(phone.receive(nil, anchor: start, at: start)))
        XCTAssertNil(phone.number)
        XCTAssertNil(phone.takeSelection(id, at: start))
        XCTAssertEqual(second.state, .ready)
        let later = start.advanced(by: .seconds(1))
        let next = try XCTUnwrap(second.packet(number: nil, date: date, at: later))
        XCTAssertEqual(next, requested)
        XCTAssertTrue(path.begin(next))
        XCTAssertEqual(phone.receive(next, anchor: start, at: later), .waiting)
        XCTAssertEqual(path.picker, second.id)
        XCTAssertEqual(path.retire(id, transferring: true), .idle)
        phone.beginPicking(second.id, at: later)
        phone.pick(id, number: number, at: later)
        XCTAssertNil(phone.number)
        phone.pick(second.id, number: other, at: later)
        XCTAssertEqual(phone.number, other)
        XCTAssertNil(phone.takeSelection(second.id, at: later))
    }

    func testPickerRevocationStopsTheTransferBeforeDecodingOrIssuingAnotherRead() {
        for step in [CompanionDialRequest.Step.pick, .check, .approveSelection, .release] {
            var path = PhoneDialPolls()
            XCTAssertTrue(path.begin(packet(.pick)))
            XCTAssertTrue(path.begin(packet(step)))
            if step == .check {
                XCTAssertTrue(path.permitsReply { $0 == self.id })
                XCTAssertFalse(path.permitsReply { _ in false })
            }
            XCTAssertEqual(path.retire(id, transferring: true), .disconnect)
            XCTAssertFalse(path.permitsReply { _ in true })
            XCTAssertFalse(path.begin(packet(.check)))
            XCTAssertFalse(path.confirm(.supported))
            path = PhoneDialPolls()
            XCTAssertNil(path.current)
            XCTAssertNil(path.picker)
            XCTAssertFalse(path.withdrawing)
            XCTAssertEqual(path.retire(id, transferring: false), .idle)
            XCTAssertTrue(path.begin(nil))
            XCTAssertTrue(path.permitsReply { _ in XCTFail("No picker"); return false })
        }
    }

    func testOneLineNeedsShareApprovalThenBothFinalDecisions() throws {
        var pad = tablet()
        var phone = CompanionDialInbox()
        let invitation = try XCTUnwrap(pad.packet(number: nil, date: date, at: start))
        let token = invitation.id
        XCTAssertEqual(invitation.step, .pick)
        XCTAssertNil(invitation.number)
        XCTAssertEqual(pad.reply(phone.receive(invitation, anchor: start, at: start)), .wait)
        phone.show(token, at: start)
        XCTAssertEqual(phone.state, .waiting)
        phone.beginPicking(UUID(), at: start)
        phone.pick(token, number: number, at: start)
        XCTAssertNil(phone.number)
        phone.beginPicking(token, at: start)
        phone.pick(UUID(), number: other, at: start)
        XCTAssertNil(phone.number)
        phone.pick(token, number: "＋１ (２０２) ５５５－０１７５", at: start)
        phone.pick(token, number: other, at: start)
        XCTAssertEqual(phone.number, number)
        XCTAssertEqual(phone.picking, .preview)
        XCTAssertNil(phone.takeSelection(token, at: start))
        phone.share(token, number: other, at: start)
        phone.share(UUID(), number: number, at: start)
        XCTAssertNil(phone.takeSelection(token, at: start))
        phone.share(token, number: number, at: start)
        let check = try XCTUnwrap(pad.packet(number: nil, date: date, at: start))
        XCTAssertEqual(phone.receive(check, anchor: start, at: start), .waiting)
        let sent = try XCTUnwrap(phone.takeSelection(token, at: start))
        XCTAssertEqual(sent, number)
        XCTAssertNil(phone.takeSelection(token, at: start))
        XCTAssertTrue(pad.receiveSelection(sent, for: token, date: date, at: start))
        XCTAssertFalse(pad.receiveSelection(other, for: token, date: date, at: start))
        XCTAssertEqual(pad.selection?.number, number)
        XCTAssertEqual(pad.state, .confirmingSelection)
        phone.open(token, at: start)
        XCTAssertEqual(phone.state, .waiting)
        XCTAssertFalse(pad.approveSelection(other, for: token, date: date, at: start))
        XCTAssertFalse(pad.approveSelection(sent, for: UUID(), date: date, at: start))
        XCTAssertEqual(pad.packet(number: nil, date: date, at: start)?.step, .check)
        XCTAssertTrue(pad.approveSelection(sent, for: token, date: date, at: start))
        XCTAssertEqual(pad.reply(.waiting), .wait)
        let approval = try XCTUnwrap(pad.packet(number: nil, date: date, at: start))
        XCTAssertEqual(approval.step, .approveSelection)
        XCTAssertNil(approval.number)
        XCTAssertEqual(pad.reply(phone.receive(approval, anchor: start, at: start)), .wait)
        XCTAssertEqual(phone.state, .reviewing)
        XCTAssertNil(phone.consume(token, at: start))
        phone.open(token, at: start)
        XCTAssertEqual(pad.reply(phone.receive(check, anchor: start, at: start)), .checkOpen)
        pad.verified(.checkOpen)
        let release = try XCTUnwrap(pad.packet(number: nil, date: date, at: start))
        XCTAssertNil(release.number)
        XCTAssertEqual(release.step, .release)
        XCTAssertEqual(phone.receive(release, anchor: start, at: start), .accepted)
        XCTAssertEqual(phone.consume(token, at: start)?.number, number)
        XCTAssertNil(phone.consume(token, at: start))
        XCTAssertNil(phone.picking)
        XCTAssertNil(phone.number)
        XCTAssertNil(pad.packet(number: nil, date: date, at: start))
    }

    func testOneOffPickerCannotBeUsedByARegularCallOrInjectANewRoute() throws {
        var ordinary = CompanionDialOffer(created: date, limit: start.advanced(by: .seconds(40)))
        let token = ordinary.id
        _ = ordinary.packet(number: number, date: date, at: start)
        XCTAssertFalse(ordinary.receiveSelection(other, for: token, date: date, at: start))
        XCTAssertFalse(ordinary.approveSelection(other, for: token, date: date, at: start))
        XCTAssertEqual(ordinary.reply(.selected), .cancel)
        var regularPhone = CompanionDialInbox()
        _ = regularPhone.receive(packet(.offer), anchor: start, at: start)
        regularPhone.beginPicking(id, at: start)
        regularPhone.pick(id, number: number, at: start)
        regularPhone.share(id, number: number, at: start)
        XCTAssertNil(regularPhone.takeSelection(id, at: start))
        XCTAssertNil(regularPhone.picking)
        XCTAssertEqual(regularPhone.receive(packet(.approveSelection), anchor: start, at: start), .unavailable)
        var pad = tablet()
        XCTAssertNil(pad.packet(number: number, date: date, at: start))
        let fresh = pad.id
        XCTAssertFalse(pad.receiveSelection(number, for: fresh, date: date, at: start))
        _ = pad.packet(number: nil, date: date, at: start)
        XCTAssertFalse(pad.receiveSelection(number, for: token, date: date, at: start))
        XCTAssertEqual(pad.reply(.open), .cancel)
        XCTAssertEqual(pad.reply(.reveal), .cancel)
        XCTAssertThrowsError(try PhoneOperation.parse("phone.call", ["to": number, "pick": true]))
        let local = PhoneReview(operation: nil, choices: [], locked: false)
        let choice = PhoneChoice(destination: try XCTUnwrap(PhoneDestination(number)))
        XCTAssertFalse(local.permits(.dial(choice), id: local.id))
        XCTAssertFalse(local.permits(.once, id: local.id))
        XCTAssertFalse(local.permits(.ongoing, id: local.id))
        XCTAssertTrue(local.permits(.declined, id: local.id))
    }

    func testStalePickerCallbackInterruptionAndWithdrawalDiscardTheNumber() {
        for phase in 0...5 {
            var phone = CompanionDialInbox()
            _ = phone.receive(packet(.pick), anchor: start, at: start)
            phone.beginPicking(id, at: start)
            if phase > 0 { phone.pick(id, number: number, at: start) }
            if phase > 1 { phone.share(id, number: number, at: start) }
            if phase > 2 { _ = phone.takeSelection(id, at: start) }
            if phase > 3 { _ = phone.receive(packet(.approveSelection), anchor: start, at: start) }
            if phase > 4 { phone.open(id, at: start) }
            if phase.isMultiple(of: 2) { phone.cancel(id, declined: true) }
            else { _ = phone.receive(nil, anchor: start, at: start) }
            phone.pick(id, number: other, at: start)
            phone.share(id, number: number, at: start)
            XCTAssertNil(phone.takeSelection(id, at: start))
            XCTAssertNil(phone.id)
            XCTAssertNil(phone.number)
            XCTAssertNil(phone.picking)
            XCTAssertNotEqual(phone.receive(packet(.release), anchor: start, at: start), .accepted)
            XCTAssertNil(phone.consume(id, at: start))
        }
    }

    func testFirstDeadlineStillAppliesToThePickerItsPreviewAndTheTabletDecision() {
        var phone = CompanionDialInbox()
        let late = start.advanced(by: .seconds(1))
        _ = phone.receive(packet(.pick, ms: 1_000), anchor: start, at: start)
        phone.beginPicking(id, at: start)
        phone.pick(id, number: number, at: late)
        XCTAssertNil(phone.number)
        XCTAssertEqual(phone.state, .expired)
        var stalled = preview()
        stalled.share(id, number: number, at: start)
        XCTAssertNil(stalled.takeSelection(id, at: start.advanced(by: .seconds(2))))
        XCTAssertNil(stalled.number)
        var pad = tablet()
        let token = pad.id
        let lastSecond = start.advanced(by: .seconds(39))
        let end = start.advanced(by: .seconds(40))
        XCTAssertEqual(pad.packet(number: nil, date: date, at: lastSecond)?.milliseconds, 1_000)
        XCTAssertFalse(pad.receiveSelection(number, for: token, date: date, at: end))
        XCTAssertTrue(pad.receiveSelection(number, for: token, date: date, at: lastSecond))
        XCTAssertFalse(pad.approveSelection(number, for: token, date: date, at: end))
        XCTAssertFalse(pad.approveSelection(number, for: token, date: date.addingTimeInterval(40), at: lastSecond))
        XCTAssertNil(pad.packet(number: nil, date: date, at: end))
    }

    func testMalformedShortAndEmergencySelectionsFailAtBothBoundaries() {
        for prohibited in ["", "１１９", "0-0-0", "911", "+81118", "１１２", "184110", "186119",
                           "*123#", "345", "tel:" + number, number + "#", number + ";2", number + "\n",
                           "1234567890123456", String(repeating: " ", count: 41) + number] {
            var phone = CompanionDialInbox()
            _ = phone.receive(packet(.pick), anchor: start, at: start)
            phone.beginPicking(id, at: start)
            phone.pick(id, number: prohibited, at: start)
            XCTAssertNil(phone.number, prohibited)
            XCTAssertNil(phone.id, prohibited)
            var pad = tablet()
            let token = pad.id
            _ = pad.packet(number: nil, date: date, at: start)
            XCTAssertFalse(pad.receiveSelection(prohibited, for: token, date: date, at: start))
            XCTAssertFalse(NearbyFrame(accepted: true, dialReply: .selected, pickerAvailable: true,
                                       selectedNumber: prohibited).valid(fromTablet: false))
        }
        var early = preview()
        XCTAssertEqual(early.receive(packet(.approveSelection), anchor: start, at: start), .unavailable)
        XCTAssertNil(early.number)
        var wrong = preview()
        var injection = packet(.disclose)
        injection.number = other
        XCTAssertEqual(wrong.receive(injection, anchor: start, at: start), .unavailable)
        XCTAssertNil(wrong.number)
    }

    func testCompatibleSelectionHasNoContactMetadataAndFitsAMaximumNote() throws {
        let legacy = try JSONDecoder().decode(NearbyFrame.self, from: Data(#"{"a":true,"b":false,"h":0}"#.utf8))
        XCTAssertTrue(legacy.valid(fromTablet: false))
        XCTAssertEqual(legacy.dialReply, .supported)
        XCTAssertNil(legacy.pickerAvailable)
        XCTAssertNil(legacy.selectedNumber)
        XCTAssertFalse(NearbyFrame(accepted: true, dialReply: .selected, selectedNumber: number).valid(fromTablet: false))
        XCTAssertFalse(NearbyFrame(accepted: true, dialReply: .selected, pickerAvailable: true).valid(fromTablet: false))
        XCTAssertFalse(NearbyFrame(accepted: true, dialReply: .waiting, pickerAvailable: true,
                                   selectedNumber: number).valid(fromTablet: false))
        XCTAssertFalse(NearbyFrame(accepted: false, pickerAvailable: true).valid(fromTablet: false))
        XCTAssertFalse(NearbyFrame(accepted: true, dialRequest: packet(.pick), pickerAvailable: true).valid(fromTablet: true))
        for step in [CompanionDialRequest.Step.pick, .approveSelection] {
            var bad = packet(step)
            bad.number = number
            XCTAssertFalse(bad.valid)
        }
        let widest = "+123456789012345"
        let single = NearbyFrame(accepted: true, dialReply: .selected, pickerAvailable: true, selectedNumber: widest)
        XCTAssertTrue(single.valid(fromTablet: false))
        XCTAssertFalse(single.valid(fromTablet: true))
        let encoded = try JSONEncoder().encode(single)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["a", "b", "h", "k", "u"])
        XCTAssertEqual(payload["u"] as? String, widest)
        var note = NearbyNote(id: UUID(), text: "m", source: "test.sender", recovery: UUID(), created: date)
        let count = 351 - (try JSONEncoder().encode(note).count)
        note.text = String(repeating: "m", count: count)
        XCTAssertEqual(try JSONEncoder().encode(note).count, 350)
        let reply = NearbyFrame(accepted: true, note: note, pauseScope: UUID(), callActivity: false,
                                dialReply: .selected, pickerAvailable: true, selectedNumber: widest)
        XCTAssertTrue(reply.valid(fromTablet: false))
        let bytes = try JSONEncoder().encode(reply)
        XCTAssertLessThanOrEqual(bytes.count + 28, NearbyWire.maximum)
        XCTAssertEqual(try JSONDecoder().decode(NearbyFrame.self, from: bytes), reply)
        #if canImport(CryptoKit)
        let a = NearbyHandshake(role: .tablet, saved: nil)
        let b = NearbyHandshake(role: .phone, saved: nil)
        var pad = try a.accept(b.hello)
        var phone = try b.accept(a.hello)
        let poll = NearbyFrame(accepted: true, acceptsNotes: true, receipt: UUID(),
                               noteScope: note.recovery, pauseScope: reply.pauseScope, dialRequest: packet(.check))
        XCTAssertEqual(try phone.open(pad.seal(poll)), poll)
        XCTAssertEqual(try pad.open(phone.seal(reply)), reply)
        #endif
    }

    #if os(iOS)
    @MainActor func testOtherGrantsAndAnUnsolicitedNumberCannotStartAReview() {
        let fixture = RegistrationFixture()
        let (bus, service) = fixture.make()
        defer { withExtendedLifetime(bus) {} }
        let previous = service.archive
        service.beginPhoneSelection(connection: id)
        XCTAssertNil(service.review)
        service.enterSettings()
        XCTAssertNil(service.numberPickerConnection)
        let fetches = fixture.fetches
        service.beginPhoneSelection(connection: id)
        service.radio.dialSelection(id, number)
        service.approvePhoneSelection(number, for: id)
        XCTAssertNil(service.dialJob)
        XCTAssertNil(service.review)
        XCTAssertFalse(service.radio.allowPickerRead(id))
        XCTAssertNil(service.radio.nextDial())
        XCTAssertTrue(fixture.handoffs.isEmpty)
        XCTAssertEqual(fixture.fetches, fetches)
        XCTAssertEqual(service.archive, previous)
        service.leaveSettings()
    }
    #endif
}
