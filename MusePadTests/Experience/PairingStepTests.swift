#if os(iOS)
import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import MusePad

final class PairingStepTests: XCTestCase {
    @MainActor func testDeletingInTheProtectedFieldDoesNotEditOrDuplicateTheFixedPrefix() {
        let prefix = EnrollmentInput.prefix
        var value = prefix
        // Start empty, then type every partial prefix as actual body text.
        // Deleting it must monotonically return to five and stay there.
        for length in 0...prefix.count {
            let body = String(prefix.prefix(length))
            value = PairingSteps.revisedEntry(body, replacing: value)
            XCTAssertEqual(EnrollmentInput.count(value), prefix.count + length)
            for _ in 0..<(length + 3) {
                let before = EnrollmentInput.count(value)
                let raw = String(PairingSteps.editableEntry(value).dropLast())
                value = PairingSteps.revisedEntry(raw, replacing: value)
                XCTAssertEqual(EnrollmentInput.count(value), max(prefix.count, before - 1))
                XCTAssertNil(EnrollmentInput.token(value))
            }
            XCTAssertTrue(PairingSteps.editableEntry(value).isEmpty)
            XCTAssertTrue(value == prefix)
        }
        let edited = PairingSteps.revisedEntry("bad", replacing: value)
        XCTAssertEqual(EnrollmentInput.count(edited), 8)
        XCTAssertTrue(PairingSteps.revisedEntry("", replacing: edited) == prefix)
    }

    @MainActor func testProtectedEditorAcceptsAWholePasteOrContinuationWithoutRepairingInvalidInput() {
        let prefix = EnrollmentInput.prefix
        let body = LinkWire.url64(Data(repeating: 0, count: 32))
        let whole = prefix + body
        for raw in [body, whole, " \n" + whole + "\t ", " \t" + body + "\n"] {
            let value = PairingSteps.revisedEntry(raw, replacing: prefix)
            XCTAssertEqual(EnrollmentInput.count(value), 48)
            XCTAssertTrue(EnrollmentInput.token(value) == whole)
            XCTAssertTrue(PairingSteps.editableEntry(value) == body)
        }
        let startsSame = prefix + String(body.dropFirst(prefix.count))
        let continued = PairingSteps.revisedEntry(startsSame, replacing: prefix)
        XCTAssertTrue(EnrollmentInput.token(continued) == prefix + startsSame)
        for raw in [String(whole.dropLast()) + "!", String(repeating: "!", count: 48)] {
            let invalid = PairingSteps.revisedEntry(raw, replacing: prefix)
            XCTAssertEqual(EnrollmentInput.count(invalid), 48)
            XCTAssertNil(EnrollmentInput.token(invalid))
        }
        for raw in [body + "X", whole + "X", whole + whole, prefix + whole] {
            let invalid = PairingSteps.revisedEntry(raw, replacing: prefix)
            XCTAssertGreaterThan(EnrollmentInput.count(invalid), 48)
            XCTAssertNil(EnrollmentInput.token(invalid))
        }
        let corrected = PairingSteps.revisedEntry(whole, replacing: prefix + "bad")
        XCTAssertTrue(EnrollmentInput.token(corrected) == whole)
    }

