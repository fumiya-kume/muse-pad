#if os(iOS)
import AVFoundation
import Foundation
import SwiftUI
import UIKit

/// The room owns Media. A sheet, completion or permission request may
/// retain Media after the room is gone. Retire its actual resources on
/// the main actor even when the final room reference was released elsewhere.
private final class MediaRoomLifetime {
    let media: MuseMedia
    init(_ media: MuseMedia) { self.media = media }

    deinit {
        Task { @MainActor [media = self.media] in media.roomClosed() }
    }
}

@MainActor final class MuseMedia: ObservableObject {
    private(set) weak var bus: RoomBus?
    let device = DeviceAudio()
    let speech = AppleListener()
    let synthesizer = AVSpeechSynthesizer()
    let storage: MediaStorage
    let music = MusicDeck()
    var now: Double { ProcessInfo.processInfo.systemUptime }
    var conditions: RoomConditions { bus?.conditions ?? RoomConditions() }

    private var protectedDataLocked = false
    private(set) var revisions = MediaRevisions()
    @Published var choices = MediaChoices() {
        didSet {
            revisions.change(from: oldValue, to: choices)
            if oldValue.spokenNotes && !choices.spokenNotes { noteSpeechEpoch = UUID() }
            if (oldValue.spokenNotes && !choices.spokenNotes) ||
                (oldValue.syntheticBackup && !choices.syntheticBackup && localRead) {
                bus?.linkAudio.stopSpeech()
                stopReply()
            }
            if oldValue.musicConnected != choices.musicConnected ||
                oldValue.shareMusic != choices.shareMusic || oldValue.controlMusic != choices.controlMusic {
                music.permissionsChanged()
            }
        }
    }
    @Published var sensitivity = WakeSensitivity(saved: UserDefaults.standard.string(forKey: "voice.sensitivity")) {
        didSet { if bus != nil { UserDefaults.standard.set(sensitivity.rawValue, forKey: "voice.sensitivity") } }
    }
    @Published var wait = AnswerWait(rawValue: UserDefaults.standard.string(forKey: "voice.wait") ?? "") ?? .standard {
        didSet { if bus != nil { UserDefaults.standard.set(wait.rawValue, forKey: "voice.wait") } }
    }
    @Published var volume = min(100, max(0, UserDefaults.standard.object(forKey: "voice.gain") as? Int ?? 85)) {
        didSet {
            if volume == 0 {
                noteSpeechEpoch = UUID()
                music.cancelPreparation()
            }
        }
    }
    @Published var warning: String?
    private(set) var saveRetry = WakeReloadSchedule()
    @Published private(set) var saveIssue: MediaSaveIssue? {
        didSet {
            guard saveIssue != oldValue else { return }
            if saveIssue == .untilQuit { saveRetry.failed(at: now) }
            else { saveRetry.clear() }
        }
    }
    private(set) var wakeReload = WakeReloadSchedule()
    @Published var damaged = false {
        didSet {
            guard oldValue != damaged else { return }
            if damaged { wakeReload.failed(at: now) } else { wakeReload.clear() }
            bus?.media.wakeUnavailable = damaged
        }
    }
    @Published var cleanupPending = false
    private(set) var waitingForClose = false
    @Published var owner: String?
    @Published var training: TrainingFlow?
    @Published var approvedTrainer: ApprovedTrainer? {
        didSet { revisions.equipment &+= 1 }
    }
    private var trainerRecheckAt = 0.0
    @Published var trainingNotice: String?
    var trainedListener: TrainedWakeListener?
    var trainedInterval = TrainedWakeInterval()
    @Published var practice: LocalPractice?
    @Published var practiceHint = ""
    @Published var practicing = false
    @Published var testing = false
    @Published var recordingNote = false
    @Published var noteSeconds = 0
    var localSpeech: LocalSpeechFeed?
    var localRead: Bool { localSpeech != nil }
    @Published var permissionWaiting = false

