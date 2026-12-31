import Foundation
import XCTest
@testable import MusePad

final class PhoneConsultationTests: XCTestCase {
    private let owner = PhoneConsultation.Owner(pairing: "fixture", registration: UUID())
    private let other = LinkDestination(name: "Saved", id: UUID())

    private func context(generation: UInt64 = 1, permission: UInt64 = 2, selection: UInt64 = 3,
                         session: UInt64 = 4, destinations: [LinkDestination]? = nil) -> PhoneConsultation.Context {
        .init(generation: generation, permission: permission, selection: selection, session: session,
              destinations: destinations ?? [.main, other])
    }

    func testOnlyOneConnectedVisibleCallCanOwnTheMaskedEditor() throws {
        var first = PhoneObservation(id: UUID(), outgoing: false, connected: true, held: false, ended: false)
        var second = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
        XCTAssertNil(PhoneConsultation.writable(visible: nil, live: [first]))
        XCTAssertNil(PhoneConsultation.writable(visible: first.id, live: []))
        XCTAssertNil(PhoneConsultation.writable(visible: first.id, live: [first, second]))
        XCTAssertNil(PhoneConsultation.writable(visible: second.id, live: [second]))
        second.connected = true
        XCTAssertNil(PhoneConsultation.writable(visible: second.id, live: [first, second]))
        first.held = true
        XCTAssertNil(PhoneConsultation.writable(visible: first.id, live: [first, second]))
        XCTAssertEqual(PhoneConsultation.writable(visible: second.id, live: [first, second]), second.id)

        var notes = PhoneConsultation()
        let a = try XCTUnwrap(notes.begin(first.id, owner: owner))
        XCTAssertTrue(notes.type("First draft", for: a))
        XCTAssertNil(notes.unlock(for: owner))
        notes.closeInput(a)
        let b = try XCTUnwrap(notes.begin(second.id, owner: owner))
        XCTAssertEqual(notes.maskedInput(a), "")
        XCTAssertEqual(notes.maskedInput(b), "")
        XCTAssertFalse(notes.type("Stale keyboard", for: a))
        XCTAssertTrue(notes.type("Second draft", for: b))
        notes.ended(second.id)
        XCTAssertFalse(notes.type("Stale keyboard", for: b))
        XCTAssertNil(notes.begin(second.id, owner: owner))
        let returned = try XCTUnwrap(notes.begin(first.id, owner: owner))
        XCTAssertNotEqual(a, returned)
        XCTAssertEqual(notes.maskedInput(returned), "First draft")
        notes.ended(first.id)
        let reader = try XCTUnwrap(notes.unlock(for: owner))
        XCTAssertNil(notes.current(reader))
        XCTAssertEqual(notes.entries(reader).map(\.text), ["First draft", "Second draft"])
        XCTAssertTrue(notes.entries(reader).allSatisfy(\.ended))
        XCTAssertNil(notes.recipient)
    }

    func testMissingEndRequiresExplicitConfirmationAndReopeningResetsAllSelections() throws {
        var notes = PhoneConsultation()
        let token = try XCTUnwrap(notes.begin(UUID(), owner: owner))
        XCTAssertTrue(notes.type("Text", for: token))
        notes.lock()
        let otherRegistration = PhoneConsultation.Owner(pairing: owner.pairing, registration: UUID())
        let otherPairing = PhoneConsultation.Owner(pairing: "different", registration: owner.registration)
        for stranger in [otherRegistration, otherPairing] {
            XCTAssertNil(notes.unlock(for: stranger))
            XCTAssertNil(notes.begin(UUID(), owner: stranger))
        }
        let reader = try XCTUnwrap(notes.unlock(for: owner))
        XCTAssertNil(notes.begin(UUID(), owner: owner))
        let id = try XCTUnwrap(notes.entries(reader).first?.id)
        notes.choose(other, reader: reader)
        XCTAssertNil(notes.recipient)
        notes.select(id, reader: reader)
        XCTAssertTrue(notes.needsEndCheck(reader))
        notes.choose(other, reader: reader)
        notes.confirmEnd(UUID(), reader: reader)
        notes.prepare(reader, context: context())
        XCTAssertNil(notes.review)
        notes.confirmEnd(id, reader: reader)
        notes.prepare(reader, context: context())
        let old = try XCTUnwrap(notes.review)
        notes.lock()
        XCTAssertNil(notes.review)
        XCTAssertTrue(notes.entries(reader).isEmpty)
        XCTAssertNil(notes.current(reader))
        XCTAssertFalse(notes.submit(old, context: context()))
        let fresh = try XCTUnwrap(notes.unlock(for: owner))
        XCTAssertNotEqual(reader, fresh)
        XCTAssertNil(notes.current(fresh))
        notes.select(id, reader: fresh)
        XCTAssertTrue(notes.needsEndCheck(fresh))
        XCTAssertNil(notes.recipient)
        XCTAssertFalse(notes.edit("Other", note: id, reader: reader))
        notes.discard(id, reader: reader)
        XCTAssertEqual(notes.current(fresh)?.text, "Text")
        notes.discard(id, reader: fresh)
        XCTAssertTrue(notes.entries(fresh).isEmpty)
    }

