import CoreBluetooth
import Foundation
import XCTest
@testable import MusePadPhone

final class PhoneBeaconTests: XCTestCase {
    func testRemovingTheOnlyQueuedNoteClearsTheHintBeforeAndAfterReconnect() {
        let scope = UUID(), now = ContinuousClock.now
        let note = NearbyNote(id: UUID(), text: "one", source: "example.note")
        for language in CabinLanguage.allCases {
            var box = NoteOutbox()
            var feedback = PhoneNoteFeedback.interrupted
            box.interrupted(scope: scope, at: now)
            XCTAssertFalse(feedback.text(outbox: box, pending: nil, live: false, at: now, language: language).isEmpty)
            XCTAssertTrue(box.queue(note, date: Date(), at: now))
            feedback.enqueued()
            XCTAssertEqual(feedback.text(outbox: box, pending: nil, live: false, at: now, language: language),
                           language.select("Waiting for this iPad to reconnect and confirm permission.",
                                           "同じiPadへの再接続と受信許可の確認を待っています。",
                                           "正在等待这台 iPad 重新连接并确认接收权限。", "正在等待這部 iPad 重新連線並確認接收權限。"))
            box.remove(note.id)
            // The user can still create a different note during this outage.
            XCTAssertTrue(box.waiting(at: now))
            XCTAssertTrue(box.notes.isEmpty)
            XCTAssertEqual(feedback.text(outbox: box, pending: nil, live: false, at: now, language: language), "")
            XCTAssertEqual(feedback.text(outbox: box, pending: nil, live: true, at: now, language: language), "")
            XCTAssertNil(box.next(scope: scope, at: now))
        }
    }

    func testRemovingOtherNotesPreservesTheWaitAndThePendingReceipt() throws {
        let scope = UUID(), now = ContinuousClock.now
        let removed = NearbyNote(id: UUID(), text: "remove", source: "example.note")
        let kept = NearbyNote(id: UUID(), text: "keep", source: "example.note")
        let last = NearbyNote(id: UUID(), text: "last", source: "example.note")
        var box = NoteOutbox()
        var feedback = PhoneNoteFeedback.interrupted
        box.interrupted(scope: scope, at: now)
        for note in [removed, kept, last] {
            XCTAssertTrue(box.queue(note, date: Date(), at: now))
            feedback.enqueued()
        }
        box.remove(removed.id)
        let resume = now.advanced(by: .seconds(119))
        for language in CabinLanguage.allCases {
            XCTAssertFalse(feedback.text(outbox: box, pending: nil, live: false, at: resume, language: language).isEmpty)
        }
        let pending = try XCTUnwrap(box.next(scope: scope, at: resume))
        XCTAssertEqual(pending.id, kept.id)
        box.remove(last.id)
        XCTAssertEqual(box.notes, [pending])
        for language in CabinLanguage.allCases {
            XCTAssertEqual(feedback.text(outbox: box, pending: pending, live: true, at: resume, language: language),
                           language.select("Waiting for a receipt…", "受領を確認中…", "正在等待回执…", "正在等候回條…"))
        }
        let poll = NearbyFrame(accepted: true, acceptsNotes: true, receipt: kept.id, noteScope: scope)
        XCTAssertEqual(box.settle(poll, at: resume), .received(kept.id))
        XCTAssertTrue(box.notes.isEmpty)
        XCTAssertEqual(feedback.text(outbox: box, pending: nil, live: true, at: resume), "")
    }

    func testRemovingAnotherNotePreservesAReceiptOrAnUnconfirmedResult() throws {
        let scope = UUID(), now = ContinuousClock.now
        let first = NearbyNote(id: UUID(), text: "first", source: "example.note")
        let second = NearbyNote(id: UUID(), text: "second", source: "example.note")
        for confirmed in [true, false] {
            var box = NoteOutbox()
            box.interrupted(scope: scope, at: now)
            XCTAssertTrue(box.queue(first, date: Date(), at: now))
            XCTAssertTrue(box.queue(second, date: Date(), at: now))
            let pending = try XCTUnwrap(box.next(scope: scope, at: now))
            let poll = NearbyFrame(accepted: true, acceptsNotes: true, receipt: confirmed ? pending.id : nil, noteScope: scope)
            XCTAssertEqual(box.settle(poll, at: now), confirmed ? .received(first.id) : .noReceipt)
            let result = confirmed ? "Received" : "Unconfirmed"
            var feedback = PhoneNoteFeedback.outcome(result)
            box.remove(second.id)
            XCTAssertEqual(feedback.text(outbox: box, pending: nil, live: true, at: now), result)
            box.interrupted(scope: scope, at: now)
            XCTAssertTrue(box.queue(second, date: Date(), at: now))
            feedback.enqueued()
            for language in CabinLanguage.allCases {
                let hint = PhoneNoteFeedback.activity.text(outbox: box, pending: nil, live: false, at: now, language: language)
                let combined = feedback.text(outbox: box, pending: nil, live: false, at: now, language: language)
                XCTAssertTrue(combined.contains(hint))
                XCTAssertTrue(combined.contains(result))
            }
            box.remove(second.id)
            XCTAssertEqual(feedback.text(outbox: box, pending: nil, live: false, at: now), result)
        }
    }

