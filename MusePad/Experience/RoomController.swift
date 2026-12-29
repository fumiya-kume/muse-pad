#if os(iOS)
import SwiftUI
import UIKit

enum RoomOverlay: String, Identifiable {
    case settings, setup, memo, unlock, consent, nextChat, updates
    var id: String { rawValue }
}

enum CabinRest { case awake, automatic, manual }
enum LocalTour { case off, widgets, sample }

struct ApprovalRequest: Identifiable {
    let id = UUID()
    let owner: String
    let title: String
    let message: String
    let deadline: Date
    let action: String
}

enum NativeCard {
    static let today = ".today"
    static let timer = ".timer"
    static let memo = ".memo"
    static let player = ".player"
}

@MainActor final class RoomController: ObservableObject {
    let bus = RoomBus()
    let protection = RoomProtection()
    let releases = RoomReleases()
    @Published private(set) var approval: ApprovalRequest?
    @Published var brightnessAllowed = false {
        didSet { defaults.set(brightnessAllowed, forKey: "room.brightnessAllowed") }
    }
    @Published var showRestore = false
    private var answer: CheckedContinuation<Bool,Never>?
    private var decisionDeadline: Task<Void,Never>?
    private var lastAppliedBrightness: CGFloat?
    @Published var timer = CabinTimer() {
        didSet {
            guard timer != oldValue else { return }
            if let bytes = try? JSONEncoder().encode(timer) { defaults.set(bytes, forKey: "room.timer") }
            scheduleExpiry()
        }
    }
    @Published var light = CabinLight.automatic {
        didSet { defaults.set(light.rawValue, forKey: "room.light") }
    }
    @Published var sleepMinutes = 10 {
        didSet { defaults.set(sleepMinutes, forKey: "room.sleep"); touch() }
    }
    @Published var keepAwake = false {
        didSet { defaults.set(keepAwake, forKey: "room.awake"); sync() }
    }
    @Published var muted = false {
        didSet { defaults.set(muted, forKey: "room.muted"); sync() }
    }
    @Published var overlay: RoomOverlay?
    @Published var resting = CabinRest.awake
    @Published var tour = LocalTour.off
    @Published var sampleAnswer: Int?
    @Published var chosen = NativeCard.today
    @Published var toast: String?
    @Published var now = Date()
    @Published var foreground = false
    @Published var unlocked = false
    @Published var temporary: String?
    @Published var secondary: String?
    @Published var compactSecondary = false
    @Published var expired = false
    private var activity = RoomInactivity()
    private var idleTask, alertTask, expiryTask, spotlightTask: Task<Void, Never>?
    private let defaults = UserDefaults.standard
    private var previousBrightness: CGFloat?
    private var lastStatus: LinkStatus?
    private var outage: Task<Void, Never>?
    var expectedOverlay = RoomOverlay.settings
    var isNight: Bool { light.night(at: now) }
    var local: Bool { bus.link.owner == nil }
    var inConversation: Bool { bus.media.inCall || bus.media.invitation != nil }
    var rightOccupied: Bool {
        bus.phoneCardVisible || bus.media.invitation != nil ||
            (bus.media.inCall && !bus.media.deferringCard)
    }
    var protecting: Bool {
        inConversation || bus.media.noteRecording || rightOccupied || bus.browserVisible || overlay != nil || bus.phoneBusy || bus.link.sending
    }
    var shownWidget: RoomWidget? { bus.widgets.first { $0.id == chosen } }
    var nextCards: [String] {
        var items = [String]()
        if bus.player != nil { items.append(NativeCard.player) }
        if !bus.memo.isEmpty { items.append(NativeCard.memo) }
        items += bus.widgets.map(\.id)
        items += [NativeCard.today, NativeCard.timer]
        if bus.memo.isEmpty { items.append(NativeCard.memo) }
        return items
    }

