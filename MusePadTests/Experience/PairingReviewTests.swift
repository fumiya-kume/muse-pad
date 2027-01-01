#if os(iOS)
import XCTest
@testable import MusePad

final class PairingReviewTests: XCTestCase {
    @MainActor func testTokenCorrectionRequiresAnExplicitlyUnpairedRegistration() {
        var state = RoomLinkState()
        state.tokenSuffix = "••••"
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .unavailable)
        state.vaultAccess = .ready
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .tokenOnly)
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: true), .unavailable)
        state.owner = "first"
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .unavailable)
        for status in [LinkStatus.offline, .reconnecting, .serviceUnavailable, .ready] {
            state.status = status
            XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: true), .resetAccount)
            XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .unavailable)
        }
        state.status = .unavailable
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: true), .unavailable)
        for access in [LinkVaultAccess.checking, .locked, .corrupt] {
            state.vaultAccess = access
            XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .unavailable)
            XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: true), .unavailable)
        }
        state.vaultAccess = .ready
        state.owner = nil
        state.status = .damaged
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .tokenOnly)
        for status in [LinkStatus.unavailable, .enrolling] {
            state.status = status
            XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .unavailable)
        }
    }

    @MainActor func testLocalRegistrationRefusesDeferredCallsInvitationRecordingAndFinalization() {
        let bus = RoomBus()
        XCTAssertTrue(MuseLink.registrationIdle(bus, callsIdle: true))
        for phase in [RoomPhase.connect, .listen, .think, .speak, .wait] {
            bus.media.phase = phase
            bus.media.deferringCard = true
            XCTAssertFalse(MuseLink.registrationIdle(bus, callsIdle: true))
        }
        bus.media = RoomMediaState()
        bus.media.invitation = "pending"
        XCTAssertFalse(MuseLink.registrationIdle(bus, callsIdle: true))
        bus.media.invitation = nil
        bus.media.capturing = true
        XCTAssertFalse(MuseLink.registrationIdle(bus, callsIdle: true))
        bus.media.capturing = false
        bus.media.noteRecording = true
        XCTAssertFalse(MuseLink.registrationIdle(bus, callsIdle: true))
        bus.media.noteRecording = false
        bus.link.activeChat = "Main"
        XCTAssertFalse(MuseLink.registrationIdle(bus, callsIdle: true))
        bus.link.activeChat = nil
        XCTAssertFalse(MuseLink.registrationIdle(bus, callsIdle: false))
        bus.media.wakeEnabled = true
        XCTAssertTrue(MuseLink.registrationIdle(bus, callsIdle: true))
    }

    @MainActor func testEndPostDuringVerificationOrConfirmationRequiresANewLocalReview() async throws {
        let bus = RoomBus()
        let gate = LinkRegistrationGate()
        let endings = LinkEndOperations()
        let owner = "test"
        let binding = LinkRegistrationGate.Binding.linked(UUID(), owner: owner, sdk: UUID().uuidString)
        endings.load(owner, restorePause: false)
        func current() throws -> LinkRegistrationGate.Binding {
            guard MuseLink.registrationIdle(bus, callsIdle: !endings.closing && endings.retryCount == 0)
            else { throw LinkFailure.busy }
            return binding
        }
        let first = LinkAdmission(scope: owner, node: "test", destination: .main)
        let notice = try LinkEndNotice(call: first, thread: nil, now: Date())
        do {
            _ = try await gate.review(.remove, current: current) {
                XCTAssertTrue(endings.begin(notice))
                return true
            }
            XCTFail("An in-flight end must block local removal")
        } catch LinkFailure.busy {}
        XCTAssertTrue(endings.inProgress(notice))
        endings.finish(notice, reply: nil)
        let old = try await gate.review(.remove, current: current) { true }
        let next = LinkAdmission(scope: owner, node: "test", destination: .main)
        let waiting = try LinkEndNotice(call: next, thread: nil, now: Date())
        XCTAssertTrue(endings.begin(waiting))
        XCTAssertThrowsError(try gate.consume(old, for: .remove, approved: true, current: current))
        XCTAssertTrue(endings.inProgress(waiting))
        endings.finish(waiting, reply: nil)
        XCTAssertThrowsError(try gate.consume(old, for: .remove, approved: true, current: current))
        let fresh = try await gate.review(.remove, current: current) { true }
        XCTAssertEqual(try gate.consume(fresh, for: .remove, approved: true, current: current), .removeAccount)
        XCTAssertTrue(endings.paused)
        XCTAssertEqual(endings.queue.pending, [notice, waiting])
    }

    @MainActor func testTelephoneHoldBlocksPairingAndRequiresReviewEvenAfterBriefInterruption() async throws {
        let bus = RoomBus()
        bus.link.vaultAccess = .ready
        bus.link.tokenSuffix = "••••"
        bus.memo = "Local"
        bus.offlineContents = { .memo }
        bus.update(RoomConditions(foreground: true, modal: true, authorized: true))
        var starts = 0
        bus.startPairing = { _ in starts += 1 }
        let signals: [(Bool) -> Void] = [
            { bus.phoneBusy = $0 }, { bus.conditions.phoneBusy = $0 }, { bus.phoneCardVisible = $0 }
        ]
        for signal in signals {
            let before = starts
            let review = PairingReview()
            signal(true)
            XCTAssertFalse(review.request(in: bus))
            XCTAssertNil(review.id)
            signal(false)
            XCTAssertTrue(review.request(in: bus))
            let old = try XCTUnwrap(review.id)
            signal(true)
            signal(false)
            do {
                try await review.confirm(old, in: bus, eraseApproved: true)
                XCTFail("An old approval must not start pairing after a telephone interruption")
            } catch is CancellationError {}
            XCTAssertNil(review.id)
            XCTAssertEqual(starts, before)
            XCTAssertTrue(review.request(in: bus))
            XCTAssertTrue(review.needsConfirmation)
            let fresh = try XCTUnwrap(review.id)
            XCTAssertNotEqual(fresh, old)
            try await review.confirm(fresh, in: bus, eraseApproved: true)
            XCTAssertEqual(starts, before + 1)
            XCTAssertEqual(bus.link.tokenSuffix, "••••")
            XCTAssertEqual(bus.memo, "Local")
        }
    }

    @MainActor func testInterruptedOrStaleConfirmationCannotStartPairing() async throws {
        let bus = RoomBus()
        bus.link.vaultAccess = .ready
        bus.link.tokenSuffix = "••••"
        bus.startPairing = { _ in XCTFail("A revoked confirmation must not start Bluetooth") }
        let review = PairingReview()
        let active = RoomConditions(foreground: true, modal: true, authorized: true)
        XCTAssertFalse(review.request(in: bus))
        bus.update(active)
        XCTAssertTrue(review.request(in: bus))
        let first = try XCTUnwrap(review.id)
        review.cancel()
        XCTAssertTrue(review.request(in: bus))
        let second = try XCTUnwrap(review.id)
        do {
            try await review.confirm(first, in: bus, eraseApproved: true)
            XCTFail("Cancelled review accepted")
        } catch is CancellationError {}
        XCTAssertEqual(review.id, second)
        bus.update(RoomConditions())
        do {
            try await review.confirm(second, in: bus, eraseApproved: true)
            XCTFail("Background review accepted")
        } catch is CancellationError {}
        XCTAssertNil(review.id)
        bus.update(active)
        bus.link.owner = "other"
        XCTAssertFalse(review.request(in: bus))
    }

    @MainActor func testRegistrationTimingIsShownEvenWhenNoErasureDialogIsNeeded() throws {
        let bus = RoomBus()
        bus.link.vaultAccess = .ready
        bus.link.tokenSuffix = "demo"
        bus.update(RoomConditions(foreground: true, modal: true, authorized: true))
        bus.startPairing = { _ in XCTFail("Showing the notice must never start pairing") }
        let review = PairingReview()
        let step = PairingStep.token.continued(in: bus.link)
        for contents in [OfflineRoomContents.empty, .memo, .media, .memoAndMedia, .unknown] {
            bus.offlineContents = { contents }
            let notice = try XCTUnwrap(step.startNotice(in: bus.link, waiting: false))
            XCTAssertNil(review.id)
            XCTAssertTrue(review.request(in: bus))
            XCTAssertEqual(review.needsConfirmation, contents != .empty)
            XCTAssertEqual(review.warning.isEmpty, contents == .empty)
            let messages = contents == .empty ? [notice] : [notice, review.warning]
            for message in messages {
                XCTAssertTrue(message.contains(cabinText("room changes owners when this iPad saves", "登録を保存すると、部屋の所有者",
                        "保存 Muse 注册信息时会更换房间所有者", "儲存 Muse 註冊資訊時會更換房間擁有者")))
                XCTAssertTrue(message.contains(cabinText("before your phone confirms pairing or Muse reconnects", "完了表示や通信の復旧より前",
                        "手机确认配对或 Muse 重新连接之前", "手機確認配對或 Muse 重新連線之前")))
                XCTAssertTrue(message.contains(cabinText("cancellation or failure before that save", "登録を保存する前だけ",
                        "只有在保存前取消或失败", "只有在儲存前取消或失敗")))
            }
            XCTAssertEqual(review.warning.contains(cabinText("copy the memo", "メモを控える", "复制备忘", "拷貝備忘")),
                           contents == .memo || contents == .memoAndMedia || contents == .unknown)
            XCTAssertEqual(review.warning.contains(cabinText("Original files", "元のファイル", "原始文件", "原始檔案")),
                           contents == .media || contents == .memoAndMedia || contents == .unknown)
            XCTAssertEqual(review.warning.contains(cabinText("couldn’t verify", "保存内容を確認できません", "无法核实", "無法確認")),
                           contents == .unknown)
            review.cancel()
        }
    }

    @MainActor func testOnlyVerifiedEmptyOfflineContentStartsWithoutAnErasureDialog() async throws {
        let room = RoomFixture(local: true)
        defer { room.close() }
        let bus = room.bus
        bus.link.vaultAccess = .ready
        bus.link.tokenSuffix = "••••"
        bus.update(RoomConditions(foreground: true, modal: true, authorized: true))
        var starts = 0
        bus.startPairing = { _ in starts += 1 }
        let review = PairingReview()
        XCTAssertTrue(review.request(in: bus))
        XCTAssertFalse(review.needsConfirmation)
        XCTAssertTrue(review.warning.isEmpty)
        let clean = try XCTUnwrap(review.id)
        try await review.confirm(clean, in: bus, eraseApproved: false)
        XCTAssertEqual(starts, 1)

        XCTAssertTrue(review.request(in: bus))
        let stale = try XCTUnwrap(review.id)
        try room.model.pin("Private note")
        do {
            try await review.confirm(stale, in: bus, eraseApproved: false)
            XCTFail("The room gained content after review")
        } catch is CancellationError {}
        XCTAssertTrue(review.request(in: bus))
        XCTAssertTrue(review.needsConfirmation)
        XCTAssertEqual(review.contents, .memo)
        XCTAssertFalse(review.warning.contains("Private note"))
        let memo = try XCTUnwrap(review.id)
        do {
            try await review.confirm(memo, in: bus, eraseApproved: false)
            XCTFail("The memo requires approval")
        } catch is CancellationError {}
        XCTAssertEqual(starts, 1)
        try room.model.pin("")
        let transfer = try room.model.begin(slot: "night", remote: false)
        XCTAssertTrue(review.request(in: bus))
        XCTAssertTrue(review.needsConfirmation)
        XCTAssertEqual(review.contents, .unknown)
        room.model.finish(transfer)
        XCTAssertEqual(bus.offlineContents(), .empty)
        let archive = try XCTUnwrap(room.model.archive)
        let movie = RoomAsset(.video, bytes: 3)
        _ = try archive.stage(Data([1, 2, 3]), as: movie.id, movie: true)
        try room.model.commit { try $0.putAction(movie, as: "listen-night") }
        XCTAssertTrue(review.request(in: bus))
        XCTAssertEqual(review.contents, .media)
        XCTAssertTrue(review.needsConfirmation)
    }

    @MainActor func testOfflineMemoAndImageSurviveFailureUntilOwnerAdmission() async throws {
        let room = RoomFixture(local: true)
        defer { room.close() }
        let bus = room.bus
        bus.link.vaultAccess = .ready
        bus.link.tokenSuffix = "••••"
        bus.update(RoomConditions(foreground: true, modal: true, authorized: true))
        let archive = try XCTUnwrap(room.model.archive)
        let original = Data("local backdrop".utf8)
        let image = RoomAsset(.image, bytes: original.count)
        let file = try archive.stage(original, as: image.id)
        let memo = "旅の予定\n<駅で集合>"
        try room.model.commit {
            $0.memo = memo
            $0.setBackground(image, nightOnly: false)
        }
        let review = PairingReview()
        var attempts = 0
        bus.startPairing = { _ in
            attempts += 1
            throw RoomFailure("Pairing unavailable")
        }
        XCTAssertTrue(review.request(in: bus))
        XCTAssertEqual(review.contents, .memoAndMedia)
        XCTAssertTrue(review.needsConfirmation)
        review.cancel()
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(try archive.load().memo, memo)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertTrue(review.request(in: bus))
        let failed = try XCTUnwrap(review.id)
        do {
            try await review.confirm(failed, in: bus, eraseApproved: true)
            XCTFail("Expected simulated start failure")
        } catch is RoomFailure {}
        XCTAssertNil(review.id)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(bus.memo, memo)
        XCTAssertEqual(try archive.load().day, image)
        XCTAssertEqual(try Data(contentsOf: file), original)

        bus.startPairing = { [weak bus] _ in bus?.link.status = .enrolling }
        XCTAssertTrue(review.request(in: bus))
        let retry = try XCTUnwrap(review.id)
        try await review.confirm(retry, in: bus, eraseApproved: true)
        XCTAssertEqual(try archive.load().memo, memo)
        XCTAssertEqual(try Data(contentsOf: file), original)
        room.change(owner: "new")
        XCTAssertTrue(bus.memo.isEmpty)
        XCTAssertNil(room.model.library.day)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        room.change(owner: nil)
        XCTAssertTrue(bus.memo.isEmpty)
        XCTAssertNil(room.model.library.day)
    }
}
#endif
