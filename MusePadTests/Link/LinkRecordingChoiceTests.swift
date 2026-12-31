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
        XCTAssertTrue(interrupted.accessChanged)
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
        XCTAssertFalse(refused.accessChanged)
        XCTAssertTrue(refusedAccess.revoked)

        room.bus.authorizeOwner = { true }
        let (canceled, canceledAccess) = try request(room)
        canceled.cancel()
        let lateAnswer = await canceled.verify()
        XCTAssertNil(lateAnswer)
        XCTAssertFalse(canceled.accessChanged)
        XCTAssertTrue(canceledAccess.revoked)

        let (pending, pendingAccess) = try request(room)
        room.bus.authorizeOwner = {
            pending.cancel()
            return true
        }
        let afterCancel = await pending.verify()
        XCTAssertNil(afterCancel)
        XCTAssertFalse(pending.accessChanged)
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

    @MainActor func testPhoneRequirementAndConnectionRecoveryTakePriorityOverPasscodeAdvice() throws {
        let room = makeRoom()
        defer { room.overlay = nil }
        let bus = room.bus
        XCTAssertNil(LinkRecordingGuidance.current(in: room))
        XCTAssertTrue(LinkRecordingPasscodeHelp.needed(in: room))
        bus.presenceAllowed = false
        bus.update(room.currentConditions())
        XCTAssertEqual(LinkRecordingGuidance.current(in: room), .phone)
        XCTAssertFalse(LinkRecordingPasscodeHelp.needed(in: room))
        XCTAssertThrowsError(try request(room))
        bus.link.status = .offline
        bus.update(room.currentConditions())
        XCTAssertEqual(LinkRecordingGuidance.current(in: room), .phone)
        bus.presenceAllowed = true
        bus.update(room.currentConditions())
        XCTAssertEqual(LinkRecordingGuidance.current(in: room), .reconnect)
        XCTAssertFalse(LinkRecordingPasscodeHelp.needed(in: room))
        bus.link.status = .ready
        bus.link.chatStorage = .unknownSelection
        bus.update(room.currentConditions())
        XCTAssertEqual(LinkRecordingGuidance.current(in: room), .destination)
        XCTAssertFalse(LinkRecordingPasscodeHelp.needed(in: room))
        bus.link.chatStorage = .ready
        XCTAssertNil(LinkRecordingGuidance.current(in: room))
        XCTAssertTrue(LinkRecordingPasscodeHelp.needed(in: room))
        XCTAssertNil(bus.recordingNotice)
    }

    @MainActor func testOnlyAnInterruptedUnsentSelectionCanExplainItsLossInTheSameVisit() async throws {
        let room = makeRoom()
        defer { room.overlay = nil }
        let bus = room.bus
        bus.authorizeOwner = { true }
        let (choice, access) = try request(room)
        let result = await choice.verify()
        XCTAssertTrue(result === access)
        bus.link.selectionID = UUID()
        bus.link.selectionID = nil
        bus.link.chatGeneration += 1
        XCTAssertTrue(access.revoked)
        let lost = try XCTUnwrap(choice.visit.retained(after: .interrupted, in: room))
        XCTAssertEqual(LinkRecordingGuidance.current(in: room, interrupted: lost), .interrupted)
        XCTAssertNil(lost.retained(after: .cancelled, in: room))
        XCTAssertNil(lost.retained(after: .submitted, in: room))
        bus.link.status = .reconnecting
        bus.update(room.currentConditions())
        XCTAssertEqual(LinkRecordingGuidance.current(in: room, interrupted: lost), .reconnect)
        bus.link.status = .ready
        bus.update(room.currentConditions())
        XCTAssertEqual(LinkRecordingGuidance.current(in: room, interrupted: lost), .interrupted)
        XCTAssertFalse(access.permits())
        bus.link.sending = true
        XCTAssertNil(LinkRecordingGuidance.current(in: room, interrupted: lost))
        bus.link.sending = false
        bus.phoneCardVisible = true
        XCTAssertNil(LinkRecordingGuidance.current(in: room, interrupted: lost))
        bus.phoneCardVisible = false
        room.overlay = nil
        XCTAssertNil(LinkRecordingGuidance.current(in: room, interrupted: lost))
        XCTAssertNil(lost.retained(after: .interrupted, in: room))
        room.overlay = .settings
        bus.update(room.currentConditions())
        XCTAssertNil(LinkRecordingGuidance.current(in: room, interrupted: lost))
        XCTAssertNil(bus.recordingNotice)
    }

    @MainActor func testNoSelectionHintSurvivesOwnerReplacementLockOrDismissal() throws {
        let changes: [(RoomController) -> Void] = [
            { $0.bus.link.owner = "changed" },
            { $0.bus.link.vaultAccess = .locked },
            { $0.bus.passcodeSet = true },
            { $0.overlay = .memo },
            { $0.overlay = nil }
        ]
        for change in changes {
            let room = makeRoom()
            defer { room.overlay = nil }
            let (choice, access) = try request(room)
            change(room)
            room.bus.update(room.currentConditions())
            XCTAssertFalse(access.permits())
            XCTAssertNil(choice.visit.retained(after: .interrupted, in: room))
            XCTAssertNil(LinkRecordingGuidance.current(in: room, interrupted: choice.visit))
        }
    }

    @MainActor func testPendingPartialAndUnknownReceiptsCannotPromptAnotherSelection() async throws {
        for secondStarted in [false, true] {
            let room = makeRoom()
            let bus = room.bus
            let peer = LinkTestService()
            defer { room.overlay = nil; peer.mux.close() }
            let client = LinkChatClient(mux: peer.mux, node: "test")
            bus.authorizeOwner = { true }
            let (choice, access) = try request(room)
            let grant = await choice.verify()
            XCTAssertTrue(grant === access)
            // Two short synthetic silence packets, sent only to the in-memory peer.
            var writer = LinkOggOpus.Writer()
            try writer.append(Data([0xf8, 0xff, 0xfe]))
            let bytes = try writer.finish(samples: 960, priming: 0)
            let parts = try ["one.ogg", "two.ogg"].map {
                try LinkRecordingPart(LinkTransferFile(name: $0, mime: "audio/ogg", bytes: bytes))
            }
            let item = try LinkRecordingReview(parts: parts, date: Date(timeIntervalSinceReferenceDate: 12),
                                               seconds: 1, owner: choice.owner, destination: .main,
                                               client: client, access: access)
            var posts = 0
            peer.handle = { [weak peer] frame in
                guard let peer, frame.kind == 2 else { return }
                if frame.path == "/chat/subscribe" {
                    try peer.send(frame.stream, status: 200)
                } else {
                    XCTAssertEqual(frame.path, "/chat/stream")
                    posts += 1
                    if posts == 1 { try peer.send(frame.stream, status: 202, end: true) }
                    else { try peer.reset(frame.stream) }
                }
            }
            let task = try XCTUnwrap(LinkRecordingNotice.submit(item, in: bus, send: { progress in
                try await item.submit(approved: true, scope: item.owner, client: client, current: .main,
                                      authorized: { secondStarted || item.accepted == 0 }, progress: progress)
            }))
            XCTAssertTrue(try XCTUnwrap(bus.recordingNotice).needsReview)
            XCTAssertNil(LinkRecordingGuidance.current(in: room, interrupted: choice.visit))
            XCTAssertFalse(LinkRecordingPasscodeHelp.needed(in: room))
            await task.value
            let receipt = try XCTUnwrap(LinkRecordingNotice.current(in: room))
            XCTAssertTrue(receipt.finished)
            XCTAssertTrue(receipt.needsReview)
            XCTAssertEqual(receipt.accepted, 1)
            XCTAssertEqual(posts, secondStarted ? 2 : 1)
            XCTAssertEqual(receipt.uncertain, secondStarted ? 2 : nil)
            XCTAssertEqual(receipt.remaining, secondStarted ? 0 : 1)
            let later = LinkRecordingVisit(owner: choice.owner, in: room)
            XCTAssertNil(later.retained(after: .interrupted, in: room))
            XCTAssertNil(LinkRecordingGuidance.current(in: room, interrupted: later))
            XCTAssertFalse(LinkRecordingPasscodeHelp.needed(in: room))
            bus.presenceAllowed = false
            bus.update(room.currentConditions())
            XCTAssertNil(LinkRecordingNotice.current(in: room))
            XCTAssertEqual(LinkRecordingGuidance.current(in: room, interrupted: later), .phone)
            bus.presenceAllowed = true
            bus.update(room.currentConditions())
            XCTAssertEqual(LinkRecordingNotice.current(in: room), receipt)
            XCTAssertNil(LinkRecordingGuidance.current(in: room, interrupted: later))
            XCTAssertTrue(item.documents.isEmpty)
            XCTAssertFalse(access.permits())
        }
    }

    @MainActor func testBothFileScreensExplainPhoneRegistrationAndCallPriorityAfterForgettingARequiredPhone() throws {
        let room = makeRoom()
        defer { room.overlay = nil }
        let bus = room.bus
        var archive = PhoneArchive(owner: bus.link.owner)
        archive.preferences.requiresPhone = true
        let tablet = NearbyHandshake(role: .tablet, saved: nil)
        let companion = NearbyHandshake(role: .phone, saved: nil)
        archive.trust = try PhoneTrust(identity: tablet.accept(companion.hello).identity,
                                       routingHint: UUID(), lastProof: .now)
        @MainActor func publish(verified: Bool, busy: Bool = false) {
            PhonePriority.apply(archive, liveProof: verified, busy: busy, to: bus)
            bus.update(room.currentConditions())
        }
        publish(verified: true)
        XCTAssertNil(LinkTransferPhoneHelp.current(in: bus))
        XCTAssertNil(LinkRecordingGuidance.current(in: room))
        let (choice, access) = try request(room)
        defer { choice.cancel() }

        for remove in [false, true] {
            if remove { archive.forgetPhone() }
            publish(verified: false)
            XCTAssertEqual(archive.trust == nil, remove)
            XCTAssertTrue(archive.preferences.requiresPhone)
            XCTAssertFalse(bus.chatAllowed)
            XCTAssertFalse(access.permits())
            XCTAssertThrowsError(try request(room))
            XCTAssertFalse(LinkRecordingPasscodeHelp.needed(in: room))
            let guide = try XCTUnwrap(LinkRecordingGuidance.current(in: room, interrupted: choice.visit))
            XCTAssertEqual(guide, .phone)
            for language in CabinLanguage.allCases {
                let text = try XCTUnwrap(LinkTransferPhoneHelp.current(in: bus, language: language))
                XCTAssertEqual(text, guide.message(in: language))
                let required = language.select("Require iPhone to talk", "会話にはiPhoneが必要",
                                               "对话时必须有 iPhone 在附近", "對話時必須有 iPhone 在附近")
                let find = language.select("Find an iPhone", "iPhoneを探す", "查找 iPhone", "尋找 iPhone")
                let reconnect = language.select("Reconnect", "再接続", "重新连接", "重新連線")
                let calls = language.select("all calls have ended", "すべての通話が終わった", "所有通话均已结束", "所有通話均已結束")
                let resume = language.select("manually resuming audio", "手動で解除", "手动恢复音频", "手動恢復音訊")
                let unpaired = language.select("no iPhone is paired", "未登録の場合", "尚未配对", "尚未配對")
                let paired = language.select("If already paired", "登録済みの場合", "如果已配对", "如果已配對")
                var tail = text[...]
                for part in [calls, resume, required, unpaired, find, paired, reconnect] {
                    let match = try XCTUnwrap(tail.range(of: part))
                    tail = tail[match.upperBound...]
                }
                XCTAssertFalse(text.contains("recording-test"))
            }
        }
        publish(verified: false, busy: true)
        XCTAssertTrue(bus.phoneBusy)
        for language in CabinLanguage.allCases {
            let pause = try XCTUnwrap(LinkTransferPhoneHelp.current(in: bus, language: language))
            XCTAssertTrue(pause.contains(language.select("all calls have ended", "すべての通話が終わった",
                                                         "所有通话均已结束", "所有通話均已結束")))
            XCTAssertFalse(pause.contains(language.select("Find an iPhone", "iPhoneを探す", "查找 iPhone", "尋找 iPhone")))
            XCTAssertFalse(pause.contains(language.select("Reconnect", "再接続", "重新连接", "重新連線")))
        }
        XCTAssertNil(LinkRecordingGuidance.current(in: room))
        XCTAssertFalse(LinkRecordingPasscodeHelp.needed(in: room))
        XCTAssertThrowsError(try request(room))
        archive.preferences.requiresPhone = false
        publish(verified: false)
        XCTAssertTrue(bus.chatAllowed)
        XCTAssertNil(LinkTransferPhoneHelp.current(in: bus))
        XCTAssertNil(LinkRecordingGuidance.current(in: room))
        XCTAssertFalse(access.permits())
        XCTAssertNil(bus.recordingNotice)
    }

    func testRecordingGuidanceNamesTheRealRoutesWithoutAnOldFileOrChatInFourLanguages() {
        for language in CabinLanguage.allCases {
            let phone = LinkRecordingGuidance.phone.message(in: language)
            let reconnect = LinkRecordingGuidance.reconnect.message(in: language)
            let destination = LinkRecordingGuidance.destination.message(in: language)
            let interrupted = LinkRecordingGuidance.interrupted.message(in: language)
            let chat = language.select("Chat destination", "会話の保存先", "对话目标", "對話目標")
            XCTAssertTrue(phone.contains(language.select("Settings → Phone", "「設定」→「スマートフォン」",
                                                       "“设置”→“手机”", "「設定」→「手機」")))
            XCTAssertTrue(phone.contains("iPhone"))
            XCTAssertTrue(reconnect.contains(language.select("Reconnect", "再接続", "重新连接", "重新連線")))
            XCTAssertTrue(destination.contains(chat))
            XCTAssertTrue(interrupted.contains(chat))
            let unsent = language.select("Nothing from this selection was sent", "今回の選択分は送信していません",
                                         "本次所选文件均未发送", "本次所選檔案均未傳送")
            XCTAssertTrue(interrupted.contains(unsent))
            for text in [phone, reconnect, destination] { XCTAssertFalse(text.contains(unsent)) }
            for text in [phone, reconnect, destination, interrupted] {
                XCTAssertFalse(text.contains("recording-test"))
                XCTAssertFalse(text.contains("Main"))
            }
        }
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
