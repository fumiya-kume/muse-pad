#if os(iOS) && DEBUG
import SwiftUI
import XCTest
@testable import MusePad

/// No media bindings, microphone, Link connection or music controller.
@MainActor private final class TextWakeRoom {
    let room: RoomController
    let media: MuseMedia
    var bus: RoomBus { room.bus }
    var devicePermits = true
    var attempts = 0
    var sent = [String]()
    var fail = false
    var disconnect = false
    var beforeWrite: (() -> Void)?
    var afterWrite: (() -> Void)?
    let question = "明日の予定を教えて"

    init() {
        let room = RoomController(display: RoomPreviewScreen(), defaults: RoomPreviewDefaults.isolated(),
                                  installFeatures: { _, _ in })
        self.room = room
        media = MuseMedia(bus: room.bus)
        room.foreground = true
        room.resting = .automatic
        bus.link.owner = "synthetic-listener"
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.update(room.currentConditions())
        media.owner = bus.link.owner
        media.choices.enabled = true
        bus.media.wakeEnabled = true
        bus.sendText = { _ in XCTFail("A wake request needs a revocable upload permission") }
        bus.sendWakeText = { [weak self] text, allowed in
            guard let self else { return }
            self.attempts += 1
            self.bus.link.sending = true
            defer { self.bus.link.sending = false }
            XCTAssertTrue(allowed(), "A request may continue its own upload")
            self.beforeWrite?()
            guard allowed() else { throw CancellationError() }
            if self.disconnect { self.bus.link.status = .offline }
            if self.fail { throw RoomFailure("Synthetic failure") }
            self.sent.append(text)
            self.afterWrite?()
            try Task.checkCancellation()
            self.bus.lines = [RoomLine(id: "answer", speaker: .muse, text: "Sample reply")]
        }
    }

    func arm() -> TextWakeAdmission {
        bus.media.wakeListening = true
        var admission = TextWakeAdmission(media)
        admission.simulatedPermissions = { [weak self] in self?.devicePermits == true }
        return admission
    }

    func recognize(_ phrase: String? = nil, admission: TextWakeAdmission? = nil) {
        media.receivedWakeText(phrase ?? question, admission: admission ?? arm())
    }

    func close() {
        media.pendingAction?.cancel()
        beforeWrite = nil
        afterWrite = nil
        room.phaseChanged(.background, protectedData: true)
    }
}

final class TextWakeTests: XCTestCase {
    @MainActor func testOneRequestRevealsChatAbovePreviousRightWidgetAndRenewsActivity() async throws {
        let f = TextWakeRoom()
        defer { f.close() }
        f.room.wake()
        f.bus.widgets = [RoomWidget(id: "right", name: "Calendar", right: true)]
        XCTAssertTrue(f.bus.showWidget("right", 60))
        XCTAssertTrue(f.room.rightWidget)
        f.room.sleep(manual: false)
        XCTAssertTrue(f.room.restingCoverVisible)
        XCTAssertNil(f.room.idleDeadline)
        let admission = f.arm()
        f.recognize(admission: admission)
        f.recognize(admission: admission)
        let delivery = try XCTUnwrap(f.media.pendingAction)
        XCTAssertEqual(f.room.resting, .awake)
        XCTAssertFalse(f.bus.conditions.autoRest)
        XCTAssertEqual(f.bus.panel, .chat)
        XCTAssertFalse(f.room.rightWidget)
        XCTAssertNil(f.bus.selectedWidget)
        XCTAssertNil(f.room.temporary)
        XCTAssertFalse(f.bus.media.wakeListening)
        XCTAssertFalse(f.bus.media.inCall)
        await delivery.value
        XCTAssertEqual(f.attempts, 1)
        XCTAssertEqual(f.sent, [f.question])
        XCTAssertEqual(f.bus.lines.last?.text, "Sample reply")
        XCTAssertNil(f.media.pendingAction)
        let deadline = try XCTUnwrap(f.room.idleDeadline)
        XCTAssertGreaterThan(deadline.timeIntervalSinceNow, 55)
        f.room.scheduleChanged()
        XCTAssertEqual(f.bus.panel, .chat)
    }