    func testFirstReceiptDoesNotImplyTheSecondNoteHasArrived() throws {
        let scope = UUID(), now = ContinuousClock.now
        let first = NearbyNote(id: UUID(), text: "A", source: "example.note")
        let second = NearbyNote(id: UUID(), text: "B", source: "example.note")
        var box = NoteOutbox()
        box.interrupted(scope: scope, at: now)
        XCTAssertTrue(box.queue(first, date: Date(), at: now))
        XCTAssertTrue(box.queue(second, date: Date(), at: now))
        let resume = now.advanced(by: .seconds(60))
        XCTAssertEqual(box.next(scope: scope, at: resume)?.id, first.id)
        var poll = NearbyFrame(accepted: true, acceptsNotes: true, receipt: first.id, noteScope: scope)
        XCTAssertEqual(box.settle(poll, at: resume), .received(first.id))
        let feedback = PhoneNoteFeedback.recovered(box)
        let pending = try XCTUnwrap(box.next(scope: scope, at: resume))
        XCTAssertEqual(pending.id, second.id)
        for language in CabinLanguage.allCases {
            XCTAssertEqual(feedback.text(outbox: box, pending: pending, live: true, at: resume, language: language),
                           language.select("Current · Waiting for a receipt…\nEarlier · 1 received on the iPad.",
                                           "現在のメモ　受領を確認中…\n先のメモ　iPadが1件受領しました。",
                                           "当前备忘录　正在等待回执…\n先前的备忘录　iPad 已接收 1 条。",
                                           "目前的備忘錄　正在等候回條…\n先前的備忘錄　iPad 已接收 1 則。"))
        }
        poll.receipt = second.id
        XCTAssertEqual(box.settle(poll, at: resume), .received(second.id))
        XCTAssertTrue(box.notes.isEmpty)
        let completed = PhoneNoteFeedback.recovered(box)
        for language in CabinLanguage.allCases {
            XCTAssertEqual(completed.text(outbox: box, pending: nil, live: true, at: resume, language: language),
                           language.select("2 received on the iPad.", "iPadが2件受領しました。",
                                           "iPad 已接收 2 条。", "iPad 已接收 2 則。"))
        }
    }

    func testUnconfirmedFirstNoteIsSeparateFromPendingAndQueuedNotes() throws {
        let scope = UUID(), now = ContinuousClock.now
        let first = NearbyNote(id: UUID(), text: "A", source: "example.note")
        let second = NearbyNote(id: UUID(), text: "B", source: "example.note")
        let third = NearbyNote(id: UUID(), text: "C", source: "example.note")
        var box = NoteOutbox()
        box.interrupted(scope: scope, at: now)
        for note in [first, second, third] {
            XCTAssertTrue(box.queue(note, date: Date(), at: now))
        }
        XCTAssertEqual(box.next(scope: scope, at: now)?.id, first.id)
        let poll = NearbyFrame(accepted: true, acceptsNotes: true, noteScope: scope)
        XCTAssertEqual(box.settle(poll, at: now), .noReceipt)
        let feedback = PhoneNoteFeedback.recovered(box)
        let pending = try XCTUnwrap(box.next(scope: scope, at: now))
        XCTAssertEqual(pending.id, second.id)
        for language in CabinLanguage.allCases {
            let hint = language.select("Waiting for a receipt for the first note listed. The others are queued.",
                                       "一覧の先頭のメモは受領を確認中です。残りは保留中です。",
                                       "正在等待列表中第一条备忘录的回执，其余备忘录待发送。",
                                       "正在等候列表中第一則備忘錄的回條，其餘備忘錄待傳送。")
            let warning = language.select("0 received, 1 unconfirmed. Check the iPad before resending.",
                                          "受領済み0件、受領未確認1件。再送前にiPadで確認してください。",
                                          "已接收 0 条，未确认 1 条。重发前请先检查 iPad。",
                                          "已接收 0 則，未確認 1 則。重傳前請先檢查 iPad。")
            let status = feedback.text(outbox: box, pending: pending, live: true, at: now, language: language)
            XCTAssertTrue(status.contains(hint))
            XCTAssertTrue(status.contains(warning))
            var afterRemoval = box
            afterRemoval.remove(third.id)
            let updated = feedback.text(outbox: afterRemoval, pending: pending, live: true, at: now, language: language)
            XCTAssertFalse(updated.contains(hint))
            XCTAssertTrue(updated.contains(warning))
            XCTAssertTrue(updated.contains(language.select("Waiting for a receipt…", "受領を確認中…",
                                                           "正在等待回执…", "正在等候回條…")))
        }
        box.remove(third.id)
        let receipt = NearbyFrame(accepted: true, acceptsNotes: true, receipt: second.id, noteScope: scope)
        XCTAssertEqual(box.settle(receipt, at: now), .received(second.id))
        XCTAssertTrue(box.notes.isEmpty)
        let completed = PhoneNoteFeedback.recovered(box)
        for language in CabinLanguage.allCases {
            XCTAssertEqual(completed.text(outbox: box, pending: nil, live: true, at: now, language: language),
                           language.select("1 received, 1 unconfirmed. Check the iPad before resending.",
                                           "受領済み1件、受領未確認1件。再送前にiPadで確認してください。",
                                           "已接收 1 条，未确认 1 条。重发前请先检查 iPad。",
                                           "已接收 1 則，未確認 1 則。重傳前請先檢查 iPad。"))
        }
    }

