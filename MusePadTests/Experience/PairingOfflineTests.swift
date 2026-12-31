#if os(iOS)
import CoreBluetooth
import SwiftUI
import UIKit
import XCTest
@testable import MusePad

/// Only the production review and access gate are installed. No Bluetooth
/// manager, permission request, registration storage or network is involved.
@MainActor private final class OfflinePairingRoom {
    let room: RoomController
    let review = PairingReview()
    let binding = LinkPairingAccess.Binding(identity: LinkIdentity(), sdk: UUID().uuidString)
    let suite: String
    let defaults: UserDefaults
    var bus: RoomBus { room.bus }
    var gate: LinkPairingAccess { bus.pairingAccess }
    var started = [UUID]()
    var stopped = [UUID]()
    var draftsDiscarded = 0
    var page = UUID()

    init(_ route: RoomOverlay = .setup) throws {
        let name = "OfflinePairingRoom." + UUID().uuidString
        let values = try XCTUnwrap(UserDefaults(suiteName: name))
        suite = name
        defaults = values
        room = RoomController(defaults: values, installFeatures: { _, _ in })
        room.foreground = true
        bus.passcodeSet = false
        bus.link.vaultAccess = .ready
        bus.link.tokenSuffix = "••••"
        bus.memo = "散歩の予定"
        bus.offlineContents = { .memo }
        room.timer.choose(11)
        room.timer.start(at: .now)
        bus.saveToken = { _, _, _ in XCTFail("Returning must not rewrite a token") }
        bus.unpair = { _, _ in XCTFail("Returning must not remove a registration") }
        bus.startPairing = { [weak self] approval in
            guard let self else { throw CancellationError() }
            let id = try self.gate.start(approval, binding: self.binding, bus: self.bus)
            self.started.append(id)
            self.bus.link.status = .enrolling
        }
        gate.onStop = { [weak self] id, _ in
            guard let self else { return }
            self.stopped.append(id)
            self.gate.ended(id)
            if self.bus.link.status == .enrolling { self.bus.link.status = .unpaired }
        }
        room.present(route)
        room.showPairingPage(page, session: room.accessSession)
    }

    func close() {
        room.phaseChanged(.background, protectedData: true)
        room.timer.cancel()
        defaults.removePersistentDomain(forName: suite)
    }

    func shown(_ step: PairingStep = .bluetooth) -> PairingPageAction {
        PairingPageAction(step, in: room, review: review)
    }

    func leave(_ action: PairingPageAction, from step: PairingStep = .bluetooth) {
        action.returnToRoom(from: step, in: room, review: review) { self.draftsDiscarded += 1 }
    }

    func start() async throws -> UUID {
        XCTAssertTrue(review.request(in: bus))
        XCTAssertTrue(review.needsConfirmation)
        let decision = try XCTUnwrap(review.id)
        try await review.confirm(decision, in: bus, eraseApproved: true)
        return try XCTUnwrap(started.last)
    }

    func holdForPrompt() {
        room.phaseChanged(.inactive, protectedData: true)
        gate.interrupt(permissionUntil: Date().addingTimeInterval(120))
        room.foreground = true
        room.sync()
        XCTAssertTrue(gate.waitingPermission)
    }
}

final class PairingOfflineTests: XCTestCase {
    @MainActor func testOfflineExitCancelsPendingConsentWithoutStartingOrChangingLocalData() async throws {
        for route in [RoomOverlay.setup, .settings] {
            let example = try OfflinePairingRoom(route)
            defer { example.close() }
            let timer = example.room.timer
            XCTAssertTrue(example.review.request(in: example.bus))
            let pending = try XCTUnwrap(example.review.id)
            let button = example.shown()
            example.leave(button)
            example.leave(button)
            XCTAssertEqual(example.draftsDiscarded, 1)
            XCTAssertNil(example.room.overlay)
            do {
                try await example.review.confirm(pending, in: example.bus, eraseApproved: true)
                XCTFail("An old consent must not start pairing after leaving")
            } catch is CancellationError {}
            XCTAssertTrue(example.started.isEmpty)
            XCTAssertEqual(example.bus.link.tokenSuffix, "••••")
            XCTAssertEqual(example.bus.memo, "散歩の予定")
            XCTAssertEqual(example.room.timer, timer)
            example.room.open(NativeCard.memo)
            XCTAssertEqual(example.bus.selectedWidget, NativeCard.memo)
            example.room.open(NativeCard.timer)
            XCTAssertEqual(example.bus.selectedWidget, NativeCard.timer)
        }
    }

