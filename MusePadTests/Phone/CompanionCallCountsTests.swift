import Foundation
import XCTest
@testable import MusePad

final class CompanionCallCountsTests: XCTestCase {
    private func sample(incoming: Int = 0, outgoing: Int = 0, connected: Int = 0, held: Int = 0) -> CompanionCallCounts {
        var report = CompanionCallCounts()
        for _ in 0..<incoming { report.observe(outgoing: false, connected: false, held: false, ended: false) }
        for _ in 0..<outgoing { report.observe(outgoing: true, connected: false, held: false, ended: false) }
        for _ in 0..<connected { report.observe(outgoing: true, connected: true, held: false, ended: false) }
        for _ in 0..<held { report.observe(outgoing: false, connected: true, held: true, ended: false) }
        return report
    }

    private func response(_ audio: UUID, _ active: Bool, _ report: CompanionCallCounts? = nil) -> NearbyFrame {
        NearbyFrame(accepted: true, pauseScope: audio, callActivity: active, callCounts: report)
    }

    private func request(_ tablet: inout CompanionCallPause, at now: ContinuousClock.Instant) throws -> (UUID, UUID) {
        tablet.request()
        let audio = try XCTUnwrap(tablet.scope)
        tablet.receive(response(audio, false), requested: audio, at: now)
        XCTAssertEqual(tablet.status, .listening)
        XCTAssertEqual(tablet.countStatus, .off)
        XCTAssertNil(tablet.countScope)
        XCTAssertTrue(tablet.canRequestCounts)
        tablet.requestCounts()
        let counts = try XCTUnwrap(tablet.countScope)
        XCTAssertNotEqual(audio, counts)
        XCTAssertEqual(tablet.countStatus, .requesting)
        XCTAssertNil(tablet.currentCounts(at: now))
        return (audio, counts)
    }

