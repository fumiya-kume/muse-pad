import Foundation
import XCTest
@testable import MusePad

/// Exercise the existing, authenticated reply path without a device or a real delay.
final class CompanionCallQuestionExpiryTests: XCTestCase {
    func testUnansweredActivityCannotStartAfterFifteenMinutesOfPolling() throws {
        var tablet = CompanionCallPause()
        tablet.request()
        let activity = try XCTUnwrap(tablet.scope)
        let start = ContinuousClock.now
        let waiting = NearbyFrame(accepted: true, pauseScope: activity)
        for second in stride(from: 0, to: 900, by: 2) {
            tablet.receive(waiting, requested: activity, at: start.advanced(by: .seconds(second)))
        }
        XCTAssertEqual(tablet.status, .waiting)

        let late = NearbyFrame(accepted: true, pauseScope: activity, callActivity: true)
        tablet.receive(late, requested: activity, at: start.advanced(by: .seconds(900)))
        XCTAssertNil(tablet.scope)
        XCTAssertFalse(tablet.blocking)
        XCTAssertNil(tablet.card)
    }

    func testLateCountsCannotStartSharingButApprovedActivityStillPausesAudio() throws {
        var tablet = CompanionCallPause()
        tablet.request()
        let activity = try XCTUnwrap(tablet.scope)
        let idle = NearbyFrame(accepted: true, pauseScope: activity, callActivity: false)
        tablet.receive(idle, requested: activity, at: .now)
        tablet.requestCounts()
        let counts = try XCTUnwrap(tablet.countScope)
        let start = ContinuousClock.now
        let waiting = NearbyFrame(accepted: true, pauseScope: activity, callActivity: false, callCounts: .waiting)
        for second in 0..<900 {
            tablet.receive(waiting, requested: activity, requestedCounts: counts, at: start.advanced(by: .seconds(second)))
        }
        XCTAssertEqual(tablet.countStatus, .waiting)

        var report = CompanionCallCounts()
        report.observe(outgoing: false, connected: false, held: false, ended: false)
        let late = NearbyFrame(accepted: true, pauseScope: activity, callActivity: true, callCounts: report)
        let expiry = start.advanced(by: .seconds(900))
        tablet.receive(late, requested: activity, requestedCounts: counts, at: expiry)
        XCTAssertNil(tablet.countScope)
        XCTAssertNil(tablet.currentCounts(at: expiry))
        XCTAssertEqual(tablet.scope, activity)
        XCTAssertEqual(tablet.status, .observed)
        XCTAssertTrue(tablet.blocking)
    }

    func testPhoneUsesItsOwnClockAndThePriorReplyToBoundTheQuestion() throws {
        let start = ContinuousClock.now
        let phoneStart = start.advanced(by: .seconds(43_200))
        let activity = UUID()
        var question = CompanionCallQuestion(activity, at: start, limit: .seconds(300))
        // Settings can expire earlier than a question. A later change
        // cannot extend a deadline that has already been sent.
        question.limit(to: start.advanced(by: .milliseconds(299_123) + .microseconds(456)))
        question.limit(to: start.advanced(by: .seconds(350)))
        let receipt = start.advanced(by: .milliseconds(297_800))
        var frame = NearbyFrame(accepted: true, pauseScope: activity)
        question.apply(to: &frame, previousReceipt: receipt, at: start.advanced(by: .seconds(299)))
        XCTAssertEqual(frame.callQuestionMilliseconds, 1_323)
        XCTAssertTrue(frame.valid(fromTablet: true))
        var phone = CompanionCallConsent()
        // The phone prepared its previous reply 20 ms before receipt.
        phone.poll(activity: frame.pauseScope, counts: nil, questionMilliseconds: frame.callQuestionMilliseconds,
                   previousReply: phoneStart.advanced(by: .milliseconds(297_780)),
                   at: phoneStart.advanced(by: .milliseconds(299_040)))
        XCTAssertEqual(phone.question?.deadline, phoneStart.advanced(by: .milliseconds(299_103)))
        let tap = phoneStart.advanced(by: .milliseconds(299_103))
        phone.confirm(activity, at: tap)
        XCTAssertFalse(phone.checking)
        XCTAssertFalse(phone.approved)
        XCTAssertFalse(phone.withdrawn)
    }

    func testOnlyPendingPermissionIsRemovedWhenPollHasNoLiveTimeReference() {
        let start = ContinuousClock.now
        let activity = UUID(), count = UUID()
        let original = NearbyFrame(accepted: true, acceptsNotes: true, receipt: UUID(), noteScope: UUID(),
                                   pauseScope: activity, dialRequest: .init(id: UUID(), step: .check, milliseconds: 40_000))
        let expired = CompanionCallQuestion(activity, at: start, limit: .seconds(5))
        var activityRequest = original
        expired.apply(to: &activityRequest, previousReceipt: start, at: start.advanced(by: .seconds(5)))
        var otherTraffic = original
        otherTraffic.pauseScope = nil
        XCTAssertEqual(activityRequest, otherTraffic)
        XCTAssertTrue(activityRequest.valid(fromTablet: true))

        let pending = CompanionCallQuestion(count, at: start, limit: .seconds(5))
        let now = start.advanced(by: .seconds(4))
        let anchors: [ContinuousClock.Instant?] = [
            nil, now.advanced(by: .seconds(1)), now.advanced(by: .zero - NearbyWire.lease)
        ]
        for anchor in anchors {
            var counting = original
            counting.countScope = count
            pending.apply(to: &counting, previousReceipt: anchor, at: now)
            XCTAssertEqual(counting, original)
            XCTAssertTrue(counting.valid(fromTablet: true))
        }
        var replacement = original
        replacement.countScope = UUID()
        let unchanged = replacement
        pending.apply(to: &replacement, previousReceipt: start, at: pending.deadline)
        XCTAssertEqual(replacement, unchanged)
    }

