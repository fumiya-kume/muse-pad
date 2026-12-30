import Foundation
import XCTest
@testable import MusePad

final class PhoneAuthorizationTests: XCTestCase {
    func testGateNeverConfersReadOrReceiptAccess() {
        var preferences = PhonePreferences()
        func evaluate(_ pinned: Bool, _ live: Bool, passcode: Bool = true) -> PhoneAdmission {
            PhoneAdmission(preferences: preferences, pinned: pinned, liveProof: live, passcode: passcode)
        }
        XCTAssertFalse(PhoneAdmission(preferences: nil, pinned: true, liveProof: true, passcode: true).conversationAllowed)
        XCTAssertTrue(evaluate(false, false).conversationAllowed)
        preferences.requiresPhone = true
        XCTAssertFalse(evaluate(true, false).conversationAllowed)
        XCTAssertFalse(evaluate(false, true).conversationAllowed)
        XCTAssertTrue(evaluate(true, true).conversationAllowed)
        XCTAssertFalse(evaluate(true, true).ownerVerified)
        preferences.allowOwnerAccess = true
        XCTAssertTrue(evaluate(true, true).ownerVerified)
        XCTAssertFalse(evaluate(true, false).ownerVerified)
        XCTAssertFalse(evaluate(true, true, passcode: false).ownerVerified)
        XCTAssertFalse(preferences.accepts("test.source"))
        XCTAssertTrue(PhoneScope.allCases.allSatisfy { preferences.reads[$0] == .ask })
        preferences.requiresPhone = false
        XCTAssertTrue(evaluate(true, false).conversationAllowed)
        XCTAssertFalse(evaluate(true, false).ownerVerified)
    }

    func testReadChoicesDoNotBleedAcrossScopesOrSurviveRevocation() {
        for scope in PhoneScope.allCases {
            var permissions = PhonePermissions()
            permissions.record(.once, for: scope)
            XCTAssertEqual(permissions[scope], .ask)
            permissions.record(.ongoing, for: scope)
            XCTAssertEqual(permissions[scope], .ongoing)
            permissions.record(.declined, for: scope)
            XCTAssertEqual(permissions[scope], .blocked)
            permissions.record(.ongoing, for: scope)
            XCTAssertEqual(permissions[scope], .blocked)
            permissions[scope] = .ask
            permissions.record(.timeout, for: scope)
            XCTAssertEqual(permissions[scope], .blocked)
            for other in PhoneScope.allCases where other != scope { XCTAssertEqual(permissions[other], .ask) }
        }
    }

    func testContactRefusalSurvivesAllSelectionChangesAndArchiveRoundTrip() throws {
        for result in [PhoneAnswer.declined, .timeout] {
            var preferences = PhonePreferences()
            preferences.reads.calls = .ongoing
            preferences.reads.notifications = .blocked
            preferences.selectContact("first")
            preferences.reads.record(result, for: .contacts)
            let expected = preferences.reads
            XCTAssertEqual(expected.contacts, .blocked)
            preferences.clearContacts()
            preferences.selectContact("second")
            preferences.removeContact("second")
            preferences.expireContactGrant()
            preferences.selectContact("third")
            preferences.reads.record(.ongoing, for: .contacts)
            let saved = try JSONEncoder().encode(preferences)
            let restored = try JSONDecoder().decode(PhonePreferences.self, from: saved)
            XCTAssertEqual(restored.reads, expected)
            XCTAssertEqual(restored.selectedContacts, ["third"])
        }
    }

    func testContactGrantExpiresOnRevocationOrSelectionExpansion() {
        var preferences = PhonePreferences()
        preferences.selectContact("first")
        preferences.reads.contacts = .ongoing
        preferences.selectContact("second")
        XCTAssertEqual(preferences.reads.contacts, .ask)
        preferences.reads.contacts = .ongoing
        preferences.removeContact("second")
        preferences.removeContact("first")
        XCTAssertEqual(preferences.reads.contacts, .ask)
        preferences.selectContact("first")
        preferences.reads.contacts = .ongoing
        preferences.clearContacts()
        preferences.selectContact("first")
        XCTAssertEqual(preferences.reads.contacts, .ask)
    }

    func testPendingLookupInvalidAfterAnyAuthorizationChange() {
        let ticket = UUID()
        let permit = PhoneLookupPermit(ticket: ticket, identifiers: ["one", "two"])
        XCTAssertTrue(permit.permits(ticket, allowed: ["two", "one"], authorized: true))
        XCTAssertFalse(permit.permits(ticket, allowed: ["one"], authorized: true))
        XCTAssertFalse(permit.permits(ticket, allowed: ["two", "one"], authorized: false))
        XCTAssertFalse(permit.permits(nil, allowed: ["two", "one"], authorized: true))
        XCTAssertFalse(permit.permits(UUID(), allowed: ["two", "one"], authorized: true))
    }