    @MainActor func testFailureAppearsInAwakeRoomWithoutAnAutomaticRetry() async throws {
        for disconnect in [false, true] {
            let f = TextWakeRoom()
            defer { f.close() }
            f.fail = true
            f.disconnect = disconnect
            f.recognize()
            let delivery = try XCTUnwrap(f.media.pendingAction)
            await delivery.value
            XCTAssertFalse(f.room.restingCoverVisible)
            XCTAssertEqual(f.bus.panel, .chat)
            XCTAssertNotNil(f.room.toast)
            XCTAssertEqual(f.attempts, 1)
            XCTAssertTrue(f.sent.isEmpty)
            XCTAssertNil(f.media.pendingAction)
        }
    }

    @MainActor func testDismissalKeepsRestAndDisplayShortcutCanShowItsCardWithoutChat() {
        let f = TextWakeRoom()
        defer { f.close() }
        for dismissal in ["キャンセル", "never mind", "stop"] {
            f.recognize(dismissal)
            XCTAssertEqual(f.room.resting, .automatic)
            XCTAssertNil(f.room.idleDeadline)
            XCTAssertNil(f.media.pendingAction)
            XCTAssertEqual(f.bus.panel, .center)
        }
        f.bus.widgets = [RoomWidget(id: "sky", name: "Weather")]
        f.recognize("show weather")
        XCTAssertEqual(f.room.resting, .awake)
        XCTAssertEqual(f.bus.selectedWidget, "sky")
        XCTAssertEqual(f.bus.panel, .widgets)
        XCTAssertEqual(f.room.temporary, "sky")
        XCTAssertNotNil(f.room.idleDeadline)
        XCTAssertNil(f.media.pendingAction)
        XCTAssertTrue(f.sent.isEmpty)
    }

    @MainActor func testRecognizedQuestionsAndQuotedCommandsReachChatIntact() async throws {
        // Exercise only the text returned by the device. No assumption is
        // made about which locales supply punctuation or quotation marks.
        for (suffix, expected) in [(", next?", "next?"), ("、次？。", "次？。"),
                                   ("：『終了して』", "『終了して』"), ("，取消？", "取消？"),
                                   ("　「結束通話」", "「結束通話」"), (", “show weather”", "“show weather”"),
                                   (", 'next'", "'next'"), (", stop?", "stop?")] {
            let f = TextWakeRoom()
            defer { f.close() }
            f.bus.widgets = [RoomWidget(id: "sky", name: "Weather")]
            for word in ["next", "次"] {
                _ = try f.media.choices.shortcuts.register(word, rules: [
                    ["command": "widget.show", "params": ["name": "Weather"]]
                ], widgets: ["Weather"])
            }
            let request = try XCTUnwrap(AppleListener.postPhraseRequest(suffix))
            XCTAssertEqual(request, expected)
            f.recognize(request)
            let delivery = try XCTUnwrap(f.media.pendingAction, suffix)
            await delivery.value
            XCTAssertEqual(f.sent, [expected], suffix)
            XCTAssertEqual(f.attempts, 1)
            XCTAssertNil(f.bus.selectedWidget)
            XCTAssertNil(f.media.call)
        }
    }

    @MainActor func testOrdinaryWakeSeparatorsRetainShortcutsAndUnquotedDismissals() throws {
        for raw in ["", " 、 ", "…", " ？ ", "。！"] {
            XCTAssertNil(AppleListener.postPhraseRequest(raw), raw)
        }
        let f = TextWakeRoom()
        defer { f.close() }
        f.recognize(try XCTUnwrap(AppleListener.postPhraseRequest(", that's all.")))
        XCTAssertEqual(f.room.resting, .automatic)
        XCTAssertNil(f.media.pendingAction)
        f.bus.widgets = [RoomWidget(id: "sky", name: "Weather")]
        let request = try XCTUnwrap(AppleListener.postPhraseRequest("、　show weather  "))
        XCTAssertEqual(request, "show weather")
        f.recognize(request)
        XCTAssertEqual(f.bus.selectedWidget, "sky")
        XCTAssertNil(f.media.pendingAction)
        XCTAssertTrue(f.sent.isEmpty)
    }