    func testOnlyCurrentMutuallyExclusiveCountsAreSent() throws {
        var report = sample(incoming: 2, outgoing: 1, connected: 3, held: 1)
        report.observe(outgoing: false, connected: true, held: false, ended: false)
        report.observe(outgoing: true, connected: true, held: true, ended: false)
        report.observe(outgoing: true, connected: true, held: true, ended: true)
        report.observe(outgoing: false, connected: false, held: false, ended: true)
        XCTAssertEqual(report.total, 9)
        XCTAssertTrue(report.sampled)
        let frame = response(UUID(), true, report)
        let data = try JSONEncoder().encode(frame)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["a", "b", "p", "c", "g"])
        XCTAssertEqual(object["g"] as? [Int], [2, 1, 4, 2])
        XCTAssertEqual(try JSONDecoder().decode(NearbyFrame.self, from: data), frame)
        XCTAssertFalse(CompanionCallCounts.waiting.sampled)
        XCTAssertFalse(CompanionCallCounts.declined.sampled)
        XCTAssertTrue(sample().sampled)
        for item in [CompanionCallCounts.waiting, .declined, sample()] {
            let encoded = try JSONEncoder().encode(item)
            XCTAssertEqual(try JSONDecoder().decode(CompanionCallCounts.self, from: encoded), item)
        }
    }

    func testInvalidDirectionMixedScopesAndUnrepresentableObservationsFailClosed() throws {
        let audio = UUID()
        let request = NearbyFrame(accepted: true, pauseScope: audio, countScope: UUID())
        XCTAssertTrue(request.valid(fromTablet: true))
        XCTAssertFalse(request.valid(fromTablet: false))
        XCTAssertFalse(NearbyFrame(accepted: true, countScope: UUID()).valid(fromTablet: true))
        XCTAssertFalse(NearbyFrame(accepted: true, pauseScope: audio, countScope: audio).valid(fromTablet: true))
        XCTAssertFalse(NearbyFrame(accepted: false, pauseScope: audio, countScope: UUID()).valid(fromTablet: true))
        XCTAssertFalse(NearbyFrame(accepted: true, pauseScope: audio, callCounts: .waiting).valid(fromTablet: false))
        let live = sample(connected: 1)
        XCTAssertTrue(response(audio, true, live).valid(fromTablet: false))
        XCTAssertFalse(response(audio, true, live).valid(fromTablet: true))
        XCTAssertFalse(response(audio, false, live).valid(fromTablet: false))
        XCTAssertFalse(response(audio, true, sample()).valid(fromTablet: false))
        for input in ["[1]", "[1,2,3]", "[1,2,3,4,5]", "[-1,0,0,0]", "[98,0,1,1]", "[0,0,0,100]", "{}"] {
            XCTAssertThrowsError(try JSONDecoder().decode(CompanionCallCounts.self, from: Data(input.utf8)))
        }
        let overflow = sample(incoming: 100)
        XCTAssertFalse(overflow.sampled)
        XCTAssertThrowsError(try JSONEncoder().encode(overflow))
        var phone = CompanionCallConsent()
        let counts = UUID()
        phone.update(audio)
        phone.allow(audio)
        phone.updateCounts(counts)
        phone.allowCounts(counts)
        XCTAssertNil(phone.counts { overflow })
        XCTAssertEqual(phone.activity { true }, true)
    }

    func testNoCountSamplingBeforeIndependentApprovalOrAfterRefusalAndReplacement() {
        var phone = CompanionCallConsent()
        let audio = UUID(), first = UUID(), second = UUID()
        let report = sample(incoming: 1, connected: 1)
        var samples = 0
        func read() -> CompanionCallCounts? { samples += 1; return report }
        phone.update(audio)
        phone.updateCounts(first)
        phone.allowCounts(first)
        XCTAssertNil(phone.counts(read))
        phone.allow(audio)
        XCTAssertNil(phone.counts(read))
        phone.updateCounts(first)
        phone.allowCounts(second)
        XCTAssertEqual(phone.counts(read), .waiting)
        phone.stopCounts(first)
        phone.allowCounts(first)
        phone.updateCounts(first)
        XCTAssertEqual(phone.counts(read), .declined)
        XCTAssertEqual(samples, 0)
        XCTAssertEqual(phone.activity { true }, true)
        phone.updateCounts(second)
        phone.allowCounts(first)
        XCTAssertEqual(phone.counts(read), .waiting)
        phone.allowCounts(second)
        phone.stopCounts(first)
        XCTAssertEqual(phone.counts(read), report)
        phone.stopCounts(second)
        XCTAssertEqual(phone.counts(read), .declined)
        XCTAssertEqual(phone.activity { false }, false)
        phone.updateCounts(nil)
        XCTAssertNil(phone.counts(read))
        phone.updateCounts(first)
        phone.allowCounts(first)
        let replacement = UUID()
        phone.update(replacement)
        XCTAssertNil(phone.countScope)
        XCTAssertFalse(phone.countsApproved)
        XCTAssertNil(phone.counts(read))
        phone.allow(replacement)
        phone.updateCounts(second)
        phone.allowCounts(second)
        phone.stop(replacement)
        XCTAssertNil(phone.countScope)
        XCTAssertFalse(phone.countsApproved)
        XCTAssertNil(phone.counts(read))
        XCTAssertEqual(samples, 1)
    }

    func testOlderPhoneRefusalAndStalePollCannotAuthorizeCountsOrDisableAudioPriority() throws {
        let now = ContinuousClock.now
        var tablet = CompanionCallPause()
        tablet.requestCounts()
        XCTAssertNil(tablet.countScope)
        let (audio, unsupported) = try request(&tablet, at: now)
        let legacy = response(audio, false)
        tablet.receive(legacy, requested: audio, requestedCounts: unsupported, at: now)
        XCTAssertEqual(tablet.countStatus, .unsupported)
        XCTAssertNil(tablet.countScope)
        XCTAssertEqual(tablet.status, .listening)

        tablet.requestCounts()
        let first = try XCTUnwrap(tablet.countScope)
        tablet.receive(response(audio, false, .waiting), requested: audio, requestedCounts: first, at: now)
        XCTAssertEqual(tablet.countStatus, .waiting)
        tablet.stopCounts(first)
        XCTAssertEqual(tablet.countStatus, .off)
        tablet.requestCounts()
        let second = try XCTUnwrap(tablet.countScope)
        XCTAssertNotEqual(first, second)
        tablet.stopCounts(first)
        let oldReply = response(audio, true, sample(incoming: 2))
        tablet.receive(oldReply, requested: audio, requestedCounts: first, at: now)
        XCTAssertTrue(tablet.blocking)
        XCTAssertEqual(tablet.countScope, second)
        XCTAssertNil(tablet.currentCounts(at: now))
        tablet.receive(response(audio, true, .declined), requested: audio, requestedCounts: second, at: now)
        XCTAssertEqual(tablet.countStatus, .stopped)
        XCTAssertNil(tablet.countScope)
        tablet.receive(oldReply, requested: audio, requestedCounts: second, at: now)
        XCTAssertNil(tablet.currentCounts(at: now))
        XCTAssertEqual(tablet.scope, audio)
        XCTAssertEqual(tablet.status, .observed)
        XCTAssertTrue(tablet.blocking)
    }

    func testOnlyAnAdditionalIncomingCallCanReshowTheHiddenCard() throws {
        var tablet = CompanionCallPause()
        let start = ContinuousClock.now
        let (audio, counts) = try request(&tablet, at: start)
        func show(_ report: CompanionCallCounts, at seconds: Int) {
            let now = start.advanced(by: .seconds(seconds))
            tablet.receive(response(audio, true, report), requested: audio, requestedCounts: counts, at: now)
            XCTAssertEqual(tablet.currentCounts(at: now), report)
        }
        show(sample(connected: 1), at: 0)
        let original = try XCTUnwrap(tablet.card(at: start))
        let pause = tablet.pause
        tablet.hide(original, at: start)
        show(sample(held: 1), at: 1)
        show(sample(outgoing: 1, held: 1), at: 2)
        show(sample(incoming: 1, held: 1), at: 3)
        XCTAssertNil(tablet.card(at: start.advanced(by: .seconds(3))))
        show(sample(connected: 1), at: 4)
        let next = sample(incoming: 1, connected: 1)
        show(next, at: 5)
        let arrival = try XCTUnwrap(tablet.card(at: start.advanced(by: .seconds(5))))
        XCTAssertNotEqual(arrival, original)
        XCTAssertEqual(tablet.pause, pause)
        tablet.hide(original, at: start.advanced(by: .seconds(5)))
        show(next, at: 6)
        let repeated = start.advanced(by: .seconds(6))
        XCTAssertEqual(tablet.card(at: repeated), arrival)
        tablet.hide(arrival, at: repeated)
        show(next, at: 7)
        XCTAssertNil(tablet.card(at: start.advanced(by: .seconds(7))))
        XCTAssertTrue(tablet.blocking)
        XCTAssertNil(tablet.manual)
    }

    func testCoveredArrivalCannotRedisplayADismissedSingleCallAfterItHasPassed() throws {
        for remaining in [sample(connected: 1), sample(held: 1), sample(outgoing: 1)] {
            let start = ContinuousClock.now
            var tablet = CompanionCallPause()
            let (audio, counts) = try request(&tablet, at: start)
            let single = response(audio, true, remaining)
            tablet.receive(single, requested: audio, requestedCounts: counts, at: start)
            let first = try XCTUnwrap(tablet.card(at: start))
            tablet.hide(first, at: start)
            var added = remaining
            added.observe(outgoing: false, connected: false, held: false, ended: false)
            // A local iPad call takes priority. No display query or dismissal
            // occurs between the additional ring and the return to one call.
            tablet.receive(response(audio, true, added), requested: audio, requestedCounts: counts,
                           at: start.advanced(by: .seconds(1)))
            let returned = start.advanced(by: .seconds(2))
            tablet.receive(single, requested: audio, requestedCounts: counts, at: returned)
            XCTAssertNil(tablet.card(at: returned))
            XCTAssertEqual(tablet.currentCounts(at: returned), remaining)
            XCTAssertEqual(tablet.pause, first)
            XCTAssertTrue(tablet.blocking)
            XCTAssertNil(tablet.manual)
            XCTAssertEqual(tablet.countStatus, .sharing)
            XCTAssertEqual(tablet.countScope, counts)
            XCTAssertNil(tablet.currentCounts(at: returned.advanced(by: NearbyWire.lease)))
        }
    }

    func testAdditionalCardPersistsForMultipleOrRingingCallsAndLaterArrivalsGetNewCards() throws {
        let start = ContinuousClock.now
        var tablet = CompanionCallPause()
        let (audio, counts) = try request(&tablet, at: start)
        func update(_ report: CompanionCallCounts, second: Int) -> UUID? {
            let now = start.advanced(by: .seconds(second))
            tablet.receive(response(audio, true, report), requested: audio, requestedCounts: counts, at: now)
            return tablet.card(at: now)
        }
        let one = sample(connected: 1)
        let ringing = sample(incoming: 1, connected: 1)
        let original = try XCTUnwrap(update(one, second: 0))
        tablet.hide(original, at: start)
        let arrival = try XCTUnwrap(update(ringing, second: 1))
        XCTAssertEqual(update(sample(connected: 1, held: 1), second: 2), arrival)
        XCTAssertEqual(update(sample(incoming: 1), second: 3), arrival)
        XCTAssertNil(update(one, second: 4))
        XCTAssertNil(update(sample(outgoing: 1, held: 1), second: 5))
        XCTAssertNil(update(one, second: 6))
        let next = try XCTUnwrap(update(ringing, second: 7))
        XCTAssertNotEqual(next, original)
        XCTAssertNotEqual(next, arrival)
        let now = start.advanced(by: .seconds(7))
        tablet.hide(arrival, at: now)
        XCTAssertEqual(tablet.card(at: now), next)
        XCTAssertEqual(tablet.pause, original)
        XCTAssertNil(tablet.card(at: now.advanced(by: NearbyWire.lease)))
    }

    func testAnUndismissedCardStaysVisibleWhenAnAdditionalCallEnds() throws {
        let start = ContinuousClock.now
        var tablet = CompanionCallPause()
        let (audio, counts) = try request(&tablet, at: start)
        let single = response(audio, true, sample(connected: 1))
        tablet.receive(single, requested: audio, requestedCounts: counts, at: start)
        let original = try XCTUnwrap(tablet.card(at: start))
        let added = response(audio, true, sample(incoming: 1, connected: 1))
        let later = start.advanced(by: .seconds(1))
        tablet.receive(added, requested: audio, requestedCounts: counts, at: later)
        XCTAssertEqual(tablet.card(at: later), original)
        let returned = later.advanced(by: .seconds(1))
        tablet.receive(single, requested: audio, requestedCounts: counts, at: returned)
        XCTAssertEqual(tablet.card(at: returned), original)
        XCTAssertEqual(tablet.pause, original)
        XCTAssertTrue(tablet.blocking)
    }

    func testRevokingEitherSideMissingDataOrExpiryClearsOnlyTheAdditionalReport() throws {
        enum Loss: CaseIterable { case local, remote, omitted, pendingAgain, expired, replaced }
        for loss in Loss.allCases {
            let start = ContinuousClock.now
            var tablet = CompanionCallPause()
            let (audio, counts) = try request(&tablet, at: start)
            let one = response(audio, true, sample(connected: 1))
            let two = response(audio, true, sample(incoming: 1, connected: 1))
            tablet.receive(one, requested: audio, requestedCounts: counts, at: start)
            let first = try XCTUnwrap(tablet.card(at: start))
            tablet.hide(first, at: start)
            tablet.receive(two, requested: audio, requestedCounts: counts, at: start)
            XCTAssertNotNil(tablet.card(at: start))
            var now = start
            switch loss {
            case .local: tablet.stopCounts(counts)
            case .remote:
                tablet.receive(response(audio, true, .declined), requested: audio, requestedCounts: counts, at: now)
            case .omitted:
                tablet.receive(response(audio, true), requested: audio, requestedCounts: counts, at: now)
            case .pendingAgain:
                tablet.receive(response(audio, true, .waiting), requested: audio, requestedCounts: counts, at: now)
            case .expired:
                now = start.advanced(by: NearbyWire.lease)
                XCTAssertNil(tablet.currentCounts(at: now))
                XCTAssertNil(tablet.card(at: now))
            case .replaced:
                tablet.receive(two, requested: audio, requestedCounts: UUID(), at: now)
            }
            tablet.receive(two, requested: audio, requestedCounts: counts, at: now)
            XCTAssertNil(tablet.countScope)
            XCTAssertNil(tablet.currentCounts(at: now))
            XCTAssertNil(tablet.card(at: now))
            XCTAssertEqual(tablet.pause, first)
            XCTAssertEqual(tablet.status, .observed)
        }
    }

    func testIdleGapDoesNotInventAnArrivalOrShortenTheEightSecondAudioHold() throws {
        var tablet = CompanionCallPause()
        let start = ContinuousClock.now
        let (audio, counts) = try request(&tablet, at: start)
        let idle = response(audio, false, sample())
        tablet.receive(idle, requested: audio, requestedCounts: counts, at: start)
        XCTAssertEqual(tablet.countStatus, .sharing)
        XCTAssertNil(tablet.currentCounts(at: start))
        tablet.receive(response(audio, true, sample(connected: 1)), requested: audio, requestedCounts: counts, at: start)
        let original = try XCTUnwrap(tablet.card(at: start))
        tablet.hide(original, at: start)
        tablet.receive(idle, requested: audio, requestedCounts: counts, at: start)
        XCTAssertEqual(tablet.status, .checking)
        XCTAssertNil(tablet.currentCounts(at: start))
        let again = start.advanced(by: .seconds(1))
        let returned = response(audio, true, sample(incoming: 1, held: 1))
        tablet.receive(returned, requested: audio, requestedCounts: counts, at: again)
        XCTAssertNil(tablet.card(at: again))
        XCTAssertEqual(tablet.currentCounts(at: again)?.held, 1)
        tablet.receive(idle, requested: audio, requestedCounts: counts, at: again)
        tablet.stopCounts(counts)
        tablet.receive(response(audio, false), requested: audio, at: again.advanced(by: .milliseconds(7_999)))
        XCTAssertTrue(tablet.blocking)
        tablet.receive(response(audio, false), requested: audio, at: again.advanced(by: .seconds(8)))
        XCTAssertFalse(tablet.blocking)
        XCTAssertEqual(tablet.status, .listening)
    }

    func testReplacingThePeerLeavesOnlyAManualAudioPause() throws {
        var tablet = CompanionCallPause()
        let start = ContinuousClock.now
        let (audio, counts) = try request(&tablet, at: start)
        let previous = response(audio, true, sample(incoming: 1, held: 1))
        tablet.receive(previous, requested: audio, requestedCounts: counts, at: start)
        let original = try XCTUnwrap(tablet.card(at: start))
        tablet.withdraw()
        let manual = try XCTUnwrap(tablet.manual)
        XCTAssertNotEqual(original, manual)
        XCTAssertNil(tablet.countScope)
        XCTAssertNil(tablet.currentCounts(at: start))
        tablet.resume(original)
        tablet.receive(previous, requested: audio, requestedCounts: counts, at: start)
        XCTAssertEqual(tablet.manual, manual)
        tablet.resume(manual)
        let (newAudio, newCounts) = try request(&tablet, at: start)
        XCTAssertNotEqual(newAudio, audio)
        XCTAssertNotEqual(newCounts, counts)
        tablet.receive(previous, requested: audio, requestedCounts: counts, at: start)
        XCTAssertNil(tablet.currentCounts(at: start))
        XCTAssertEqual(tablet.countStatus, .requesting)
        XCTAssertFalse(tablet.blocking)
    }

    func testCountsFitWithFullNoteAndSelectedNumberInOneAuthenticatedExchange() throws {
        let audio = UUID(), counts = UUID()
        var note = NearbyNote(id: UUID(), text: "x", source: "sample.sender", recovery: UUID(),
                              created: Date(timeIntervalSinceReferenceDate: 700_000))
        note.text = String(repeating: "n", count: 351 - (try JSONEncoder().encode(note).count))
        XCTAssertEqual(try JSONEncoder().encode(note).count, 350)
        let snapshot = sample(incoming: 25, outgoing: 25, connected: 25, held: 24)
        let poll = NearbyFrame(accepted: true, acceptsNotes: true, receipt: UUID(), noteScope: note.recovery,
                               pauseScope: audio, dialRequest: .init(id: UUID(), step: .check, milliseconds: 40_000),
                               countScope: counts, callQuestionMilliseconds: CompanionCallQuestion.maximumMilliseconds)
        let reply = NearbyFrame(accepted: true, note: note, pauseScope: audio, callActivity: true,
                                dialReply: .selected, pickerAvailable: true, selectedNumber: "+120255501500001",
                                callCounts: snapshot)
        XCTAssertTrue(poll.valid(fromTablet: true))
        XCTAssertTrue(reply.valid(fromTablet: false))
        for frame in [poll, reply] {
            let data = try JSONEncoder().encode(frame)
            XCTAssertLessThanOrEqual(data.count + 28, NearbyWire.maximum)
            XCTAssertEqual(try JSONDecoder().decode(NearbyFrame.self, from: data), frame)
        }
        #if canImport(CryptoKit)
        let tablet = NearbyHandshake(role: .tablet, saved: nil)
        let phone = NearbyHandshake(role: .phone, saved: nil)
        var sender = try tablet.accept(phone.hello)
        var receiver = try phone.accept(tablet.hello)
        XCTAssertEqual(try receiver.open(sender.seal(poll)), poll)
        XCTAssertEqual(try sender.open(receiver.seal(reply)), reply)
        #endif
    }
}