    var generation = UUID()
    var permissionID = UUID()
    var permissionTask: Task<Void, Never>?
    var permissionFromSettings = false
    var gainRequest: Task<Void, Never>?
    var wakeDeliveries: [UUID: Task<Void, Error>] = [:]
    @Published var interrupted = false
    var inputRecovery = AudioInputRecovery()
    @Published private(set) var systemMuted = false
    private var nextMuteCheck = 0.0
    var inputUnavailableMessage: String {
        cabinText("Microphone unavailable. Listening will retry when the input is available.",
                  "マイクを使用できません。利用可能になったら待ち受けを再確認します。",
                 "麦克风不可用。输入恢复后将重试监听。", "麥克風無法使用。輸入恢復後將重試聆聽。")
    }
    var blockedUntil = 0.0
    var listeningStarted = 0.0
    var listenerID = UUID()
    // Speech retries must not shorten the independent post-call or input hold.
    var speechRetryAfter = 0.0
    var recognitionFailures = 0
    var practiceSample = VoiceSample()
    var practiceDeadline = 0.0
    var sampleStarts = 0.0
    var testDeadline = 0.0
    var scanner: OfflineListener?
    var bridge: WakeBridge?
    var call: LiveAudioCall? {
        didSet {
            if call != nil && call !== oldValue {
                pendingAction?.cancel()
                pendingAction = nil
                music.newConversation()
                call?.shortcutDestination = bus?.shortcutDestinationRevision
            }
        }
    }
    var sound: SoundOperation?
    var note = VoiceNoteBuffer()
    var noteTarget: VoiceNoteDestination?
    var noteTask: Task<Void, Never>?
    var noteUploadID: UUID?
    private var noteSpeechEpoch = UUID()
    var noteSpeechGrant: UUID? { choices.spokenNotes && volume > 0 ? noteSpeechEpoch : nil }
    @Published var speechID: UUID?
    var activeTask: Task<Void, Never>?
    var pendingAction: Task<Void, Never>?
    var closingCueUntil = 0.0
    var observers = [NSObjectProtocol]()
    // An authorized receive-only video session. Install on LinkAudioPort before
    // MuseMedia. The adapter owns RT5–7, including actual Opus/H.264 capability
    // checks, conversion to the 48 kHz codec clock and normal RT4 teardown.
    // Both PCM directions on this boundary are mono 24 kHz signed Int16 LE.
    // Send .ready only when admission and consent checks pass. Publish no
    // synthesized captions. A frame stall alone is independent of audio liveness.
    var installedVideo: (any MediaVideoAdapter)? { bus?.linkAudio.video }
    @Published var prefersVideo = UserDefaults.standard.bool(forKey: "voice.video") {
        didSet { if bus != nil { UserDefaults.standard.set(prefersVideo, forKey: "voice.video") } }
    }

    init(bus: RoomBus, storage: MediaStorage = MediaStorage()) {
        self.bus = bus
        self.storage = storage
        device.gain = Float(volume) / 100
        synthesizer.usesApplicationAudioSession = true
        bus.retain(MediaRoomLifetime(self))
    }

    static func install(in bus: RoomBus) {
        let unit = MuseMedia(bus: bus)
        unit.bind()
        unit.registerCommands()
        unit.observeAudioSession()
    }

    fileprivate func roomClosed() {
        guard bus == nil else { return }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        discardOwner()
    }

    private func view<Content: View>(_ build: @escaping @MainActor (MuseMedia) -> Content) -> () -> AnyView {
        { [weak self] in
            guard let self, self.bus != nil else { return AnyView(EmptyView()) }
            return AnyView(build(self))
        }
    }

