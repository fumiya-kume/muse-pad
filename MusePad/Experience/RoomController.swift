#if os(iOS)
import CryptoKit
import SwiftUI
import UIKit

enum RoomOverlay: String, Identifiable {
    case settings, setup, memo, unlock, consent, nextChat, updates, wakeSettings, registrationRecovery
    var id: String { rawValue }
}

enum CabinRest { case awake, automatic, manual }
enum LocalTour { case off, widgets, sample }

extension RoomConditions {
    /// Opening even the local release details changes the room's input and
    /// audio policy. Consult live signals as well as the room's snapshot so a
    /// last-moment recording or approval wins over a previously rendered tap.
    @MainActor func allowsReleaseTransition(on bus: RoomBus) -> Bool {
        foreground && !inCall && !phoneBusy && !preparingConversation && !pendingDecision &&
            !preserveCall && !bus.phoneBusy && !bus.phoneCardVisible && !bus.phonePromptVisible &&
            !bus.browserDecisionVisible && !bus.trainingVisible && bus.spokenPromptID == nil &&
            !bus.media.inCall && !bus.media.announcement && !bus.media.noteRecording &&
            !bus.media.capturing && bus.media.invitation == nil && bus.media.phase != .incoming &&
            !bus.link.sending && !bus.link.chatCreating && bus.link.activeChat == nil &&
            !bus.link.closingCall && !bus.link.awaitingCallEnd
    }
}

struct MemoAccess: Equatable {
    let session: UUID
    let owner: String?
}

struct DeferredConversation {
    let phase: RoomPhase
    let capturing: Bool
    let countdown: Int?
    let end: () -> Void
}

/// Identity of the visible PIN field, captured before the comparison.
struct RoomUnlockTarget: Equatable {
    let session: UUID
    let owner: String?
    let policy: UInt64
    let route: RoomOverlay
    let destination: RoomOverlay
    let request: UUID?
}

struct ApprovalRequest: Identifiable {
    let id = UUID()
    let owner: String
    let title: String
    let message: String
    let deadline: Date
    let limit: ContinuousClock.Instant
    let rest: CabinRest
    let question: OwnerQuestion?
    let action: String
    let phonePrompt: Bool
    let training: Bool
    let trainingAccess: ((TrainingReviewAccess) -> Void)?
}

enum NativeCard {
    static let today = ".today"
    static let timer = ".timer"
    static let memo = ".memo"
    static let player = ".player"
}

@MainActor final class RoomController: ObservableObject {
    let bus = RoomBus()
    let protection: RoomProtection
    let releases: RoomReleases
    let reminders: RoomReminders
    let shortcuts: RoomShortcutEntry?
    @Published private(set) var approval: ApprovalRequest?
    @Published var drafts = RoomDrafts()
    @Published var brightnessAllowed = false {
        didSet {
            if oldValue != brightnessAllowed { bus.brightnessPermissionRevision &+= 1 }
            defaults.set(brightnessAllowed, forKey: "room.brightnessAllowed")
            if !brightnessAllowed { restoreBrightness() }
        }
    }
    @Published var showRestore = false
    private var answer: CheckedContinuation<Bool,Never>?
    private var decisionDeadline: Task<Void,Never>?
    let displayBrightness: RoomBrightness
    @Published var timer = CabinTimer() {
        didSet {
            guard timer != oldValue else { return }
            if let bytes = try? JSONEncoder().encode(timer) { defaults.set(bytes, forKey: "room.timer") }
            if timer.end != oldValue.end { expired = false }
            scheduleExpiry()
            if timer.end != oldValue.end { reminders.timerChanged() }
        }
    }
    @Published var light = CabinLight.automatic {
        didSet { defaults.set(light.rawValue, forKey: "room.light") }
    }
    @Published var sleepMinutes = 10 {
        didSet {
            defaults.set(sleepMinutes, forKey: "room.sleep")
            if let screen = reviewScreen { reviewInput(on: screen) }
            touch()
        }
    }
    @Published var keepAwake = false {
        didSet { defaults.set(keepAwake, forKey: "room.awake"); sync() }
    }
    @Published var muted = false {
        didSet {
            if muted != oldValue { reminders.retireTap() }
            defaults.set(muted, forKey: "room.muted")
            sync()
        }
    }
    private var widgetUnlock = UUID()
    private var widgetReview = UUID()
    @Published var overlay: RoomOverlay? {
        didSet {
            guard oldValue != overlay else { return }
            // A swipe can clear SwiftUI's binding before the dismissal
            // animation completes. A new visit must already require a PIN.
            if overlay == nil, unlocked { unlocked = false }
            accessSession = UUID()
            // The widget can briefly hand off to its own local confirmation.
            // Opening Settings or any other sheet retires that review.
            let confirming = (oldValue == nil && overlay == .consent) || (oldValue == .consent && overlay == nil)
            if !confirming { widgetReview = UUID() }
            reconcileReview()
        }
    }
    @Published private(set) var accessSession = UUID() {
        didSet { if oldValue != accessSession { bus.pairingAccess.dismiss() } }
    }
    @Published private(set) var displayWindow: UUID?
    private var hadRegistration = false
    @Published var resting = CabinRest.awake {
        didSet { if oldValue != resting { tourVisit = UUID() } }
    }
    @Published var tour = LocalTour.off {
        didSet {
            if oldValue == .sample, tour != .sample {
                sampleOrigin = nil
                sampleAnswer = nil
            }
        }
    }
    private var sampleOrigin: String?
    @Published var sampleAnswer: Int?
    @Published var chosen = NativeCard.today
    @Published var toast: String? {
        didSet { serviceAdvice = nil }
    }
    @Published var now = Date()
    @Published var foreground = false
    @Published var unlocked = false {
        didSet {
            if oldValue != unlocked { widgetUnlock = UUID() }
            if oldValue && !unlocked && bus.passcodeSet { bus.pairingAccess.dismiss() }
        }
    }
    @Published private(set) var temporary: String?
    private(set) var cardPresentation: UUID?
    @Published private(set) var cardVisit = UUID()
    private var dismissedDuringCall = Set<String>()
    private var temporaryIsExplicit = false
    private(set) var temporaryDeadline: Date?
    private var schedulePending = false
    private var chosenByUser = false
    @Published var secondary: String?
    @Published var compactSecondary = false
    @Published var expired = false
    private var activity = RoomInactivity()
    private var restAtDeparture: CabinRest?
    private(set) var reviewTimer = RoomReviewTimer()
    private var reviewTask: Task<Void, Never>?
    private(set) var idleDeadline: Date?
    private var idleTask, alertTask, expiryTask, spotlightTask: Task<Void, Never>?
    private let defaults: UserDefaults
    private var phoneInProgress = false
    private var temporaryWake: UUID?
    private var displayedNotes = Set<UUID>()
    // A verified unpaired room is distinct from a registration that has
    // not been read yet. Keep existing paired owners' saved values intact.
    private enum RestOwner: Equatable {
        case unpaired
        case paired(String)

        var marker: Data {
            switch self {
            case .unpaired: return Data("unpaired".utf8) // Distinct from every 32-byte owner digest.
            case .paired(let owner): return Data(SHA256.hash(data: Data(owner.utf8)))
            }
        }
    }
    private var mountedRestOwner: RestOwner?
    private let manualRestKey = "room.manualRestOwner"
    private var tourVisit = UUID()
    private var serviceAdvice: (owner: String, suspended: Bool, since: Date?)?
    private var outageOwner: String?
    private(set) var outageSince: Date?
    @Published var preparingConversation: RoomCallRequest?
    var pendingConversation: Task<Void, Never>?
    private var outage: Task<Void, Never>?
    var expectedOverlay = RoomOverlay.settings {
        didSet { if oldValue != expectedOverlay { bus.pairingAccess.dismiss() } }
    }
    var isNight: Bool { light.night(at: now) }
    var local: Bool { bus.link.owner == nil }
    var registrationAvailable: Bool { bus.link.registrationVerified }
    var memoAccess: MemoAccess? {
        guard foreground, registrationAvailable, reviewCurrent, overlay == .memo else { return nil }
        return MemoAccess(session: accessSession, owner: bus.link.owner)
    }

