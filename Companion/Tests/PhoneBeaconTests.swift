import CoreBluetooth
import Foundation
import SwiftUI
import XCTest
@testable import MusePadPhone

final class PhoneBeaconTests: XCTestCase {
    func testPermissionDoesNotRestartTheVisibleOrMonotonicPairingDeadline() {
        let now = ContinuousClock.now
        let date = Date(timeIntervalSinceReferenceDate: 1_000)
        let original = PhoneBeaconPrompt.Window(at: now, date: date)
        XCTAssertEqual(original.deadline, date.addingTimeInterval(120))
        XCTAssertEqual(original.limit, now.advanced(by: .seconds(120)))
        func interrupted() -> PhoneBeaconPrompt {
            var prompt = PhoneBeaconPrompt()
            prompt.begin(.notDetermined, window: original)
            return prompt.holding(during: .inactive, unlocked: true)
        }
        var live = interrupted()
        let answer = live.consume(.allowedAlways, at: now.advanced(by: .seconds(119)), date: date.addingTimeInterval(119))
        XCTAssertEqual(answer, .resume(original))
        XCTAssertNil(live.consume(.allowedAlways, at: now, date: date))
        XCTAssertTrue(original.expired(at: now.advanced(by: .seconds(120)), date: date))
        for (elapsed, displayed) in [(120, 119), (119, 120), (121, 121), (125, -600)] {
            var late = interrupted()
            XCTAssertEqual(late.consume(.allowedAlways, at: now.advanced(by: .seconds(elapsed)),
                                        date: date.addingTimeInterval(Double(displayed))), .expired)
            XCTAssertNil(late.consume(.allowedAlways, at: now, date: date))
        }
    }

    func testOnlyAnUninterruptedFirstQuestionCanResumeTheBeaconOnce() {
        let window = PhoneBeaconPrompt.Window()
        var first = PhoneBeaconPrompt()
        first.begin(.notDetermined, window: window)
        let refusals: [(CBManagerAuthorization, NearbyBluetoothIssue)] = [
            (.denied, .denied), (.restricted, .restricted), (.notDetermined, .undecided)
        ]
        for (authorization, issue) in refusals {
            var pending = first.holding(during: .inactive, unlocked: true)
            XCTAssertEqual(pending.consume(authorization), .blocked(issue))
            XCTAssertNil(pending.consume(.allowedAlways))
        }
        var background = first.holding(during: .background, unlocked: true)
        var locked = first.holding(during: .inactive, unlocked: false)
        var stopped = first.holding(during: .inactive, unlocked: true)
        stopped.cancel()
        XCTAssertNil(locked.consume(.allowedAlways))
        XCTAssertNil(background.consume(.allowedAlways))
        XCTAssertNil(stopped.consume(.allowedAlways))
        for value in [CBManagerAuthorization.allowedAlways, .denied, .restricted] {
            first.begin(value, window: window)
            XCTAssertNil(first.consume(.allowedAlways))
        }
    }

    @MainActor func testBluetoothFailureOnlyOffersSettingsForUserDenialAndStopClearsIt() {
        // No scene activation, storage read, permission request or manager.
        let beacon = PhoneBeacon()
        XCTAssertFalse(beacon.needsSettings)
        for issue in [NearbyBluetoothIssue.denied, .restricted, .off, .undecided, .unavailable, .denied] {
            beacon.reportBluetoothIssue(issue)
            XCTAssertEqual(beacon.needsSettings, issue == .denied)
            XCTAssertEqual(beacon.status, issue.explanation(on: .iPhone))
            XCTAssertFalse(beacon.running)
            XCTAssertFalse(beacon.live)
            XCTAssertNil(beacon.deadline)
            XCTAssertTrue(beacon.sessionName.isEmpty)
        }
        beacon.stop()
        XCTAssertFalse(beacon.needsSettings)
        XCTAssertNotEqual(beacon.status, NearbyBluetoothIssue.denied.explanation(on: .iPhone))
    }