    func bind() {
        guard let bus else { return }
        bus.onChange { [weak self] state in self?.reconcile(state) }
        bus.onReset { [weak self] in self?.discardOwner() }
        bus.onOwnerErase(.media) { [weak self] in
            guard let self, self.bus != nil else { throw LinkFailure.storage }
            try self.storage.erase()
        }
        bus.mediaRegistrationChanged = { [weak self] in self?.registrationChanged() }
        bus.trainingAuthorityChanged = { [weak self] in self?.recheckTrainingAuthority() }
        bus.startCall = { [weak self] in self?.tap() }
        bus.prepareInvitationAnswer = { [weak self] in self?.invitationAnswer() }
        bus.endCall = { [weak self] in self?.endTapped() }
        bus.enforcePhonePriority = { [weak self] in
            guard let self, let bus = self.bus else { return }
            self.music.phonePriority(bus.phoneBusy)
            if bus.phoneBusy { self.interruptForPhone() }
            self.cancelPendingAccess()
            self.halt()
        }
        bus.interrupt = { [weak self] in self?.interruptReply() }
        bus.setWake = { [weak self] on in self?.setWake(on) }
        bus.trainingOverlay = view { TrainingOverlay(media: $0) }
        bus.mediaSettings = view { VoiceSettings(media: $0) }
        bus.wakeChoiceSettings = view { VoiceSettings(media: $0, showPhraseFirst: true) }
        bus.shortcutSettings = view { QuickSettings(media: $0) }
        bus.musicSettings = view { MusicSettings(media: $0, deck: $0.music) }
        bus.voiceNote = view { NoteButtons(media: $0) }
        bus.remoteAction = { [weak self] name, input in self?.observeRemoteAction(name, input: input) }
        bus.linkAudio.cancelSpeech = { [weak self] in self?.stopReply() }
        bus.linkAudio.spokenReply = { [weak self] data, text in await self?.playReply(data, text: text) }
        bus.linkAudio.wakeClosing = { [weak self] closing in
            guard let self, self.bus != nil else { return }
            self.waitingForClose = closing
            if closing { self.stopStandby() }
            else { self.refreshStandby() }
        }
        bus.linkAudio.wakePaused = { [weak self] pending in
            guard let self, self.bus != nil else { return }
            self.cleanupPending = pending
            if pending {
                self.stopStandby()
                self.bus?.notify(cabinText("Call end unconfirmed. Review listening in Settings.",
                                          "通話終了を確認できません。設定で待ち受けを確認してください。",
                 "尚未确认通话结束。请在设置中检查待机聆听。", "尚未確認通話結束。請在設定中檢查待機聆聽。"))
            }
            self.refreshStandby()
        }
        music.attach(self)
    }