    func saveMemo(_ text: String, for access: MemoAccess) async throws {
        guard !Task.isCancelled, access == memoAccess, let save = bus.saveMemo else { throw CancellationError() }
        let visit = cardVisit
        try await save(text)
        guard !Task.isCancelled, access == memoAccess else { throw CancellationError() }
        // A pinned memo can have opened automatically. Saving is a user
        // choice too: show the result (including the empty card) through
        // the usual inactivity interval before resuming the schedule.
        if visit == cardVisit, bus.panel == .widgets, chosen == NativeCard.memo,
           bus.selectedWidget == NativeCard.memo, temporary == nil {
            chosenByUser = true
            userInput()
        }
        closeOverlay()
    }

    /// A retained name, avatar or memo is not evidence that this launch has
    /// established who owns it. Only registration recovery is reachable until then.
    func destination(for route: RoomOverlay) -> RoomOverlay {
        let target = route == .unlock ? expectedOverlay : route
        // A retry can restore the registration before the next SwiftUI update.
        // A sheet opened over a resting room must never become full Settings.
        if target == .registrationRecovery { return settingsAllowed ? .registrationRecovery : .unlock }
        if !registrationAvailable { return settingsAllowed ? .settings : .unlock }
        if route != .memo && !settingsAllowed { return .unlock }
        return target
    }

    private var recoveringAtRest: Bool {
        overlay == .registrationRecovery || (overlay == .unlock && expectedOverlay == .registrationRecovery)
    }

    /// Both direct setup and a child of Settings can host pairing. The
    /// parent sheet alone does not prove that the user is still on that page.
    func showPairingPage(_ id: UUID, session: UUID) {
        guard let route = overlay, session == accessSession else { return }
        let target = destination(for: route)
        guard target == .setup || target == .settings else { return }
        let policy = bus.trainingPolicyRevision
        let phone = bus.trainingPhoneRevision
        let presence = bus.chatPermissionRevision
        let byPhone = bus.passcodeSet && !unlocked
        bus.pairingAccess.present(id) { [weak self] in
            guard let self, self.foreground, self.resting == .awake, !self.deciding,
                  self.overlay == route, self.accessSession == session, self.registrationAvailable,
                  self.settingsAllowed, self.destination(for: route) == target,
                  self.bus.trainingPolicyRevision == policy else { return false }
            return !byPhone || (self.bus.trainingPhoneRevision == phone && self.bus.chatPermissionRevision == presence)
        }
    }

    func leavePairingPage(_ id: UUID) {
        bus.pairingAccess.dismiss(id)
    }

    /// UIKit is configured for a single scene. Only one SwiftUI root may ever
    /// attach the sheet and foreground observers, even during a scene handoff.
    func attachWindow(_ id: UUID) {
        guard displayWindow == nil else {
            if displayWindow != id {
                shortcuts?.retire()
                closeOverlay()
                bus.stopPairing()
                sync()
            }
            return
        }
        displayWindow = id
    }

    func detachWindow(_ id: UUID) {
        guard displayWindow == id else { return }
        closeOverlay()
        phaseChanged(.background)
        displayWindow = nil
    }

    var restingCoverVisible: Bool { resting != .awake && !bus.phoneCardVisible }
    // A note may briefly reveal the room without ending its automatic rest.
    var underlyingRest: CabinRest { resting == .awake && temporaryWake != nil ? .automatic : resting }
    var verifiedOwner: Bool {
        foreground && reviewCurrent && (unlocked || (registrationAvailable && bus.trustedDevicePresent && bus.presenceAllowed))
    }
    var settingsAllowed: Bool { reviewCurrent && (!bus.passcodeSet || verifiedOwner) }

    var unlockTarget: RoomUnlockTarget? {
        guard foreground, reviewCurrent, let route = overlay, destination(for: route) == .unlock,
              !bus.phoneCardVisible, !bus.browserVisible, !(recoveringAtRest && registrationAvailable) else { return nil }
        if route == .consent {
            guard let approval, stillVisible(approval) else { return nil }
        } else if approval != nil { return nil }
        return RoomUnlockTarget(session: accessSession, owner: bus.link.owner,
                                policy: bus.trainingPolicyRevision, route: route,
                                destination: route == .unlock ? expectedOverlay : route,
                                request: approval?.id)
    }

    @discardableResult
    func acceptUnlock(_ target: RoomUnlockTarget) -> Bool {
        guard unlockTarget == target, !Task.isCancelled else { return false }
        unlocked = true
        return true
    }
    private var otherDecision: Bool {
        approval != nil || bus.phonePromptVisible || bus.spokenPromptID != nil || bus.trainingVisible
    }
    var deciding: Bool { otherDecision || bus.browserDecisionVisible }
    var nextChatVisible: Bool { overlay == .nextChat || (overlay == .unlock && expectedOverlay == .nextChat) }
    var inConversation: Bool { bus.media.inCall || bus.media.invitation != nil }
    var rightOccupied: Bool {
        bus.phoneCardVisible || bus.media.invitation != nil ||
            (bus.media.inCall && !bus.media.deferringCard)
    }
    var deferredConversation: DeferredConversation? {
        let media = bus.media
        guard resting == .awake, media.inCall, media.deferringCard, !rightOccupied else { return nil }
        let remaining = media.countdown.flatMap { (1...5).contains($0) ? $0 : nil }
        return DeferredConversation(phase: media.phase, capturing: media.capturing,
                                    countdown: remaining, end: bus.endCall)
    }

    var protecting: Bool {
        editingDraft || inConversation || bus.media.noteRecording || rightOccupied || bus.browserVisible ||
            overlay != nil || bus.phoneBusy || bus.link.sending || deciding
    }
    var shownWidget: RoomWidget? { bus.widgets.first { $0.id == chosen } }
    var rightWidget: Bool {
        !rightOccupied && bus.panel == .chat && shownWidget?.right == true && bus.selectedWidget == chosen
    }
    var nextCards: [String] {
        // Saving or clearing a real memo must not reorder the tour's pages.
        // The ordinary room still puts a saved memo just after the player.
        let pinned = !bus.memo.isEmpty && tour == .off
        var items = [String]()
        if bus.player != nil { items.append(NativeCard.player) }
        if pinned { items.append(NativeCard.memo) }
        items += bus.widgets.map(\.id)
        items += [NativeCard.today, NativeCard.timer]
        if !pinned { items.append(NativeCard.memo) }
        return items
    }

    func preferredCard(on panel: RoomPanel) -> String? {
        guard panel != .center else { return nil }
        if let id = bus.scheduledWidgetsBySide[panel],
           bus.widgets.contains(where: { $0.id == id && $0.right == (panel == .chat) }) { return id }
        if panel == .chat { return nil }
        return bus.widgets.last(where: { !$0.right })?.id ?? nextCards.first
    }

    func fullCard(_ item: String) -> Bool {
        bus.widgets.first(where: { $0.id == item })?.full == true
    }