    func testManualBluetoothStartAndReturnFromPermissionInEveryLanguage() {
        XCTAssertNil(NearbyBluetoothIssue.beforeUse(.notDetermined, mayRequest: true))
        XCTAssertEqual(NearbyBluetoothIssue.beforeUse(.notDetermined, mayRequest: false), .undecided)
        XCTAssertEqual(NearbyBluetoothIssue.refusal(.allowedAlways), .unavailable)
        for manual in [true, false] {
            XCTAssertNil(NearbyBluetoothIssue.beforeUse(.allowedAlways, mayRequest: manual))
            XCTAssertEqual(NearbyBluetoothIssue.beforeUse(.denied, mayRequest: manual), .denied)
            XCTAssertEqual(NearbyBluetoothIssue.beforeUse(.restricted, mayRequest: manual), .restricted)
        }
        let issues: [NearbyBluetoothIssue] = [.denied, .restricted, .undecided, .off, .unavailable]
        for language in CabinLanguage.allCases {
            let messages = issues.map { $0.explanation(on: .iPhone, in: language) }
            XCTAssertEqual(Set(messages).count, issues.count)
            for (issue, text) in zip(issues, messages) {
                XCTAssertTrue(text.contains(language.select("Bluetooth", "Bluetooth", "蓝牙", "藍牙")))
                XCTAssertEqual(text.contains(language.select("Settings", "設定", "设置", "設定")), issue == .denied)
                XCTAssertEqual(text.contains(language.select("restricted", "制限", "限制", "限制")), issue == .restricted)
                XCTAssertFalse(text.contains("iPad"))
                if issue == .denied || issue == .restricted { XCTAssertTrue(text.contains("iPhone")) }
            }
        }
    }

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

    private struct ObservedCall: PhoneCallStatus {
        var hasEnded = false
        var extra: (outgoing: Bool, connected: Bool, held: Bool)?

        private var flags: (outgoing: Bool, connected: Bool, held: Bool) {
            guard let extra else {
                XCTFail("An ended call or activity-only permission cannot expose call states.")
                return (false, false, false)
            }
            return extra
        }
        var isOutgoing: Bool { flags.outgoing }
        var hasConnected: Bool { flags.connected }
        var isOnHold: Bool { flags.held }
    }

    @MainActor func testDialAndPickerUseOnlyTheActivityStillAuthorizedByTheSamePoll() {
        let start = ContinuousClock.now
        let audio = UUID()
        let scopes: [UUID?] = [nil, UUID(), audio]
        for step in [CompanionDialRequest.Step.offer, .pick] {
            for scope in scopes {
                var consent = CompanionCallConsent()
                consent.update(audio, at: start)
                consent.allow(audio, at: start)
                let offer = CompanionDialRequest(id: UUID(), step: step, milliseconds: 10_000)
                let frame = NearbyFrame(accepted: true, pauseScope: scope, dialRequest: offer)
                let now = start.advanced(by: .seconds(1))
                let first = consent.poll(activity: frame.pauseScope, counts: nil, previousReply: start, at: now)
                var reads = 0
                func currentCalls() -> [ObservedCall] {
                    reads += 1
                    return [ObservedCall()]
                }
                func unexpected() -> Bool? {
                    XCTFail("The offer may not query a withdrawn or unrelated observer.")
                    return nil
                }
                let sample = consent.observe(frame, verified: true, firstGrant: first, calls: currentCalls())
                var dial = CompanionDialInbox()
                XCTAssertEqual(dial.receive(frame.dialRequest, anchor: start, at: now), .waiting)
                XCTAssertEqual(dial.callsPermitDial(shared: sample.activity, local: unexpected()), scope != audio)
                XCTAssertEqual(reads, scope == audio ? 1 : 0)
                XCTAssertEqual(consent.approved, scope == audio)
                if scope == audio { consent.stop(audio) }
                XCTAssertTrue(dial.callsPermitDial(shared: consent.activity(unexpected), local: unexpected()))
            }
        }
    }

    @MainActor func testShortRestDeadlineStopsConfirmationInTransitWithoutInspectingActivity() {
        let start = ContinuousClock.now
        let request = UUID()
        let frame = NearbyFrame(accepted: true, pauseScope: request)
        func unexpected() -> [ObservedCall]? {
            XCTFail("An expired confirmation cannot start activity observation.")
            return nil
        }
        for delay in [0, 100] {
            var consent = CompanionCallConsent()
            consent.update(request, at: start)
            consent.confirm(request, at: start.advanced(by: .seconds(297)))
            // A fresh relay after the tap, still inside the normal response
            // window, reaches the phone at or beyond the iPad's deadline.
            let sent = start.advanced(by: .milliseconds(297_800))
            let arrived = start.advanced(by: .milliseconds(300_000 + delay))
            XCTAssertNil(consent.poll(activity: request, counts: nil, questionMilliseconds: 2_200,
                                      previousReply: sent, at: arrived))
            XCTAssertNil(consent.question)
            XCTAssertFalse(consent.checking)
            XCTAssertFalse(consent.approved)
            XCTAssertFalse(consent.withdrawn)
            XCTAssertNil(consent.respondingScope)
            consent.poll(activity: request, counts: nil, previousReply: arrived, at: arrived.advanced(by: .seconds(2)))
            XCTAssertNil(consent.question)
            XCTAssertNil(consent.observe(frame, verified: true, calls: unexpected()).activity)
        }
    }

