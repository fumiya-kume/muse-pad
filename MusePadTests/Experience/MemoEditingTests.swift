#if os(iOS)
import Combine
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
        let first = try XCTUnwrap(edit.discardQuestion)
        edit.keepEditing(first, in: room)
        XCTAssertTrue(edit.acceptsInput(in: room))
        XCTAssertEqual(edit.text, "")
        edit.replace("別の案", in: room)
        XCTAssertEqual(edit.text, "別の案")
        edit.cancel(in: room)
        XCTAssertTrue(edit.confirmingDiscard)
        let second = try XCTUnwrap(edit.discardQuestion)
        XCTAssertNotEqual(first.id, second.id)
        edit.discard(second, in: room)
        XCTAssertNil(edit.discardQuestion)
        XCTAssertNil(room.overlay)
        XCTAssertEqual(room.bus.memo, "First")
    }

    @MainActor func testOldDiscardCannotCloseANewDraftOrAnswerANewQuestionInTheSameEditor() throws {
        let (room, edit) = open()
        defer { room.phaseChanged(.background, protectedData: true) }
        edit.replace("下書き", in: room)
        edit.cancel(in: room)
        let previous = try XCTUnwrap(edit.discardQuestion)
        // Keep, the keyboard cancel shortcut and VoiceOver Escape share this action.
        edit.keepEditing(previous, in: room)
        edit.replace("別の下書き", in: room)
        edit.discard(previous, in: room)
        XCTAssertTrue(edit.acceptsInput(in: room))
        XCTAssertEqual(room.memoAccess, previous.access)
        XCTAssertEqual(edit.text, "別の下書き")
        edit.cancel(in: room)
        let current = try XCTUnwrap(edit.discardQuestion)
        XCTAssertEqual(previous.access, current.access)
        XCTAssertNotEqual(previous.id, current.id)
        edit.keepEditing(previous, in: room)
        edit.discard(previous, in: room)
        XCTAssertEqual(edit.discardQuestion, current)
        XCTAssertEqual(room.memoAccess, current.access)
        XCTAssertTrue(edit.blocksDismissal)
        edit.keepEditing(current, in: room)
        XCTAssertTrue(edit.acceptsInput(in: room))
        XCTAssertEqual(edit.text, "別の下書き")
        XCTAssertEqual(room.bus.memo, "First")
    }

    @MainActor func testProtectedInterruptionRejectsBothAnswersAndPreservesTheQuestion() throws {
        let (room, edit) = open()
        defer { room.phaseChanged(.background, protectedData: true) }
        edit.replace("未保存", in: room)
        edit.cancel(in: room)
        let pending = try XCTUnwrap(edit.discardQuestion)
        room.phaseChanged(.inactive, protectedData: true)
        edit.reconcile(in: room)
        XCTAssertNil(room.memoAccess)
        edit.keepEditing(pending, in: room)
        edit.discard(pending, in: room)
        XCTAssertEqual(room.overlay, .memo)
        XCTAssertEqual(edit.discardQuestion, pending)
        XCTAssertTrue(edit.blocksDismissal)
        room.phaseChanged(.active, protectedData: true)
        edit.reconcile(in: room)
        XCTAssertEqual(room.memoAccess, pending.access)
        edit.keepEditing(pending, in: room)
        XCTAssertTrue(edit.acceptsInput(in: room))
        XCTAssertEqual(edit.text, "未保存")
        XCTAssertEqual(room.bus.memo, "First")
    }

    @MainActor func testInputPublishesOncePerChangeAndReturnsTheLengthLimitToTheEditor() {
        let (room, edit) = open("")
        defer { room.phaseChanged(.background, protectedData: true) }
        var updates = 0
        let subscription = edit.objectWillChange.sink { _ in updates += 1 }
        defer { subscription.cancel() }
        edit.replace("", in: room)
        XCTAssertEqual(updates, 0)
        edit.replace("が", in: room)
        edit.replace("が", in: room)
        XCTAssertEqual(updates, 1)
        let decomposed = "か\u{3099}"
        edit.replace(decomposed, in: room)
        XCTAssertEqual(updates, 2)
        XCTAssertTrue(edit.text.utf8.elementsEqual(decomposed.utf8))
        let limit = String(repeating: "🌸", count: 200)
        edit.replace(limit, in: room)
        XCTAssertEqual(updates, 3)
        edit.replace(limit + "超過", in: room)
        XCTAssertEqual(updates, 4)
        XCTAssertEqual(edit.text, limit)
        edit.replace(limit, in: room)
        XCTAssertEqual(updates, 4)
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
            let pending = try XCTUnwrap(edit.discardQuestion)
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
            edit.keepEditing(pending, in: room)
            edit.discard(pending, in: room)
            edit.cancel(in: room)
            await edit.save(in: room)
            XCTAssertEqual(room.memoAccess, fresh)
        }
    }

    @MainActor func testDiscardPromptWrapsInEveryDisplayLanguageAtCompactWidth() {
        for language in CabinLanguage.allCases {
            for type in [DynamicTypeSize.large, .accessibility1, .accessibility5] {
                let prompt = MemoDiscardPrompt(language: language, keepEditing: {}, discard: {})
                    .environment(\.dynamicTypeSize, type)
                let host = UIHostingController(rootView: prompt)
                host.safeAreaRegions = []
                // A 320-point sheet with 20 points of padding on each side.
                // The question and both answers may scroll at large sizes.
                let size = host.sizeThatFits(in: CGSize(width: 280, height: 1800))
                XCTAssertLessThanOrEqual(size.width, 280.5)
                XCTAssertGreaterThan(size.height, 44 + 16 + 44)
            }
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