    @MainActor func testSelectAllCorrectionCountsTheNewWholeOrContinuationAndRejectsMalformedPastes() {
        var value = EnrollmentInput.prefix
        let input = PairingTokenField(prompt: "Private",
                                      value: Binding(get: { value }, set: { value = $0 }),
                                      editing: .constant(false), submit: { XCTFail("Editing must not submit") })
        let coordinator = input.makeCoordinator()
        let field = input.makeField(coordinator: coordinator)
        XCTAssertTrue(field.isSecureTextEntry)
        XCTAssertTrue(field.delegate === coordinator)
        XCTAssertEqual(field.accessibilityIdentifier, "setup.token")
        XCTAssertEqual(field.accessibilityLabel, "Private")
        XCTAssertEqual(field.keyboardType, .asciiCapable)
        XCTAssertEqual(field.autocorrectionType, .no)
        XCTAssertEqual(field.returnKeyType, .done)
        func replaceSelection(with replacement: String) {
            let all = NSRange(location: 0, length: field.text?.utf16.count ?? 0)
            XCTAssertTrue(coordinator.textField(field, shouldChangeCharactersIn: all, replacementString: replacement))
            field.text = replacement
            field.sendActions(for: .editingChanged)
        }
        let body = LinkWire.url64(Data(repeating: 0, count: 32))
        let prefix = EnrollmentInput.prefix
        for incorrect in ["MGST_" + body, "wrong" + body, String(repeating: "!", count: 48)] {
            replaceSelection(with: "bad")
            XCTAssertEqual(EnrollmentInput.count(value), 8)
            XCTAssertTrue(EnrollmentInput.token(value) == nil)
            replaceSelection(with: " \t" + incorrect + "\n")
            XCTAssertEqual(EnrollmentInput.count(value), 48)
            XCTAssertTrue(field.text == incorrect)
            XCTAssertTrue(EnrollmentInput.token(value) == nil)
            replaceSelection(with: " \n" + body + "\t ")
            XCTAssertEqual(EnrollmentInput.count(value), 48)
            XCTAssertTrue(EnrollmentInput.token(value) == prefix + body)
            XCTAssertTrue(field.text == body)
            replaceSelection(with: incorrect)
            replaceSelection(with: String(body.dropLast()) + "!")
            XCTAssertEqual(EnrollmentInput.count(value), 48)
            XCTAssertTrue(EnrollmentInput.token(value) == nil)
            replaceSelection(with: incorrect + "X")
            XCTAssertEqual(EnrollmentInput.count(value), 49)
            XCTAssertTrue(EnrollmentInput.token(value) == nil)
            replaceSelection(with: "")
            XCTAssertEqual(EnrollmentInput.count(value), 5)
        }
    }

    @MainActor func testDiscardAfterCorrectionClearsTheDraftAndRejectsLateFieldEvents() {
        var draft = PairingTokenDraft()
        let session = draft.id
        var submits = 0
        let input = PairingTokenField(
            prompt: "Private",
            value: Binding(get: { draft.value }, set: { draft.value = $0 }),
            editing: Binding(get: { draft.editing }, set: { draft.editing = $0 }),
            submit: { submits += 1; draft.editing = false },
            current: { draft.id == session })
        let editor = input.makeCoordinator()
        let field = input.makeField(coordinator: editor)
        defer { PairingTokenField.dismantleUIView(field, coordinator: editor) }
        editor.textFieldDidBeginEditing(field)
        XCTAssertTrue(draft.editing)
        XCTAssertFalse(draft.hasInput)
        XCTAssertFalse(draft.canSave)
        let range = NSRange(location: 0, length: 0)
        XCTAssertTrue(editor.textField(field, shouldChangeCharactersIn: range, replacementString: "bad"))
        field.text = "bad"
        field.sendActions(for: .editingChanged)
        XCTAssertEqual(EnrollmentInput.count(draft.value), 8)
        XCTAssertTrue(draft.hasInput)
        XCTAssertTrue(draft.canSave)
        XCTAssertNil(EnrollmentInput.token(draft.value))
        XCTAssertFalse(editor.textFieldShouldReturn(field))
        XCTAssertEqual(submits, 1)
        XCTAssertFalse(draft.editing)
        editor.textFieldDidBeginEditing(field)
        XCTAssertTrue(draft.editing)
        XCTAssertTrue(editor.textField(field, shouldChangeCharactersIn: NSRange(location: 3, length: 0),
                                       replacementString: "x"))
        let controls = PairingTokenControls(count: 8, valid: false, hasInput: draft.hasInput,
                                            canSave: draft.canSave, save: { XCTFail("Discard cannot save") },
                                            cancel: { _ = draft.discard(session) })
        controls.cancel()
        XCTAssertNotEqual(draft.id, session)
        XCTAssertFalse(draft.editing)
        XCTAssertFalse(draft.hasInput)
        XCTAssertFalse(draft.canSave)
        XCTAssertEqual(EnrollmentInput.count(draft.value), 5)
        XCTAssertTrue(PairingSteps.editableEntry(draft.value).isEmpty)

        // Events queued by the software keyboard may outlive the removed row.
        field.text = "badx"
        field.sendActions(for: .editingChanged)
        editor.textFieldDidBeginEditing(field)
        XCTAssertFalse(editor.textFieldShouldReturn(field))
        XCTAssertFalse(editor.textField(field, shouldChangeCharactersIn: range, replacementString: "x"))
        XCTAssertEqual(submits, 1)
        XCTAssertFalse(draft.editing)
        XCTAssertEqual(EnrollmentInput.count(draft.value), 5)
        XCTAssertFalse(draft.canSave)

        draft.value = EnrollmentInput.prefix + "new"
        draft.editing = true
        controls.cancel()
        editor.textFieldDidEndEditing(field)
        XCTAssertTrue(draft.editing)
        XCTAssertEqual(EnrollmentInput.count(draft.value), 8)
        XCTAssertTrue(draft.canSave)
    }