    func testRepeatedPollsCanTightenButNeverRenewAPendingQuestionOrReplaceARefusal() {
        let start = ContinuousClock.now
        let request = UUID()
        var consent = CompanionCallConsent()
        consent.poll(activity: request, counts: nil, questionMilliseconds: 300_000,
                     previousReply: start, at: start.advanced(by: .seconds(1)))
        let second = start.advanced(by: .seconds(2))
        consent.poll(activity: request, counts: nil, questionMilliseconds: 900_000,
                     previousReply: second, at: second.advanced(by: .seconds(1)))
        XCTAssertEqual(consent.question?.deadline, start.advanced(by: .seconds(300)))
        let fourth = start.advanced(by: .seconds(4))
        consent.poll(activity: request, counts: nil, questionMilliseconds: 295_000,
                     previousReply: fourth, at: fourth.advanced(by: .seconds(1)))
        XCTAssertEqual(consent.question?.deadline, start.advanced(by: .seconds(299)))
        consent.confirm(request, at: start.advanced(by: .seconds(297)))
        XCTAssertTrue(consent.checking)
        consent.stop(request)
        consent.poll(activity: request, counts: nil, questionMilliseconds: 1_000,
                     previousReply: start.advanced(by: .seconds(298)), at: start.advanced(by: .seconds(299)))
        XCTAssertTrue(consent.withdrawn)
        XCTAssertFalse(consent.approved)
        XCTAssertNil(consent.question)
        let fresh = UUID()
        consent.poll(activity: fresh, counts: nil, questionMilliseconds: 300_000,
                     previousReply: start.advanced(by: .seconds(300)), at: start.advanced(by: .seconds(301)))
        XCTAssertEqual(consent.question?.id, fresh)
        XCTAssertFalse(consent.withdrawn)
        XCTAssertFalse(consent.checking)
    }

    @MainActor func testObserverSetupMustFinishInTimeButAnEstablishedGrantDoesNotExpire() throws {
        let start = ContinuousClock.now
        let expiry = start.advanced(by: .seconds(300))
        let request = UUID()
        var consent = CompanionCallConsent()
        consent.update(request, at: start)
        consent.confirm(request, at: start.advanced(by: .seconds(297)))
        let before = expiry.advanced(by: .milliseconds(-1))
        let grant = try XCTUnwrap(consent.poll(activity: request, counts: nil, questionMilliseconds: 2_200,
                                               previousReply: start.advanced(by: .milliseconds(297_800)), at: before))
        XCTAssertEqual(grant.deadline, expiry)
        let frame = NearbyFrame(accepted: true, pauseScope: request)
        var interrupted = consent
        func unexpected() -> [ObservedCall]? {
            XCTFail("Observer setup finished too late to read even an idle list.")
            return nil
        }
        XCTAssertNil(interrupted.observe(frame, verified: true, firstGrant: grant,
                                         clock: { expiry }, calls: unexpected()).activity)
        XCTAssertFalse(interrupted.approved)
        XCTAssertFalse(interrupted.withdrawn)
        XCTAssertNil(interrupted.respondingScope)
        XCTAssertEqual(consent.observe(frame, verified: true, firstGrant: grant,
                                       clock: { before }, calls: [ObservedCall()]).activity, true)
        consent.expire(at: start.advanced(by: .seconds(901)))
        XCTAssertTrue(consent.approved)
        XCTAssertEqual(consent.observe(frame, verified: true, calls: [ObservedCall(hasEnded: true)]).activity, false)
    }