    private func observeAudioSession() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                            queue: .main) { [weak self] notification in
            let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let options = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue
            let mayResume = options.map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.interrupted = type != AVAudioSession.InterruptionType.ended.rawValue
                self.music.audioInterruption(began: self.interrupted, shouldResume: mayResume)
                if self.interrupted {
                    // The system audio notification may lead CallKit.
                    self.cancelPendingAccess()
                    self.interruptForPhone(observed: self.bus?.phoneBusy == true)
                    self.halt()
                } else {
                    self.inputRecovery.available(self.now)
                    self.blockedUntil = self.now + 1
                    self.refreshStandby()
                }
            }
        })
        // The reason alone cannot distinguish our own category switch from
        // a physical change. Compare the actual active route after the current
        // synchronous setup completes. Also cover an in-place engine change.
        for event in [AVAudioSession.routeChangeNotification, Notification.Name.AVAudioEngineConfigurationChange] {
            observers.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] note in
                let value = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
                let reason = value.flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
                if event == AVAudioSession.routeChangeNotification {
                    MainActor.assumeIsolated {
                        self?.music.outputChanged(removed: reason == .oldDeviceUnavailable)
                    }
                }
                if reason == .oldDeviceUnavailable,
                   let prior = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription {
                    let ended = MainActor.assumeIsolated {
                        guard let self, DeviceAudio.external(prior),
                              !DeviceAudio.external(AVAudioSession.sharedInstance().currentRoute) else { return false }
                        // May arrive during download or before the engine is
                        // installed, when routeChanged has no active route.
                        self.audioRouteChanged()
                        self.inputRecovery.available(self.now)
                        return true
                    }
                    if ended { return }
                }
                Task { @MainActor in
                    guard let self else { return }
                    if self.device.routeChanged(now: self.now, notified: true) { self.audioRouteChanged() }
                    if reason == .newDeviceAvailable || reason == .oldDeviceUnavailable ||
                        reason == .routeConfigurationChange {
                        self.inputRecovery.available(self.now)
                    }
                }
            })
        }
        for event in [UIApplication.protectedDataWillBecomeUnavailableNotification,
                      UIApplication.protectedDataDidBecomeAvailableNotification] {
            observers.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.protectionChanged(locked: event == UIApplication.protectedDataWillBecomeUnavailableNotification)
                }
            })
        }
        for event in [AVAudioSession.mediaServicesWereResetNotification,
                      AVAudioSession.mediaServicesWereLostNotification,
                      UIApplication.didEnterBackgroundNotification] {
            observers.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if event == AVAudioSession.mediaServicesWereResetNotification { self.interrupted = false }
                    if event == AVAudioSession.mediaServicesWereLostNotification { self.interrupted = true }
                    self.invalidate()
                }
            })
        }
    }

    func audioRouteChanged() {
        music.outputChanged()
        let active = call != nil || practice != nil || testing || recordingNote ||
            sound != nil || speechID != nil || training != nil
        cancelPendingAccess()
        call?.session?.discardInput()
        halt()
        blockedUntil = now + 1
        if active && conditions.foreground {
            bus?.notify(cabinText("Audio stopped. Check the microphone and output, then start again.",
                                 "音声を停止しました。マイクと出力先を確認してから再開してください。",
                 "音频已停止。请检查麦克风和输出设备，然后重新开始。", "音訊已停止。請檢查麥克風和輸出裝置，然後重新開始。"))
        }
    }

    func invalidate() {
        inputRecovery.reset()
        cancelPendingAccess()
        cancelGainRequest()
        for delivery in wakeDeliveries.values { delivery.cancel() }
        wakeDeliveries.removeAll()
        music.cancelConnection()
        music.suspendLocal()
        generation = UUID()
        approvedTrainer = nil
        trainingNotice = nil
        music.cancelResume()
        halt()
        blockedUntil = now + 1
    }

    private var verifiedOwner: String? {
        guard !protectedDataLocked, UIApplication.shared.isProtectedDataAvailable else { return nil }
        return bus?.link.verifiedMediaOwner
    }
    var hasCurrentOwner: Bool {
        guard let owner else { return false }
        return verifiedOwner == owner && conditions.owner == owner
    }
    var physicalAccess: Bool {
        hasCurrentOwner && conditions.foreground && !conditions.muted && !conditions.manualRest &&
        !interrupted && !systemMuted && !conditions.phoneBusy && bus?.phoneBusy == false &&
        conditions.presenceAllowed && bus?.presenceAllowed == true
    }
    var canCall: Bool {
        physicalAccess && bus?.link.status == .ready && (training == nil || call != nil) &&
            conditions.permitsConversation(existing: call != nil)
    }
    var canPractice: Bool {
        physicalAccess && training == nil && conditions.authorized && conditions.modal && !conditions.pendingDecision &&
            !conditions.preserveCall && bus?.browserVisible == false && call == nil
    }
    var canListen: Bool { eligibleForStandby(microphoneGranted: DeviceAudio.microphoneGranted) }

    func eligibleForStandby(microphoneGranted: Bool) -> Bool {
        guard let bus else { return false }
        // The two local detectors never use Apple's speech recognizer.
        // Keep its retry deadline in case the owner switches back.
        let usesSpeech = choices.method == .standard || choices.method == .text
        return canCall && choices.enabled && choices.method != .paused && !waitingForClose && !cleanupPending && !damaged &&
        !bus.link.suspended && !bus.link.awaitingCallEnd && bus.link.chatStorage == .ready &&
        !bus.phoneCardVisible && !bus.phonePromptVisible && !bus.browserVisible && !bus.trainingVisible &&
        bus.spokenPromptID == nil && bus.link.activeChat == nil && !bus.link.chatCreating &&
        recognitionFailures < 5 && (!usesSpeech || now >= speechRetryAfter) && inputRecovery.permits(now) &&
        !permissionWaiting && microphoneGranted &&
        now >= blockedUntil && now >= closingCueUntil && call == nil && speechID == nil &&
        practice == nil && !testing && (sound == nil || sound?.phase == .checking) &&
        !recordingNote && pendingAction == nil &&
        !bus.link.sending && noteTask == nil
    }

    func protectionChanged(locked: Bool) {
        protectedDataLocked = locked
        registrationChanged()
    }

    private func registrationChanged() {
        // A loss and recovery may happen before SwiftUI has a chance to
        // publish different conditions. Always retire the old generation.
        if owner != nil && owner != verifiedOwner { suspendRegistration() }
        if let verifiedOwner, conditions.owner == verifiedOwner, conditions.foreground {
            reconcile(conditions)
        }
    }

    /// Drop private state without writing, deleting or reauthorizing any
    /// account. Only the explicit reset handler erases the owner's file.
    private func suspendRegistration() {
        activeTask?.cancel()
        activeTask = nil
        guard owner != nil else { return }
        let interruptedChat = call?.chat
        owner = nil
        call?.session?.discardInput()
        invalidate()
        if let bus, let interruptedChat, bus.lineDestination == interruptedChat {
            bus.lineDestination = nil
            bus.lines = []
        }
        choices = MediaChoices()
        music.clear()
        warning = nil
        saveIssue = nil
        damaged = false
        practiceHint = ""
        trainingNotice = nil
        bus?.media.wakeEnabled = false
    }

    func reconcile(_ state: RoomConditions) {
        // A permission sheet can deactivate the scene. Only a real change
        // of screen or authority retires the action that opened it.
        if permissionWaiting && (state.modal != permissionFromSettings || state.pendingDecision ||
                                 (permissionFromSettings && state.foreground && !state.authorized)) {
            cancelPendingAccess()
        }
        if !state.modal || state.phoneBusy || state.manualRest || state.autoRest ||
            (state.foreground && !state.authorized) { cancelGainRequest() }
        if !state.modal || state.phoneBusy || state.pendingDecision || state.manualRest || state.autoRest ||
            (state.foreground && !state.authorized) { music.cancelConnection() }
        guard let bus, let active = verifiedOwner, active == state.owner else {
            suspendRegistration()
            return
        }
        if active != owner {
            if owner != nil { suspendRegistration() }
            guard state.foreground else { return }
            invalidate()
            owner = active
            speechRetryAfter = 0
            recognitionFailures = 0
            damaged = false
            warning = nil
            saveIssue = storage.saveIssue(owner: active)
            do { choices = try storage.read(owner: active) }
            catch {
                choices = MediaChoices()
                choices.method = .paused
                damaged = true
                warning = cabinText("Listening data is damaged. Choose a recovery option.",
                                    "呼びかけの設定を読み込めません。復旧方法を選んでください。",
                 "唤醒数据已损坏。请选择恢复方式。", "喚醒資料已損毀。請選擇復原方式。")
            }
            bus.media.wakeEnabled = choices.enabled
            retryRevocations(at: now, afterRead: true)
        }
        if state.foreground { observeInputMute(AVAudioApplication.shared.isInputMuted, at: now) }
        if let current = training, !trainingAllowed(current) { cancelTraining(current, error: .changed) }
        if !state.foreground || state.manualRest || !state.presenceAllowed || !bus.presenceAllowed {
            music.suspendPlaybackAccess(foreground: state.foreground)
        }
        if !state.foreground { bus.trustedDevicePresent = false }
        music.phonePriority(state.phoneBusy || bus.phoneBusy)
        music.validateLocalReview()
        if !physicalAccess {
            // An OS permission sheet briefly deactivates the scene. Lock,
            // loss of the required phone and explicit rest still win.
            if permissionWaiting && (state.muted || state.manualRest || state.phoneBusy ||
                                     bus.phoneBusy || !state.presenceAllowed || !bus.presenceAllowed) {
                cancelPendingAccess()
            }
            halt()
        } else {
            if !canPractice { cancelPractice() }
            if let call { synchronizePrivacy(call, held: state.holdInput || bus.trainingVisible) }
            if !canCall {
                if call != nil { finishCall(cue: false) }
                if recordingNote { stopNote(send: false) }
                if sound != nil { cancelSound() }
                if speechID != nil { stopReply() }
                stopStandby()
            }
            if !DeviceAudio.microphoneGranted && device.capturing { halt() }
        }
        if state.foreground {
            music.updateAccess()
            startClock()
            refreshStandby()
        } else {
            activeTask?.cancel()
            activeTask = nil
        }
    }

    private func discardOwner() {
        activeTask?.cancel()
        activeTask = nil
        owner = nil
        call?.session?.discardInput()
        invalidate()
        music.clear()
        choices = MediaChoices()
        cleanupPending = false
        waitingForClose = false
        damaged = false
        warning = nil
        saveIssue = nil
        practiceHint = ""
        trainingNotice = nil
        bus?.media = RoomMediaState()
    }

    func halt() {
        bus?.linkAudio.stopSpeech()
        if let current = training { cancelTraining(current, error: .interrupted) }
        blockedUntil = now + 0.5
        bridge = nil
        stopStandby()
        if sound != nil { cancelSound() }
        if call != nil { finishCall(cue: false) }
        cancelPractice()
        stopNote(send: false)
        noteUploadID = nil
        noteSpeechEpoch = UUID()
        noteTask?.cancel()
        noteTask = nil
        pendingAction?.cancel()
        pendingAction = nil
        stopReply()
        device.stop()
        closingCueUntil = 0
        bus?.media.capturing = false
        bus?.media.level = 0
    }

    private func applyChoices(_ updated: MediaChoices) {
        let stop = choices.enabled && !updated.enabled
        let stopAnswer = choices.handsFree && !updated.handsFree
        let retireShortcut = choices.shortcuts != updated.shortcuts
        choices = updated
        bus?.media.wakeEnabled = updated.enabled
        if stop {
            stopStandby()
            if sound?.invitation == true { cancelSound() }
        } else if stopAnswer && call?.waitingAnswer == true {
            settleInvitation(.missed)
        }
        if retireShortcut {
            pendingAction?.cancel()
            pendingAction = nil
        }
    }

    private var saveFailureMessage: String {
        cabinText("Unable to save audio settings on this iPad.", "このiPadに音声の設定を保存できません。",
                  "无法在此 iPad 上保存音频设置。", "無法在此 iPad 上儲存音訊設定。")
    }

    /// Never copy a failed grant or a damaged placeholder into the real
    /// preference record. A restrictive delta is safe to apply immediately.
    private func retainStops(_ stops: MediaRevocations, owner: String) {
        guard !stops.isEmpty else {
            saveIssue = storage.saveIssue(owner: owner) ?? .notSaved
            return
        }
        let restricted = stops.applying(to: choices)
        if restricted != choices { applyChoices(restricted) }
        do {
            try storage.restrict(stops, owner: owner)
            saveIssue = .restrictionsSaved
        } catch {
            saveIssue = .untilQuit
        }
    }

    func revoke(_ kinds: Set<MediaRevocations.Kind>) {
        guard hasCurrentOwner, let owner else { return }
        let stops = MediaRevocations(kinds)
        if damaged {
            // The placeholder may already say "off". Record the owner's
            // decision against the unreadable original regardless.
            retainStops(stops, owner: owner)
        } else {
            _ = save(stops.applying(to: choices))
        }
    }

    @discardableResult
    func save(_ updated: MediaChoices, recover: Bool = false, localDecision: Bool = false) -> Bool {
        guard hasCurrentOwner, let owner else { return false }
        let stops = MediaRevocations(from: choices, to: updated)
        guard !damaged || recover else {
            retainStops(stops, owner: owner)
            return false
        }
        // Stop capture and retire old action tickets before any synchronous
        // disk work. Successful persistence is required for grants only.
        if !stops.isEmpty {
            applyChoices(stops.applying(to: choices))
            guard hasCurrentOwner, self.owner == owner else { return false }
        }
        do {
            try storage.saveCurrent(updated, owner: owner, localDecision: localDecision)
            applyChoices(updated)
            saveIssue = nil
            damaged = false
            if warning == saveFailureMessage { warning = nil }
            return true
        } catch {
            retainStops(stops, owner: owner)
            if stops.isEmpty { warning = saveFailureMessage }
            return false
        }
    }

    func edit(_ change: (inout MediaChoices) -> Void) {
        let previous = choices
        var copy = previous
        change(&copy)
        guard save(copy, localDecision: true) else { return }
        // Only a deliberate switch to this owner's already saved detector
        // retires speech failures. Never grant listening or begin capture here.
        guard previous.method == .standard || previous.method == .text,
              copy.method == .practice, previous.profile?.valid == true else { return }
        var expected = previous
        expected.method = .practice
        guard copy == expected else { return }
        recognitionFailures = 0
        if SpeechWarning.allCases.contains(where: { $0.message == warning }) { warning = nil }
    }

    /// Do not wait for a second tap when protected storage becomes writable.
    /// First try the small restriction record. If only the main storage is
    /// available, fold in the stops only after confirming its current contents.
    func retryRevocations(at time: Double, afterRead: Bool = false) {
        guard saveIssue == .untilQuit, afterRead || saveRetry.due(at: time),
              conditions.foreground, hasCurrentOwner, let owner else { return }
        do {
            try storage.restrict(MediaRevocations(), owner: owner)
            saveIssue = .restrictionsSaved
        } catch {
            if !damaged, let effective = try? storage.read(owner: owner, requireExisting: true),
               effective == choices {
                do {
                    try storage.saveCurrent(effective, owner: owner, localDecision: false)
                    saveIssue = nil
                    if warning == saveFailureMessage { warning = nil }
                    return
                } catch {}
            }
            saveRetry.failed(at: time)
        }
    }

    func retryMediaSave() {
        guard hasCurrentOwner, conditions.foreground, conditions.authorized, conditions.modal,
              !conditions.pendingDecision, saveIssue == .untilQuit || saveIssue == .restrictionsSaved else { return }
        if damaged { retryWakeData(at: now, requested: true) }
        if damaged { retryRevocations(at: now, afterRead: true) }
        else { _ = save(choices) }
    }

    func startClock() {
        guard bus != nil, activeTask == nil else { return }
        activeTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard self?.bus != nil, let delay = self?.tick() else { break }
                do { try await Task.sleep(nanoseconds: delay) } catch { break }
            }
        }
    }

    func retryWakeData(at time: Double, requested: Bool = false) {
        guard damaged, requested || wakeReload.due(at: time), conditions.foreground, hasCurrentOwner, let owner,
              call == nil, sound == nil, !recordingNote, practice == nil, training == nil,
              !permissionWaiting, !testing else { return }
        do {
            let restored = try storage.read(owner: owner, requireExisting: true)
            guard choices.method == .paused || choices.method == restored.method else {
                throw LinkFailure.storage
            }
            if restored.method == .trained {
                guard let trained = restored.trained else { throw LinkFailure.storage }
                _ = try trained.restore()
            }
            applyChoices(restored)
            saveIssue = storage.saveIssue(owner: owner)
            damaged = false
            retryRevocations(at: time, afterRead: true)
            recognitionFailures = 0
            warning = nil
        } catch {
            wakeReload.failed(at: time)
        }
    }

    func observeInputMute(_ muted: Bool, at time: Double) {
        guard muted != systemMuted else { return }
        systemMuted = muted
        if muted {
            cancelPendingAccess()
            call?.session?.discardInput()
            halt()
            warning = inputUnavailableMessage
        } else {
            inputRecovery.available(time)
            blockedUntil = max(blockedUntil, time + 0.5)
            if warning == inputUnavailableMessage { warning = nil }
        }
    }

    func tick() -> UInt64 {
        let time = now
        if time >= nextMuteCheck {
            nextMuteCheck = time + 0.25
            observeInputMute(AVAudioApplication.shared.isInputMuted, at: time)
        }
        retryWakeData(at: time)
        retryRevocations(at: time)
        if closingCueUntil > 0 && time >= closingCueUntil {
            closingCueUntil = 0
            if call == nil && sound == nil && speechID == nil && !device.capturing { device.stop() }
        }
        if practice != nil && time >= practiceDeadline {
            cancelPractice()
            practiceHint = cabinText("Practice expired. Partial examples were erased.",
                                     "練習時間が終了し、途中の記録を消去しました。",
                 "练习已超时，未完成的样本已清除。", "練習已逾時，未完成的樣本已清除。")
        }
        if testing && time >= testDeadline {
            endTest(matched: false)
        }
        if device.routeChanged(now: time) {
            audioRouteChanged()
        } else if device.installed && (!device.capturing || time - device.lastInput > 3) {
            warning = inputUnavailableMessage
            inputRecovery.failed(time)
            audioRouteChanged()
        }
        if approvedTrainer != nil && time >= trainerRecheckAt {
            trainerRecheckAt = time + 1
            if !trainerReady {
                approvedTrainer = nil
                trainingNotice = TrainingProblem.expired.message
            }
        }
        if let current = training { updateTraining(current, now: time) }
        if let call { advance(call, now: time) }
        if let sound { advance(sound, now: time) }
        music.refreshIfDue(now: time)
        if call == nil && sound == nil { refreshStandby() }
        return call == nil && sound == nil ? 65_000_000 : 5_000_000
    }

    func capture(_ purpose: AudioMix.Purpose) throws {
        try device.capture(purpose) { [weak self] samples in self?.receive(samples) }
    }

    func receive(_ block: [Int16]) {
        guard physicalAccess else { halt(); return }
        if let current = training, current.stage == .recording {
            trainingInput(block, flow: current)
            return
        }
        if practicing { processPractice(block); return }
        if testing {
            if scanner?.feed(block) == true { endTest(matched: true) }
            return
        }
        if recordingNote { record(block); return }
        if let call { microphone(block, in: call); return }
        guard canListen else { return }
        if bridge != nil {
            bridge?.add(block)
            admitWakeIfDecided()
        } else if choices.method == .trained {
            trainedInterval.observe(block)
            if trainedListener?.feed(block) == true { detected(trainedInterval.matched()) }
        } else if choices.method == .practice {
            if scanner?.feed(block) == true { detected(WakeBridge()) }
        } else {
            speech.append(block)
        }
    }
}
#endif