    @MainActor func testDiscardInvalidatesPendingVerificationWithoutRemovingASavedToken() {
        let link = savedToken()
        var draft = PairingTokenDraft()
        XCTAssertTrue(draft.canContinue(in: link))
        XCTAssertFalse(draft.canContinue(in: RoomLinkState()))
        let token = EnrollmentInput.prefix + LinkWire.url64(Data(repeating: 0, count: 32))
        draft.value = token
        XCTAssertTrue(EnrollmentInput.token(draft.value) != nil)
        let check = UUID()
        draft.checking = check
        XCTAssertTrue(draft.accepts(check, token: token))
        XCTAssertFalse(draft.canContinue(in: link))
        XCTAssertFalse(draft.canSave)
        XCTAssertTrue(draft.hasInput)
        let session = draft.id
        XCTAssertTrue(draft.discard(session))
        XCTAssertNil(draft.checking)
        XCTAssertFalse(draft.discard(session))
        XCTAssertFalse(draft.hasInput)
        XCTAssertFalse(draft.canSave)
        XCTAssertEqual(EnrollmentInput.count(draft.value), 5)
        XCTAssertTrue(draft.canContinue(in: link))
        XCTAssertFalse(draft.canContinue(in: RoomLinkState()))
        XCTAssertFalse(draft.accepts(check, token: token))
        draft.value = token
        draft.checking = UUID()
        XCTAssertFalse(draft.accepts(check, token: token))
        XCTAssertFalse(draft.canContinue(in: link))
    }

    @MainActor func testTokenActionsFitNarrowLandscapeAndLargeTypeAcrossAllFourLanguages() {
        XCTAssertTrue(PairingSteps.inlineCorrection(height: 320, textSize: .large))
        XCTAssertTrue(PairingSteps.inlineCorrection(height: 768, textSize: .accessibility5))
        XCTAssertFalse(PairingSteps.inlineCorrection(height: 694, textSize: .large))
        for language in CabinLanguage.allCases {
            for (width, type) in [(CGFloat(500), DynamicTypeSize.large), (CGFloat(220), DynamicTypeSize.accessibility5)] {
                @MainActor func measure(_ entered: Bool) -> CGSize {
                    let row = PairingTokenControls(count: entered ? 8 : 5, valid: false, hasInput: entered,
                                                   canSave: entered, save: {}, cancel: {}, language: language)
                    let host = UIHostingController(rootView: row.environment(\.dynamicTypeSize, type))
                    host.safeAreaRegions = []
                    let size = host.sizeThatFits(in: CGSize(width: width, height: 1600))
                    XCTAssertGreaterThan(size.width, 0, language.rawValue)
                    XCTAssertLessThanOrEqual(size.width, width + 0.5, language.rawValue)
                    XCTAssertGreaterThanOrEqual(size.height, 44, language.rawValue)
                    return size
                }
                let initial = measure(false)
                let typing = measure(true)
                XCTAssertGreaterThanOrEqual(typing.height - initial.height, 54, language.rawValue)
            }
        }
    }

    @MainActor func testDeletingMalformedWholeTo43NeverSuppliesAPrefixWithoutAWholeReplacement() {
        // The final 43 letters would be a valid continuation if selected and
        // pasted anew. Removing one or several letters is a different edit.
        let prefix = EnrollmentInput.prefix
        let letters = String(repeating: "A", count: 48)
        let original = PairingSteps.revisedEntry(letters, replacing: prefix + "bad")
        XCTAssertEqual(EnrollmentInput.count(original), 48)
        XCTAssertTrue(EnrollmentInput.token(original) == nil)
        var value = original
        for length in stride(from: 47, through: 43, by: -1) {
            let range = NSRange(location: length, length: 1)
            value = PairingSteps.revisedEntry(String(letters.prefix(length)), replacing: value, range: range)
            XCTAssertEqual(EnrollmentInput.count(value), length)
            XCTAssertTrue(EnrollmentInput.token(value) == nil)
        }
        let body = String(letters.prefix(43))
        let removedHead = PairingSteps.revisedEntry(body, replacing: original, range: NSRange(location: 0, length: 5))
        XCTAssertEqual(EnrollmentInput.count(removedHead), 43)
        XCTAssertTrue(EnrollmentInput.token(removedHead) == nil)
        let selected = PairingSteps.revisedEntry(body, replacing: value, range: NSRange(location: 0, length: 43))
        XCTAssertEqual(EnrollmentInput.count(selected), 48)
        XCTAssertTrue(EnrollmentInput.token(selected) == prefix + body)
        for length in 44...48 {
            let range = NSRange(location: length - 1, length: 0)
            value = PairingSteps.revisedEntry(String(letters.prefix(length)), replacing: value, range: range)
            XCTAssertEqual(EnrollmentInput.count(value), length)
            XCTAssertTrue(EnrollmentInput.token(value) == nil)
        }
    }

