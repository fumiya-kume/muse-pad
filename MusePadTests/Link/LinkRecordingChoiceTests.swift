#if os(iOS) && DEBUG
import SwiftUI
import UIKit
import XCTest
@testable import MusePad

/// The preview controller has no device service, transport or Keychain store.
/// Use the actual settings verifier with new, disposable in-memory data.
@MainActor private final class RecordingPasscodeStore: RoomProtectionStore {
    private var record: Data?
    func read() throws -> Data? { record }
    func write(_ data: Data) throws { record = data }
    func erase() throws { record = nil }
}

final class LinkRecordingChoiceTests: XCTestCase {
    @MainActor private func makeRoom() -> RoomController {
        let room = RoomController(preview: .day)
        room.protection.installIsolatedStore(RecordingPasscodeStore())
        room.foreground = true
        room.bus.link.owner = "recording-test"
        room.bus.link.status = .ready
        room.overlay = .settings
        room.bus.update(room.currentConditions())
        return room
    }

    @MainActor private func request(_ room: RoomController, events: NotificationCenter = NotificationCenter())
        throws -> (LinkRecordingChoice, LinkTransferAccess) {
        let owner = try XCTUnwrap(room.bus.link.verifiedMediaOwner)
        let session = room.accessSession
        let settings = LinkTransferAccess.Settings(
            foreground: room.$foreground, overlay: room.$overlay, entry: room.overlay,
            destination: { [weak room] in room?.destination(for: $0) },
            unlocked: room.$unlocked, verifiedLocally: room.unlocked)
        let access = try LinkTransferAccess.review(in: room.bus, settings: settings, owner: owner,
            target: .chat(.main, ""), notifications: events) { [weak room] in
                room?.accessSession == session && room?.settingsAllowed == true
            }
        return (try LinkRecordingChoice(in: room, observing: access), access)
    }

    @MainActor func testInterruptedVerificationNeedsANewChoiceAfterPasscodeSetupAndUnlock() async throws {
        let room = makeRoom()
        defer { room.overlay = nil }
        let bus = room.bus
        XCTAssertTrue(LinkRecordingPasscodeHelp.needed(in: room))
        let (interrupted, original) = try request(room)
        var checks = 0
        bus.authorizeOwner = { [weak room] in
            guard let room else { return false }
            checks += 1
            // Restore everything before returning the simulated system answer.
            // SwiftUI need not have rendered either intermediate state.
            room.foreground = false
            room.bus.link.status = .reconnecting
            room.bus.link.status = .ready
            room.foreground = true
            return true
        }
        let first = await interrupted.verify()
        XCTAssertNil(first)
        XCTAssertTrue(original.revoked)
        XCTAssertTrue(LinkRecordingPasscodeHelp.needed(in: room))

        let code = String(repeating: "6", count: 6)
        let edit = try XCTUnwrap(RoomPasscodeEdit(.save(code), shown: RoomPasscodeAccess(room), in: room))
        try await edit.commit(in: room)
        XCTAssertFalse(LinkRecordingPasscodeHelp.needed(in: room))
        room.overlay = nil
        room.overlay = .unlock
        bus.update(room.currentConditions())
        XCTAssertFalse(room.settingsAllowed)
        XCTAssertThrowsError(try request(room))
        let target = try XCTUnwrap(room.unlockTarget)
        let result = await room.protection.verify(code)
        XCTAssertEqual(result, .allowed)
        XCTAssertTrue(room.acceptUnlock(target))
        bus.update(room.currentConditions())
        XCTAssertEqual(room.destination(for: .unlock), .settings)
        XCTAssertTrue(room.verifiedOwner)
        bus.authorizeOwner = { [weak room] in
            checks += 1
            return room?.verifiedOwner == true
        }
        let retry = await interrupted.verify()
        XCTAssertNil(retry)
        XCTAssertEqual(checks, 1)
        XCTAssertNil(bus.recordingNotice)
        let (fresh, access) = try request(room)
        XCTAssertEqual(checks, 1)
        let selected = await fresh.verify()
        XCTAssertTrue(selected === access)
        XCTAssertFalse(access === original)
        let replay = await fresh.verify()
        XCTAssertNil(replay)
        XCTAssertEqual(checks, 2)
        XCTAssertNil(bus.recordingNotice)
        room.unlocked = false
        XCTAssertTrue(access.revoked)
    }