    @MainActor func testCountDeadlineDuringSnapshotKeepsActivityWithoutReadingExtraProperties() throws {
        let start = ContinuousClock.now
        let expiry = start.advanced(by: .seconds(300))
        let audio = UUID(), counts = UUID()
        var consent = CompanionCallConsent()
        consent.update(audio, at: start)
        consent.allow(audio, at: start)
        consent.updateCounts(counts, at: start)
        consent.confirm(counts, at: start.advanced(by: .seconds(297)))
        var refused = consent
        refused.stopCounts(counts)
        let frame = NearbyFrame(accepted: true, pauseScope: audio, countScope: counts)
        var time = start.advanced(by: .milliseconds(299_900))
        let sent = start.advanced(by: .milliseconds(297_800))
        let grant = try XCTUnwrap(consent.poll(activity: audio, counts: counts, questionMilliseconds: 2_200,
                                               previousReply: sent, at: time))
        func snapshot() -> [ObservedCall] {
            time = expiry
            return [ObservedCall()]
        }
        let sample = consent.observe(frame, verified: true, firstGrant: grant, clock: { time }, calls: snapshot())
        XCTAssertEqual(sample.activity, true)
        XCTAssertNil(sample.counts)
        XCTAssertTrue(consent.approved)
        XCTAssertFalse(consent.countsApproved)
        XCTAssertFalse(consent.countsWithdrawn)
        consent.poll(activity: audio, counts: counts, previousReply: expiry, at: expiry.advanced(by: .seconds(1)))
        XCTAssertNil(consent.question)
        refused.poll(activity: audio, counts: counts, questionMilliseconds: 2_200, previousReply: sent, at: expiry)
        XCTAssertTrue(refused.approved)
        XCTAssertTrue(refused.countsWithdrawn)
        XCTAssertEqual(refused.observe(frame, verified: true, calls: [ObservedCall()]).counts, .declined)
    }

    @MainActor func testCallSharingWaitsForANewPollAfterTheTapAndDoesNotInspectCallsEarly() {
        let start = ContinuousClock.now
        let request = UUID()
        var consent = CompanionCallConsent()
        let frame = NearbyFrame(accepted: true, pauseScope: request)
        func unexpected() -> [ObservedCall]? {
            XCTFail("A pending confirmation must not read call activity.")
            return nil
        }
        consent.update(request, at: start)
        let tap = start.advanced(by: .seconds(1))
        consent.confirm(request, at: tap)
        XCTAssertTrue(consent.checking)
        XCTAssertFalse(consent.approved)
        XCTAssertNil(consent.observe(frame, verified: true, calls: unexpected()).activity)

        let afterTap = start.advanced(by: .seconds(2))
        consent.poll(activity: request, counts: nil, previousReply: start, at: afterTap)
        XCTAssertFalse(consent.approved)
        XCTAssertNil(consent.observe(frame, verified: true, calls: unexpected()).activity)
        consent.poll(activity: request, counts: nil, previousReply: afterTap, at: start.advanced(by: .seconds(4)))
        XCTAssertTrue(consent.approved)
        XCTAssertNil(consent.question)
        XCTAssertFalse(consent.checking)
        XCTAssertEqual(consent.observe(frame, verified: true, calls: [ObservedCall()]).activity, true)
        consent.expire(at: start.advanced(by: .seconds(901)))
        XCTAssertTrue(consent.approved)
    }

    func testMissingRelayRevocationAndAReplacedActivityQuestionCannotGrantPermission() {
        let start = ContinuousClock.now
        let old = UUID(), fresh = UUID()
        var pending = CompanionCallConsent()
        pending.update(old, at: start)
        pending.confirm(old, at: start.advanced(by: .seconds(1)))
        let sent = start.advanced(by: .seconds(2))
        var lost = pending
        lost.poll(activity: old, counts: nil, previousReply: sent, at: sent.advanced(by: NearbyWire.responseLimit))
        XCTAssertNil(lost.respondingScope)
        XCTAssertFalse(lost.approved)
        XCTAssertFalse(lost.checking)
        var closed = pending
        closed.poll(activity: nil, counts: nil, previousReply: sent, at: sent.advanced(by: .seconds(1)))
        closed.confirm(old, at: sent.advanced(by: .seconds(2)))
        XCTAssertNil(closed.question)
        XCTAssertFalse(closed.approved)
        var replaced = pending
        replaced.poll(activity: fresh, counts: nil, previousReply: sent, at: sent.advanced(by: .seconds(1)))
        replaced.confirm(old, at: sent.advanced(by: .seconds(2)))
        XCTAssertEqual(replaced.question?.id, fresh)
        XCTAssertFalse(replaced.checking)
        XCTAssertFalse(replaced.approved)
        pending.stop(old)
        pending.poll(activity: old, counts: nil, previousReply: sent, at: sent.advanced(by: .seconds(1)))
        XCTAssertTrue(pending.withdrawn)
        XCTAssertNil(pending.respondingScope)
        XCTAssertFalse(pending.approved)
    }