    @MainActor func testContinuationKeepsThePrefixWhileTypingPastTheLimitAndBack() {
        let body = LinkWire.url64(Data(repeating: 0, count: 32))
        var value = PairingSteps.revisedEntry(body, replacing: EnrollmentInput.prefix)
        for extra in 1...8 {
            let editable = PairingSteps.editableEntry(value)
            value = PairingSteps.revisedEntry(editable + "A", replacing: value,
                                              range: NSRange(location: editable.utf16.count, length: 0))
            XCTAssertEqual(EnrollmentInput.count(value), 48 + extra)
            XCTAssertTrue(EnrollmentInput.token(value) == nil)
        }
        for extra in stride(from: 7, through: 0, by: -1) {
            let editable = PairingSteps.editableEntry(value)
            value = PairingSteps.revisedEntry(String(editable.dropLast()), replacing: value,
                                              range: NSRange(location: editable.utf16.count - 1, length: 1))
            XCTAssertEqual(EnrollmentInput.count(value), 48 + extra)
            XCTAssertEqual(EnrollmentInput.token(value) != nil, extra == 0)
        }
    }

    private func savedToken() -> RoomLinkState {
        var link = RoomLinkState()
        link.vaultAccess = .ready
        link.tokenSuffix = "demo"
        return link
    }

    func testPhoneAndBrowserNoticeAppearsBeforeEveryStartButNotDuringOrAfterPairing() throws {
        var link = savedToken()
        let step = PairingStep.token.continued(in: link)
        XCTAssertNil(PairingStep.token.startNotice(in: link, waiting: false))
        let notice = try XCTUnwrap(step.startNotice(in: link, waiting: false))
        XCTAssertTrue(notice.contains(cabinText("iPhone link", "iPhone連携", "iPhone 连接", "iPhone 連線")))
        XCTAssertTrue(notice.contains(cabinText("phone data in MusePad", "MusePad内の電話データ", "MusePad 中的手机数据", "MusePad 中的手機資料")))
        XCTAssertTrue(notice.contains(cabinText("Shared browser sign-ins", "共有ブラウザのログイン状態", "共享浏览器登录状态", "共享瀏覽器登入狀態")))
        XCTAssertTrue(notice.contains(cabinText("iPhone helper after pairing", "ペアリング後に登録", "配对后，可重新设置", "配對後，可重新設定")))
        XCTAssertFalse(notice.contains("demo"))

        XCTAssertNil(step.startNotice(in: link, waiting: true))
        link.status = .enrolling
        XCTAssertNil(step.startNotice(in: link, waiting: false))
        link.status = .unpaired
        XCTAssertEqual(step.startNotice(in: link, waiting: false), notice)
        link.vaultAccess = .locked
        XCTAssertNil(step.startNotice(in: link, waiting: false))
        link.vaultAccess = .ready
        link.tokenSuffix = nil
        XCTAssertNil(step.startNotice(in: link, waiting: false))
        link = savedToken()
        link.owner = "new"
        for status in [LinkStatus.offline, .reconnecting, .serviceUnavailable, .ready] {
            link.status = status
            XCTAssertEqual(step.resolved(in: link), .controls("new"))
            XCTAssertNil(step.startNotice(in: link, waiting: false))
        }
    }