    func testTransientHintsEndOnStopExpiryOrDifferentPermission() {
        let scope = UUID(), now = ContinuousClock.now
        let note = NearbyNote(id: UUID(), text: "one", source: "example.note")
        var box = NoteOutbox()
        var feedback = PhoneNoteFeedback.interrupted
        box.interrupted(scope: scope, at: now)
        XCTAssertEqual(feedback.text(outbox: box, pending: nil, live: true, at: now), "")
        XCTAssertTrue(box.queue(note, date: Date(), at: now))
        feedback.enqueued()
        XCTAssertEqual(feedback.text(outbox: NoteOutbox(), pending: nil, live: false, at: now), "")
        XCTAssertEqual(feedback.text(outbox: box, pending: nil, live: false, at: now.advanced(by: .seconds(121))), "")
        XCTAssertNil(box.next(scope: UUID(), at: now))
        XCTAssertTrue(box.notes.isEmpty)
        XCTAssertEqual(feedback.text(outbox: box, pending: nil, live: true, at: now), "")
    }

    func testDialConfirmationUsesOnlyTheObserverForItsCurrentStage() {
        func unexpectedSample() -> Bool? {
            XCTFail("The other observer must not be queried.")
            return nil
        }
        for step in [CompanionDialRequest.Step.pick, .offer] {
            let request = CompanionDialRequest(id: UUID(), step: step, milliseconds: 10_000)
            let now = ContinuousClock.now
            var dial = CompanionDialInbox()
            XCTAssertEqual(dial.receive(request, anchor: now, at: now), .waiting)
            XCTAssertTrue(dial.callsPermitDial(shared: nil, local: unexpectedSample()))
            XCTAssertFalse(dial.callsPermitDial(shared: true, local: unexpectedSample()))
            if step == .pick { dial.beginPicking(request.id, at: now) }
            else { dial.show(request.id, at: now) }
            XCTAssertFalse(dial.callsPermitDial(shared: unexpectedSample(), local: nil))
            XCTAssertFalse(dial.callsPermitDial(shared: unexpectedSample(), local: true))
            XCTAssertTrue(dial.callsPermitDial(shared: unexpectedSample(), local: false))
        }
    }

    func testEvenABriefCallFromTheCurrentObserverRetiresThePreview() {
        let previous = NSObject(), current = NSObject()
        let request = CompanionDialRequest(id: UUID(), step: .pick, milliseconds: 10_000)
        let now = ContinuousClock.now
        var dial = CompanionDialInbox()
        XCTAssertEqual(dial.receive(request, anchor: now, at: now), .waiting)
        dial.beginPicking(request.id, at: now)
        dial.pick(request.id, number: "+12025550174", at: now)
        XCTAssertEqual(dial.picking, .preview)
        XCTAssertFalse(dial.cancelForCallChange(from: previous, observing: current))
        XCTAssertFalse(dial.cancelForCallChange(from: current, observing: nil))
        XCTAssertNotNil(dial.number)
        XCTAssertTrue(dial.cancelForCallChange(from: current, observing: current))
        XCTAssertNil(dial.number)
        XCTAssertNil(dial.id)
        XCTAssertNil(dial.picking)
        XCTAssertFalse(dial.cancelForCallChange(from: current, observing: current))
    }

    private let peer = UUID()
    private let bytes = Data([7, 12, 19, 33])