    init(display: (any BrightnessDisplay)? = nil, defaults: UserDefaults = .standard,
         notificationCenter: RoomReminderCenter? = nil,
         shortcuts: RoomShortcutEntry? = nil,
         installFeatures: @MainActor (RoomBus, RoomReleases) -> Void = { bus, releases in
             DisplayCommands.install(in: bus)
             releases.install(in: bus)
             RoomFeatures.install(in: bus)
         }) {
        protection = RoomProtection()
        releases = RoomReleases()
        self.defaults = defaults
        reminders = RoomReminders(defaults: defaults, center: notificationCenter)
        self.shortcuts = shortcuts
        displayBrightness = RoomBrightness(screen: display ?? UIScreen.main)
        if let bytes = defaults.data(forKey: "room.timer"),
           let saved = try? JSONDecoder().decode(CabinTimer.self, from: bytes) {
            timer = saved
        }
        keepAwake = defaults.bool(forKey: "room.awake")
        muted = defaults.bool(forKey: "room.muted")
        let minutes = defaults.object(forKey: "room.sleep") as? Int ?? 10
        sleepMinutes = [0, 5, 10, 30, 60].contains(minutes) ? minutes : 10
        light = CabinLight(rawValue: defaults.string(forKey: "room.light") ?? "") ?? .automatic
        brightnessAllowed = defaults.bool(forKey: "room.brightnessAllowed")
        bus.passcodeSet = protection.configured
        bus.widgetWindow = { [weak self] surface in
            guard let self, self.foreground, self.registrationAvailable, self.resting == .awake,
                  self.reviewCurrent, self.approval == nil, self.bus.media.invitation == nil else { return nil }
            let session: UUID
            switch surface {
            case .settings:
                guard self.overlay == .settings ||
                        (self.overlay == .unlock && self.expectedOverlay == .settings) else { return nil }
                session = self.accessSession
            case .prompt:
                guard self.overlay == nil else { return nil }
                session = self.widgetReview
            }
            return WidgetWindow(session: session, localUnlock: self.unlocked ? self.widgetUnlock : nil)
        }
        bus.interruptForPhone = { [weak self] in
            guard let self else { return }
            // Observation can precede SwiftUI reconciliation.
            if self.preparingConversation != nil { self.cancelPreparedConversation() }
            if self.overlay != nil || self.approval != nil { self.closeOverlay() }
            if self.bus.browserVisible { self.bus.closeBrowser() }
            if self.secondary != nil { self.cancelSpotlight() }
        }
        bus.retireQuestion = { [weak self] id in
            guard let self, let request = self.approval, request.question?.id == id else { return }
            self.resolveApproval(false, id: request.id)
        }
        bus.authorizeQuestion = { [weak self] question in
            guard let self, !Task.isCancelled, question.valid(), self.bus.passcodeSet,
                  !self.verifiedOwner else { return false }
            return await self.requestApproval(title: question.title, message: question.message,
                                              action: question.action, forPhone: question.kind == .phone,
                                              question: question)
        }
        bus.authorizeOwner = { [weak self] in
            guard let self, self.foreground, !Task.isCancelled, self.approval == nil,
                  !self.bus.phonePromptVisible, !self.bus.trainingVisible, self.bus.spokenPromptID == nil,
                  !self.bus.phoneBusy, !self.bus.phoneCardVisible else { return false }
            if self.verifiedOwner { return true }
            if self.bus.passcodeSet {
                return await self.requestApproval(
                    title: cabinText("Confirm access", "アクセスの確認", "确认访问权限", "確認存取權限"),
                    message: cabinText("Allow the pending request on this iPad?", "このiPadで保留中の操作を許可しますか？",
                            "要允许这台 iPad 上待处理的请求吗？", "要允許這部 iPad 上待處理的要求嗎？"),
                    action: cabinText("Allow once", "今回のみ許可", "仅允许一次", "只允許一次"))
            }
            return await self.verifyDeviceOwner()
        }
        bus.refreshBrowserDecision = { [weak self] in
            guard let self, self.foreground, self.bus.conditions.foreground,
                  self.bus.media.inCall || self.bus.conditions.inCall else { return }
            self.bus.update(self.currentConditions())
        }
        bus.trainingSettingsAccess = { [weak self] in
            guard let self, self.foreground, self.registrationAvailable, self.settingsAllowed,
                  let route = self.overlay, [.settings, .wakeSettings].contains(self.destination(for: route)) else { return nil }
            return TrainingReviewAccess(self.bus, locallyUnlocked: self.unlocked, settingsSession: self.accessSession)
        }
        bus.leaveTrainingSettings = { [weak self] in
            guard let self, self.foreground, self.registrationAvailable, self.settingsAllowed,
                  let route = self.overlay, [.settings, .wakeSettings].contains(self.destination(for: route)),
                  !self.deciding, !self.bus.browserVisible, !self.bus.phoneBusy else { return false }
            self.closeOverlay()
            self.sync()
            return true
        }
        bus.reviewTraining = { [weak self] in
            guard let self, self.bus.trainingVisible, self.foreground, self.registrationAvailable else { return nil }
            if self.settingsAllowed {
                return TrainingReviewAccess(self.bus, locallyUnlocked: self.unlocked)
            }
            // The local unlock ends with the sheet. Bind its actual basis
            // before dismissal, even if a phone also connects during review.
            var access: TrainingReviewAccess?
            let accepted = await self.requestApproval(
                title: cabinText("Review wake training", "呼びかけ学習を確認", "查看唤醒词训练", "檢視喚醒詞訓練"),
                message: cabinText("Unlock to review this step. You will decide separately before any action.",
                                   "ロックを解除して内容を確認します。操作ごとに別の確認があります。", "请解锁以查看此步骤。执行操作前会另行确认。", "請解鎖以檢視此步驟。執行操作前會另外確認。"),
                action: cabinText("Review", "確認する", "查看", "檢視"), forTraining: true, trainingAccess: { access = $0 })
            return accepted ? access : nil
        }
        bus.confirmChat = { [weak self] name, greeting in
            guard let self else { return false }
            return await self.requestApproval(
                title: cabinText("Create a chat?", "会話を作成しますか？", "要创建新对话吗？", "要建立新對話嗎？"),
                message: cabinText("Chat name", "会話名", "对话名称", "對話名稱") + "  " + name + "\n\n" +
                    cabinText("The first message will be", "最初に送信するメッセージ", "即将发送的首条消息", "即將傳送的首則訊息") + "\n" + greeting,
                action: cabinText("Send and create", "送信して作成", "发送并创建", "傳送並建立"), presentOverRest: true)
        }
        bus.notify = { [weak self] in self?.show($0) }
        bus.activity = { [weak self] in self?.touch() }
        bus.revealWakeRequest = { [weak self] in self?.revealWakeRequest($0) ?? false }
        bus.wakeRoomActive = { [weak self] in
            guard let self else { return false }
            return self.resting == .awake && self.canRevealWakeRequest
        }
        bus.rest = { [weak self] in self?.sleep(manual: true) }
        bus.showWidget = { [weak self] key, seconds in
            guard let self else { return false }
            let card = self.bus.widgets.first { $0.name == key || $0.id == key }?.id
            let id = card ?? (key == "music_player" ? NativeCard.player : key)
            return self.spotlight(id, seconds: seconds)
        }
        bus.showWidgetOnUpdate = { [weak self] key, seconds in
            guard let self, self.bus.media.inCall, !self.dismissedDuringCall.contains(key),
                  self.bus.selectedWidget == nil else { return false }
            return self.spotlight(key, seconds: seconds)
        }
        bus.hideWidget = { [weak self] in self?.hideSpotlight() ?? false }
        bus.showPlayer = { [weak self] in _ = self?.spotlight(NativeCard.player, seconds: 15, automated: true) }
        bus.requestMusic = { [weak self] seconds in
            guard let self, seconds > 0 else { return false }
            return self.spotlight(NativeCard.player, seconds: seconds)
        }
        bus.openPlayer = { [weak self] in
            guard let self else { return }
            _ = self.bus.requestMusic(self.bus.media.inCall ? 20 : 15)
        }
        bus.dismissPlayer = { [weak self] in
            guard let self, self.temporary == NativeCard.player || self.secondary == NativeCard.player else { return }
            _ = self.hideSpotlight()
        }
        bus.dismissPausedPlayer = { [weak self] in
            guard let self else { return }
            if self.temporary == NativeCard.player || self.secondary == NativeCard.player {
                self.bus.dismissPlayer()
            } else if self.temporary == nil, self.secondary == nil, self.bus.panel == .widgets,
                      self.bus.selectedWidget == NativeCard.player, self.overlay == nil,
                      !self.rightOccupied, !self.deciding, !self.bus.browserVisible {
                // A voice pause also closes a player opened by swiping.
                // A focus timeout must leave manually opened cards alone.
                self.closeCard()
            }
        }
        bus.spotlightMusic = { [weak self] seconds in
            if seconds > 0 { _ = self?.spotlight(NativeCard.player, seconds: seconds, automated: true) }
            else { self?.bus.dismissPlayer() }
        }
        bus.brightnessPercent = { [weak self] in self?.displayBrightness.percent ?? 0 }
        bus.setBrightness = { [weak self] percent in
            guard let self else { throw RoomFailure("Display unavailable") }
            return try self.applyBrightness(percent)
        }
        bus.onReset { [weak self] in self?.clearOwner() }
        bus.preparationsChanged = { [weak self] in self?.reminders.preparationsChanged() }
        installFeatures(bus, releases)
        reminders.connect(self)
        shortcuts?.connect(self)
    }