    func testUnansweredAndUnconfirmedQuestionsExpireWithoutInventingARefusal() {
        let start = ContinuousClock.now
        let audio = UUID(), counts = UUID()
        for request in [audio, counts] {
            var consent = CompanionCallConsent()
            consent.update(audio, at: start)
            if request == counts {
                consent.allow(audio, at: start)
                consent.updateCounts(counts, at: start)
            }
            let extra: UUID? = request == counts ? counts : nil
            let last = start.advanced(by: .seconds(899))
            let expiry = start.advanced(by: .seconds(900))
            consent.poll(activity: audio, counts: extra, previousReply: last.advanced(by: .seconds(-1)), at: last)
            XCTAssertEqual(consent.question?.deadline, expiry)
            var waiting = consent
            waiting.confirm(request, at: expiry)
            XCTAssertNil(waiting.question)
            XCTAssertFalse(waiting.checking)
            consent.confirm(request, at: last)
            XCTAssertTrue(consent.checking)
            consent.poll(activity: audio, counts: extra, previousReply: last.advanced(by: .milliseconds(500)), at: expiry)
            consent.poll(activity: audio, counts: extra, previousReply: expiry, at: expiry.advanced(by: .seconds(1)))
            XCTAssertNil(consent.question)
            XCTAssertFalse(consent.checking)
            XCTAssertFalse(consent.withdrawn)
            XCTAssertFalse(consent.countsWithdrawn)
            XCTAssertEqual(consent.approved, request == counts)
            XCTAssertFalse(consent.countsApproved)
            XCTAssertNil(consent.counts { XCTFail("Expired count request sampled"); return nil })
        }
    }

    func testCountRelayNeedsItsOwnFreshAnswerAndLosingItKeepsActivity() {
        let start = ContinuousClock.now
        let audio = UUID(), old = UUID(), next = UUID()
        var consent = CompanionCallConsent()
        consent.update(audio, at: start)
        consent.allow(audio, at: start)
        consent.updateCounts(old, at: start)
        consent.confirm(old, at: start.advanced(by: .seconds(1)))
        let first = start.advanced(by: .seconds(2))
        consent.poll(activity: audio, counts: old, previousReply: start, at: first)
        XCTAssertEqual(consent.counts { XCTFail("Stale poll sampled counts"); return nil }, .waiting)
        var withdrawn = consent
        withdrawn.poll(activity: audio, counts: nil, previousReply: first, at: first.advanced(by: .seconds(1)))
        XCTAssertNil(withdrawn.question)
        XCTAssertNil(withdrawn.countScope)
        XCTAssertTrue(withdrawn.approved)
        XCTAssertFalse(withdrawn.countsApproved)

        let second = first.advanced(by: .seconds(1))
        consent.poll(activity: audio, counts: next, previousReply: first, at: second)
        consent.confirm(old, at: second)
        XCTAssertFalse(consent.checking)
        XCTAssertFalse(consent.countsApproved)
        consent.confirm(next, at: second.advanced(by: .milliseconds(100)))
        let third = second.advanced(by: .seconds(1))
        consent.poll(activity: audio, counts: next, previousReply: second, at: third)
        XCTAssertFalse(consent.countsApproved)
        consent.poll(activity: audio, counts: next, previousReply: third, at: third.advanced(by: .seconds(1)))
        XCTAssertTrue(consent.countsApproved)
        consent.expire(at: start.advanced(by: .seconds(901)))
        XCTAssertTrue(consent.countsApproved)
        XCTAssertTrue(consent.approved)
    }

    @MainActor func testOnlyTheCurrentAdditionalGrantCanInspectCallStates() {
        func unexpected() -> [ObservedCall]? {
            XCTFail("The call observer must not be queried.")
            return nil
        }
        var consent = CompanionCallConsent()
        let scope = UUID(), request = UUID()
        var poll = NearbyFrame(accepted: true, pauseScope: scope)
        consent.update(scope)
        XCTAssertNil(consent.observe(poll, verified: true, calls: unexpected()).activity)
        consent.allow(scope)
        let activityOnly = [ObservedCall()]
        let legacy = consent.observe(poll, verified: true, calls: activityOnly)
        XCTAssertEqual(legacy.activity, true)
        XCTAssertNil(legacy.counts)
        poll.countScope = request
        consent.updateCounts(request)
        XCTAssertEqual(consent.observe(poll, verified: true, calls: activityOnly).counts, .waiting)
        consent.stopCounts(request)
        consent.allowCounts(request)
        let declined = consent.observe(poll, verified: true, calls: activityOnly)
        XCTAssertEqual(declined.counts, .declined)
        XCTAssertEqual(declined.activity, true)
        let replacement = UUID()
        consent.updateCounts(replacement)
        consent.allowCounts(replacement)
        XCTAssertNil(consent.observe(poll, verified: true, calls: activityOnly).counts)
        poll.countScope = replacement
        XCTAssertNil(consent.observe(poll, verified: false, calls: unexpected()).counts)
        poll.pauseScope = UUID()
        XCTAssertNil(consent.observe(poll, verified: true, calls: unexpected()).activity)
        poll.pauseScope = scope
        consent.stop(scope)
        XCTAssertNil(consent.observe(poll, verified: true, calls: unexpected()).counts)
    }