    func testStoppedPairingAndRetryDoNotAdvanceUntilRegistrationIsVerified() {
        var link = savedToken()
        let discovery = PairingStep.token.continued(in: link)
        XCTAssertEqual(discovery, .bluetooth)
        link.status = .enrolling
        XCTAssertEqual(discovery.resolved(in: link), .bluetooth)
        link.status = .unpaired // manual stop or expiry keeps the saved token
        XCTAssertEqual(discovery.resolved(in: link), .bluetooth)
        link.tokenSuffix = nil
        XCTAssertEqual(discovery.resolved(in: link), .token)
        XCTAssertEqual(PairingStep.token.continued(in: link), .token)

        link = savedToken()
        link.owner = "A"
        XCTAssertEqual(discovery.resolved(in: link), .token)
        link.status = .reconnecting
        XCTAssertEqual(discovery.resolved(in: link), .controls("A"))
    }

    func testKnownOfflineRegistrationKeepsControlsAndFinishUntilOwnerOrVerificationChanges() {
        var link = savedToken()
        link.owner = "A"
        for status in [LinkStatus.ready, .offline, .reconnecting, .serviceUnavailable] {
            link.status = status
            let controls = PairingStep.token.continued(in: link)
            XCTAssertEqual(controls, .controls("A"))
            let complete = controls.continued(in: link)
            XCTAssertEqual(complete, .complete("A"))
            XCTAssertEqual(complete.resolved(in: link), .complete("A"))
            XCTAssertEqual(link.waitingForService, status != .ready)
        }
        link.owner = "B"
        for previous in [PairingStep.controls("A"), .complete("A")] {
            XCTAssertEqual(previous.resolved(in: link), .token)
            XCTAssertEqual(previous.continued(in: link), .token)
        }
        link.owner = "A"
        for status in [LinkStatus.damaged, .unavailable, .unpaired, .enrolling] {
            link.status = status
            XCTAssertEqual(PairingStep.controls("A").continued(in: link), .token)
            XCTAssertEqual(PairingStep.complete("A").resolved(in: link), .token)
        }
        link.status = .ready
        for access in [LinkVaultAccess.checking, .locked, .corrupt] {
            link.vaultAccess = access
            XCTAssertEqual(PairingStep.controls("A").resolved(in: link), .token)
            XCTAssertEqual(PairingStep.complete("A").resolved(in: link), .token)
        }
    }

    @MainActor func testSynchronousRemovalOrRevocationWhileDeferringPasscodeInvalidatesBothPages() throws {
        let suite = "PairingSteps." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for status in [LinkStatus.unpaired, .damaged] {
            let room = RoomController(defaults: defaults, installFeatures: { _, _ in })
            defer { room.phaseChanged(.background, protectedData: true) }
            let bus = room.bus
            room.foreground = true
            bus.passcodeSet = false
            bus.link = savedToken()
            room.present(.setup)
            let session = room.accessSession
            let search = PairingStep.token.continued(in: bus.link)
            bus.link.status = .enrolling
            bus.link.owner = "A"
            bus.link.status = .ready
            room.sync()
            let options = search.resolved(in: bus.link)
            let finish = options.continued(in: bus.link)
            XCTAssertTrue(options.accepts(.controls("A"), in: room, session: session))
            XCTAssertTrue(finish.accepts(.complete("A"), in: room, session: session))

            // The entire reset happens within one actor turn. No observed
            // vault transition or intermediate SwiftUI redraw is required.
            bus.discardOwner()
            bus.link = RoomLinkState()
            bus.link.status = status
            bus.link.vaultAccess = .ready
            room.sync()
            XCTAssertTrue(room.registrationAvailable)
            XCTAssertEqual(room.overlay, .setup)
            XCTAssertNotEqual(room.accessSession, session)
            XCTAssertEqual(options.resolved(in: bus.link), .token)
            XCTAssertEqual(finish.resolved(in: bus.link), .token)
            XCTAssertFalse(options.accepts(.controls("A"), in: room, session: session))
            XCTAssertFalse(finish.accepts(.complete("A"), in: room, session: session))

            // Even a later pairing with the same opaque owner cannot reuse
            // a callback captured from the previous settings sheet.
            bus.link = savedToken()
            bus.link.owner = "A"
            bus.link.status = .ready
            room.sync()
            XCTAssertFalse(finish.accepts(.complete("A"), in: room, session: session))
            let reopened = PairingStep.token.continued(in: bus.link)
            XCTAssertEqual(reopened, .controls("A"))
            XCTAssertTrue(reopened.accepts(.controls("A"), in: room, session: room.accessSession))
            room.closeOverlay()
            bus.discardOwner()
            XCTAssertNil(room.overlay)
        }
    }
}
#endif
