#if os(iOS)
import AVFoundation
import Foundation
import SwiftUI
import UIKit

@MainActor final class MuseMedia: ObservableObject {
    unowned let bus: RoomBus
    let device = DeviceAudio()
    let speech = AppleListener()
    let synthesizer = AVSpeechSynthesizer()
    let storage: MediaStorage
    let music = MusicDeck()
    var now: Double { ProcessInfo.processInfo.systemUptime }
    var conditions: RoomConditions { bus.conditions }

    private var protectedDataLocked = false
    private(set) var revisions = MediaRevisions()
    @Published var choices = MediaChoices() {
        didSet {
            revisions.change(from: oldValue, to: choices)
            if oldValue.musicConnected != choices.musicConnected ||
                oldValue.shareMusic != choices.shareMusic || oldValue.controlMusic != choices.controlMusic {
                music.permissionsChanged()
            }
        }
    }
    @Published var sensitivity = WakeSensitivity(saved: UserDefaults.standard.string(forKey: "voice.sensitivity")) {
        didSet { UserDefaults.standard.set(sensitivity.rawValue, forKey: "voice.sensitivity") }
    }
    @Published var wait = AnswerWait(rawValue: UserDefaults.standard.string(forKey: "voice.wait") ?? "") ?? .standard {
        didSet { UserDefaults.standard.set(wait.rawValue, forKey: "voice.wait") }
    }
    @Published var volume = min(100, max(0, UserDefaults.standard.object(forKey: "voice.gain") as? Int ?? 85))
    @Published var warning: String?
    @Published var damaged = false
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
    @Published var localRead = false
    @Published var permissionWaiting = false

    var generation = UUID()
    var permissionID = UUID()
    var interrupted = false
    var blockedUntil = 0.0
    var listeningStarted = 0.0
    var listenerID = UUID()
    var recognitionFailures = 0
    var practiceSample = VoiceSample()
    var practiceDeadline = 0.0
    var sampleStarts = 0.0
    var testDeadline = 0.0
    var scanner: OfflineListener?
    var bridge: WakeBridge?
    var call: LiveAudioCall? {
        didSet { if call != nil && call !== oldValue { music.newConversation() } }
    }
    var sound: SoundOperation?
    var note = VoiceNoteBuffer()
    var noteTarget: VoiceNoteDestination?
    var noteTask: Task<Void, Never>?
    var speechID: UUID?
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
    var installedVideo: (any MediaVideoAdapter)? { bus.linkAudio.video }
    @Published var prefersVideo = UserDefaults.standard.bool(forKey: "voice.video") {
        didSet { UserDefaults.standard.set(prefersVideo, forKey: "voice.video") }
    }

    init(bus: RoomBus, storage: MediaStorage = MediaStorage()) {
        self.bus = bus
        self.storage = storage
        device.gain = Float(volume) / 100
        synthesizer.usesApplicationAudioSession = true
    }

    static func install(in bus: RoomBus) {
        let unit = MuseMedia(bus: bus)
        bus.retain(unit)
        unit.bind()
        unit.registerCommands()
        unit.observeAudioSession()
    }