    func testHeldCallWithoutANoteOutlivesTheEditorAndAnotherCallRevokesTheEndCheck() throws {
        var notes = PhoneConsultation()
        let first = UUID(), held = UUID(), incoming = UUID()
        let input = try XCTUnwrap(notes.begin(first, owner: owner, observed: [held]))
        XCTAssertTrue(notes.type("Local draft", for: input))
        notes.lock()
        notes.ended(first)
        let reader = try XCTUnwrap(notes.unlock(for: owner))
        let id = try XCTUnwrap(notes.entries(reader).first?.id)
        notes.select(id, reader: reader)
        XCTAssertTrue(notes.needsEndCheck(reader))
        notes.confirmEnd(id, reader: reader)
        notes.choose(other, reader: reader)
        notes.prepare(reader, context: context())
        let review = try XCTUnwrap(notes.review)

        notes.observeOpenCall(incoming)
        XCTAssertNil(notes.review)
        XCTAssertNil(notes.recipient)
        XCTAssertFalse(notes.submit(review, context: context()))
        XCTAssertTrue(notes.needsEndCheck(reader))
        notes.ended(held)
        XCTAssertTrue(notes.needsEndCheck(reader))
        notes.ended(incoming)
        XCTAssertFalse(notes.needsEndCheck(reader))
        XCTAssertFalse(notes.submit(review, context: context()))
        notes.choose(other, reader: reader)
        notes.prepare(reader, context: context())
        XCTAssertNotNil(notes.review)
    }

    func testOnlyExplicitlyChosenNoteTextRecipientAndCurrentPermissionCanBeSubmitted() throws {
        var notes = PhoneConsultation()
        let reader = try XCTUnwrap(notes.unlock(for: owner))
        notes.create(reader: reader)
        let note = try XCTUnwrap(notes.current(reader))
        notes.confirmEnd(note.id, reader: reader)
        notes.choose(other, reader: reader)
        XCTAssertTrue(notes.edit("  \n ", note: note.id, reader: reader))
        notes.prepare(reader, context: context())
        XCTAssertNil(notes.review)
        XCTAssertTrue(notes.edit("Private\nquestion", note: note.id, reader: reader))
        let lookalike = LinkDestination(name: other.name, id: UUID())
        notes.prepare(reader, context: context(destinations: [.main, lookalike]))
        XCTAssertNil(notes.review)
        notes.prepare(reader, context: context())
        let first = try XCTUnwrap(notes.review)
        XCTAssertEqual(first.text, "Private\nquestion")
        XCTAssertEqual(first.recipient, other)
        XCTAssertFalse(notes.edit("Late edit", note: note.id, reader: reader))
        for changed in [context(generation: 7), context(permission: 7), context(selection: 7),
                        context(session: 7), context(destinations: [.main, lookalike])] {
            XCTAssertFalse(notes.submit(first, context: changed))
            XCTAssertNil(notes.sending)
        }
        notes.invalidateRecipient()
        XCTAssertNil(notes.review)
        XCTAssertNil(notes.recipient)
        XCTAssertEqual(notes.current(reader)?.text, "Private\nquestion")
        notes.prepare(reader, context: context())
        XCTAssertNil(notes.review)
        notes.choose(.main, reader: reader)
        XCTAssertFalse(notes.submit(first, context: context()))
        notes.prepare(reader, context: context())
        let cancelled = try XCTUnwrap(notes.review)
        notes.cancelReview()
        XCTAssertTrue(notes.edit("New", note: note.id, reader: reader))
        notes.prepare(reader, context: context())
        let latest = try XCTUnwrap(notes.review)
        XCTAssertNotEqual(cancelled.revision, latest.revision)
        XCTAssertFalse(notes.submit(cancelled, context: context()))
        XCTAssertTrue(notes.submit(latest, context: context()))
        XCTAssertFalse(notes.submit(latest, context: context()))
        notes.discard(note.id, reader: reader)
        XCTAssertEqual(notes.current(reader)?.text, "New")
        notes.finish(first, outcome: .accepted("Old"))
        XCTAssertEqual(notes.sending, latest)
        notes.finish(latest, outcome: .accepted("New reply"))
        XCTAssertEqual(notes.current(reader)?.result, .accepted("New reply"))
        XCTAssertFalse(notes.edit("Try again", note: note.id, reader: reader))
        XCTAssertNil(notes.recipient)
    }

