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

    private func release(date: Date, at now: ContinuousClock.Instant) throws
        -> (CompanionDialOffer, CompanionDialInbox, CompanionDialRequest) {
        var phone = CompanionDialInbox()
        var pad = CompanionDialOffer(created: date, limit: now.advanced(by: .seconds(40)))
        let first = try XCTUnwrap(pad.packet(number: number, date: date, at: now))
        XCTAssertEqual(phone.receive(first, anchor: now, at: now), .waiting)
        phone.show(first.id, at: now)
        let poll = try XCTUnwrap(pad.packet(number: number, date: date, at: now))
        XCTAssertEqual(pad.reply(phone.receive(poll, anchor: now, at: now)), .checkNumber)
        pad.verified(.checkNumber)
        let disclosure = try XCTUnwrap(pad.packet(number: number, date: date, at: now))
        XCTAssertEqual(phone.receive(disclosure, anchor: now, at: now), .reviewing)
        phone.open(first.id, at: now)
        XCTAssertEqual(pad.reply(phone.receive(poll, anchor: now, at: now)), .checkOpen)
        pad.verified(.checkOpen)
        let final = try XCTUnwrap(pad.packet(number: number, date: date, at: now))
        XCTAssertEqual(final.step, .release)
        return (pad, phone, final)
    }

    func testFinalReadDistinguishesWithdrawalExpiryReceiptAndLostReplyWithoutAnotherHandoff() throws {
        let scenarios: [(CompanionDialReply?, PhoneAnswer)] = [
            (.declined, .declined), (.expired, .timeout), (.accepted, .companion),
            (.unavailable, .unconfirmed), (nil, .unconfirmed)
        ]
        for (reply, outcome) in scenarios {
            let exchange = try release(date: date, at: start)
            var pad = exchange.0
            var phone = exchange.1
            let final = exchange.2
            let token = final.id
            let later = start.advanced(by: .seconds(3))
            if reply == .declined { phone.cancel(token, declined: true) }
            if reply == .unavailable { phone.cancel(token) }
            let instant = reply == .expired ? later : start
            let reported = phone.receive(final, anchor: start, at: instant)
            XCTAssertEqual(reported, reply ?? .accepted)
            XCTAssertNil(pad.receipt(.accepted, for: token))
            XCTAssertFalse(pad.beginFinalRead(UUID(), date: date, at: instant))
            XCTAssertFalse(pad.beginFinalRead(token, date: date, at: start.advanced(by: .seconds(40))))
            XCTAssertTrue(pad.beginFinalRead(token, date: date, at: instant))
            XCTAssertFalse(pad.beginFinalRead(token, date: date, at: instant))
            XCTAssertNil(pad.packet(number: number, date: date, at: instant))
            XCTAssertNil(pad.receipt(reply, for: UUID()))
            let receipt = try XCTUnwrap(pad.receipt(reply, for: token))
            XCTAssertEqual(PhoneAnswer(receipt: receipt), outcome)
            XCTAssertEqual(phone.consume(token, at: instant)?.number, reported == .accepted ? number : nil)
            XCTAssertNil(phone.consume(token, at: instant))
            let choice = PhoneChoice(destination: try XCTUnwrap(PhoneDestination(number)))
            var memory = PhoneDialRefusals()
            let question = PhoneReview(operation: .call(to: number), choices: [choice], locked: false)
            memory.record(outcome, for: question, at: instant)
            XCTAssertEqual(memory.decision(for: choice.destination, at: instant), outcome)
            let other = try XCTUnwrap(PhoneDestination("+12025550151"))
            XCTAssertNil(memory.decision(for: other, at: instant))
            XCTAssertNil(memory.decision(for: choice.destination, at: instant.advanced(by: .seconds(120))))
            XCTAssertFalse(question.permits(.unconfirmed, id: question.id))
        }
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
    /// Drive the real remote question and its observers. Substitute an
    /// already issued one-shot read for the two radios, with no system calls.
    @MainActor private func pendingReceipt(_ phone: MusePhone, bus: RoomBus) async throws
        -> (PhoneReview, UUID, Task<String, Never>) {
        let target = number
        bus.link.activeChat = bus.link.selection
        bus.media.phase = .listen
        let operation = Task { @MainActor () -> String in
            do {
                let reply = try await phone.perform(.call(to: target))
                reply.finish()
                return "Unexpected call result"
            } catch let failure as RoomFailure { return failure.reason }
            catch { return "Unexpected error" }
        }
        let end = ContinuousClock.now.advanced(by: .seconds(2))
        while phone.review == nil && ContinuousClock.now < end { await Task.yield() }
        guard let question = phone.review else {
            operation.cancel()
            throw RoomFailure("Missing remote question")
        }
        let source = CompanionDialSource(
            origin: .request, review: question.id, connection: UUID(), session: phone.sessionRevision,
            epoch: phone.epoch, recipient: phone.recipient, label: "Test", ticket: phone.operationID,
            policy: bus.trainingPolicyRevision, proof: bus.trainingPhoneRevision, gate: bus.chatPermissionRevision,
            owner: phone.archive.owner, selection: bus.link.selection, thread: bus.link.selectionID,
            generation: bus.link.chatGeneration, active: bus.link.activeChat, activeThread: bus.link.activeChatID,
            grant: nil, contacts: [], picksNumber: false)
        let exchange = try release(date: .now, at: .now)
        var job = CompanionDialJob(source: source, choice: try XCTUnwrap(question.choices.first), offer: exchange.0)
        phone.dialSource = source
        phone.dialJob = job
        // The media session closes the active chat synchronously before
        // returning. Its deferred observer must not destroy the receipt.
        bus.link.activeChat = nil
        bus.media.phase = .idle
        XCTAssertNotEqual(source.recipient, phone.recipient)
        XCTAssertFalse(job.beginFinalRead(exchange.2.id, recipient: phone.recipient, closing: false, date: .now, at: .now))
        XCTAssertTrue(job.beginFinalRead(exchange.2.id, recipient: phone.recipient, closing: true, date: .now, at: .now))
        phone.dialJob = job
        await Task.yield()
        XCTAssertEqual(phone.review?.id, question.id)
        return (question, exchange.2.id, operation)
    }

    @MainActor func testClosingVoiceRetainsOnlyTheIssuedReceiptAndSuppressesARepeat() async throws {
        let cases: [(CompanionDialReply?, String, PhoneAnswer)] = [
            (.declined, "declined:", .declined), (.expired, "no_answer:", .timeout),
            (.accepted, "iPhone received", .companion), (nil, "iPhone handoff unconfirmed", .unconfirmed)
        ]
        for (response, prefix, outcome) in cases {
            let fixture = RegistrationFixture()
            let (bus, phone) = fixture.make()
            defer { withExtendedLifetime(bus) {} }
            let (question, id, operation) = try await pendingReceipt(phone, bus: bus)
            defer { operation.cancel() }
            let choice = try XCTUnwrap(question.choices.first)
            phone.answer(.dial(choice), id: question.id)
            phone.answer(.declined, id: question.id)
            phone.radio.dialProgress(UUID(), .accepted)
            XCTAssertEqual(phone.review?.id, question.id)
            XCTAssertNil(phone.radio.nextDial())
            XCTAssertFalse(phone.radio.allowDialWrite(id))
            XCTAssertFalse(phone.radio.allowPickerRead(id))
            XCTAssertFalse(phone.radio.authorizeDialRead(id))
            phone.radio.dialProgress(id, response)
            phone.radio.dialProgress(id, .accepted)
            XCTAssertNil(phone.review)
            XCTAssertNil(phone.dialJob)
            let message = await operation.value
            XCTAssertTrue(message.hasPrefix(prefix))
            XCTAssertFalse(message.contains("555"))
            XCTAssertNil(phone.operationID)
            XCTAssertFalse(bus.phonePromptVisible || bus.media.inCall)
            XCTAssertTrue(fixture.handoffs.isEmpty)
            let suppression = try XCTUnwrap(phone.deniedDestinations.decision(for: choice.destination))
            XCTAssertEqual(suppression, outcome)
            do {
                let duplicate = try await phone.perform(.call(to: number))
                duplicate.finish()
                XCTFail("Repeated request must not start a new handoff")
            } catch let failure as RoomFailure {
                if outcome == .declined || outcome == .timeout {
                    XCTAssertEqual(failure.reason, message)
                } else {
                    XCTAssertTrue(failure.reason.hasPrefix("Repeated handoff blocked."))
                    XCTAssertNotEqual(failure.reason, message)
                }
                XCTAssertFalse(failure.reason.contains("555"))
            }
            XCTAssertNil(phone.review)
            XCTAssertTrue(fixture.handoffs.isEmpty)
        }
    }

    @MainActor func testChangedRecipientPolicyOrInterruptionCannotUseAPendingReceipt() async throws {
        enum Interruption: CaseIterable { case changedChat, policy, incoming, timeout, lostLink }
        for interruption in Interruption.allCases {
            let fixture = RegistrationFixture()
            let (bus, phone) = fixture.make()
            defer { withExtendedLifetime(bus) {} }
            let (question, id, operation) = try await pendingReceipt(phone, bus: bus)
            defer { operation.cancel() }
            switch interruption {
            case .changedChat:
                let selected = bus.link.selection
                bus.link.selection = "Other"
                bus.link.selection = selected
            case .policy:
                bus.passcodeSet.toggle()
                bus.passcodeSet.toggle()
            case .incoming:
                fixture.changed?(.init(id: UUID(), outgoing: false, connected: false, held: false, ended: false))
            case .timeout: phone.finish(.timeout)
            case .lostLink: phone.radio.stopped()
            }
            // A stale success arriving before a deferred invalidation must
            // be just as powerless as one that arrives after it.
            phone.radio.dialProgress(id, .accepted)
            phone.radio.dialProgress(id, .declined)
            let message = await operation.value
            XCTAssertTrue(message.hasPrefix("iPhone handoff unconfirmed"))
            XCTAssertFalse(message.contains("555"))
            let choice = try XCTUnwrap(question.choices.first)
            if interruption == .lostLink {
                // The read failed and the caller already received its result.
                // A delayed acceptance cannot replace it or lift the repeat block.
                XCTAssertNil(phone.operationID)
                XCTAssertEqual(phone.deniedDestinations.decision(for: choice.destination), .unconfirmed)
                phone.radio.dialProgress(id, .accepted)
                XCTAssertEqual(phone.deniedDestinations.decision(for: choice.destination), .unconfirmed)
                XCTAssertFalse(phone.radio.allowDialWrite(id))
            }
            XCTAssertNil(phone.review)
            XCTAssertNil(phone.dialJob)
            XCTAssertNil(phone.radio.nextDial())
            XCTAssertFalse(phone.radio.authorizeDialRead(id))
            phone.answer(.dial(choice), id: question.id)
            XCTAssertTrue(fixture.handoffs.isEmpty)
            XCTAssertFalse(bus.media.inCall)
        }
    }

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