    func bind() {
        bus.onChange { [weak self] state in self?.reconcile(state) }
        bus.onReset { [weak self] in self?.discardOwner() }
        bus.onOwnerErase(.media) { [weak self] in
            guard let self else { throw LinkFailure.storage }
            try self.storage.erase()
        }
        bus.mediaRegistrationChanged = { [weak self] in self?.registrationChanged() }
        bus.trainingAuthorityChanged = { [weak self] in self?.recheckTrainingAuthority() }
        bus.startCall = { [weak self] in self?.tap() }
        bus.endCall = { [weak self] in self?.endTapped() }
        bus.enforcePhonePriority = { [weak self] in
            guard let self else { return }
            if self.bus.phoneBusy { self.interruptForPhone() }
            self.permissionID = UUID()
            self.permissionWaiting = false
            self.halt()
            self.music.phonePriority(self.bus.phoneBusy)
        }
        bus.interrupt = { [weak self] in self?.interruptReply() }
        bus.answer = { [weak self] yes in self?.answerByTouch(yes) }
        bus.setWake = { [weak self] on in self?.setWake(on) }
        bus.trainingOverlay = { [unowned self] in AnyView(TrainingOverlay(media: self)) }
        bus.mediaSettings = { [unowned self] in AnyView(VoiceSettings(media: self)) }
        bus.shortcutSettings = { [unowned self] in AnyView(QuickSettings(media: self)) }
        bus.musicSettings = { [unowned self] in AnyView(MusicSettings(media: self, deck: music)) }
        bus.voiceNote = { [unowned self] in AnyView(NoteButtons(media: self)) }
        bus.remoteAction = { [weak self] name, input in self?.observeRemoteAction(name, input: input) }
        bus.linkAudio.cancelSpeech = { [weak self] in self?.stopReply() }
        bus.linkAudio.spokenReply = { [weak self] data, text in await self?.playReply(data, text: text) }
        bus.linkAudio.wakeClosing = { [weak self] closing in
            guard let self else { return }
            self.waitingForClose = closing
            if closing { self.stopStandby() }
            else { self.refreshStandby() }
        }
        bus.linkAudio.wakePaused = { [weak self] pending in
            guard let self else { return }
            self.cleanupPending = pending
            if pending {
                self.stopStandby()
                self.bus.notify(cabinText("Call end unconfirmed. Review listening in Settings.",
                                          "通話終了を確認できません。設定で待ち受けを確認してください。"))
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
            Task { @MainActor in
                guard let self else { return }
                self.interrupted = type != AVAudioSession.InterruptionType.ended.rawValue
                if self.interrupted {
                    // The system audio notification may lead CallKit.
                    self.interruptForPhone(observed: self.bus.phoneBusy)
                    self.halt()
                }
                else { self.blockedUntil = self.now + 1; self.refreshStandby() }
            }
        })
        // The reason alone cannot distinguish our own category switch from
        // a physical change. Compare the actual active route after the current
        // synchronous setup completes. Also cover an in-place engine change.
        for event in [AVAudioSession.routeChangeNotification, Notification.Name.AVAudioEngineConfigurationChange] {
            observers.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.device.routeChanged(now: self.now, notified: true) else { return }
                    self.audioRouteChanged()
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
                Task { @MainActor in self?.invalidate() }
            })
        }
    }

    func audioRouteChanged() {
        let active = call != nil || practice != nil || testing || recordingNote ||
            sound != nil || speechID != nil || training != nil
        permissionID = UUID()
        permissionWaiting = false
        call?.session?.discardInput()
        halt()
        blockedUntil = now + 1
        if active && conditions.foreground {
            bus.notify(cabinText("Audio stopped. Check the microphone and output, then start again.",
                                 "音声を停止しました。マイクと出力先を確認してから再開してください。"))
        }
    }

    func invalidate() {
        permissionID = UUID()
        permissionWaiting = false
        generation = UUID()
        approvedTrainer = nil
        trainingNotice = nil
        music.cancelResume()
        halt()
        blockedUntil = now + 1
    }

    private var verifiedOwner: String? {
        guard !protectedDataLocked, UIApplication.shared.isProtectedDataAvailable else { return nil }
        return bus.link.verifiedMediaOwner
    }
    var hasCurrentOwner: Bool {
        guard let owner else { return false }
        return verifiedOwner == owner && conditions.owner == owner
    }
    var physicalAccess: Bool {
        hasCurrentOwner && conditions.foreground && !conditions.muted && !conditions.manualRest &&
        !interrupted && !conditions.phoneBusy && !bus.phoneBusy &&
        conditions.presenceAllowed && bus.presenceAllowed
    }
    var canCall: Bool {
        physicalAccess && bus.link.status == .ready && (training == nil || call != nil) &&
            conditions.permitsConversation(existing: call != nil)
    }
    var canPractice: Bool {
        physicalAccess && training == nil && conditions.authorized && conditions.modal && !conditions.pendingDecision &&
            !conditions.preserveCall && !bus.browserVisible && call == nil
    }
    var canListen: Bool {
        canCall && choices.enabled && choices.method != .paused && !waitingForClose && !cleanupPending && !damaged &&
        !bus.phoneCardVisible && !bus.phonePromptVisible && !bus.browserVisible && !bus.trainingVisible &&
        bus.spokenPromptID == nil && bus.link.activeChat == nil && !bus.link.chatCreating &&
        recognitionFailures < 5 && !permissionWaiting && DeviceAudio.microphoneGranted &&
        now >= blockedUntil && now >= closingCueUntil && call == nil && speechID == nil &&
        practice == nil && !testing && sound == nil && !recordingNote && pendingAction == nil &&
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
        if let interruptedChat, bus.lineDestination == interruptedChat {
            bus.lineDestination = nil
            bus.lines = []
        }
        choices = MediaChoices()
        music.clear()
        warning = nil
        damaged = false
        practiceHint = ""
        trainingNotice = nil
        bus.media.wakeEnabled = false
    }

    func reconcile(_ state: RoomConditions) {
        guard let active = verifiedOwner, active == state.owner else {
            suspendRegistration()
            return
        }
        if active != owner {
            if owner != nil { suspendRegistration() }
            guard state.foreground else { return }
            invalidate()
            owner = active
            recognitionFailures = 0
            damaged = false
            warning = nil
            do { choices = try storage.read(owner: active) }
            catch {
                choices = MediaChoices()
                choices.method = .paused
                damaged = true
                warning = cabinText("Listening data is damaged. Choose a recovery option.",
                                    "呼びかけの設定を読み込めません。復旧方法を選んでください。")
            }
            bus.media.wakeEnabled = choices.enabled
        }
        if let current = training, !trainingAllowed(current) { cancelTraining(current, error: .changed) }
        if !state.foreground { bus.trustedDevicePresent = false; music.cancelResume() }
        music.phonePriority(state.phoneBusy || bus.phoneBusy)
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
        practiceHint = ""
        trainingNotice = nil
        bus.media = RoomMediaState()
    }

    func halt() {
        if let current = training { cancelTraining(current, error: .interrupted) }
        blockedUntil = now + 0.5
        bridge = nil
        stopStandby()
        if sound != nil { cancelSound() }
        if call != nil { finishCall(cue: false) }
        cancelPractice()
        stopNote(send: false)
        noteTask?.cancel()
        noteTask = nil
        pendingAction?.cancel()
        pendingAction = nil
        stopReply()
        device.stop()
        closingCueUntil = 0
        bus.media.capturing = false
        bus.media.level = 0
    }

    @discardableResult
    func save(_ updated: MediaChoices, recover: Bool = false) -> Bool {
        guard hasCurrentOwner, let owner, !damaged || recover else { return false }
        do {
            try storage.save(updated, owner: owner)
            choices = updated
            damaged = false
            bus.media.wakeEnabled = updated.enabled
            return true
        } catch {
            warning = cabinText("Unable to save audio settings on this iPad.", "このiPadに音声の設定を保存できません。")
            return false
        }
    }

    func edit(_ change: (inout MediaChoices) -> Void) {
        var copy = choices
        change(&copy)
        _ = save(copy)
    }

    func startClock() {
        guard activeTask == nil else { return }
        activeTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let delay = self?.tick() else { break }
                do { try await Task.sleep(nanoseconds: delay) } catch { break }
            }
        }
    }

    func tick() -> UInt64 {
        let time = now
        if closingCueUntil > 0 && time >= closingCueUntil {
            closingCueUntil = 0
            if call == nil && sound == nil && speechID == nil && !device.capturing { device.stop() }
        }
        if practice != nil && time >= practiceDeadline {
            cancelPractice()
            practiceHint = cabinText("Practice expired. Partial examples were erased.",
                                     "練習時間が終了し、途中の記録を消去しました。")
        }
        if testing && time >= testDeadline {
            endTest(matched: false)
        }
        if device.routeChanged(now: time) {
            audioRouteChanged()
        } else if device.installed && (!device.capturing || time - device.lastInput > 3) {
            warning = cabinText("Check the microphone route.", "マイクの接続先を確認してください。")
            recognitionFailures += 1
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
        if call == nil && sound == nil && !bus.media.wakeListening && bridge == nil { refreshStandby() }
        return call == nil && sound == nil ? 65_000_000 : 5_000_000
    }

    func capture(duck: Bool) throws {
        try device.capture(duck: duck) { [weak self] samples in self?.receive(samples) }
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