    @MainActor func testTransientLossBeforeOrDuringVerificationCannotRebindThePicker() async throws {
        let interruptions: [(RoomController, NotificationCenter) -> Void] = [
            { room, _ in room.bus.link.owner = "other"; room.bus.link.owner = "recording-test" },
            { room, _ in room.bus.link.status = .reconnecting; room.bus.link.status = .ready },
            { room, _ in room.bus.link.vaultAccess = .locked; room.bus.link.vaultAccess = .ready },
            { room, _ in room.bus.link.chatStorage = .unknownSelection; room.bus.link.chatStorage = .ready },
            { room, _ in room.bus.link.selectionID = UUID(); room.bus.link.selectionID = nil },
            { room, _ in room.bus.link.chatGeneration += 1 },
            { room, _ in room.bus.presenceAllowed = false; room.bus.presenceAllowed = true },
            { room, _ in room.bus.phoneBusy = true; room.bus.phoneBusy = false },
            { room, _ in room.bus.passcodeSet = true; room.bus.passcodeSet = false },
            { room, _ in room.overlay = nil; room.overlay = .settings },
            { room, _ in room.protection.cancel() },
            { _, events in events.post(name: UIApplication.willResignActiveNotification, object: nil) },
            { _, events in events.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil) }
        ]
        for interrupt in interruptions {
            for duringCheck in [false, true] {
                let room = makeRoom()
                defer { room.overlay = nil }
                let events = NotificationCenter()
                let (choice, access) = try request(room, events: events)
                var checks = 0
                room.bus.authorizeOwner = { [weak room] in
                    guard let room else { return false }
                    checks += 1
                    if duringCheck { interrupt(room, events) }
                    return true
                }
                if !duringCheck { interrupt(room, events) }
                let result = await choice.verify()
                XCTAssertNil(result)
                XCTAssertTrue(access.revoked)
                XCTAssertEqual(checks, duringCheck ? 1 : 0)
            }
        }
    }

    @MainActor func testRefusalCancellationAndExpiryRevokeTheSameSelection() async throws {
        let room = makeRoom()
        defer { room.overlay = nil }
        room.bus.authorizeOwner = { false }
        let (refused, refusedAccess) = try request(room)
        let denied = await refused.verify()
        XCTAssertNil(denied)
        XCTAssertTrue(refusedAccess.revoked)

        room.bus.authorizeOwner = { true }
        let (canceled, canceledAccess) = try request(room)
        canceled.cancel()
        let lateAnswer = await canceled.verify()
        XCTAssertNil(lateAnswer)
        XCTAssertTrue(canceledAccess.revoked)

        let (pending, pendingAccess) = try request(room)
        room.bus.authorizeOwner = {
            pending.cancel()
            return true
        }
        let afterCancel = await pending.verify()
        XCTAssertNil(afterCancel)
        XCTAssertTrue(pendingAccess.revoked)

        room.bus.authorizeOwner = { true }
        let (choice, access) = try request(room)
        let selected = await choice.verify()
        XCTAssertTrue(selected === access)
        let end = try XCTUnwrap(room.reviewTimer.deadline)
        room.expireReview(.sheet(room.accessSession), at: end)
        XCTAssertNil(room.overlay)
        XCTAssertTrue(access.revoked)
        XCTAssertFalse(access.permits())
    }

    @MainActor func testPasscodeHelpNamesTheSettingsRouteAndWrapsInAllFourLanguages() {
        for language in CabinLanguage.allCases {
            let help = LinkRecordingPasscodeHelp(language: language)
            let passcode = language.select("Set a passcode", "パスコードを設定", "设置密码", "設定密碼")
            let file = language.select("Send a file", "ファイルを送る", "发送文件", "傳送檔案")
            let recording = language.select("Share an approved call recording", "許可済みの通話記録を提出",
                                            "分享已获许可的通话录音", "分享已獲許可的通話錄音")
            for name in [passcode, file, recording] { XCTAssertTrue(help.steps.contains(name)) }
            let view = help.environment(\.dynamicTypeSize, .accessibility5)
            let host = UIHostingController(rootView: view)
            host.safeAreaRegions = []
            let narrow = host.sizeThatFits(in: CGSize(width: 220, height: 10_000))
            let wide = host.sizeThatFits(in: CGSize(width: 620, height: 10_000))
            XCTAssertGreaterThan(narrow.width, 0)
            XCTAssertLessThanOrEqual(narrow.width, 220.5)
            XCTAssertGreaterThan(narrow.height, wide.height)
        }
    }
}
#endif