    func testInFlightLockRetainsOutcomeAndOnlyUnsentDraftCanBeReviewedAgain() throws {
        for result in [LinkConsultationOutcome.notSent, .unconfirmed, .accepted(nil), .accepted("Answer")] {
            var notes = PhoneConsultation()
            let token = try XCTUnwrap(notes.begin(UUID(), owner: owner))
            XCTAssertTrue(notes.type("Question", for: token))
            notes.ended(token.call)
            let reader = try XCTUnwrap(notes.unlock(for: owner))
            let id = try XCTUnwrap(notes.entries(reader).first?.id)
            notes.select(id, reader: reader)
            notes.choose(other, reader: reader)
            notes.prepare(reader, context: context())
            let review = try XCTUnwrap(notes.review)
            XCTAssertTrue(notes.submit(review, context: context()))
            notes.lock(outcome: result)
            notes.finish(review, outcome: .accepted("Late answer"))
            XCTAssertFalse(notes.open)
            let next = try XCTUnwrap(notes.unlock(for: owner))
            notes.select(id, reader: next)
            XCTAssertEqual(notes.current(next)?.result, result)
            XCTAssertEqual(notes.current(next)?.recipient, other)
            XCTAssertNil(notes.recipient)
            notes.choose(other, reader: next)
            notes.prepare(next, context: context())
            XCTAssertEqual(notes.review != nil, result == .notSent)
        }
    }

    func testEmptyNotesDisappearAndInvalidInputCannotReplaceTheLastValidEdit() throws {
        var notes = PhoneConsultation()
        let empty = try XCTUnwrap(notes.begin(UUID(), owner: owner))
        notes.closeInput(empty)
        let token = try XCTUnwrap(notes.begin(UUID(), owner: owner))
        let text = String(repeating: "あ", count: 21_845) + "x"
        XCTAssertEqual(text.utf8.count, 65_536)
        XCTAssertTrue(notes.type(text, for: token))
        XCTAssertFalse(notes.type(text + "x", for: token))
        XCTAssertFalse(notes.type("bad\u{0}", for: token))
        XCTAssertEqual(notes.maskedInput(token), text)
        notes.ended(token.call)
        let reader = try XCTUnwrap(notes.unlock(for: owner))
        XCTAssertEqual(notes.entries(reader).count, 1)
        let id = try XCTUnwrap(notes.entries(reader).first?.id)
        notes.select(id, reader: reader)
        XCTAssertFalse(notes.edit("bad\u{202E}", note: id, reader: reader))
        XCTAssertEqual(notes.current(reader)?.text, text)
    }
}

#if os(iOS)
extension PhoneConsultationTests {
    @MainActor func testCallNotesRequireMuseEvenWithATrustedIPhoneAndKeepTheOwnerCheck() throws {
        for registered in [false, true] {
            let source = RegistrationFixture()
            if !registered { source.record?.owner = nil }
            let (bus, phone) = source.make(owner: source.record?.owner)
            phone.enterSettings()
            defer { phone.leaveSettings(); withExtendedLifetime(bus) {} }
            var state = bus.conditions
            state.modal = true
            bus.update(state)
            XCTAssertNotNil(phone.archive.trust)
            XCTAssertEqual(phone.consultationOwner != nil, registered)
            XCTAssertEqual(phone.canReadConsultation, registered)
            for language in CabinLanguage.allCases {
                let text = try XCTUnwrap(phone.consultationGuide(in: language))
                let pair = language.select("Settings → Pair Muse", "「設定」→「Museと接続」", "“设置”→“配对 Muse”", "「設定」→「配對 Muse」")
                let verify = language.select("verify your identity", "本人確認", "验证身份", "驗證身分")
                let reset = language.select("won’t carry over", "引き継がれません", "不会保留", "不會保留")
                XCTAssertEqual(text.contains(pair), !registered)
                XCTAssertEqual(text.contains("iPhone") && text.contains(reset), !registered)
                XCTAssertEqual(text.contains(verify), registered)
            }
            XCTAssertFalse(phone.consultation.open || bus.link.sending || phone.radio.running)
            source.protectedData = false
            XCTAssertNil(phone.consultationGuide())
            XCTAssertFalse(phone.canReadConsultation)
        }
    }