    @MainActor func testOwnerWakeTakesPriorityWhileIncomingInvitationIsStillChecking() async throws {
        let f = TextWakeRoom()
        defer { f.close() }
        let admission = f.arm()
        let op = SoundOperation("muserooms.call", started: f.media.now, chat: f.bus.link.selection,
                                pairing: f.media.generation)
        op.phase = .checking
        f.media.sound = op
        XCTAssertTrue(f.media.eligibleForStandby(microphoneGranted: true))
        XCTAssertTrue(admission.permits(f.media))
        XCTAssertNil(f.media.invitationAnswer())
        f.recognize(admission: admission)
        let delivery = try XCTUnwrap(f.media.pendingAction)
        await delivery.value
        XCTAssertEqual(f.sent, [f.question])
        guard case .failure? = op.result else { return XCTFail("The owner must supersede the incoming offer") }
        XCTAssertNil(f.media.sound)
        XCTAssertNil(f.bus.media.invitation)
        XCTAssertFalse(f.bus.media.capturing)
    }

    @MainActor func testDisabledNameOrAliasNeverRevealsAnotherCardAfterWake() async throws {
        for (phrase, word, short) in [("Show newsplease", "newsplease", "news"),
                                     ("musepadを見せて", "musepad", "pad"),
                                     ("ミューズパッドを見せて", "ミューズパッド", "パッド"),
                                     ("ミューズニュースを出して", "ミューズニュース", "ニュース"),
                                     ("少し天気を見せて", "少し天気", "天気")] {
            for target in [word, "Owner label"] {
                for disabled in [true, false] {
                    let f = TextWakeRoom()
                    defer { f.close() }
                    f.bus.widgets = [RoomWidget(id: "intended", name: target),
                                     RoomWidget(id: "other", name: short)]
                    if target != word { f.bus.resolveWidget = { $0 == SpokenText.key(word) ? target : nil } }
                    if disabled { f.media.choices.shortcuts.disabledWidgets.insert(target) }
                    f.recognize(phrase)
                    if disabled {
                        let delivery = try XCTUnwrap(f.media.pendingAction, phrase)
                        await delivery.value
                        XCTAssertEqual(f.sent, [phrase])
                        XCTAssertNil(f.bus.selectedWidget)
                    } else {
                        XCTAssertEqual(f.bus.selectedWidget, "intended", phrase)
                        XCTAssertNil(f.media.pendingAction)
                        XCTAssertTrue(f.sent.isEmpty)
                    }
                }
            }
        }
    }

    @MainActor func testStaleOrBlockedRecognitionCannotWakeOrRunAShortcut() {
        enum Block: CaseIterable {
            case manual, muted, background, protectedData, presence, phone, unlockedAgain, changedOwner
            case permission, disabled, changedPhrase, newSession, staleChat, damagedChat, settings, browser
        }
        for block in Block.allCases {
            let f = TextWakeRoom()
            defer { f.close() }
            let admission = f.arm()
            switch block {
            case .manual: f.room.resting = .manual
            case .muted: f.room.muted = true
            case .background: f.room.foreground = false
            case .protectedData: f.bus.link.vaultAccess = .locked
            case .presence: f.bus.presenceAllowed = false
            case .phone: f.bus.phoneBusy = true
            case .unlockedAgain: f.room.muted = true; f.room.muted = false
            case .changedOwner: f.bus.link.owner = "new"
            case .permission: f.devicePermits = false
            case .disabled: f.media.choices.enabled = false
            case .changedPhrase: f.media.choices.method = .text; f.media.choices.method = .standard
            case .newSession: f.media.generation = UUID()
            case .staleChat: f.bus.link.selection = "Other"; f.bus.link.selection = "Main"
            case .damagedChat: f.bus.link.chatStorage = .damaged
            case .settings: f.room.overlay = .settings
            case .browser: f.bus.browserVisible = true
            }
            let rest = f.room.resting
            f.bus.widgets = [RoomWidget(id: "sky", name: "Weather")]
            for phrase in [f.question, "show weather"] {
                f.bus.media.wakeListening = true
                f.recognize(phrase, admission: admission)
                XCTAssertEqual(f.room.resting, rest, String(describing: block))
                XCTAssertEqual(f.bus.panel, .center)
                XCTAssertNil(f.media.pendingAction)
                XCTAssertNil(f.bus.selectedWidget)
                XCTAssertEqual(f.attempts, 0)
            }
        }
    }

