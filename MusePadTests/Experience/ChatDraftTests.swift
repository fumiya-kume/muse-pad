#if os(iOS)
import XCTest
@testable import MusePad

final class ChatDraftTests: XCTestCase {
    @MainActor private func chat() -> RoomController {
        let room = RoomController()
        room.foreground = true
        room.bus.link.owner = "original"
        room.bus.link.vaultAccess = .ready
        room.bus.link.status = .ready
        room.move(to: .chat)
        XCTAssertFalse(room.bus.presenceAllowed)
        XCTAssertNil(room.draftDestination)
        PhonePriority.apply(PhoneArchive(owner: "original"), liveProof: false, busy: false, to: room.bus)
        XCTAssertTrue(room.bus.presenceAllowed)
        return room
    }

    @MainActor func testJapaneseCompositionProtectsTheEditorAcrossAnIdleIntervalAndRotation() throws {
        let room = chat()
        let target = try XCTUnwrap(room.draftDestination)
        let first = UUID()
        let second = UUID()
        XCTAssertNotNil(room.idleDeadline)
        room.editorChanged(first, destination: target, active: true)
        XCTAssertTrue(room.protecting)
        XCTAssertNil(room.idleDeadline)
        room.bus.widgets = [RoomWidget(id: "agenda", name: "agenda")]
        room.bus.scheduledWidget = "agenda"
        room.scheduleChanged(at: Date().addingTimeInterval(65))
        XCTAssertFalse(room.bus.showWidget("agenda", 10))
        XCTAssertEqual(room.bus.panel, .chat)
        room.editDraft("あしたのよてい", for: target)
        room.editorChanged(second, destination: target, active: true)
        room.editorChanged(first, destination: target, active: false)
        XCTAssertTrue(room.editingDraft)
        room.editDraft("明日の予定", for: target)
        XCTAssertEqual(room.draft(for: target)?.text, "明日の予定")
        room.editorChanged(second, destination: target, active: false)
        XCTAssertFalse(room.protecting)
        let before = try XCTUnwrap(room.idleDeadline)
        room.editDraft("明日の予定は？", for: target)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(room.idleDeadline), before)
        room.move(to: .center)
        room.move(to: .chat)
        XCTAssertEqual(room.draft(for: target)?.text, "明日の予定は？")
    }

    @MainActor func testPresenceAndChatBoundariesDoNotLeakDraftsOrAcceptAnOldAcknowledgement() throws {
        let room = chat()
        let first = try XCTUnwrap(room.draftDestination)
        room.editDraft("一つ目", for: first)
        let old = try XCTUnwrap(room.draft(for: first))
        room.editorChanged(UUID(), destination: first, active: true)
        room.bus.presenceAllowed = false
        room.reconcileDrafts()
        XCTAssertNil(room.draftDestination)
        XCTAssertNil(room.draft(for: first))
        XCTAssertFalse(room.editingDraft)
        room.editDraft("unapproved", for: first)
        room.bus.presenceAllowed = true
        XCTAssertEqual(room.draft(for: first), old)
        room.bus.link.selection = "Second"
        let second = try XCTUnwrap(room.draftDestination)
        XCTAssertNil(room.draft(for: first))
        XCTAssertNil(room.draft(for: second))
        room.editDraft("二つ目", for: second)
        room.bus.link.selection = first.name
        room.editDraft(old.text, for: first)
        room.sentDraft(old, for: first)
        let revised = try XCTUnwrap(room.draft(for: first))
        XCTAssertNotEqual(revised, old)
        room.sentDraft(revised, for: first)
        XCTAssertNil(room.draft(for: first))
        room.bus.link.selection = second.name
        XCTAssertEqual(room.draft(for: second)?.text, "二つ目")
    }

    @MainActor func testLockedRegistrationTemporarilyHidesDraftAndRejectsEditorChanges() throws {
        let room = chat()
        let original = try XCTUnwrap(room.draftDestination)
        room.editDraft("In progress", for: original)
        for access in [LinkVaultAccess.checking, .locked, .corrupt] {
            room.bus.link.vaultAccess = access
            room.reconcileDrafts()
            XCTAssertNil(room.draftDestination)
            XCTAssertNil(room.draft(for: original))
            room.editDraft("Stale input", for: original)
        }
        room.bus.link.vaultAccess = .ready
        XCTAssertEqual(room.draft(for: original)?.text, "In progress")
    }

    @MainActor func testRecoveredNamesAndRecreatedThreadsDoNotAcquireOldDrafts() throws {
        let room = chat()
        room.bus.link.selection = "Quiet"
        room.bus.link.selectionID = UUID()
        let original = try XCTUnwrap(room.draftDestination)
        room.editDraft("private", for: original)
        let old = try XCTUnwrap(room.draft(for: original))
        room.bus.link.selectionID = UUID()
        let renamed = try XCTUnwrap(room.draftDestination)
        XCTAssertNotEqual(original, renamed)
        XCTAssertNil(room.draft(for: renamed))
        room.bus.link.chatStorage = .damaged
        room.bus.link.chatGeneration &+= 1
        room.reconcileDrafts()
        XCTAssertNil(room.draftDestination)
        room.bus.link.selectionID = original.thread
        room.bus.link.chatStorage = .ready
        let repaired = try XCTUnwrap(room.draftDestination)
        XCTAssertNotEqual(original, repaired)
        XCTAssertNil(room.draft(for: repaired))
        room.editDraft("stale", for: original)
        room.editDraft("fresh", for: repaired)
        room.sentDraft(old, for: original)
        XCTAssertEqual(room.draft(for: repaired)?.text, "fresh")
    }

    @MainActor func testChangedAndRepairedOwnersRejectPriorEditorCallbacks() throws {
        let room = chat()
        let previous = try XCTUnwrap(room.draftDestination)
        room.editDraft("private", for: previous)
        room.bus.link.owner = "other"
        PhonePriority.apply(PhoneArchive(owner: "other"), liveProof: false, busy: false, to: room.bus)
        XCTAssertNil(room.draft(for: previous))
        room.reconcileDrafts()
        let replacement = try XCTUnwrap(room.draftDestination)
        XCTAssertNil(room.draft(for: replacement))
        room.bus.link.owner = previous.owner
        PhonePriority.apply(PhoneArchive(owner: previous.owner), liveProof: false, busy: false, to: room.bus)
        room.reconcileDrafts()
        room.editDraft("stale", for: previous)
        let fresh = try XCTUnwrap(room.draftDestination)
        XCTAssertNotEqual(fresh, previous)
        XCTAssertNil(room.draft(for: fresh))
    }
}
#endif