    #if DEBUG
    /// A separate initializer avoids installing any device or network services.
    /// The real room model still owns navigation, cards and sample interactions.
    init(preview: RoomPreviewScene) {
        let local = RoomPreviewDefaults.isolated()
        defaults = local
        reminders = RoomReminders(defaults: local)
        shortcuts = nil
        protection = RoomProtection(preview: ())
        releases = RoomReleases(current: "Preview", record: local.unusedRecord, preferences: local, load: { [] })
        displayBrightness = RoomBrightness(screen: RoomPreviewScreen())
        bus.link.vaultAccess = .ready
        light = preview.light
        now = preview.time
        switch preview {
        case .day, .night: break
        case .widgets: startTour()
        case .sample:
            startTour()
            sample()
            sampleAnswer = 0
        }
    }
    #endif

    func verifyDeviceOwner() async -> Bool {
        guard foreground, !Task.isCancelled else { return false }
        let session = accessSession
        let owner = bus.link.owner
        let access = bus.link.vaultAccess
        guard await protection.deviceOwner() else { return false }
        // A biometric sheet can complete before the scene returns to active.
        // Actual backgrounding or a lock invalidates this session immediately.
        for _ in 0..<20 {
            guard !Task.isCancelled, session == accessSession,
                  owner == bus.link.owner, access == bus.link.vaultAccess else { return false }
            if foreground { return reviewCurrent }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return false
    }

    private func requestApproval(title: String, message: String, action: String, forPhone: Bool = false,
                                 forTraining: Bool = false, question: OwnerQuestion? = nil, presentOverRest: Bool = false,
                                 trainingAccess: ((TrainingReviewAccess) -> Void)? = nil) async -> Bool {
        guard let owner = bus.link.owner, foreground, registrationAvailable, bus.link.status == .ready, overlay == nil,
              !bus.browserVisible, !bus.phoneBusy, !bus.phoneCardVisible, bus.presenceAllowed,
              approval == nil, bus.media.invitation == nil,
              bus.phonePromptVisible == forPhone, bus.spokenPromptID == nil, bus.trainingVisible == forTraining,
              (resting == .awake || presentOverRest), question?.valid() != false, !Task.isCancelled else { return false }
        let request = ApprovalRequest(owner: owner, title: title, message: message,
                                      deadline: Date().addingTimeInterval(40), limit: .now.advanced(by: .seconds(40)),
                                      rest: resting, question: question, action: action, phonePrompt: forPhone,
                                      training: forTraining, trainingAccess: trainingAccess)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer = continuation
                approval = request
                overlay = .consent
                sync()
                decisionDeadline = Task { [weak self] in
                    do { try await Task.sleep(until: request.limit, clock: .continuous) } catch { return }
                    self?.expireApproval(id: request.id, at: .now)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolveApproval(false, id: request.id) }
        }
    }

    func expireApproval(id: UUID, at now: ContinuousClock.Instant) {
        guard let request = approval, id == request.id, now >= request.limit else { return }
        resolveApproval(false, id: id)
        sync()
    }

    // The sheet may cover a sleeping room. It never changes the underlying
    // rest policy. A separate change of that policy invalidates the question.
    private func stillVisible(_ request: ApprovalRequest) -> Bool {
        foreground && overlay == .consent && registrationAvailable && resting == request.rest &&
            request.question?.valid() != false && Date.now < request.deadline &&
            ContinuousClock.now < request.limit && bus.link.owner == request.owner && bus.link.status == .ready &&
            !bus.phoneBusy && !bus.phoneCardVisible && request.phonePrompt == bus.phonePromptVisible &&
            request.training == bus.trainingVisible && bus.media.invitation == nil &&
            bus.spokenPromptID == nil && !bus.browserVisible && bus.presenceAllowed
    }

    /// Record a decision made on the visible sheet, including VoiceOver
    /// activation. Expiry, cancellation and service callbacks use resolveApproval.
    func answerReview(_ allowed: Bool, id: UUID) {
        guard let request = approval, request.id == id else { return }
        if reviewCurrent, stillVisible(request) { userInput() }
        resolveApproval(allowed, id: id)
    }

    func resolveApproval(_ allowed: Bool, id: UUID? = nil) {
        guard let request = approval, id == nil || request.id == id else { return }
        let valid = allowed && id == request.id && settingsAllowed && stillVisible(request) &&
            (request.question == nil || unlocked)
        if valid, request.training, let access = TrainingReviewAccess(bus, locallyUnlocked: unlocked) {
            request.trainingAccess?(access)
        }
        decisionDeadline?.cancel()
        protection.cancel()
        let pending = answer
        answer = nil
        approval = nil
        overlay = nil
        unlocked = false
        pending?.resume(returning: valid)
    }

    private func clearOwner() {
        shortcuts?.retire()
        reminders.reset()
        // A replacement may go straight from one verified registration to
        // the next without a frame in which the room appears locked.
        dismissToast()
        if displayWindow != nil { defaults.removeObject(forKey: manualRestKey) }
        mountedRestOwner = nil
        temporaryWake = nil
        displayedNotes.removeAll()
        resting = .awake
        // A token replacement can keep setup open. Its previous navigation
        // and decisions must not survive even a synchronous re-registration.
        accessSession = UUID()
        drafts = RoomDrafts()
        resolveApproval(false)
        protection.cancel()
        brightnessAllowed = false
        restoreBrightness()
        tour = .off
        sampleAnswer = nil
        chosen = NativeCard.today
        cancelSpotlight()
        dismissedDuringCall.removeAll()
        schedulePending = false
        chosenByUser = false
        timer.cancel()
        unlocked = false
        if overlay != .setup { overlay = nil }
    }

    func protectionLost() {
        overlay = nil
        unlocked = false
        resolveApproval(false)
        phaseChanged(.background, protectedData: false)
    }

    func phaseChanged(_ phase: ScenePhase) {
        phaseChanged(phase, protectedData: UIApplication.shared.isProtectedDataAvailable)
    }

    func phaseChanged(_ phase: ScenePhase, protectedData: Bool) {
        // Capture the first departure, including active → inactive → background.
        // A temporary interruption over a resting room does not count as awake.
        if foreground, phase != .active || !protectedData {
            restAtDeparture = underlyingRest
        }
        if !protectedData { reminders.retireTap() }
        if !protectedData || phase == .background || (foreground && phase != .active) {
            shortcuts?.retire()
        }
        foreground = phase == .active && protectedData
        if !foreground {
            tourVisit = UUID()
            cancelIdle()
            expiryTask?.cancel()
            UIApplication.shared.isIdleTimerDisabled = false
            restoreBrightness()
            if approval != nil { resolveApproval(false) }
            if !protection.authenticatingDeviceOwner {
                protection.cancel()
                unlocked = false
            }
            if phase == .background || !protectedData {
                protection.cancel()
                accessSession = UUID()
                unlocked = false
                if overlay != .setup || bus.passcodeSet || !protectedData || !local { overlay = nil }
                bus.stopPairing()
            }
            sync()
            return
        }
        let returningAwake = restAtDeparture == .awake && underlyingRest == .awake
        let returningAsleep = restAtDeparture == .automatic && underlyingRest == .automatic
        restAtDeparture = nil
        protection.reload()
        bus.passcodeSet = protection.configured
        now = .now
        sync()
        scheduleExpiry(returningAsleep: returningAsleep)
        reminders.synchronize(force: true)
        handleIdle(returningAwake: returningAwake)
    }