    @MainActor func testQueuedQuestionCannotFollowAReplacedDestinationOrReenabledPermission() async throws {
        enum Change: CaseIterable { case presence, chatID, repaired, lock, method, enabled, owner, away }
        for change in Change.allCases {
            let f = TextWakeRoom()
            defer { f.close() }
            f.recognize()
            let delivery = try XCTUnwrap(f.media.pendingAction)
            switch change {
            case .presence: f.bus.presenceAllowed = false; f.bus.presenceAllowed = true
            case .chatID: f.bus.link.selectionID = UUID(); f.bus.link.selectionID = nil
            case .repaired: f.bus.link.chatGeneration &+= 1
            case .lock: f.room.muted = true; f.room.muted = false
            case .method: f.media.choices.method = .paused; f.media.choices.method = .standard
            case .enabled: f.media.choices.enabled = false; f.media.choices.enabled = true
            case .owner: f.bus.link.owner = "replacement"; f.bus.link.owner = "synthetic-listener"
            case .away: f.room.phaseChanged(.background, protectedData: false)
            }
            await delivery.value
            XCTAssertEqual(f.attempts, 0, String(describing: change))
            XCTAssertTrue(f.sent.isEmpty)
            XCTAssertNil(f.media.pendingAction)
        }
    }

    @MainActor func testChangingOnlyTheActiveThreadRetiresTheOldListenerAndPendingUpload() async throws {
        let f = TextWakeRoom()
        defer { f.close() }
        let side = UUID()
        f.bus.link.activeChat = "Main"
        let before = f.bus.wakeRequestRevision
        var stopped = 0
        f.bus.stopTextListener = { stopped += 1 }
        f.bus.link.activeChatID = side
        XCTAssertNotEqual(f.bus.wakeRequestRevision, before)
        XCTAssertEqual(stopped, 1)
        f.bus.link.activeChatID = side
        XCTAssertEqual(stopped, 1)
        f.bus.stopTextListener = nil
        f.bus.link.activeChat = nil
        f.bus.link.activeChatID = nil

        let late = f.arm()
        XCTAssertTrue(late.permits(f.media))
        f.bus.link.activeChatID = side
        f.bus.link.activeChatID = nil
        XCTAssertFalse(late.permits(f.media))
        f.recognize(admission: late)
        XCTAssertNil(f.media.pendingAction)
        XCTAssertEqual(f.attempts, 0)
        f.beforeWrite = { [weak f] in
            f?.bus.link.activeChatID = side
            f?.bus.link.activeChatID = nil
        }
        f.recognize()
        let queued = try XCTUnwrap(f.media.pendingAction)
        await queued.value
        XCTAssertEqual(f.attempts, 1)
        XCTAssertTrue(f.sent.isEmpty)
        f.beforeWrite = nil
        f.recognize()
        let next = try XCTUnwrap(f.media.pendingAction)
        await next.value
        XCTAssertEqual(f.sent, [f.question])
    }

    @MainActor func testRetiringInputStopsQueuedWritesButLeavesAcceptedReplyReadable() async throws {
        for accepted in [false, true] {
            let f = TextWakeRoom()
            defer { f.close() }
            let interrupt = { [weak f] in
                guard let f else { return }
                f.room.muted = true
                f.media.halt()
            }
            if accepted { f.afterWrite = interrupt }
            else { f.beforeWrite = interrupt }
            f.recognize()
            let delivery = try XCTUnwrap(f.media.pendingAction)
            await delivery.value
            XCTAssertEqual(f.attempts, 1)
            XCTAssertEqual(f.sent, accepted ? [f.question] : [])
            XCTAssertEqual(f.bus.lines.last?.text, accepted ? "Sample reply" : nil)
            XCTAssertNil(f.room.toast)
            XCTAssertNil(f.media.pendingAction)
            XCTAssertTrue(f.room.muted)
            XCTAssertFalse(f.bus.media.wakeListening)
        }
    }

