#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import MusePad

final class MemoEditingTests: XCTestCase {
    @MainActor private func open(_ text: String = "First") -> (RoomController, MemoEditingSession) {
        let room = RoomController(installFeatures: { _, _ in })
        room.foreground = true
        room.bus.link.vaultAccess = .ready
        room.bus.link.status = .unpaired
        room.bus.passcodeSet = false
        room.bus.memo = text
        room.bus.saveMemo = { _ in XCTFail("Editing or cancelling must not write a memo") }
        room.present(.memo)
        let edit = MemoEditingSession()
        edit.reconcile(in: room)
        XCTAssertTrue(edit.acceptsInput(in: room))
        XCTAssertEqual(edit.text, text)
        return (room, edit)
    }

    @MainActor func testCancelAfterClearCanKeepEditingOrDiscardWithoutReplacingThePin() async throws {
        let (room, edit) = open()
        defer { room.phaseChanged(.background, protectedData: true) }
        let shown = try XCTUnwrap(edit.access)
        XCTAssertFalse(edit.blocksDismissal)
        edit.replace("", in: room)
        XCTAssertTrue(edit.blocksDismissal)
        edit.cancel(in: room)
        XCTAssertTrue(edit.confirmingDiscard)
        XCTAssertEqual(room.memoAccess, shown)
        edit.replace("Blocked", in: room)
        await edit.save(in: room)
        XCTAssertEqual(edit.text, "")
        edit.confirmingDiscard = false // Keep editing.
        edit.replace("別の案", in: room)
        XCTAssertEqual(edit.text, "別の案")
        edit.cancel(in: room)
        XCTAssertTrue(edit.confirmingDiscard)
        edit.discard(shown, in: room)
        XCTAssertNil(room.overlay)
        XCTAssertEqual(room.bus.memo, "First")
    }

    @MainActor func testUnchangedAndRestoredTextCancelImmediately() {
        for changed in [true, false] {
            let (room, edit) = open()
            defer { room.phaseChanged(.background, protectedData: true) }
            if changed {
                edit.replace("First ", in: room)
                XCTAssertTrue(edit.blocksDismissal)
                edit.replace("First", in: room)
            }
            XCTAssertFalse(edit.blocksDismissal)
            edit.cancel(in: room)
            XCTAssertFalse(edit.confirmingDiscard)
            XCTAssertNil(room.overlay)
            XCTAssertEqual(room.bus.memo, "First")
        }
    }

    @MainActor func testAProtectedInterruptionKeepsTheOriginalComparisonAndTheExactDraft() async {
        let (room, edit) = open("")
        defer { room.phaseChanged(.background, protectedData: true) }
        let line = "予定\n<見本>"
        let draft = line + String(repeating: "🌸", count: 200 - line.count)
        edit.replace(draft + "超過", in: room)
        XCTAssertEqual(edit.text, draft)
        XCTAssertEqual(edit.text.count, 200)
        room.phaseChanged(.inactive, protectedData: true)
        edit.reconcile(in: room)
        edit.replace("", in: room)
        edit.cancel(in: room)
        await edit.save(in: room)
        XCTAssertEqual(edit.text, draft)
        XCTAssertFalse(edit.confirmingDiscard)
        // An update while the editor is shielded must not overwrite input
        // or change the reference text used by the dismissal guard.
        room.bus.memo = draft
        room.phaseChanged(.active, protectedData: true)
        edit.reconcile(in: room)
        XCTAssertTrue(edit.acceptsInput(in: room))
        XCTAssertTrue(edit.blocksDismissal)
        XCTAssertEqual(edit.text, draft)
    }