    @MainActor private func read(_ answer: PhoneReadReply, from source: UUID? = nil, offset: Int = 0,
                                 scope: UUID? = nil, validate: (UUID) -> Bool = { _ in
                                     XCTFail("Unexpected number validation.")
                                     return false
                                 }) -> (status: CBATTError.Code?, value: Data?, launch: UUID?) {
        var responses = [(CBATTError.Code, Data?)]()
        let launch = answer.respond(to: source ?? peer, selected: peer, offset: offset, approvedScope: scope,
                                    validateDial: validate) { responses.append(($0, $1)) }
        XCTAssertEqual(responses.count, 1)
        return (responses.first?.0, responses.first?.1, launch)
    }

    @MainActor func testActivityIncludingIdleRequiresCurrentConsentAtEveryOffset() {
        let scope = UUID()
        for active in [false, true] {
            let frame = NearbyFrame(accepted: true, pauseScope: scope, callActivity: active)
            let reply = PhoneReadReply(bytes: bytes, frame: frame, dialID: nil)
            XCTAssertTrue(reply.includesActivity)
            XCTAssertEqual(read(reply, scope: scope).value, bytes)
            XCTAssertEqual(read(reply, offset: 2, scope: scope).value, Data([19, 33]))
            let withdrawn = read(reply, offset: 2)
            XCTAssertEqual(withdrawn.status, .readNotPermitted)
            XCTAssertNil(withdrawn.value)
            XCTAssertEqual(read(reply, offset: 2, scope: UUID()).status, .readNotPermitted)
        }
        let combined = NearbyFrame(accepted: true, pauseScope: scope, callActivity: false, dialReply: .accepted)
        let denied = read(PhoneReadReply(bytes: bytes, frame: combined, dialID: UUID()))
        XCTAssertEqual(denied.status, .readNotPermitted)
        XCTAssertNil(denied.value)
        XCTAssertNil(denied.launch)
        let prompt = NearbyFrame(accepted: true, pauseScope: scope)
        let offer = PhoneReadReply(bytes: bytes, frame: prompt, dialID: nil)
        XCTAssertFalse(offer.includesActivity)
        XCTAssertEqual(read(offer).value, bytes)
        XCTAssertEqual(read(offer, offset: bytes.count).value, Data())
    }

    @MainActor func testSelectedNumberIsProtectedAfterTheFirstRead() {
        let token = UUID()
        let frame = NearbyFrame(accepted: true, dialReply: .selected, pickerAvailable: true,
                                selectedNumber: "+12025550175")
        let reply = PhoneReadReply(bytes: bytes, frame: frame, dialID: token)
        let first = read(reply) { $0 == token }
        XCTAssertEqual(first.value, bytes)
        XCTAssertNil(first.launch)
        XCTAssertTrue(reply.requiresDial)
        let tail = read(reply, offset: 1) { $0 == token }
        XCTAssertEqual(tail.value, Data([12, 19, 33]))
        XCTAssertNil(tail.launch)
        let withdrawn = read(reply, offset: 1) { _ in false }
        XCTAssertEqual(withdrawn.status, .readNotPermitted)
        XCTAssertNil(withdrawn.value)
        XCTAssertNil(withdrawn.launch)
        let expired = PhoneReadReply(bytes: bytes, frame: frame, dialID: nil)
        XCTAssertEqual(read(expired).status, .readNotPermitted)
    }

    @MainActor func testOnlyAcceptedFirstReadBySelectedPeerReturnsOneLaunchRequest() {
        let token = UUID()
        for state in [CompanionDialReply.reveal, .open, .accepted] {
            let frame = NearbyFrame(accepted: true, dialReply: state)
            let reply = PhoneReadReply(bytes: bytes, frame: frame, dialID: token)
            let stranger = read(reply, from: UUID())
            XCTAssertEqual(stranger.status, .readNotPermitted)
            XCTAssertNil(stranger.value)
            XCTAssertNil(stranger.launch)
            for offset in [-1, bytes.count + 1] {
                let invalid = read(reply, offset: offset)
                XCTAssertEqual(invalid.status, .invalidOffset)
                XCTAssertNil(invalid.value)
                XCTAssertNil(invalid.launch)
            }
            let tail = read(reply, offset: 1) { $0 == token }
            XCTAssertEqual(tail.status, .success)
            XCTAssertNil(tail.launch)
            XCTAssertTrue(reply.requiresDial)
            let first = read(reply) { $0 == token }
            XCTAssertEqual(first.status, .success)
            XCTAssertEqual(first.value, bytes)
            XCTAssertEqual(first.launch, state == .accepted ? token : nil)
            XCTAssertFalse(reply.requiresDial)
            XCTAssertNil(read(reply).launch)
            let revoked = PhoneReadReply(bytes: bytes, frame: frame, dialID: token)
            let denied = read(revoked) { _ in false }
            XCTAssertEqual(denied.status, .readNotPermitted)
            XCTAssertNil(denied.value)
            XCTAssertNil(denied.launch)
        }
    }
}