    func testDeadlineIsOptionalBoundedAndOnlySentByTheRequestingTablet() throws {
        struct EarlierPoll: Decodable { let p: UUID; let q: UUID }
        let start = ContinuousClock.now
        let audio = UUID(), count = UUID()
        var poll = NearbyFrame(accepted: true, pauseScope: audio, countScope: count)
        let original = try JSONEncoder().encode(poll)
        XCTAssertFalse(try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any]).keys.contains("t"))
        let previous = try JSONDecoder().decode(NearbyFrame.self, from: original)
        XCTAssertNil(previous.callQuestionMilliseconds)
        XCTAssertTrue(previous.valid(fromTablet: true))

        // A newly opened request may be later than the last receipt.
        let question = CompanionCallQuestion(count, at: start.advanced(by: .seconds(2)))
        question.apply(to: &poll, previousReceipt: start, at: start.advanced(by: .seconds(3)))
        XCTAssertEqual(poll.callQuestionMilliseconds, 902_000)
        XCTAssertTrue(poll.valid(fromTablet: true))
        let earlier = try JSONDecoder().decode(EarlierPoll.self, from: JSONEncoder().encode(poll))
        XCTAssertEqual(earlier.p, audio)
        XCTAssertEqual(earlier.q, count)
        for invalid in [-1, 0, CompanionCallQuestion.maximumMilliseconds + 1] {
            poll.callQuestionMilliseconds = invalid
            XCTAssertFalse(poll.valid(fromTablet: true))
        }
        poll.countScope = nil
        poll.callQuestionMilliseconds = 1
        XCTAssertTrue(poll.valid(fromTablet: true))
        XCTAssertFalse(poll.valid(fromTablet: false))
        poll.pauseScope = nil
        XCTAssertFalse(poll.valid(fromTablet: true))
    }

    func testTimelyCountSampleArrivingAtDeadlineCannotReplaceAnExistingPauseOrDiscardANote() throws {
        let start = ContinuousClock.now
        let expiry = start.advanced(by: .seconds(300))
        var tablet = CompanionCallPause()
        tablet.request(at: start)
        let activity = try XCTUnwrap(tablet.scope)
        tablet.receive(NearbyFrame(accepted: true, pauseScope: activity, callActivity: false),
                       requested: activity, at: start)
        tablet.requestCounts(at: start, limit: .seconds(300))
        let counts = try XCTUnwrap(tablet.countScope)
        let tap = start.advanced(by: .seconds(297))
        tablet.receive(NearbyFrame(accepted: true, pauseScope: activity, callActivity: true, callCounts: .waiting),
                       requested: activity, requestedCounts: counts, at: tap)
        let pause = try XCTUnwrap(tablet.pause)
        let sent = start.advanced(by: .milliseconds(297_800))
        var poll = NearbyFrame(accepted: true, pauseScope: activity, countScope: counts)
        let pending = try XCTUnwrap(tablet.question)
        pending.apply(to: &poll, previousReceipt: sent, at: start.advanced(by: .milliseconds(299_800)))
        var phone = CompanionCallConsent()
        phone.update(activity, at: start)
        phone.allow(activity, at: start)
        phone.updateCounts(counts, at: start)
        phone.confirm(counts, at: tap)
        let prepared = start.advanced(by: .milliseconds(299_900))
        let grant = try XCTUnwrap(phone.poll(activity: activity, counts: counts,
                                             questionMilliseconds: poll.callQuestionMilliseconds,
                                             previousReply: sent, at: prepared))
        phone.checkFirstObservation(grant, at: prepared)
        let report = try XCTUnwrap(phone.counts {
            var sample = CompanionCallCounts()
            sample.observe(outgoing: false, connected: false, held: false, ended: false)
            return sample
        })
        let note = NearbyNote(id: UUID(), text: "Sample", source: "sample.sender")
        let reply = NearbyFrame(accepted: true, note: note, pauseScope: phone.respondingScope,
                                callActivity: true, dialReply: .supported, callCounts: report)
        XCTAssertTrue(reply.valid(fromTablet: false))
        let arrived = try JSONDecoder().decode(NearbyFrame.self, from: JSONEncoder().encode(reply))
        tablet.receive(arrived, requested: activity, requestedCounts: counts, at: expiry)
        XCTAssertNil(tablet.currentCounts(at: expiry))
        XCTAssertNil(tablet.countScope)
        XCTAssertEqual(tablet.countStatus, .off)
        XCTAssertEqual(tablet.scope, activity)
        XCTAssertEqual(tablet.status, .observed)
        XCTAssertEqual(tablet.pause, pause)
        XCTAssertEqual(arrived.dialReply, .supported)
        let noteScope = UUID()
        XCTAssertEqual(NoteReceipt.review(try XCTUnwrap(arrived.note), requested: noteScope, current: noteScope) {
            $0 == note
        }, .confirmed(note.id))
    }
}