    @MainActor func testReturningDuringDiscoveryOrPermissionHoldRejectsLatePermissionAndAdmission() async throws {
        for holding in [false, true] {
            let example = try OfflinePairingRoom()
            defer { example.close() }
            let timer = example.room.timer
            let active = try await example.start()
            if holding {
                example.holdForPrompt()
                XCTAssertFalse(example.review.request(in: example.bus))
            }
            example.leave(example.shown())
            XCTAssertNil(example.room.overlay)
            XCTAssertTrue(example.stopped.contains(active))
            XCTAssertFalse(example.gate.waitingPermission)
            XCTAssertThrowsError(try example.gate.resume(binding: example.binding, bus: example.bus, permitted: true))
            XCTAssertThrowsError(try example.gate.commit(active, binding: example.binding, bus: example.bus) {
                XCTFail("Admission cannot follow exit")
            })
            XCTAssertEqual(example.bus.memo, "散歩の予定")
            XCTAssertEqual(example.bus.link.tokenSuffix, "••••")
            XCTAssertEqual(example.room.timer, timer)
            XCTAssertEqual(example.bus.link.status, .unpaired)
        }
    }

    @MainActor func testPermissionFailuresRetireOnlyTheirOwnHoldAndAllowAnExplicitRetry() async throws {
        for authorization in [CBManagerAuthorization.restricted, .denied] {
            for consumed in [false, true] {
                let example = try OfflinePairingRoom(.settings)
                defer { example.close() }
                let old = try await example.start()
                let oldButton = example.shown()
                example.holdForPrompt()
                let revision = example.gate.revision
                if consumed {
                    XCTAssertThrowsError(try example.gate.resume(binding: example.binding, bus: example.bus, permitted: false))
                }
                MuseLink.permissionResumeFailed(in: example.bus, revision: revision, authorization: authorization)
                XCTAssertFalse(example.gate.waitingPermission)
                XCTAssertEqual(example.bus.link.pairingDetail, LinkBluetoothHelp.refusal(authorization))
                XCTAssertEqual(example.started, [old])
                XCTAssertEqual(example.bus.memo, "散歩の予定")
                let priorPage = example.shown()
                example.room.leavePairingPage(example.page)
                example.page = UUID()
                example.room.showPairingPage(example.page, session: example.room.accessSession)
                example.leave(priorPage)
                XCTAssertEqual(example.room.overlay, .settings)
                let next = try await example.start()
                XCTAssertNotEqual(next, old)
                example.bus.link.pairingDetail = "Retry"
                example.leave(oldButton)
                MuseLink.permissionResumeFailed(in: example.bus, revision: revision, authorization: authorization)
                XCTAssertEqual(example.bus.link.pairingDetail, "Retry")
                XCTAssertEqual(example.draftsDiscarded, 0)
                XCTAssertFalse(example.stopped.contains(next))
                XCTAssertEqual(example.bus.link.status, .enrolling)
                var admitted = false
                try example.gate.commit(next, binding: example.binding, bus: example.bus) { admitted = true }
                XCTAssertTrue(admitted)
            }
        }
    }