    @MainActor func testDelayedShortcutStopsWhenInputPermissionExpires() async throws {
        let f = TextWakeRoom()
        defer { f.close() }
        var applied = [Int]()
        f.bus.setBrightness = { applied.append($0); return $0 }
        let steps: [RoomCommand.Object] = [30, 70].map {
            ["command": "display.set_brightness", "params": ["percent": $0]]
        }
        _ = try f.media.choices.shortcuts.register("reading time", rules: steps, widgets: [])
        f.recognize("reading time")
        XCTAssertEqual(f.room.resting, .awake)
        XCTAssertEqual(applied, [30])
        let action = try XCTUnwrap(f.media.pendingAction)
        f.devicePermits = false
        await action.value
        XCTAssertEqual(applied, [30])
        XCTAssertNil(f.media.pendingAction)
        XCTAssertTrue(f.sent.isEmpty)
    }

    @MainActor func testTrackChangeWaitChecksRevocationEvenOnFinalTick() async throws {
        for revokedAt in [1, 45] {
            var ticks = 0
            do {
                try await MusicDeck.waitForTrackChange(pending: { ticks < revokedAt },
                                                        active: { ticks < revokedAt },
                                                        pause: { ticks += 1 })
                XCTFail("A revoked shortcut resumed after the previous track changed")
            } catch is CancellationError {}
            XCTAssertEqual(ticks, revokedAt)
        }
        var ticks = 0
        try await MusicDeck.waitForTrackChange(pending: { ticks < 2 }, active: { true },
                                                pause: { ticks += 1 })
        XCTAssertEqual(ticks, 2)
    }
}
#endif

#if os(iOS) && DEBUG
extension TextWakeTests {
    @MainActor func testLateDetectionCannotConsumeTheNextListener() {
        let f = TextWakeRoom()
        defer { f.close() }
        let stale = f.arm()
        f.media.stopStandby()
        let current = f.arm()
        XCTAssertNotEqual(stale.listener, current.listener)
        f.media.heard(.matched(WakeBridge()), admission: stale)
        f.media.heard(.expired, admission: stale)
        f.recognize(admission: stale)
        XCTAssertTrue(f.bus.media.wakeListening)
        XCTAssertNil(f.media.bridge)
        XCTAssertNil(f.media.call)
        XCTAssertNil(f.media.pendingAction)
        XCTAssertEqual(f.attempts, 0)
    }
}
#endif

#if os(iOS) && DEBUG
extension TextWakeTests {
    @MainActor func testBothFreshAndDelayedWakeCallbacksAreBlockedWhileSuspendedOrAwaitingEnd() {
        for suspended in [true, false] {
            let f = TextWakeRoom()
            defer { f.close() }
            f.bus.widgets = [RoomWidget(id: "sky", name: "Weather")]
            let previous = f.arm()
            XCTAssertTrue(previous.permits(f.media))
            if suspended { f.bus.link.suspended = true }
            else { f.bus.link.awaitingCallEnd = true }
            let during = f.arm()
            XCTAssertFalse(previous.permits(f.media))
            XCTAssertFalse(during.permits(f.media))
            f.recognize("show weather", admission: during)
            XCTAssertNil(f.bus.selectedWidget)
            XCTAssertNil(f.media.pendingAction)
            XCTAssertEqual(f.attempts, 0)
            f.bus.link.suspended = false
            f.bus.link.awaitingCallEnd = false
            XCTAssertFalse(previous.permits(f.media))
            XCTAssertFalse(during.permits(f.media))
            XCTAssertTrue(f.arm().permits(f.media))
        }
    }

    @MainActor func testAOneBreathRequestCannotInheritLastTurnsMusicReceipt() {
        let f = TextWakeRoom()
        defer { f.close() }
        f.bus.widgets = [RoomWidget(id: "sky", name: "Weather")]
        var echoes = MusicEchoes()
        let before = f.media.music.scope(f.media)
        echoes.dispatchedLocally(.next, scope: before, now: 1)
        f.recognize("show weather")
        let current = f.media.music.scope(f.media)
        XCTAssertNotEqual(current.conversation, before.conversation)
        XCTAssertFalse(echoes.consume(.next, scope: current, now: 1.1))
        XCTAssertNil(f.media.call)
        XCTAssertEqual(f.bus.selectedWidget, "sky")
    }
}
#endif