    init() {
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
        bus.authorizeOwner = { [weak self] in
            guard let self, self.foreground else { return false }
            if self.unlocked && self.bus.passcodeSet { return true }
            if self.bus.passcodeSet {
                return await self.requestApproval(
                    title: cabinText("Confirm access", "アクセスの確認"),
                    message: cabinText("Allow the pending request on this iPad?", "このiPadで保留中の操作を許可しますか？"),
                    action: cabinText("Allow once", "今回のみ許可"))
            }
            return await self.protection.deviceOwner()
        }
        bus.confirmChat = { [weak self] name, greeting in
            guard let self else { return false }
            return await self.requestApproval(
                title: cabinText("Create a chat?", "会話を作成しますか？"),
                message: cabinText("Chat name", "会話名") + "  " + name + "\n\n" +
                    cabinText("The first message will be", "最初に送信するメッセージ") + "\n" + greeting,
                action: cabinText("Send and create", "送信して作成"))
        }
        bus.notify = { [weak self] in self?.show($0) }
        bus.activity = { [weak self] in self?.touch() }
        bus.rest = { [weak self] in self?.sleep(manual: true) }
        bus.showWidget = { [weak self] key, seconds in
            guard let self else { return false }
            let card = self.bus.widgets.first { $0.name == key || $0.id == key }?.id
            let id = card ?? (key == "music_player" ? NativeCard.player : key)
            return self.spotlight(id, seconds: seconds)
        }
        bus.hideWidget = { [weak self] in self?.hideSpotlight() ?? false }
        bus.showPlayer = { [weak self] in _ = self?.spotlight(NativeCard.player, seconds: 15) }
        bus.openPlayer = { [weak self] in _ = self?.spotlight(NativeCard.player, seconds: 15) }
        bus.dismissPlayer = { [weak self] in
            guard let self, self.temporary == NativeCard.player || self.secondary == NativeCard.player else { return }
            _ = self.hideSpotlight()
        }
        bus.spotlightMusic = { [weak self] seconds in
            if seconds > 0 { _ = self?.spotlight(NativeCard.player, seconds: seconds) }
            else { _ = self?.hideSpotlight() }
        }
        bus.brightnessPercent = { Int((UIScreen.main.brightness * 100).rounded()) }
        bus.setBrightness = { [weak self] percent in
            guard let self, self.foreground, self.brightnessAllowed, (0...100).contains(percent) else {
                throw RoomFailure("Display unavailable")
            }
            if self.previousBrightness == nil { self.previousBrightness = UIScreen.main.brightness }
            UIScreen.main.brightness = CGFloat(percent) / 100
            self.lastAppliedBrightness = UIScreen.main.brightness
            self.showRestore = true
            self.show(cabinText("Brightness", "明るさ") + "  " + String(self.bus.brightnessPercent()) + "%", seconds: 1.6)
            return self.bus.brightnessPercent()
        }
        bus.onReset { [weak self] in self?.clearOwner() }
        installModules()
        if bus.saveMemo == nil { installLocalMemo() }
    }

    private func installModules() {
        DisplayCommands.install(in: bus)
        releases.install(in: bus)
        RoomFeatures.install(in: bus)
    }