    @MainActor func testOnlyFreshAnonymousCountsAccompanyActivityIncludingIdle() throws {
        var consent = CompanionCallConsent()
        let scope = UUID(), request = UUID()
        let poll = NearbyFrame(accepted: true, pauseScope: scope, countScope: request)
        consent.update(scope)
        consent.allow(scope)
        consent.updateCounts(request)
        consent.allowCounts(request)
        let incoming = ObservedCall(extra: (false, false, false))
        let connected = ObservedCall(extra: (true, true, false))
        let held = ObservedCall(extra: (false, true, true))
        let dialing = ObservedCall(extra: (true, false, false))
        let ended = ObservedCall(hasEnded: true)
        var reads = 0
        func simultaneous() -> [ObservedCall] {
            reads += 1
            return [connected, incoming, ended, held, dialing]
        }
        let report = consent.observe(poll, verified: true, calls: simultaneous())
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(report.activity, true)
        let counts = try XCTUnwrap(report.counts)
        XCTAssertEqual([counts.incoming, counts.connected, counts.held, counts.outgoing], [1, 1, 1, 1])
        let idle = consent.observe(poll, verified: true, calls: [ended])
        XCTAssertEqual(idle.activity, false)
        XCTAssertEqual(idle.counts, CompanionCallCounts())
        let absent: [ObservedCall]? = nil
        let missing = consent.observe(poll, verified: true, calls: absent)
        XCTAssertNil(missing.activity)
        XCTAssertNil(missing.counts)
        let excess = Array(repeating: incoming, count: 100) + [ObservedCall()]
        let overflow = consent.observe(poll, verified: true, calls: excess)
        XCTAssertEqual(overflow.activity, true)
        XCTAssertNil(overflow.counts)
        consent.stopCounts(request)
        let after = consent.observe(poll, verified: true, calls: [ObservedCall()])
        XCTAssertEqual(after.activity, true)
        XCTAssertEqual(after.counts, .declined)
    }