    @MainActor func testUnpairedCallNoteGuideDelaysMuseSetupUntilAllCallsEnd() throws {
        let source = RegistrationFixture()
        source.record?.owner = nil
        let (bus, phone) = source.make(owner: nil)
        var call = PhoneObservation(id: UUID(), outgoing: true, connected: true, held: false, ended: false)
        source.current = [call]
        source.changed?(call)
        phone.dismissCall(call.id)
        phone.enterSettings()
        defer { phone.leaveSettings() }
        bus.update(RoomConditions(foreground: true, modal: true, authorized: true, phoneBusy: true))
        XCTAssertTrue(bus.phoneBusy)
        XCTAssertFalse(bus.phoneCardVisible)
        XCTAssertTrue(phone.canReduceAccess)
        XCTAssertFalse(phone.canReadConsultation || phone.canConfigure)
        for language in CabinLanguage.allCases {
            let guide = try XCTUnwrap(phone.consultationGuide(in: language))
            let end = language.select("all calls to end", "すべての通話が終わる", "所有通话结束", "所有通話結束")
            let manual = language.select("manually release", "手動で解除", "手动解除", "手動解除")
            let pair = language.select("Settings → Pair Muse", "「設定」→「Museと接続」", "“设置”→“配对 Muse”", "「設定」→「配對 Muse」")
            let reset = language.select("won’t carry over", "引き継がれません", "不会保留", "不會保留")
            var remaining = guide[...]
            for step in [end, manual, pair, reset] {
                let range = try XCTUnwrap(remaining.range(of: step))
                remaining = remaining[range.upperBound...]
            }
        }
        call.ended = true
        source.current = []
        source.changed?(call)
        bus.update(RoomConditions(foreground: true, modal: true, authorized: true))
        XCTAssertFalse(bus.phoneBusy)
        XCTAssertTrue(phone.canConfigure)
        XCTAssertFalse(phone.canReadConsultation || phone.radio.running || bus.link.sending)
        XCTAssertNotNil(phone.archive.trust)
        XCTAssertNil(phone.consultationOwner)
        XCTAssertEqual(source.erases, 0)
        let after = try XCTUnwrap(phone.consultationGuide(in: .current))
        XCTAssertFalse(after.contains(CabinLanguage.current.select("manually release", "手動で解除", "手动解除", "手動解除")))
    }