    /// A complete one-breath request has no call phase to wake the room.
    /// Check the live window as well as Media's last published conditions.
    private var canRevealWakeRequest: Bool {
        bus.media.wakeEnabled && !inConversation && !bus.media.noteRecording &&
        !deciding && !bus.phoneCardVisible && !bus.browserVisible && overlay == nil &&
        currentConditions().permitsConversation(existing: false)
    }

    private func revealWakeRequest(_ target: WakeDestination) -> Bool {
        guard canRevealWakeRequest else { return false }
        if resting == .automatic { wake() }
        guard resting == .awake, canRevealWakeRequest else { return false }
        switch target {
        case .chat:
            // This also dismisses a right-hand or temporary widget and
            // protects the request from the next scheduled card change.
            move(to: .chat, preferScheduled: false)
            return bus.panel == .chat && bus.selectedWidget == nil
        case .shortcut:
            touch()
            return true
        }
    }

    /// The Media service has already admitted the wake. A shortcut can
    /// arrive before SwiftUI observes the change to the conversation phase.
    func revealAutomaticWake() {
        guard resting == .automatic, inConversation, bus.media.wakeEnabled,
              !deciding, !bus.phoneCardVisible, !bus.browserVisible, overlay == nil,
              currentConditions().permitsConversation(existing: true) else { return }
        resting = .awake
        now = Date()
        touch()
    }

    /// An incoming card may temporarily sit above the dimmed room. It does
    /// not revoke the owner's request to keep the microphone asleep.
    func reconcilePhoneActivity() {
        if bus.phoneCardVisible && resting == .automatic {
            temporaryWake = UUID()
            resting = .awake
            now = Date()
        }
        let occupied = bus.phoneBusy || bus.phoneCardVisible
        guard occupied != phoneInProgress else { return }
        phoneInProgress = occupied
        if occupied {
            // A hidden system call can still be active. Discard the old
            // invitation as well as any local example interrupted by the call.
            tourVisit = UUID()
            if tour != .off { tour = .off; sampleAnswer = nil }
            cancelIdle()
        } else { touch() }
    }

    private var verifiedRestOwner: RestOwner? {
        guard registrationAvailable else { return nil }
        if let owner = bus.link.owner { return .paired(owner) }
        return .unpaired
    }

    // The foreground transition can restore the registration synchronously,
    // before SwiftUI observes the new owner. Keep taps pending until the room
    // has applied that owner's saved rest choice.
    var ownerRestPending: Bool {
        guard let owner = verifiedRestOwner else { return false }
        return mountedRestOwner != owner
    }

    private func restoreOwnerRest() {
        // Wait for verified registration. An inaccessible vault cannot
        // activate a microphone or revoke a prior explicit rest request.
        guard displayWindow != nil, let owner = verifiedRestOwner,
              mountedRestOwner != owner else { return }
        let changed = mountedRestOwner != nil
        mountedRestOwner = owner
        let saved = defaults.data(forKey: manualRestKey)
        if saved == owner.marker { resting = .manual }
        else if changed || saved != nil {
            defaults.removeObject(forKey: manualRestKey)
            resting = .awake
        }
        temporaryWake = nil
        displayedNotes.removeAll()
    }

    private func reconcileRestInterruption() {
        let notes = Set(bus.phoneNoticeIDs)
        if resting == .automatic, approval?.rest == .automatic {
            // The sheet covers the room. Do not invalidate its owner check
            // by waking behind it. A still-current note can appear afterwards.
            displayedNotes.formIntersection(notes)
            return
        }
        let newNote = !notes.isSubset(of: displayedNotes)
        displayedNotes = notes
        if resting == .automatic, newNote || bus.media.invitation != nil {
            temporaryWake = UUID()
            resting = .awake
            now = Date()
        }
        guard temporaryWake != nil else { return }
        if resting != .awake || (bus.media.inCall && bus.media.invitation == nil) {
            temporaryWake = nil
            return
        }
        guard !bus.phoneBusy, !bus.phoneCardVisible, !deciding, notes.isEmpty,
              bus.media.invitation == nil, overlay == nil else { return }
        temporaryWake = nil
        cancelIdle()
        resting = .automatic
    }

    /// Service activity and visual refreshes do not count as the user
    /// taking over the room after a temporary interruption.
    func userInput() {
        // A schedule refresh can change cards without a new user choice.
        // Only a real interaction supersedes the pending notification here.
        reminders.retireTap()
        temporaryWake = nil
        touch()
    }

    /// Phone and training overlays sit outside the room's gesture tree.
    /// A delayed gesture from an earlier interruption cannot take over a new one.
    var interruptionInput: (@MainActor () -> Void)? {
        guard let visit = temporaryWake else { return nil }
        let session = accessSession
        return { [weak self] in
            guard let self, self.foreground, self.resting == .awake, self.temporaryWake == visit,
                  self.accessSession == session, self.overlay == nil else { return }
            self.userInput()
        }
    }

    /// The shortcut offers only navigation in an ordinary, awake room.
    /// Never take over a brief interruption of an underlying rest period.
    var acceptsShortcut: Bool {
        foreground && displayWindow != nil && registrationAvailable && bus.conditions.foreground &&
        bus.conditions.owner == bus.link.owner && bus.chatAllowed && !bus.noticePermissionPending &&
        resting == .awake && temporaryWake == nil && !protecting && tour == .off &&
        bus.phoneNoticeIDs.isEmpty && attention == nil && toast == nil && !showRestore &&
        currentConditions().allowsReleaseTransition(on: bus)
    }