    func testChoiceBelongsToThisReviewAndNeedsExplicitSelection() throws {
        let first = PhoneChoice(destination: try XCTUnwrap(PhoneDestination("+12025550100")))
        let second = PhoneChoice(destination: try XCTUnwrap(PhoneDestination("+12025550101")))
        let outside = PhoneChoice(destination: try XCTUnwrap(PhoneDestination("+12025550102")))
        var review = PhoneReview(operation: .call(to: "test"), choices: [first, second], locked: true)
        XCTAssertFalse(review.permits(.dial(first), id: review.id))
        XCTAssertTrue(review.permits(.declined, id: review.id))
        review.locked = false
        XCTAssertFalse(review.permits(.once, id: review.id))
        XCTAssertFalse(review.permits(.ongoing, id: review.id))
        XCTAssertFalse(review.permits(.dial(first), id: UUID()))
        XCTAssertFalse(review.permits(.dial(outside), id: review.id))
        XCTAssertFalse(review.permits(.dial(second), id: review.id))
        let single = PhoneReview(operation: .call(to: "test"), choices: [second], locked: false)
        XCTAssertTrue(single.permits(.dial(second), id: single.id))
        XCTAssertFalse(single.permits(.dial(first), id: single.id))
        let local = PhoneReview(operation: nil, choices: [first, second], locked: false)
        XCTAssertTrue(local.permits(.dial(second), id: local.id))
        let overflow = PhoneReview(operation: .call(to: "test"), choices: Array(repeating: first, count: 9), locked: false)
        XCTAssertFalse(overflow.permits(.dial(first), id: overflow.id))
        let access = PhoneReview(operation: .contacts(query: "test"), choices: [], locked: false)
        XCTAssertTrue(access.permits(.once, id: access.id))
        XCTAssertTrue(access.permits(.ongoing, id: access.id))
        XCTAssertFalse(access.permits(.dial(first), id: access.id))
    }

    func testClockChangesNeverExtendApproval() {
        let wall = Date(timeIntervalSince1970: 1700000000)
        let instant = ContinuousClock.now
        let review = PhoneReview(operation: .notifications(limit: 20), choices: [], locked: false,
                                 created: wall, instant: instant)
        XCTAssertTrue(review.permits(.once, id: review.id, date: wall.addingTimeInterval(39),
                                     instant: instant.advanced(by: .seconds(39))))
        XCTAssertFalse(review.permits(.once, id: review.id, date: wall.addingTimeInterval(-600),
                                      instant: instant.advanced(by: .seconds(40))))
        XCTAssertFalse(review.permits(.once, id: review.id, date: wall.addingTimeInterval(40),
                                      instant: instant.advanced(by: .seconds(30))))
    }

    #if os(iOS)
    @MainActor func testOneImmediateStopOnRequiredPeerLossAndOnIndependentCall() throws {
        let bus = RoomBus()
        bus.link.owner = "fixture"
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.passcodeSet = true
        var archive = PhoneArchive(owner: "fixture")
        archive.preferences.requiresPhone = true
        archive.preferences.allowOwnerAccess = true
        let tablet = NearbyHandshake(role: .tablet, saved: nil)
        let phone = NearbyHandshake(role: .phone, saved: nil)
        archive.trust = try PhoneTrust(identity: tablet.accept(phone.hello).identity, routingHint: UUID(), lastProof: .now)
        var stops = 0
        var manualHangups = 0
        bus.enforcePhonePriority = { [weak bus] in
            XCTAssertTrue(bus?.phoneBusy == true || bus?.presenceAllowed == false)
            stops += 1
        }
        bus.endCall = { manualHangups += 1 }
        var calls = ObservedCalls()
        PhonePriority.apply(archive, liveProof: true, busy: false, to: bus)
        XCTAssertTrue(bus.presenceAllowed && bus.trustedDevicePresent)
        PhonePriority.apply(archive, liveProof: false, busy: false, to: bus)
        PhonePriority.apply(archive, liveProof: false, busy: false, to: bus)
        XCTAssertFalse(bus.presenceAllowed || bus.trustedDevicePresent)
        XCTAssertEqual(stops, 1)
        archive.preferences.requiresPhone = false
        PhonePriority.apply(archive, liveProof: false, busy: false, to: bus)
        XCTAssertTrue(bus.presenceAllowed)
        var ring = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
        for _ in 0..<2 {
            calls.receive(ring, now: .now)
            PhonePriority.apply(archive, liveProof: false, busy: calls.busy, to: bus)
        }
        XCTAssertEqual(stops, 2)
        calls.dismiss(ring.id)
        XCTAssertTrue(calls.busy)
        ring.connected = true
        calls.receive(ring, now: .now)
        PhonePriority.apply(archive, liveProof: false, busy: calls.busy, to: bus)
        ring.ended = true
        calls.receive(ring, now: .now)
        PhonePriority.apply(archive, liveProof: false, busy: calls.busy, to: bus)
        ring.ended = false
        XCTAssertFalse(calls.receive(ring, now: .now))
        PhonePriority.apply(archive, liveProof: false, busy: calls.busy, to: bus)
        XCTAssertFalse(bus.phoneBusy)
        XCTAssertFalse(bus.media.capturing)
        XCTAssertEqual(stops, 2)
        XCTAssertEqual(manualHangups, 0)
    }
    #endif
}