    @MainActor func testHiddenCallAndLockCannotExposeNotesOrLeaveTextInTheHistory() throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        var call = PhoneObservation(id: UUID(), outgoing: true, connected: true, held: false, ended: false)
        source.current = [call]
        source.changed?(call)
        XCTAssertEqual(phone.writableCall, call.id)
        let identity = try XCTUnwrap(phone.consultationOwner)
        let editor = try XCTUnwrap(phone.consultation.begin(call.id, owner: identity))
        XCTAssertTrue(phone.consultation.type("Local private note", for: editor))
        source.current = []
        phone.reconcileObservedCalls(at: .now)
        XCTAssertNil(phone.consultation.input)
        XCTAssertFalse(phone.consultation.type("Delayed edit", for: editor))
        XCTAssertFalse(phone.canReadConsultation)
        source.current = [call]
        source.changed?(call)
        phone.dismissCall(call.id)
        phone.enterSettings()
        defer { phone.leaveSettings() }
        bus.update(RoomConditions(foreground: true, modal: true, authorized: true, linked: true,
                                  ready: true, owner: "owner"))
        XCTAssertTrue(bus.phoneBusy)
        XCTAssertNil(phone.writableCall)
        XCTAssertFalse(phone.canReadConsultation)
        XCTAssertNil(phone.consultationContext)
        call.ended = true
        source.current = []
        source.changed?(call)
        XCTAssertFalse(bus.phoneBusy)
        XCTAssertTrue(phone.canReadConsultation)
        let reader = try XCTUnwrap(phone.consultation.unlock(for: identity))
        XCTAssertEqual(phone.consultation.entries(reader).map(\.text), ["Local private note"])
        XCTAssertNil(try JSONEncoder().encode(phone.archive).range(of: Data("Local private note".utf8)))
        XCTAssertTrue(bus.lines.isEmpty)
        XCTAssertEqual(source.speechRequests, 0)
        bus.link.vaultAccess = .locked
        XCTAssertNil(phone.consultationOwner)
        XCTAssertNil(phone.consultation.owner)
        XCTAssertTrue(phone.consultation.entries(reader).isEmpty)
    }

    @MainActor func testMissingSecondCallAfterSwitchNeedsOwnerCheckEvenWhenTheFirstNoteHasEnded() throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        bus.sendConsultation = { _ in XCTFail("No message was authorized") }
        var a = PhoneObservation(id: UUID(), outgoing: false, connected: true, held: false, ended: false)
        var b = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
        source.current = [a]
        source.changed?(a)
        let input = try XCTUnwrap(phone.beginCallNote(a.id))
        XCTAssertTrue(phone.consultation.type("First note", for: input))
        source.current = [a, b]
        source.changed?(b)
        XCTAssertNil(phone.consultation.input)
        a.held = true
        b.connected = true
        source.current = [a, b]
        source.changed?(a)
        source.changed?(b)
        XCTAssertEqual(phone.writableCall, b.id)
        a.ended = true
        source.current = [b]
        source.changed?(a)

        // No terminal callback for B. Its card drops after the normal
        // transfer grace period, but that cannot prove that B has ended.
        source.current = []
        let now = ContinuousClock.now
        phone.reconcileObservedCalls(at: now)
        phone.reconcileObservedCalls(at: now.advanced(by: .seconds(9)))
        XCTAssertFalse(bus.phoneBusy)
        phone.enterSettings()
        defer { phone.leaveSettings() }
        bus.update(RoomConditions(foreground: true, modal: true, authorized: true, linked: true,
                                  ready: true, owner: "owner"))
        let identity = try XCTUnwrap(phone.consultationOwner)
        let reader = try XCTUnwrap(phone.consultation.unlock(for: identity))
        let note = try XCTUnwrap(phone.consultation.entries(reader).first)
        XCTAssertTrue(note.ended)
        phone.consultation.select(note.id, reader: reader)
        let context = try XCTUnwrap(phone.consultationContext)
        XCTAssertTrue(phone.consultation.needsEndCheck(reader))
        phone.consultation.choose(.main, reader: reader)
        phone.consultation.prepare(reader, context: context)
        XCTAssertNil(phone.consultation.review)
        phone.consultation.confirmEnd(note.id, reader: reader)
        phone.consultation.prepare(reader, context: context)
        XCTAssertNotNil(phone.consultation.review)

        phone.closeConsultation()
        let fresh = try XCTUnwrap(phone.consultation.unlock(for: identity))
        phone.consultation.select(note.id, reader: fresh)
        XCTAssertTrue(phone.consultation.needsEndCheck(fresh))
        b.ended = true
        source.changed?(b)
        XCTAssertFalse(phone.consultation.needsEndCheck(fresh))
        phone.consultation.choose(.main, reader: fresh)
        phone.consultation.prepare(fresh, context: try XCTUnwrap(phone.consultationContext))
        XCTAssertNotNil(phone.consultation.review)
        XCTAssertTrue(bus.lines.isEmpty)
    }

    @MainActor func testOfflineQuestionNeedsFreshReviewAndDoesNotTouchTheChatDraft() async throws {
        let source = RegistrationFixture()
        let room = RoomController(installFeatures: { _, _ in })
        room.foreground = true
        let bus = room.bus
        bus.link.owner = "owner"
        bus.link.status = .ready
        bus.link.vaultAccess = .ready
        let phone = source.installPhone(in: bus)
        var captured = [LinkConsultation]()
        bus.sendConsultation = { request in captured.append(request) }
        bus.sendText = { _ in XCTFail("Call notes reached the ordinary composer") }
        bus.update(RoomConditions(foreground: true, modal: true, authorized: true, linked: true,
                                  ready: true, owner: "owner"))
        let destination = try XCTUnwrap(room.draftDestination)
        let saved = DraftMessage(text: "Ordinary draft")
        room.drafts.owner = "owner"
        room.drafts.messages[destination] = saved
        let transcript = [RoomLine(id: "earlier", speaker: .owner, text: "Ordinary text")]
        bus.lines = transcript
        phone.enterSettings()
        defer { phone.leaveSettings() }
        bus.link.status = .offline
        XCTAssertTrue(phone.canReadConsultation)
        XCTAssertNil(phone.consultationContext)
        let identity = try XCTUnwrap(phone.consultationOwner)
        let reader = try XCTUnwrap(phone.consultation.unlock(for: identity))
        phone.consultation.create(reader: reader)
        let note = try XCTUnwrap(phone.consultation.current(reader))
        XCTAssertTrue(phone.consultation.edit("Question", note: note.id, reader: reader))
        phone.consultation.confirmEnd(note.id, reader: reader)
        bus.link.status = .ready
        bus.link.chatNames = ["Main", other.name]
        bus.link.chatDestinations = [.main, other]
        phone.consultation.choose(other, reader: reader)
        let old = try XCTUnwrap(phone.consultationContext)
        phone.consultation.prepare(reader, context: old)
        let original = try XCTUnwrap(phone.consultation.review)
        bus.presenceAllowed = false
        XCTAssertNil(phone.consultationContext)
        bus.presenceAllowed = true
        let fresh = try XCTUnwrap(phone.consultationContext)
        XCTAssertNotEqual(fresh, old)
        phone.sendConsultation(original, visible: { true })
        XCTAssertNil(phone.consultationWorker)
        phone.consultation.cancelReview()
        phone.consultation.prepare(reader, context: fresh)
        let approved = try XCTUnwrap(phone.consultation.review)
        phone.sendConsultation(approved, visible: { false })
        XCTAssertNil(phone.consultationWorker)
        phone.sendConsultation(approved, visible: { true })
        phone.sendConsultation(approved, visible: { true })
        let worker = try XCTUnwrap(phone.consultationWorker)
        await worker.value
        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(captured.first?.destination, other)
        XCTAssertEqual(captured.first?.owner, "owner")
        XCTAssertEqual(phone.consultation.current(reader)?.result, .notSent)
        XCTAssertEqual(bus.link.verifiedChatSelection, .main)
        XCTAssertEqual(bus.lines, transcript)
        XCTAssertEqual(room.drafts.messages[destination], saved)
        XCTAssertEqual(source.speechRequests, 0)
        phone.eraseHistory(.calls)
        XCTAssertNil(phone.consultation.owner)
        XCTAssertTrue(phone.consultation.entries(reader).isEmpty)
    }

    @MainActor func testNewCallBetweenSendTapAndTaskExecutionCancelsTheRequestSynchronously() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        bus.sendConsultation = { _ in XCTFail("A call overtook the confirmation") }
        bus.update(RoomConditions(foreground: true, modal: true, authorized: true, linked: true,
                                  ready: true, owner: "owner"))
        phone.enterSettings()
        defer { phone.leaveSettings() }
        let owner = try XCTUnwrap(phone.consultationOwner)
        let reader = try XCTUnwrap(phone.consultation.unlock(for: owner))
        phone.consultation.create(reader: reader)
        let note = try XCTUnwrap(phone.consultation.current(reader))
        phone.consultation.confirmEnd(note.id, reader: reader)
        XCTAssertTrue(phone.consultation.edit("Private", note: note.id, reader: reader))
        phone.consultation.choose(.main, reader: reader)
        phone.consultation.prepare(reader, context: try XCTUnwrap(phone.consultationContext))
        phone.sendConsultation(try XCTUnwrap(phone.consultation.review), visible: { true })
        let worker = try XCTUnwrap(phone.consultationWorker)
        let request = try XCTUnwrap(phone.consultationRequest)
        let call = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
        source.current = [call]
        source.changed?(call)
        XCTAssertFalse(request.permitted)
        XCTAssertFalse(phone.consultation.open)
        XCTAssertTrue(phone.consultation.entries(reader).isEmpty)
        XCTAssertNil(phone.consultationWorker)
        await worker.value
        XCTAssertEqual(request.outcome, .notSent)
        XCTAssertTrue(bus.lines.isEmpty)
    }
}
#endif