    func sync() {
        defer { shortcuts?.refresh() }
        if recoveringAtRest && registrationAvailable { closeOverlay() }
        restoreOwnerRest()
        if !bus.media.inCall { dismissedDuringCall.removeAll() }
        let lostRegistration = hadRegistration && !registrationAvailable
        hadRegistration = registrationAvailable
        if lostRegistration {
            // Keep private storage intact. Dismiss the previous owner's views
            // and invalidate any in-flight settings authorization immediately.
            closeOverlay()
            tourVisit = UUID()
            tour = .off
            sampleAnswer = nil
            cancelSpotlight()
            chosen = NativeCard.today
            schedulePending = false
            chosenByUser = false
            bus.panel = .center
            bus.selectedWidget = nil
            dismissToast()
            if bus.browserVisible { bus.closeBrowser() }
            if bus.media.inCall || bus.media.noteRecording || bus.media.invitation != nil { bus.endCall() }
        }
        reconcileBrightness()
        reconcileDrafts()
        // A note can finish microphone authorization after the user has left
        // its controls. Never record or auto-send from a hidden composer.
        if bus.media.noteRecording && (bus.panel != .chat || overlay != nil ||
            bus.browserVisible || deciding || resting != .awake || rightOccupied) {
            bus.endCall()
        }
        if let request = approval, !stillVisible(request) {
            resolveApproval(false)
        }
        if bus.phonePromptVisible && overlay != nil && overlay != .consent { closeOverlay() }
        reconcilePhoneActivity()
        reconcileRestInterruption()
        revealAutomaticWake()
        if bus.phoneCardVisible && (secondary != nil || overlay != nil || bus.browserVisible) {
            if bus.browserVisible { bus.closeBrowser() }
            if overlay != nil { closeOverlay() }
            cancelSpotlight()
        }
        reconcileReview()
        if let pending = preparingConversation, !pending.current(in: self) { cancelPreparedConversation() }
        bus.update(currentConditions())
        // Link can first verify the owner inside update. Publish the owner's
        // rest policy to media before any notification is allowed to navigate.
        if displayWindow != nil, ownerRestPending {
            restoreOwnerRest()
            bus.update(currentConditions())
        }
        reminders.synchronize()
        UIApplication.shared.isIdleTimerDisabled = foreground && registrationAvailable && (inConversation || bus.trainingVisible ||
            (bus.browserVisible && bus.browserPlaying && !bus.phoneBusy && !bus.phoneCardVisible) ||
            (keepAwake && overlay == nil && !bus.browserVisible))
        if rightOccupied {
            if tour != .off { tour = .off }
            if bus.panel != .chat { bus.panel = .chat }
            if secondary == nil, bus.media.inCall, bus.media.invitation == nil, !bus.phoneCardVisible,
               let temporary { secondary = temporary }
            if bus.selectedWidget != secondary { bus.selectedWidget = secondary }
        }
        restoreDisplay()
        dismissRetiredServiceAdvice()
        // Retrying alternates between discovery and an unavailable service.
        // Those transitions are one outage for the same foreground owner.
        let waiting = foreground && bus.link.waitingForService ? bus.link.owner : nil
        let began: Date? = waiting == nil ? nil : bus.link.unavailableSince ??
            (waiting == outageOwner ? outageSince : nil) ?? Date.now
        if waiting != outageOwner || began != outageSince {
            outageOwner = waiting
            outageSince = began
            outage?.cancel()
            outage = nil
            if let waiting, let began {
                let delay = max(0, began.addingTimeInterval(120).timeIntervalSinceNow)
                outage = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    guard !Task.isCancelled, let self, self.foreground, self.bus.link.waitingForService,
                          self.bus.link.owner == waiting, self.outageSince == began else { return }
                    self.now = Date()
                }
            }
        }
    }

    func currentConditions() -> RoomConditions {
        let phase: RoomPhase
        if bus.phoneCardVisible { phase = .incoming }
        else if resting != .awake { phase = .sleep }
        else if bus.media.invitation != nil { phase = .incoming }
        else if bus.media.phase != .idle { phase = bus.media.phase }
        else if bus.media.playing { phase = .music }
        // Discovery retries can change the transport status while the
        // verified account still reports the same suspended VM.
        else if bus.link.suspended && bus.link.verifiedMediaOwner != nil { phase = .sleep }
        else { phase = .idle }
        let privateSheet = nextChatVisible || overlay == .consent
        let blockRoom = overlay != nil || bus.browserVisible || bus.phonePromptVisible
        let preserve = bus.media.inCall && (privateSheet || bus.browserVisible || bus.phonePromptVisible)
        let hold = privateSheet || bus.phonePromptVisible || bus.trainingVisible || bus.browserDecisionVisible
        return RoomConditions(
            foreground: foreground, muted: muted, manualRest: resting == .manual,
            autoRest: resting == .automatic, modal: blockRoom, preserveCall: preserve,
            holdInput: hold, pendingDecision: deciding || privateSheet, preparingConversation: preparingConversation != nil,
            browserDecisionOnly: bus.browserDecisionVisible && !otherDecision && !privateSheet,
            authorized: foreground && settingsAllowed, phoneBusy: bus.phoneBusy,
            presenceAllowed: bus.presenceAllowed, night: isNight, linked: !local,
            ready: registrationAvailable && bus.link.status == .ready, inCall: bus.media.inCall,
            owner: bus.link.owner, phase: phase)
    }

    private var reviewScreen: RoomReviewTimer.Screen? {
        if overlay != nil { return .sheet(accessSession) }
        return bus.spokenPromptID.map(RoomReviewTimer.Screen.widget)
    }

    private var reviewCurrent: Bool {
        guard let screen = reviewScreen else { return true }
        return reviewTimer.expired(at: .now) != screen
    }

    func reviewInput(on screen: RoomReviewTimer.Screen, at time: ContinuousClock.Instant = .now) {
        guard foreground, screen == reviewScreen, screen == reviewTimer.screen else { return }
        if let request = approval, time >= request.limit {
            expireApproval(id: request.id, at: time)
            return
        }
        if reviewTimer.expired(at: time) == nil { temporaryWake = nil }
        reviewTimer.input(on: screen, sleepMinutes: sleepMinutes, at: time)
        reconcileReview(at: time, reschedule: true)
    }

    private func reconcileReview(at time: ContinuousClock.Instant = .now, reschedule: Bool = false) {
        let previous = reviewTimer.screen
        reviewTimer.show(reviewScreen, sleepMinutes: sleepMinutes, at: time)
        if let expired = reviewTimer.expired(at: time) {
            expireReview(expired, at: time)
            return
        }
        guard reschedule || previous != reviewTimer.screen || reviewTask == nil else { return }
        reviewTask?.cancel()
        reviewTask = nil
        guard let deadline = reviewTimer.deadline, let screen = reviewTimer.screen else { return }
        reviewTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled, let self, self.reviewTimer.deadline == deadline else { return }
            self.expireReview(screen, at: .now)
        }
    }

    func expireReview(_ screen: RoomReviewTimer.Screen, at time: ContinuousClock.Instant) {
        guard reviewScreen == screen, reviewTimer.expired(at: time) == screen else { return }
        reviewTask?.cancel()
        reviewTask = nil
        switch screen {
        case .sheet:
            closeOverlay()
        case .widget(let id):
            bus.deferWidgetQuestion?(id)
            guard bus.spokenPromptID != id else { return }
        }
        if foreground, (1...15).contains(sleepMinutes), resting == .awake, temporaryWake == nil, !protecting {
            sleep(manual: false)
        } else {
            sync()
            touch()
        }
    }

    func touch() {
        touch(at: .now)
    }

    func touch(at date: Date) {
        activity.touch(at: date)
        planIdle()
    }

    func handleIdle(returningAwake: Bool = false) {
        guard foreground, resting == .awake, temporaryWake == nil else { return }
        switch activity.event(at: Date(), sleepMinutes: sleepMinutes, protected: protecting) {
        case .stay: break
        case .recenter: resumeSchedule()
        case .dim:
            if returningAwake { reminders.recordReturn(.dimmed) }
            sleep(manual: false)
        }
        planIdle()
    }

    private func cancelIdle() {
        idleTask?.cancel()
        idleTask = nil
        idleDeadline = nil
    }

    private func planIdle() {
        cancelIdle()
        guard foreground, !protecting, resting == .awake else { return }
        let wait = activity.centered ? sleepMinutes * 60 : 60
        guard wait > 0 else { return }
        let deadline = activity.touched.addingTimeInterval(Double(wait))
        idleDeadline = deadline
        let delay = max(0.1, deadline.timeIntervalSinceNow)
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.handleIdle()
        }
    }

    private func manualChoice(at date: Date) -> Bool {
        chosenByUser && !activity.centered && date.timeIntervalSince(activity.touched) < 60
    }

    func scheduleChanged(at date: Date = .now) {
        guard !manualChoice(at: date) else { return }
        resumeSchedule()
    }

    /// A deadline keeps running under a sheet, browser or rest screen. Recheck
    /// it when the app wakes, even if its delayed task has not yet resumed.
    func restoreDisplay(at date: Date = .now) {
        if let deadline = temporaryDeadline, deadline <= date {
            _ = hideSpotlight(dismissed: false)
        } else if !protecting, resting == .awake,
                  (schedulePending || chosenByUser), !manualChoice(at: date) {
            resumeSchedule()
        }
    }

    func reconcileDeck() {
        let deck = nextCards
        let removed = [temporary, secondary, bus.selectedWidget].compactMap { $0 }.contains { !deck.contains($0) }
        if removed { cancelSpotlight() }
        if !deck.contains(chosen) {
            chosen = preferredCard(on: bus.panel) ?? deck.first ?? NativeCard.today
        }
        if removed {
            if rightOccupied { bus.selectedWidget = nil }
            else if bus.panel == .widgets, manualChoice(at: .now) { bus.selectedWidget = chosen }
            else {
                bus.selectedWidget = nil
                bus.panel = .center
                resumeSchedule()
            }
        } else if bus.selectedWidget == chosen, !rightOccupied,
                  let card = shownWidget, !chosenByUser {
            let side: RoomPanel = card.right ? .chat : .widgets
            if bus.panel != side { bus.panel = side }
        }
    }

    func finishedActivity(deferred: Bool) {
        if !bus.media.inCall { dismissedDuringCall.removeAll() }
        if nextChatVisible { closeOverlay() }
        if secondary == NativeCard.player, temporary == NativeCard.player, temporaryIsExplicit,
           !rightOccupied, !inConversation, bus.player != nil {
            secondary = nil
            compactSecondary = false
            open(NativeCard.player, deliberate: false)
            return
        }
        if secondary != nil { cancelSpotlight() }
        if deferred && temporary != nil { return }
        guard !rightOccupied && !inConversation else { return }
        move(to: .center, deliberate: false)
        chosenByUser = false
        touch()
        resumeSchedule()
    }

    func resumeSchedule() {
        guard !protecting, resting == .awake else {
            schedulePending = true
            return
        }
        schedulePending = false
        chosenByUser = false
        if let id = temporary ?? bus.scheduledWidget, nextCards.contains(id) {
            open(id, deliberate: false)
        } else if !bus.memo.isEmpty {
            open(NativeCard.memo, deliberate: false)
        } else {
            move(to: .center, deliberate: false)
        }
    }

    func sleep(manual: Bool) {
        guard !inConversation, !rightOccupied, !bus.phoneBusy, !deciding,
              manual || !editingDraft else { return }
        if overlay != nil { closeOverlay() }
        unlocked = false
        cancelIdle()
        temporaryWake = nil
        if manual { reminders.retireTap() }
        if manual, displayWindow != nil, let owner = verifiedRestOwner {
            defaults.set(owner.marker, forKey: manualRestKey)
        }
        resting = manual ? .manual : .automatic
        sync()
    }

    func wake() {
        reminders.retireTap()
        resumeFromRest()
    }

    private func resumeFromRest() {
        if resting == .manual, displayWindow != nil {
            guard foreground, let mountedRestOwner, verifiedRestOwner == mountedRestOwner else { return }
            defaults.removeObject(forKey: manualRestKey)
        }
        temporaryWake = nil
        resting = .awake
        now = .now
        touch()
        sync()
    }

    func toggleMute() {
        muted.toggle()
        if muted { bus.endCall() }
        show(muted ? cabinText("Microphone locked", "マイクをロックしました", "麦克风已锁定", "麥克風已鎖定")
             : cabinText("Microphone unlocked", "マイクのロックを解除しました", "麦克风已解锁", "麥克風已解鎖"), seconds: 1.5)
    }

    func present(_ value: RoomOverlay) {
        #if DEBUG
        guard !protection.previewOnly else { return }
        #endif
        // On a cold launch a saved rest request is applied only after
        // verification. Keep that first retry on the recovery page too.
        let recover = !registrationAvailable && value == .settings &&
            (resting != .awake || (displayWindow != nil && mountedRestOwner == nil && defaults.data(forKey: manualRestKey) != nil))
        guard value != .registrationRecovery, registrationAvailable || value == .settings,
              !recover || (foreground && !bus.phoneBusy),
              value != .updates || currentConditions().allowsReleaseTransition(on: bus),
              !deciding, !bus.browserVisible, overlay == nil, (!rightOccupied || value == .nextChat),
              resting == .awake || recover else { return }
        touch()
        temporaryWake = nil
        expectedOverlay = recover ? .registrationRecovery : value
        overlay = !settingsAllowed && value != .memo ? .unlock : expectedOverlay
        sync()
    }

    func dismissReview(_ screen: RoomReviewTimer.Screen) {
        guard screen == reviewScreen, case .sheet = screen else { return }
        reviewInput(on: screen)
        guard screen == reviewScreen else { return }
        closeOverlay()
    }

    func finishDismissal() {
        // The previous sheet's animation may finish after another request
        // has acquired its own access session.
        guard overlay == nil else { return }
        closeOverlay()
    }

    func closeOverlay() {
        protection.cancel()
        resolveApproval(false)
        unlocked = false
        overlay = nil
        restoreDisplay()
        touch()
    }

    func tapMuse() {
        guard foreground, registrationAvailable, resting == .awake, !deciding, !editingDraft, !bus.media.noteRecording,
              overlay == nil, !bus.browserVisible, preparingConversation == nil else { return }
        reminders.retireTap()
        touch()
        if inConversation || rightOccupied {
            if bus.media.phase == .speak { bus.interrupt() }
            return
        }
        if local { present(.setup); return }
        guard !muted else {
            show(cabinText("Hold the moon to unlock the mic, or use Settings.",
                           "月を長押しするか、設定からマイクのロックを解除してください。", "长按月亮图标或前往设置解锁麦克风。", "長按月亮圖示或前往設定解鎖麥克風。"))
            return
        }
        guard bus.presenceAllowed, !bus.phoneBusy else {
            show(cabinText("Check your phone connection.", "スマートフォンとの接続を確認してください。", "请检查手机连接。", "請檢查手機連線。"))
            return
        }
        if bus.link.status == .offline {
            showServiceAdvice(LinkStatus.offline.caption, seconds: 1.5)
        } else if bus.link.waitingForService, let prepare = bus.prepareConversation {
            prepareCall(using: prepare)
        } else if bus.link.waitingForService {
            // Without a scoped connection service, this tap can only reconnect.
            showServiceAdvice(cabinText("Reconnecting. Tap again when ready.", "再接続中です。接続後にもう一度タップしてください。",
                    "正在重新连接，请在连接后再次点按。", "正在重新連線，請在連線後再點一次。"), seconds: 1.5, retry: true)
        } else if bus.link.status == .ready, let start = bus.startCall {
            start()
        } else {
            show(cabinText("Voice is unavailable.", "音声での会話は利用できません。", "语音暂不可用。", "語音暫時無法使用。"))
        }
    }

    func move(to panel: RoomPanel, deliberate: Bool = true, preferScheduled: Bool = true) {
        guard !rightOccupied, !deciding, !bus.browserVisible else { return }
        cardVisit = UUID()
        let enteringSample = deliberate && local && !bus.phoneBusy && panel == .chat &&
            bus.panel == .widgets && tour == .widgets
        let source = enteringSample ? bus.selectedWidget : nil
        let pick = deliberate && preferScheduled && !enteringSample && bus.panel != panel && !editingDraft ?
            preferredCard(on: panel) : nil
        if panel != .chat && bus.media.noteRecording { bus.endCall() }
        if bus.panel == .center && panel != .center { tourVisit = UUID() }
        if deliberate {
            userInput()
            chosenByUser = true
            schedulePending = false
            cancelSpotlight()
            if let pick { chosen = pick }
        }
        if panel == .center || !local || bus.phoneBusy { tour = .off; sampleAnswer = nil }
        if panel == .widgets, tour == .sample { tour = .widgets }
        if panel == .chat, tour == .widgets {
            sampleOrigin = source
            tour = .sample
        }
        bus.panel = panel
        bus.selectedWidget = panel == .widgets ? chosen : pick
    }

    private var localExampleVisible: Bool {
        var visible = foreground
        #if DEBUG
        visible = visible || protection.previewOnly
        #endif
        return visible && local && registrationAvailable && resting == .awake && overlay == nil &&
            !deciding && !bus.browserVisible && !rightOccupied && !inConversation
    }

    private var canStartTour: Bool {
        localExampleVisible && !bus.phoneBusy && bus.panel == .center
    }

    /// Bind the button to this visit. A tap delivered after a call or a
    /// settings sheet has closed cannot start the tour on the user's behalf.
    var tourButtonAction: (@MainActor () -> Void)? {
        guard canStartTour else { return nil }
        let visit = tourVisit
        let session = accessSession
        return { [weak self] in
            guard let self, self.tourVisit == visit, self.accessSession == session else { return }
            self.startTour()
        }
    }

    func startTour() {
        guard canStartTour else { return }
        open(NativeCard.today)
        guard bus.panel == .widgets, bus.selectedWidget == NativeCard.today else { return }
        tour = .widgets
    }

    /// Only a sample opened from a widget gets a Back button. A direct
    /// example in the local chat pane has no widget navigation history.
    var sampleBackWidget: String? {
        guard local, tour == .sample, let sampleOrigin, nextCards.contains(sampleOrigin) else { return nil }
        return sampleOrigin
    }

    /// Retire delayed actions on navigation, rest, calls or an access change.
    /// A fresh visit can have the same panel, widget and question as the last.
    private func sampleAction(_ perform: @escaping @MainActor (RoomController) -> Void) -> @MainActor () -> Void {
        let visit = cardVisit
        let entry = tourVisit
        let session = accessSession
        let mode = tour
        return { [weak self] in
            guard let self, self.localExampleVisible, !self.rightWidget, self.tour == mode,
                  self.cardVisit == visit, self.tourVisit == entry, self.accessSession == session else { return }
            perform(self)
        }
    }

    var sampleButtonAction: @MainActor () -> Void {
        sampleAction { $0.sample() }
    }

    func sampleChoiceAction(_ index: Int?) -> @MainActor () -> Void {
        let answer = sampleAnswer
        return sampleAction { room in
            guard room.sampleAnswer == answer else { return }
            room.chooseSample(index)
        }
    }

    func sampleExitAction(backTo widget: String? = nil) -> @MainActor () -> Void {
        sampleAction { room in
            guard room.tour == .sample, room.bus.panel == .chat, !room.bus.phoneBusy else { return }
            if let widget {
                guard widget == room.sampleBackWidget else { return }
                room.open(widget)
            } else {
                room.move(to: .center)
            }
        }
    }

    func sample() {
        guard localExampleVisible, !rightWidget,
              (bus.panel == .widgets && tour == .widgets) || (bus.panel == .chat && tour == .off) else { return }
        // The local chat introduction can still open during a hidden call.
        guard !bus.phoneBusy else {
            show(cabinText("Try the sample after the call.", "通話後にサンプルを試せます。", "请在通话结束后试用示例。", "請在通話結束後試用範例。"), seconds: 2)
            return
        }
        move(to: .chat)
        guard bus.panel == .chat else { return }
        tour = .sample
        sampleAnswer = nil
    }

    /// The tour is a local view with no chat, microphone, or persistence
    /// side effects. Ignore delayed taps once the owner has left the example.
    func chooseSample(_ index: Int?) {
        guard localExampleVisible, tour == .sample, bus.panel == .chat,
              !rightWidget, !bus.phoneBusy else { return }
        sampleAnswer = index
    }

    func swipe(_ movement: RoomMovement, scrollingContent: Bool = false) {
        guard !rightOccupied else { return }
        let next = movement.position(from: bus.panel)
        if next != bus.panel { move(to: next) }
        else if !scrollingContent, bus.panel == .widgets || rightWidget,
                movement == .next || movement == .previous {
            changeCard(movement)
        }
    }

    func closeCard() {
        reminders.retireTap()
        touch()
        if temporary != nil || secondary != nil { _ = hideSpotlight() }
        else { move(to: .center) }
    }

    /// A dismissal belongs to the exact presentation the owner touched.
    /// A delayed button event cannot close its replacement, even by name.
    func closeAction(for item: String) -> @MainActor () -> Void {
        let presentation = cardPresentation
        let session = accessSession
        let visit = cardVisit
        return { [weak self] in
            guard let self, self.accessSession == session, self.cardPresentation == presentation,
                  self.cardVisit == visit, self.bus.selectedWidget == item, self.overlay == nil,
                  self.resting == .awake, !self.deciding, !self.bus.browserVisible else { return }
            self.closeCard()
        }
    }

    func changeCard(_ direction: RoomMovement) {
        let deck = nextCards
        guard let index = direction.page(from: deck.firstIndex(of: chosen) ?? 0, count: deck.count) else { return }
        open(deck[index])
    }

    func open(_ item: String, deliberate: Bool = true) {
        guard nextCards.contains(item), !deciding, !bus.browserVisible,
              !bus.phoneBusy, bus.media.invitation == nil else { return }
        if rightOccupied {
            compactSecondary = true
            secondary = item
            bus.selectedWidget = item
            return
        }
        let target = bus.widgets.first { $0.id == item }
        move(to: target?.right == true && !deliberate ? .chat : .widgets, deliberate: deliberate,
             preferScheduled: false)
        chosen = item
        bus.selectedWidget = item
    }

    private func spotlight(_ item: String, seconds: Int, automated: Bool = false) -> Bool {
        revealAutomaticWake()
        guard nextCards.contains(item), !bus.phoneBusy, !bus.phoneCardVisible, !bus.browserVisible,
              !bus.media.noteRecording, !editingDraft,
              bus.media.invitation == nil, !deciding, overlay == nil, resting == .awake,
              !automated || (!temporaryIsExplicit && (rightOccupied || !manualChoice(at: .now))) else {
            return false
        }
        spotlightTask?.cancel()
        let presentation = UUID()
        cardPresentation = presentation
        if !automated { dismissedDuringCall.remove(item) }
        schedulePending = false
        chosenByUser = false
        temporaryDeadline = Date().addingTimeInterval(Double(max(1, seconds)))
        temporaryIsExplicit = !automated
        temporary = item
        open(item, deliberate: false)
        spotlightTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(1, seconds)))
            guard !Task.isCancelled, self?.cardPresentation == presentation else { return }
            _ = self?.hideSpotlight(dismissed: false)
        }
        return true
    }

    private func cancelSpotlight() {
        spotlightTask?.cancel()
        spotlightTask = nil
        cardPresentation = nil
        if temporary != nil || secondary != nil { bus.selectedWidget = nil }
        temporaryDeadline = nil
        temporaryIsExplicit = false
        temporary = nil
        compactSecondary = false
        secondary = nil
    }

    func hideSpotlight(dismissed: Bool = true) -> Bool {
        guard temporary != nil || secondary != nil else {
            reconcileDeck()
            return false
        }
        if dismissed, bus.media.inCall, let item = secondary ?? temporary {
            dismissedDuringCall.insert(item)
        }
        cancelSpotlight()
        if !rightOccupied && (protecting || resting != .awake) {
            // Do not leave the expired card on the uncovered edge of a sheet.
            bus.panel = .center
        }
        resumeSchedule()
        return true
    }

    // An outage can end before the transient explanation times out. Keep
    // the explanation with the same owner, outage and suspension diagnosis.
    func showServiceAdvice(_ text: String, seconds: Double = 8, retry: Bool = false) {
        guard let owner = bus.link.verifiedMediaOwner, bus.link.waitingForService || bus.link.suspended else { return }
        show(text, seconds: seconds)
        serviceAdvice = (owner, bus.link.suspended, bus.link.unavailableSince)
        if retry {
            bus.reconnect()
            dismissRetiredServiceAdvice()
        }
    }

    private func dismissRetiredServiceAdvice() {
        guard let advice = serviceAdvice else { return }
        guard foreground, bus.link.verifiedMediaOwner == advice.owner,
              bus.link.unavailableSince == advice.since, bus.link.suspended == advice.suspended,
              bus.link.suspended || bus.link.waitingForService else {
            dismissToast()
            return
        }
    }

    private func dismissToast() {
        alertTask?.cancel()
        alertTask = nil
        toast = nil
    }

    func show(_ text: String, seconds: Double = 8) {
        alertTask?.cancel()
        toast = text
        alertTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.toast = nil }
        }
    }

    func clockChanged() {
        if foreground, !expired { scheduleExpiry() }
        reminders.clockChanged()
    }

    private func scheduleExpiry(returningAsleep: Bool = false) {
        expiryTask?.cancel()
        // Report each end once, even when the finished timer stays on its
        // card through several departures. Resetting it arms the next run.
        guard !expired, foreground, let end = timer.end else { return }
        let delay = end.timeIntervalSinceNow
        if delay <= 0 {
            expired = true
            // Keep the finished state on the card. Changing rest under a
            // decision or its PIN would cancel the owner's pending answer.
            if resting == .automatic, !deciding, overlay == nil, !bus.phoneBusy, !bus.phoneCardVisible {
                if returningAsleep { reminders.recordReturn(.timerWake) }
                resumeFromRest()
            }
            return
        }
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.scheduleExpiry()
        }
    }
}
#endif