    private func installLocalMemo() {
        let base = URL.applicationSupportDirectory.appending(path: "Cabin", directoryHint: .isDirectory)
        let file = base.appending(path: "Memo.txt")
        if let value = try? String(contentsOf: file, encoding: .utf8) { bus.memo = String(value.prefix(200)) }
        bus.saveMemo = { [weak bus] input in
            let text = String(input.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            var privateBase = base
            try privateBase.setResourceValues(flags)
            try Data(text.utf8).write(to: file, options: [.atomic, .completeFileProtection])
            bus?.memo = text
        }
        bus.onReset { try? FileManager.default.removeItem(at: file) }
    }

    func restoreBrightness() {
        if let previousBrightness, let lastAppliedBrightness,
           abs(UIScreen.main.brightness - lastAppliedBrightness) < 0.015 {
            UIScreen.main.brightness = previousBrightness
        }
        previousBrightness = nil
        lastAppliedBrightness = nil
        showRestore = false
    }

    private func requestApproval(title: String, message: String, action: String) async -> Bool {
        guard let owner = bus.link.owner, foreground, bus.link.status == .ready, overlay == nil,
              !bus.browserVisible, !bus.phoneBusy, approval == nil,
              resting == .awake, !Task.isCancelled else { return false }
        let request = ApprovalRequest(owner: owner, title: title, message: message,
                                      deadline: Date().addingTimeInterval(40), action: action)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer = continuation
                approval = request
                overlay = .consent
                decisionDeadline = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(40))
                    guard !Task.isCancelled else { return }
                    self?.resolveApproval(false, id: request.id)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolveApproval(false, id: request.id) }
        }
    }

    func resolveApproval(_ allowed: Bool, id: UUID? = nil) {
        guard let request = approval, id == nil || request.id == id else { return }
        let valid = allowed && foreground && Date() < request.deadline &&
            bus.link.owner == request.owner && bus.link.status == .ready &&
            (!bus.passcodeSet || unlocked) && !bus.phoneBusy
        decisionDeadline?.cancel()
        let pending = answer
        answer = nil
        approval = nil
        overlay = nil
        unlocked = false
        pending?.resume(returning: valid)
    }

    private func clearOwner() {
        resolveApproval(false)
        protection.cancel()
        brightnessAllowed = false
        restoreBrightness()
        tour = .off
        sampleAnswer = nil
        chosen = NativeCard.today
        temporary = nil
        secondary = nil
        timer.cancel()
        spotlightTask?.cancel()
        unlocked = false
        if overlay != .setup { overlay = nil }
    }

    func protectionLost() {
        overlay = nil
        unlocked = false
        resolveApproval(false)
        phaseChanged(.background)
    }

    func phaseChanged(_ phase: ScenePhase) {
        foreground = phase == .active && UIApplication.shared.isProtectedDataAvailable
        if !foreground {
            idleTask?.cancel()
            expiryTask?.cancel()
            UIApplication.shared.isIdleTimerDisabled = false
            restoreBrightness()
            if approval != nil { resolveApproval(false) }
            if phase == .background {
                protection.cancel()
                unlocked = false
                if overlay != .setup || bus.passcodeSet { overlay = nil }
                bus.stopPairing()
            }
            sync()
            return
        }
        protection.reload()
        bus.passcodeSet = protection.configured
        now = .now
        sync()
        scheduleExpiry()
        handleIdle()
    }

    func sync() {
        if approval != nil && (bus.link.status != .ready || bus.phoneBusy) { resolveApproval(false) }
        let phase: RoomPhase
        if bus.phoneCardVisible { phase = .incoming }
        else if resting != .awake { phase = .sleep }
        else if bus.media.invitation != nil { phase = .incoming }
        else if bus.media.phase != .idle { phase = bus.media.phase }
        else if bus.media.playing { phase = .music }
        else if bus.link.status == .unavailable { phase = .sleep }
        else { phase = .idle }
        bus.update(RoomConditions(
            foreground: foreground, muted: muted, manualRest: resting == .manual,
            autoRest: resting == .automatic, modal: overlay != nil || bus.browserVisible,
            authorized: !bus.passcodeSet || unlocked, phoneBusy: bus.phoneBusy,
            presenceAllowed: bus.presenceAllowed, night: isNight, linked: !local,
            ready: bus.link.status == .ready, inCall: bus.media.inCall,
            owner: bus.link.owner, phase: phase))
        UIApplication.shared.isIdleTimerDisabled = foreground && (inConversation ||
            (keepAwake && overlay == nil && !bus.browserVisible))
        if rightOccupied {
            if resting != .awake { resting = .awake }
            if bus.phoneCardVisible { secondary = nil; overlay = nil }
            tour = .off
            if bus.panel != .chat { bus.panel = .chat }
        }
        if lastStatus != bus.link.status {
            lastStatus = bus.link.status
            outage?.cancel()
            if [.offline, .reconnecting, .unavailable].contains(bus.link.status) {
                outage = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(120))
                    guard !Task.isCancelled else { return }
                    self?.show(cabinText("Still offline. Reconnect in Settings.", "接続できません。設定から再接続できます。"))
                }
            }
        }
    }

    func touch() {
        activity.touch()
        planIdle()
    }

    func handleIdle() {
        guard foreground, resting == .awake else { return }
        switch activity.event(at: Date(), sleepMinutes: sleepMinutes, protected: protecting) {
        case .stay: break
        case .recenter: resumeSchedule()
        case .dim: sleep(manual: false)
        }
        planIdle()
    }

    private func planIdle() {
        idleTask?.cancel()
        guard foreground, !protecting, resting == .awake else { return }
        let wait = activity.centered ? sleepMinutes * 60 : 60
        guard wait > 0 else { return }
        let delay = max(0.1, activity.touched.addingTimeInterval(Double(wait)).timeIntervalSinceNow)
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.handleIdle()
        }
    }

    func scheduleChanged() {
        if activity.centered || Date.now.timeIntervalSince(activity.touched) >= 60 { resumeSchedule() }
    }

    func resumeSchedule() {
        guard !protecting else { return }
        if let id = temporary ?? bus.scheduledWidget, nextCards.contains(id) {
            open(id, deliberate: false)
        } else if !bus.memo.isEmpty {
            open(NativeCard.memo, deliberate: false)
        } else {
            move(to: .center, deliberate: false)
        }
    }

    func sleep(manual: Bool) {
        guard !inConversation, !rightOccupied, !bus.phoneBusy else { return }
        overlay = nil
        idleTask?.cancel()
        resting = manual ? .manual : .automatic
        sync()
    }

    func wake() {
        resting = .awake
        now = .now
        touch()
        sync()
    }

    func toggleMute() {
        muted.toggle()
        if muted { bus.endCall() }
        show(muted ? cabinText("Microphone locked", "マイクをロックしました")
             : cabinText("Microphone unlocked", "マイクのロックを解除しました"), seconds: 1.5)
    }

    func present(_ value: RoomOverlay) {
        guard (!rightOccupied || value == .nextChat), resting == .awake else { return }
        touch()
        expectedOverlay = value
        overlay = bus.passcodeSet && !unlocked && value != .memo ? .unlock : value
    }

    func closeOverlay() {
        resolveApproval(false)
        unlocked = false
        overlay = nil
        touch()
    }

    func tapMuse() {
        touch()
        if inConversation || rightOccupied {
            if bus.media.phase == .speak { bus.interrupt() }
            return
        }
        if local { present(.setup); return }
        guard !muted else {
            show(cabinText("Unlock the microphone in Settings.", "設定でマイクのロックを解除してください。"))
            return
        }
        guard bus.presenceAllowed, !bus.phoneBusy else {
            show(cabinText("Check your phone connection.", "スマートフォンとの接続を確認してください。"))
            return
        }
        guard let start = bus.startCall, bus.link.status == .ready || bus.link.status == .unavailable else {
            bus.reconnect()
            show(cabinText("Reconnecting. Tap again when ready.", "再接続中です。接続後にもう一度タップしてください。"))
            return
        }
        start()
    }

    func move(to panel: RoomPanel, deliberate: Bool = true) {
        guard !rightOccupied else { return }
        if deliberate {
            touch()
            if panel != bus.panel {
                temporary = nil
                spotlightTask?.cancel()
                if panel == .widgets { chosen = nextCards.first ?? NativeCard.today }
            }
        }
        if panel == .center || !local { tour = .off; sampleAnswer = nil }
        if panel == .widgets, tour == .sample { tour = .widgets }
        if panel == .chat, tour == .widgets { tour = .sample }
        bus.panel = panel
        bus.selectedWidget = panel == .widgets ? chosen : nil
    }

    func startTour() {
        guard local else { return }
        tour = .widgets
        open(NativeCard.today)
    }

    func sample() {
        guard local else { return }
        tour = .sample
        sampleAnswer = nil
        move(to: .chat)
    }

    func swipe(_ movement: RoomMovement) {
        guard !rightOccupied else { return }
        let next = movement.position(from: bus.panel)
        if next != bus.panel { move(to: next) }
        else if bus.panel == .widgets, movement == .next || movement == .previous {
            changeCard(movement)
        }
    }

    func changeCard(_ direction: RoomMovement) {
        let deck = nextCards
        guard let index = direction.page(from: deck.firstIndex(of: chosen) ?? 0, count: deck.count) else { return }
        open(deck[index])
    }

    func open(_ item: String, deliberate: Bool = true) {
        if rightOccupied {
            compactSecondary = false
            secondary = item
            return
        }
        let target = bus.widgets.first { $0.id == item }
        move(to: target?.right == true && !deliberate ? .chat : .widgets, deliberate: deliberate)
        chosen = item
        bus.selectedWidget = item
    }

    private func spotlight(_ item: String, seconds: Int) -> Bool {
        guard nextCards.contains(item), !bus.phoneBusy else { return false }
        spotlightTask?.cancel()
        temporary = item
        open(item, deliberate: false)
        spotlightTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(1, seconds)))
            guard !Task.isCancelled else { return }
            _ = self?.hideSpotlight()
        }
        return true
    }

    func hideSpotlight() -> Bool {
        guard temporary != nil || secondary != nil else { return false }
        spotlightTask?.cancel()
        temporary = nil
        compactSecondary = false
        secondary = nil
        resumeSchedule()
        return true
    }

    func show(_ text: String, seconds: Double = 8) {
        alertTask?.cancel()
        toast = text
        alertTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.toast = nil }
        }
    }

    private func scheduleExpiry() {
        expiryTask?.cancel()
        expired = false
        guard foreground, let end = timer.end else { return }
        let delay = end.timeIntervalSinceNow
        if delay <= 0 {
            expired = true
            if resting == .automatic { wake() }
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