    @MainActor private func read(_ answer: PhoneReadReply, from source: UUID? = nil, offset: Int = 0,
                                 scope: UUID? = nil, countScope: UUID? = nil, validate: (UUID) -> Bool = { _ in
                                     XCTFail("Unexpected number validation.")
                                     return false
                                 }) -> (status: CBATTError.Code?, value: Data?, launch: UUID?) {
        var responses = [(CBATTError.Code, Data?)]()
        let launch = answer.respond(to: source ?? peer, selected: peer, offset: offset, approvedScope: scope,
                                    approvedCountScope: countScope, validateDial: validate) { responses.append(($0, $1)) }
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

    @MainActor func testCountsIncludingZeroRequireBothPermissionsForEveryFragment() {
        let scope = UUID(), request = UUID()
        for active in [false, true] {
            var counts = CompanionCallCounts()
            if active { counts.observe(outgoing: false, connected: false, held: false, ended: false) }
            let frame = NearbyFrame(accepted: true, pauseScope: scope, callActivity: active, callCounts: counts)
            let reply = PhoneReadReply(bytes: bytes, frame: frame, dialID: nil, countScope: request)
            XCTAssertTrue(reply.includesCounts)
            XCTAssertEqual(read(reply, scope: scope, countScope: request).value, bytes)
            XCTAssertEqual(read(reply, offset: 2, scope: scope, countScope: request).value, Data([19, 33]))
            for offset in [0, 1, bytes.count] {
                let withdrawn = read(reply, offset: offset, scope: scope)
                XCTAssertEqual(withdrawn.status, .readNotPermitted)
                XCTAssertNil(withdrawn.value)
                XCTAssertNil(read(reply, offset: offset, countScope: request).value)
                XCTAssertNil(read(reply, offset: offset, scope: UUID(), countScope: request).value)
                XCTAssertNil(read(reply, offset: offset, scope: scope, countScope: UUID()).value)
                XCTAssertNil(read(reply, from: UUID(), offset: offset, scope: scope, countScope: request).value)
            }
            let unbound = PhoneReadReply(bytes: bytes, frame: frame, dialID: nil)
            XCTAssertNil(read(unbound, scope: scope, countScope: request).value)
        }
    }

    @MainActor func testStoppingCountsDuringAnIdleReadLeavesAnExistingPauseForManualRelease() throws {
        let now = ContinuousClock.now
        var tablet = CompanionCallPause()
        var phone = CompanionCallConsent()
        tablet.request()
        let activity = try XCTUnwrap(tablet.scope)
        phone.update(activity)
        phone.allow(activity)
        tablet.receive(NearbyFrame(accepted: true, pauseScope: activity, callActivity: false),
                       requested: activity, at: now)
        tablet.requestCounts()
        let counts = try XCTUnwrap(tablet.countScope)
        phone.updateCounts(counts)
        phone.allowCounts(counts)
        let poll = NearbyFrame(accepted: true, pauseScope: activity, countScope: counts)
        let call = ObservedCall(extra: (false, true, false))
        let active = phone.observe(poll, verified: true, calls: [call])
        tablet.receive(NearbyFrame(accepted: true, pauseScope: activity, callActivity: active.activity,
                                   callCounts: active.counts), requested: activity, requestedCounts: counts, at: now)
        XCTAssertEqual(tablet.currentCounts(at: now)?.connected, 1)
        XCTAssertTrue(tablet.blocking)

        // The next report contains zero calls. Only the first fragment was
        // read before the owner stopped sharing counts on the iPhone.
        let idle = phone.observe(poll, verified: true, calls: [ObservedCall(hasEnded: true)])
        XCTAssertEqual(idle.activity, false)
        XCTAssertEqual(idle.counts?.total, 0)
        let frame = NearbyFrame(accepted: true, pauseScope: activity, callActivity: idle.activity,
                                callCounts: idle.counts)
        let pending = PhoneReadReply(bytes: bytes, frame: frame, dialID: nil, countScope: counts)
        XCTAssertTrue(pending.includesCounts)
        XCTAssertEqual(read(pending, scope: activity, countScope: counts).status, .success)
        phone.stopCounts(counts)
        XCTAssertTrue(phone.approved)
        XCTAssertFalse(phone.countsApproved)
        let denied = read(pending, offset: 2, scope: phone.approved ? phone.scope : nil,
                          countScope: phone.countsApproved ? phone.countScope : nil)
        XCTAssertEqual(denied.status, .readNotPermitted)
        XCTAssertNil(denied.value)

        // Model the iPad losing the connection on the failed read. A late
        // idle report cannot clear this pause or grant access on reconnect.
        tablet.withdraw()
        let manual = try XCTUnwrap(tablet.manual)
        XCTAssertNil(tablet.currentCounts(at: now))
        tablet.receive(frame, requested: activity, requestedCounts: counts, at: now)
        tablet.receive(frame, requested: activity, requestedCounts: counts, at: now.advanced(by: .seconds(9)))
        tablet.request()
        XCTAssertEqual(tablet.manual, manual)
        XCTAssertTrue(tablet.blocking)
        XCTAssertNil(tablet.scope)
        tablet.resume(manual)
        XCTAssertFalse(tablet.blocking)
        tablet.request()
        let next = try XCTUnwrap(tablet.scope)
        XCTAssertNotEqual(next, activity)
        phone.update(next)
        phone.allow(activity)
        phone.allowCounts(counts)
        XCTAssertFalse(phone.approved)
        XCTAssertFalse(phone.countsApproved)
    }

    @MainActor func testCountConsentMessagesNeedOnlyActivityWhileRevokedSamplesCannotTriggerDial() {
        let scope = UUID(), request = UUID()
        for decision in [CompanionCallCounts.waiting, .declined] {
            let frame = NearbyFrame(accepted: true, pauseScope: scope, callActivity: true, callCounts: decision)
            let reply = PhoneReadReply(bytes: bytes, frame: frame, dialID: nil, countScope: request)
            XCTAssertFalse(reply.includesCounts)
            XCTAssertEqual(read(reply, scope: scope).value, bytes)
            XCTAssertNil(read(reply, countScope: request).value)
        }
        let token = UUID()
        let frame = NearbyFrame(accepted: true, pauseScope: scope, callActivity: false,
                                dialReply: .accepted, callCounts: CompanionCallCounts())
        let combined = PhoneReadReply(bytes: bytes, frame: frame, dialID: token, countScope: request)
        let denied = read(combined, scope: scope)
        XCTAssertEqual(denied.status, .readNotPermitted)
        XCTAssertNil(denied.value)
        XCTAssertNil(denied.launch)
        XCTAssertTrue(combined.requiresDial)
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

    private func preparePickerRelease(on phone: inout CompanionDialInbox, number: String,
                                      at now: ContinuousClock.Instant) throws -> CompanionDialRequest {
        let token = UUID()
        func request(_ step: CompanionDialRequest.Step) -> CompanionDialRequest {
            CompanionDialRequest(id: token, step: step, milliseconds: 30_000)
        }
        XCTAssertEqual(phone.receive(request(.pick), anchor: now, at: now), .waiting)
        phone.beginPicking(token, at: now)
        phone.pick(token, number: number, at: now)
        let preview = try XCTUnwrap(phone.number)
        XCTAssertEqual(preview, number)
        phone.share(token, number: preview, at: now)
        XCTAssertEqual(phone.takeSelection(token, at: now), number)
        XCTAssertEqual(phone.receive(request(.approveSelection), anchor: now, at: now), .reviewing)
        phone.open(token, at: now)
        XCTAssertEqual(phone.receive(request(.check), anchor: now, at: now), .open)
        return request(.release)
    }

    @MainActor func testWithdrawalOrExpiryBetweenOpenAndReleaseIsReportedWithoutLaunching() throws {
        let now = ContinuousClock.now
        for outcome in [CompanionDialReply.declined, .expired, .unavailable] {
            var phone = CompanionDialInbox()
            let release = try preparePickerRelease(on: &phone, number: "+12025550174", at: now)
            let token = release.id
            let end = outcome == .expired ? now.advanced(by: .seconds(3)) : now
            if outcome != .expired { phone.cancel(token, declined: outcome == .declined) }
            let result = phone.receive(release, anchor: now, at: end)
            XCTAssertEqual(result, outcome)
            XCTAssertNil(phone.number)
            XCTAssertNil(phone.consume(token, at: end))
            let frame = NearbyFrame(accepted: true, dialReply: result, pickerAvailable: true)
            XCTAssertTrue(frame.valid(fromTablet: false))
            let reply = PhoneReadReply(bytes: bytes, frame: frame, dialID: phone.id)
            XCTAssertFalse(reply.requiresDial)
            let received = read(reply)
            XCTAssertEqual(received.status, .success)
            XCTAssertEqual(received.value, bytes)
            XCTAssertNil(received.launch)
            XCTAssertNil(read(reply).launch)
        }
    }

    @MainActor func testCancellationAfterReleaseBlocksTheFirstReadEvenDuringANewRequest() throws {
        let now = ContinuousClock.now
        var phone = CompanionDialInbox()
        let release = try preparePickerRelease(on: &phone, number: "+12025550174", at: now)
        let result = phone.receive(release, anchor: now, at: now)
        XCTAssertEqual(result, .accepted)
        let frame = NearbyFrame(accepted: true, dialReply: result, pickerAvailable: true)
        XCTAssertTrue(frame.valid(fromTablet: false))
        let old = PhoneReadReply(bytes: bytes, frame: frame, dialID: phone.id)
        XCTAssertTrue(old.requiresDial)

        // The beacon discards the reply on cancellation. Even a retained
        // copy must pass the inbox's live request check on its first read.
        phone.cancel(release.id, declined: true)
        XCTAssertEqual(phone.state, .declined)
        XCTAssertNil(phone.id)
        XCTAssertNil(phone.number)
        let cancelled = read(old) { phone.current($0, at: now) }
        XCTAssertEqual(cancelled.status, .readNotPermitted)
        XCTAssertNil(cancelled.value)
        XCTAssertNil(cancelled.launch)
        XCTAssertNil(phone.consume(release.id, at: now))

        let number = "+12025550175"
        let next = try preparePickerRelease(on: &phone, number: number, at: now)
        let accepted = phone.receive(next, anchor: now, at: now)
        XCTAssertEqual(accepted, .accepted)
        let active = NearbyFrame(accepted: true, dialReply: accepted, pickerAvailable: true)
        let reply = PhoneReadReply(bytes: bytes, frame: active, dialID: phone.id)
        let delayed = read(old) { phone.current($0, at: now) }
        XCTAssertEqual(delayed.status, .readNotPermitted)
        XCTAssertNil(delayed.value)
        XCTAssertNil(delayed.launch)
        XCTAssertNil(phone.consume(release.id, at: now))
        let first = read(reply) { phone.current($0, at: now) }
        XCTAssertEqual(first.status, .success)
        let launch = try XCTUnwrap(first.launch)
        XCTAssertEqual(launch, next.id)
        XCTAssertEqual(phone.consume(launch, at: now)?.number, number)
        XCTAssertNil(read(reply).launch)
        XCTAssertNil(phone.consume(launch, at: now))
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