    @MainActor func testPermissionChangesAfterRefusalRequireManualRestartInFourLanguages() async throws {
        for language in CabinLanguage.allCases {
            let example = try OfflinePairingRoom(.settings)
            defer { example.close() }
            let bus = example.bus
            let gate = example.gate
            let timer = example.room.timer
            let first = try await example.start()
            example.holdForPrompt()
            MuseLink.permissionResumeFailed(in: bus, revision: gate.revision, authorization: .denied)
            XCTAssertFalse(gate.waitingPermission)
            XCTAssertTrue(gate.showingBluetoothDetail(in: bus))
            XCTAssertEqual(bus.link.status, .unpaired)
            example.room.leavePairingPage(example.page)
            example.page = UUID()
            example.room.showPairingPage(example.page, session: example.room.accessSession)
            let revision = gate.revision
            let stopped = example.stopped
            var expected = bus.link
            let start = language.select("Start pairing", "ペアリングを開始", "开始配对", "開始配對")
            let settings = language.select("Settings", "設定", "设置", "設定")
            for access in [CBManagerAuthorization.allowedAlways, .denied, .restricted, .notDetermined, .allowedAlways] {
                gate.refreshBluetoothDetail(in: bus, authorization: access, language: language)
                let detail = try XCTUnwrap(bus.link.pairingDetail)
                XCTAssertEqual(detail.contains(settings), access == .denied)
                XCTAssertEqual(detail.contains(start), access == .allowedAlways || access == .notDetermined)
                if access == .allowedAlways {
                    XCTAssertTrue(detail.contains(language.select("is allowed", "許可されました", "已允许", "已允許")))
                } else if access == .notDetermined {
                    XCTAssertTrue(detail.contains(language.select("undecided", "未選択", "尚未选择", "尚未選擇")))
                } else {
                    XCTAssertEqual(detail, LinkBluetoothHelp.refusal(access, in: language))
                    if access == .denied { XCTAssertTrue(detail.contains("iPad") && detail.contains("MusePad")) }
                }
                expected.pairingDetail = detail
                XCTAssertEqual(bus.link, expected)
                XCTAssertEqual(gate.revision, revision)
                XCTAssertNil(gate.permissionDeadline)
                XCTAssertEqual(example.started, [first])
                XCTAssertEqual(example.stopped, stopped)
            }
            XCTAssertEqual(bus.memo, "散歩の予定")
            XCTAssertEqual(bus.link.tokenSuffix, "••••")
            XCTAssertEqual(example.room.timer, timer)
            XCTAssertNotNil(PairingStep.bluetooth.startNotice(in: bus.link, waiting: gate.waitingPermission))
            XCTAssertThrowsError(try gate.resume(binding: example.binding, bus: bus, permitted: true))
            let next = try await example.start()
            XCTAssertNotEqual(next, first)
            XCTAssertFalse(gate.showingBluetoothDetail(in: bus))
        }
    }

    @MainActor func testDirectSetupReturnAfterRadioRefusalCannotReuseConsentOrConsumeAnotherPrompt() async throws {
        let example = try OfflinePairingRoom(.setup)
        defer { example.close() }
        let bus = example.bus
        let gate = example.gate
        let first = try await example.start()
        // Simulate a radio ending before the user leaves to change permission.
        gate.ended(first)
        gate.display(.bluetooth(.denied), in: bus)
        bus.link.status = .unpaired
        let previous = example.room.accessSession
        example.room.phaseChanged(.background, protectedData: true)
        XCTAssertEqual(example.room.overlay, .setup)
        XCTAssertNotEqual(previous, example.room.accessSession)
        example.room.foreground = true
        example.room.sync()
        gate.refreshBluetoothDetail(in: bus, authorization: .allowedAlways)
        XCTAssertEqual(bus.link.pairingDetail, LinkBluetoothHelp.afterRefusal(.allowedAlways))
        XCTAssertEqual(example.started, [first])
        XCTAssertThrowsError(try gate.resume(binding: example.binding, bus: bus, permitted: true))
        example.page = example.room.accessSession
        example.room.showPairingPage(example.page, session: example.room.accessSession)
        let second = try await example.start()
        XCTAssertNotEqual(first, second)
        example.holdForPrompt()
        let deadline = try XCTUnwrap(gate.permissionDeadline)
        let revision = gate.revision
        gate.refreshBluetoothDetail(in: bus, authorization: .restricted)
        XCTAssertEqual(gate.permissionDeadline, deadline)
        XCTAssertEqual(gate.revision, revision)
        XCTAssertEqual(example.started, [first, second])
        XCTAssertFalse(gate.showingBluetoothDetail(in: bus))
    }