    @MainActor func testSaveGuardsAgainstReentryAndKeepsTheDraftForRetry() async {
        let (room, edit) = open()
        defer { room.phaseChanged(.background, protectedData: true) }
        edit.replace("Next", in: room)
        var attempts = [String]()
        room.bus.saveMemo = { [weak room] text in
            let room = try XCTUnwrap(room)
            attempts.append(text)
            XCTAssertTrue(edit.saving)
            XCTAssertTrue(edit.blocksDismissal)
            if attempts.count == 1 {
                edit.cancel(in: room)
                edit.replace("Late input", in: room)
                await edit.save(in: room)
                throw RoomFailure("Test write failure")
            }
            room.bus.memo = text
        }
        await edit.save(in: room)
        XCTAssertEqual(attempts, ["Next"])
        XCTAssertEqual(room.overlay, .memo)
        XCTAssertEqual(room.bus.memo, "First")
        XCTAssertEqual(edit.text, "Next")
        XCTAssertTrue(edit.failed)
        XCTAssertTrue(edit.acceptsInput(in: room))
        XCTAssertTrue(edit.blocksDismissal)
        await edit.save(in: room)
        XCTAssertEqual(attempts, ["Next", "Next"])
        XCTAssertEqual(room.bus.memo, "Next")
        XCTAssertNil(room.overlay)
        XCTAssertNil(edit.access)
        XCTAssertTrue(edit.text.isEmpty)
    }

    @MainActor func testLateSaveCompletionCannotCloseOrPresentAnErrorInTheNextEditor() async throws {
        let (room, edit) = open()
        defer { room.phaseChanged(.background, protectedData: true) }
        let previous = try XCTUnwrap(edit.access)
        room.bus.saveMemo = { [weak room] _ in
            let room = try XCTUnwrap(room)
            // Even an untouched draft must stay open while a write is pending.
            XCTAssertTrue(edit.blocksDismissal)
            room.closeOverlay()
            room.present(.memo)
        }
        await edit.save(in: room)
        let next = try XCTUnwrap(room.memoAccess)
        XCTAssertNotEqual(next, previous)
        XCTAssertNil(edit.access)
        XCTAssertTrue(edit.text.isEmpty)
        XCTAssertFalse(edit.failed)
    }

    @MainActor func testForcedDismissalRetiresPendingDiscardAndRejectsStaleActions() async throws {
        enum Exit: CaseIterable { case background, lock, registration, owner, timeout }
        for exit in Exit.allCases {
            let (room, edit) = open()
            defer { room.phaseChanged(.background, protectedData: true) }
            let shown = try XCTUnwrap(edit.access)
            edit.replace("Pending", in: room)
            edit.cancel(in: room)
            XCTAssertTrue(edit.confirmingDiscard)
            switch exit {
            case .background: room.phaseChanged(.background, protectedData: true)
            case .lock: room.protectionLost()
            case .registration:
                room.bus.link.vaultAccess = .locked
                room.sync()
            case .owner: room.bus.discardOwner()
            case .timeout:
                room.expireReview(.sheet(shown.session), at: try XCTUnwrap(room.reviewTimer.deadline))
            }
            XCTAssertNil(room.overlay)
            edit.reconcile(in: room)
            XCTAssertNil(edit.access)
            XCTAssertTrue(edit.text.isEmpty)
            XCTAssertFalse(edit.confirmingDiscard)
            room.bus.link.vaultAccess = .ready
            room.phaseChanged(.active, protectedData: true)
            if room.resting != .awake { room.wake() }
            room.present(.memo)
            let fresh = try XCTUnwrap(room.memoAccess)
            XCTAssertNotEqual(fresh, shown)
            edit.reconcile(in: room)
            XCTAssertNil(edit.access)
            edit.discard(shown, in: room)
            edit.cancel(in: room)
            await edit.save(in: room)
            XCTAssertEqual(room.memoAccess, fresh)
        }
    }

    @MainActor func testMemoActionsFitACompactWidthInEveryDisplayLanguage() {
        for language in CabinLanguage.allCases {
            for type in [DynamicTypeSize.large, .xxxLarge, .accessibility5] {
                let actions = MemoEditorActions(language: language, cancel: {}, save: {})
                    .environment(\.dynamicTypeSize, type)
                let host = UIHostingController(rootView: actions)
                host.safeAreaRegions = []
                let size = host.sizeThatFits(in: CGSize(width: 320, height: 340))
                XCTAssertLessThanOrEqual(size.width, 320.5)
                XCTAssertGreaterThanOrEqual(size.height, type.isAccessibilitySize ? 96 : 44)
                XCTAssertLessThanOrEqual(size.height, 340.5)
            }
        }
    }
}
#endif
