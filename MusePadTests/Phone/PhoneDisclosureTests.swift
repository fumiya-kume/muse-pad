import Foundation
import XCTest
@testable import MusePad

final class PhoneDisclosureTests: XCTestCase {
    private func context(_ date: Date) -> PhoneReadPermit.State {
        var prefs = PhonePreferences()
        prefs.selectedContacts = ["selected"]
        var history = PhoneHistory()
        let time = date.addingTimeInterval(1 - PhoneHistory.maximumAge)
        history.record(.init(id: UUID(), time: time, title: "sample", message: "local", bundleID: "unit"), now: date)
        history.record(.init(id: UUID(), outgoing: false, connected: true, held: false, ended: true), now: time)
        return .init(ticket: UUID(), owner: "test-owner", recipient: UUID(), preferences: prefs, history: history,
                     passcode: true, trusted: true, nearby: true)
    }

    func testOnlyUnchangedUnexpiredRecordsFromTheQuestionCanBeApproved() throws {
        let now = Date.now
        let original = context(now).history
        for scope in [PhoneScope.calls, .notifications] {
            XCTAssertTrue(original.matches(original, for: scope, at: now))
            XCTAssertFalse(original.matches(original, for: scope, at: now.addingTimeInterval(1)))
        }
        for source in ["unit", "different"] {
            var changed = original
            let note = PhoneNotice(id: UUID(), time: now, title: "sample", message: "new", bundleID: source)
            changed.record(note, now: now)
            XCTAssertFalse(original.matches(changed, for: .notifications, at: now))
            XCTAssertTrue(original.matches(changed, for: .calls, at: now))
            changed.eraseNotices()
            XCTAssertFalse(original.matches(changed, for: .notifications, at: now))
        }
        var calls = original
        let id = try XCTUnwrap(calls.calls.first?.id)
        calls.record(.init(id: id, outgoing: true, connected: true, held: false, ended: true), now: now)
        XCTAssertFalse(original.matches(calls, for: .calls, at: now))
        XCTAssertTrue(original.matches(calls, for: .notifications, at: now))
        calls.eraseCalls()
        XCTAssertFalse(original.matches(calls, for: .calls, at: now))
    }

    func testEveryReadDependsOnTheOriginalOwnerTrustTicketScopeAndTwoClocks() throws {
        let date = Date.now
        let instant = ContinuousClock.now
        let original = context(date)
        let operations: [PhoneOperation] = [.calls(kind: nil, query: nil, limit: 1),
                                            .notifications(limit: 1), .contacts(query: "test"),
                                            .lightNow, .lightLog, .nearby, .nearbyLog]
        for request in operations {
            let scope = try XCTUnwrap(request.readScope)
            let review = PhoneReview(operation: request, choices: [], locked: false, created: date, instant: instant)
            let permit = PhoneReadPermit(state: original, scope: scope, review: review, approvedOnce: true)
            func allows(_ state: PhoneReadPermit.State) -> Bool {
                permit.permits(state, admitted: true, contactsAllowed: true, date: date, instant: instant)
            }
            XCTAssertTrue(allows(original))
            let missing = PhoneReadPermit(state: original, scope: scope, review: review, approvedOnce: false)
            XCTAssertFalse(missing.permits(original, admitted: true, contactsAllowed: true, date: date, instant: instant))
            var changed = original
            changed.ticket = nil
            XCTAssertFalse(allows(changed))
            changed = original
            changed.ticket = UUID()
            XCTAssertFalse(allows(changed))
            changed = original
            changed.owner = "other"
            XCTAssertFalse(allows(changed))
            changed = original
            changed.recipient = UUID()
            XCTAssertFalse(allows(changed))
            changed = original
            changed.nearby = false
            XCTAssertFalse(allows(changed))
            changed = original
            changed.trusted = false
            XCTAssertFalse(allows(changed))
            changed = original
            changed.preferences.reads[scope] = .blocked
            XCTAssertFalse(allows(changed))
            changed = original
            changed.preferences.reads[scope] = .ongoing
            let ongoing = PhoneReadPermit(state: changed, scope: scope, review: review, approvedOnce: false)
            XCTAssertTrue(ongoing.permits(changed, admitted: true, contactsAllowed: true, date: date, instant: instant))
            XCTAssertFalse(ongoing.permits(original, admitted: true, contactsAllowed: true, date: date, instant: instant))
            XCTAssertFalse(permit.permits(original, admitted: false, contactsAllowed: true, date: date, instant: instant))
            let total = request == .nearby ? 60 : (scope == .light || scope == .proximity ? 50 : 40)
            XCTAssertFalse(review.permits(.ongoing, id: review.id, date: review.deadline, instant: instant))
            XCTAssertFalse(review.permits(.once, id: review.id, date: date, instant: review.limit))
            XCTAssertFalse(permit.permits(original, admitted: true, contactsAllowed: true,
                                          date: date.addingTimeInterval(Double(total)), instant: instant))
            XCTAssertFalse(permit.permits(original, admitted: true, contactsAllowed: true, date: date,
                                          instant: instant.advanced(by: .seconds(total))))
            changed = original
            switch scope {
            case .contacts:
                changed.preferences.selectedContacts = ["another"]
                XCTAssertFalse(permit.permits(original, admitted: true, contactsAllowed: false, date: date, instant: instant))
            case .calls: changed.history.eraseCalls()
            case .notifications: changed.history.eraseNotices()
            case .light, .proximity: changed.preferences.recordsEnvironment = false
            }
            XCTAssertFalse(allows(changed))
            if scope == .notifications || scope == .calls {
                XCTAssertFalse(permit.permits(original, admitted: true, contactsAllowed: true,
                                              date: date.addingTimeInterval(1), instant: instant))
            }
        }
    }

    @MainActor func testLocalReplyChecksAgainAfterSuspendedLookupAndRetiresOnce() async {
        var active = true
        var retired = 0
        let reply = RoomReply(["private": "sample"], authorized: { active }, revalidate: {
            await Task.yield()
            active = false
            return true
        }, retire: { retired += 1 })
        let command = RoomCommand(protected: "phone.contacts", "Test") { _ in reply }
        do { _ = try await command.run([:]); XCTFail("Revoked payload escaped") }
        catch { XCTAssertEqual((error as? RoomFailure)?.reason, "Result unavailable") }
        active = true
        reply.finish()
        XCTAssertFalse(reply.authorized)
        XCTAssertEqual(retired, 1)
    }
}