    @MainActor func testBluetoothRefreshLeavesOtherDiagnosticsAndRegistrationsUntouched() throws {
        let example = try OfflinePairingRoom()
        defer { example.close() }
        let gate = example.gate
        let bus = example.bus
        func unexpectedRead() -> CBManagerAuthorization {
            XCTFail("No permission check is needed for this state")
            return .allowedAlways
        }
        gate.refreshBluetoothDetail(in: bus, authorization: unexpectedRead())
        XCTAssertNil(bus.link.pairingDetail)
        gate.display(.bluetooth(.restricted), in: bus)
        gate.refreshBluetoothDetail(in: bus, authorization: .denied)
        let denial = try XCTUnwrap(bus.link.pairingDetail)
        XCTAssertEqual(denial, LinkBluetoothHelp.refusal(.denied))
        // Even identical text from a different source is not permission state.
        gate.display(.message(denial), in: bus)
        gate.refreshBluetoothDetail(in: bus, authorization: unexpectedRead())
        XCTAssertEqual(bus.link.pairingDetail, denial)
        gate.display(.bluetooth(.denied), in: bus)
        bus.link.pairingDetail = LinkPairingAccess.stopped
        gate.refreshBluetoothDetail(in: bus, authorization: unexpectedRead())
        XCTAssertEqual(bus.link.pairingDetail, LinkPairingAccess.stopped)
        let original = bus.link
        let changes: [(inout RoomLinkState) -> Void] = [
            { $0.vaultAccess = .locked }, { $0.status = .damaged }, { $0.status = .enrolling },
            { $0.tokenSuffix = nil }, { $0.owner = "existing"; $0.status = .reconnecting }
        ]
        for change in changes {
            bus.link = original
            gate.display(.bluetooth(.denied), in: bus)
            change(&bus.link)
            let before = bus.link
            gate.refreshBluetoothDetail(in: bus, authorization: unexpectedRead())
            XCTAssertEqual(bus.link, before)
        }
        XCTAssertTrue(example.started.isEmpty)
    }

    @MainActor func testAChangedRegistrationRetiresItsOldPromptAndKeepsTheCurrentMessage() async throws {
        let example = try OfflinePairingRoom(.settings)
        defer { example.close() }
        _ = try await example.start()
        example.holdForPrompt()
        let revision = example.gate.revision
        example.bus.link.owner = "existing"
        example.bus.link.status = .reconnecting
        example.bus.link.pairingDetail = "Current registration"
        let current = example.bus.link
        MuseLink.permissionResumeFailed(in: example.bus, revision: revision, authorization: .denied)
        XCTAssertFalse(example.gate.waitingPermission)
        XCTAssertEqual(example.bus.link, current)
        XCTAssertThrowsError(try example.gate.resume(binding: example.binding, bus: example.bus, permitted: true))
        XCTAssertEqual(example.started.count, 1)
    }

    @MainActor func testLinkedRegistrationKeepsItsOwnerWhenLeavingTokenManagement() throws {
        let example = try OfflinePairingRoom(.settings)
        defer { example.close() }
        let unpaired = example.shown()
        example.bus.link.owner = "existing"
        example.bus.link.status = .reconnecting
        example.room.sync()
        let before = example.bus.link
        XCTAssertEqual(PairingStep.bluetooth.resolved(in: before), .controls("existing"))
        example.leave(unpaired)
        XCTAssertEqual(example.room.overlay, .settings)
        example.leave(example.shown(.token), from: .token)
        XCTAssertNil(example.room.overlay)
        XCTAssertEqual(example.bus.link, before)
        XCTAssertTrue(example.started.isEmpty)
        XCTAssertEqual(example.bus.memo, "散歩の予定")
    }

    @MainActor func testHiddenPhoneCallAllowsOfflineExitButOnlyANewVisitCanStartPairing() async throws {
        for step in [PairingStep.token, .bluetooth] {
            let example = try OfflinePairingRoom(.settings)
            defer { example.close() }
            let bus = example.bus
            let room = example.room
            let timer = room.timer
            let oldVisit = RegistrationCallCheck(bus)
            let oldButton = example.shown(step)
            XCTAssertTrue(oldVisit.permits(bus))
            bus.phoneBusy = true
            room.sync()
            XCTAssertNil(room.overlay)
            XCTAssertFalse(bus.phoneCardVisible)
            room.present(.setup)
            room.showPairingPage(UUID(), session: room.accessSession)
            XCTAssertEqual(room.overlay, .setup)
            XCTAssertTrue(bus.registrationHeldForCall)
            let held = RegistrationCallCheck(bus)
            XCTAssertFalse(held.permits(bus))
            XCTAssertFalse(example.review.request(in: bus))
            example.leave(oldButton, from: step)
            XCTAssertEqual(room.overlay, .setup)
            example.leave(example.shown(step), from: step)
            XCTAssertNil(room.overlay)
            XCTAssertTrue(example.started.isEmpty)
            XCTAssertEqual(example.draftsDiscarded, 1)
            bus.phoneBusy = false
            room.sync()
            XCTAssertFalse(bus.registrationHeldForCall)
            XCTAssertFalse(oldVisit.permits(bus) || held.permits(bus))
            XCTAssertTrue(example.started.isEmpty)
            XCTAssertEqual(bus.link.tokenSuffix, "••••")
            XCTAssertEqual(bus.memo, "散歩の予定")
            XCTAssertEqual(room.timer, timer)
            room.present(.settings)
            room.showPairingPage(UUID(), session: room.accessSession)
            XCTAssertTrue(RegistrationCallCheck(bus).permits(bus))
            XCTAssertTrue(example.started.isEmpty)
            let started = try await example.start()
            XCTAssertEqual(example.started, [started])
            bus.stopPairing()
            XCTAssertEqual(example.stopped, [started])
            XCTAssertEqual(bus.link.tokenSuffix, "••••")
            XCTAssertEqual(bus.memo, "散歩の予定")
            XCTAssertEqual(room.timer, timer)
        }
    }

    @MainActor func testRegistrationCallPauseNamesTheRecoveryStepsAtLargeTypeInFourLanguages() throws {
        for language in CabinLanguage.allCases {
            let notice = RegistrationCallHelp(language: language)
            let message = notice.message
            let token = language.select("save a token", "トークンの保存", "保存令牌", "儲存權杖")
            let end = language.select("all calls to end", "すべての通話が終わる", "所有通话结束", "所有通話結束")
            let release = language.select("manually release", "手動で解除", "手动解除", "手動解除")
            let path = language.select("Settings → Phone", "「設定」→「スマートフォン」", "“设置”→“手机”", "「設定」→「手機」")
            let retry = language.select("try again", "もう一度操作", "再试一次", "再試一次")
            var remaining = message[...]
            for step in [token, "Muse", end, "iPhone"] {
                let range = try XCTUnwrap(remaining.range(of: step))
                remaining = remaining[range.upperBound...]
            }
            let recovery = try XCTUnwrap(remaining.range(of: retry))
            XCTAssertTrue(remaining[..<recovery.lowerBound].contains(release))
            XCTAssertTrue(remaining[..<recovery.lowerBound].contains(path))
            XCTAssertFalse(message.contains("Bluetooth"))
            XCTAssertFalse(message.contains(language.select("passcode", "パスコード", "密码", "密碼")))
            let host = UIHostingController(rootView: notice.environment(\.dynamicTypeSize, .accessibility5))
            host.safeAreaRegions = []
            let narrow = host.sizeThatFits(in: CGSize(width: 220, height: 6000))
            let wide = host.sizeThatFits(in: CGSize(width: 600, height: 6000))
            XCTAssertLessThanOrEqual(narrow.width, 220.5)
            XCTAssertGreaterThan(narrow.height, wide.height)
        }
    }

    @MainActor func testRegistrationNoticeExplainsTimerAndReminderChoicesAtLargeTypeInFourLanguages() {
        let current = PairingReminderNotice().message
        XCTAssertTrue(current.contains(RoomSettings.pageTitle))
        XCTAssertTrue(current.contains(ReminderSettings.title))
        XCTAssertTrue(current.contains(RoomReminderKind.timer.label))
        for language in CabinLanguage.allCases {
            let notice = PairingReminderNotice(language: language)
            let message = notice.message
            XCTAssertTrue(message.contains(language.select("saves your Muse registration", "Museの登録を保存",
                                                          "保存 Muse 注册信息", "儲存 Muse 註冊資訊")))
            XCTAssertTrue(message.contains(language.select("running timer continues", "タイマーは続きます",
                                                          "计时器会继续倒计时", "計時器會繼續倒數")))
            XCTAssertTrue(message.contains(language.select("turns off local reminders", "通知はすべてオフ",
                                                          "关闭已选的本机提醒", "關閉已選的本機提醒")))
            XCTAssertTrue(message.contains(language.select("cancels pending alerts", "通知の予約も解除",
                                                          "取消已安排的提醒", "取消已排定的提醒")))
            XCTAssertTrue(message.contains(language.select("Settings → Local reminders", "「設定」→「このiPadの通知」",
                                                          "“设置”→“本机提醒”", "「設定」→「本機提醒」")))
            let host = UIHostingController(rootView: notice.environment(\.dynamicTypeSize, .accessibility5))
            host.safeAreaRegions = []
            let narrow = host.sizeThatFits(in: CGSize(width: 220, height: 6000))
            let wide = host.sizeThatFits(in: CGSize(width: 600, height: 6000))
            XCTAssertLessThanOrEqual(narrow.width, 220.5)
            XCTAssertGreaterThan(narrow.height, wide.height)
        }
    }

    @MainActor func testRefusalAndRestrictionHaveSeparateGuidanceAndLargeOfflineActionsInFourLanguages() throws {
        for language in CabinLanguage.allCases {
            let denied = try XCTUnwrap(LinkBluetoothHelp.refusal(.denied, in: language))
            let restricted = try XCTUnwrap(LinkBluetoothHelp.refusal(.restricted, in: language))
            let settings = language.select("Settings", "設定", "设置", "設定")
            XCTAssertTrue(denied.contains(settings))
            XCTAssertFalse(restricted.contains(settings))
            XCTAssertTrue(restricted.contains(language.select("restricts", "制限", "限制", "限制")))
            XCTAssertNil(LinkBluetoothHelp.refusal(.notDetermined, in: language))
            XCTAssertNil(LinkBluetoothHelp.refusal(.allowedAlways, in: language))
            for active in [false, true] {
                let option = PairingOfflineOption(stopping: active, language: language) {
                    XCTFail("Laying out the form must not activate its controls")
                }
                XCTAssertTrue(option.explanation.contains(language.select("Memo", "メモ", "备忘", "備忘")))
                XCTAssertTrue(option.explanation.contains(language.select("Timer", "タイマー", "计时器", "計時器")))
                XCTAssertTrue(option.explanation.contains(language.select("token", "トークン", "令牌", "權杖")))
                XCTAssertEqual(option.title.contains(language.select("Stop", "停止", "停止", "停止")), active)
                let host = UIHostingController(rootView: option.environment(\.dynamicTypeSize, .accessibility5))
                host.safeAreaRegions = []
                let size = host.sizeThatFits(in: CGSize(width: 220, height: 6000))
                XCTAssertLessThanOrEqual(size.width, 220.5)
                XCTAssertGreaterThan(size.height, 44)
            }
        }
    }
}
#endif
