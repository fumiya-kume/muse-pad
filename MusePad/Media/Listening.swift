import Foundation

/// Ordinary wake listening coexists with music. An example, a validation
/// utterance or a private test needs the same quiet input as a voice note.
enum WakeCapture {
    case standby, example, privateTest

    var purpose: AudioMix.Purpose {
        switch self {
        case .standby: return .standby
        case .example, .privateTest: return .recording
        }
    }
}

#if os(iOS)
enum SpeechWarning: CaseIterable {
    case permission, unavailable, paused

    var message: String {
        switch self {
        case .permission:
            return cabinText("Allow Speech Recognition in Settings or try local practice.",
                             "設定で音声認識を許可するか、このiPadだけで練習できます。",
                             "请在设置中允许语音识别，或在设备上练习。", "請在設定中允許語音辨識，或在裝置上練習。")
        case .unavailable:
            return cabinText("On-device speech unavailable. Tap to talk or practice a phrase.",
                             "音声認識が利用できません。タップか端末内の練習をご利用ください。",
                             "设备端语音识别不可用。请轻点发起对话，或练习唤醒短语。",
                             "裝置端語音辨識無法使用。請點一下開始對話，或練習喚醒詞。")
        case .paused:
            return cabinText("Listening paused. Check permissions and microphone, then retry.",
                             "待ち受けを停止しました。マイクと権限を確認して再試行してください。",
                             "聆听已暂停。请检查权限和麦克风后重试。", "聆聽已暫停。請檢查權限和麥克風後重試。")
        }
    }
}

enum PrivateTestRestriction: CaseIterable {
    case microphoneLocked, permission, inputUnavailable, phone, call, waiting, unavailable

    func message(in language: CabinLanguage = .current) -> String {
        switch self {
        case .microphoneLocked:
            return language.select("The microphone is locked. To test, turn off Lock microphone in Settings.",
                                   "マイクがロックされています。テストするには設定の「マイクをロック」をオフにしてください。",
                                   "麦克风已锁定。要测试，请在设置中关闭“锁定麦克风”。",
                                   "麥克風已鎖定。若要測試，請在設定中關閉「鎖定麥克風」。")
        case .permission:
            return language.select("To test, allow Microphone for MusePad in iPad Settings.",
                                   "テストするには、iPadの設定でMusePadにマイクの使用を許可してください。",
                                   "要测试，请在 iPad 设置中允许 MusePad 使用麦克风。",
                                   "若要測試，請在 iPad 設定中允許 MusePad 使用麥克風。")
        case .inputUnavailable:
            return language.select("Check the iPad microphone and try again when audio is available.",
                                   "テストできません。iPadのマイクを確認し、音声が使えるようになったら再度お試しください。",
                                   "无法测试。请检查 iPad 麦克风，待音频可用后重试。",
                                   "無法測試。請檢查 iPad 麥克風，待音訊可用後再試。")
        case .phone:
            return language.select("Testing is unavailable. Check Settings → Phone. If an iPhone is required, pair or reconnect it.",
                                   "テストできません。設定の「スマートフォン」を確認し、iPhoneが必須の場合は登録または再接続してください。",
                                   "无法测试。请查看“设置”中的“手机”。如需 iPhone，请配对或重新连接。",
                                   "無法測試。請查看「設定」中的「手機」。若需要 iPhone，請配對或重新連線。")
        case .call:
            return language.select("Try the test after the call ends.", "通話が終わってからテストしてください。",
                                   "请在通话结束后测试。", "請在通話結束後測試。")
        case .waiting:
            return language.select("Checking permissions. Wait before testing.", "許可の確認が終わってからテストしてください。",
                                   "正在检查权限。请稍后测试。", "正在檢查權限。請稍後測試。")
        case .unavailable:
            return language.select("Testing is unavailable. Return to the room and reopen these settings.",
                                   "テストできません。部屋に戻り、もう一度この設定を開いてください。",
                                   "无法测试。请返回房间并重新打开此设置。", "無法測試。請返回房間並重新開啟此設定。")
        }
    }
}

/// The Apple recognizer can finish a request after a conversation change.
/// Keep only the identity of its permissions, never a copy of its audio.
@MainActor struct TextWakeAdmission {
    private let owner: String?
    private let generation: UUID
    private let permission: UUID
    let listener: UUID
    private let method, enabled, request: UInt64

    init(_ media: MuseMedia) {
        owner = media.owner
        generation = media.generation
        permission = media.permissionID
        listener = media.listenerID
        method = media.revisions.wake
        enabled = media.revisions.invitation
        request = media.bus?.wakeRequestRevision ?? 0
    }

    #if DEBUG
    // Synthetic callbacks never start a microphone or present an OS prompt.
    var simulatedPermissions: (@MainActor () -> Bool)?
    #endif

    private var deviceAllowsInput: Bool {
        #if DEBUG
        if let simulatedPermissions { return simulatedPermissions() }
        #endif
        return DeviceAudio.microphoneGranted && AppleListener.authorized
    }

    func permits(_ media: MuseMedia) -> Bool {
        guard let bus = media.bus else { return false }
        guard owner != nil, media.owner == owner, media.generation == generation,
              media.permissionID == permission, media.revisions.wake == method,
              media.revisions.invitation == enabled, bus.wakeRequestRevision == request,
              media.canCall, media.call == nil, media.sound == nil || media.sound?.phase == .checking,
              media.practice == nil,
              !media.testing, !media.recordingNote, !media.permissionWaiting,
              !media.damaged, !media.cleanupPending, !media.waitingForClose,
              !bus.link.suspended, !bus.link.awaitingCallEnd, media.inputRecovery.permits(media.now),
              media.noteTask == nil, media.speechID == nil, media.choices.enabled, bus.media.wakeEnabled,
              media.choices.method == .standard || media.choices.method == .text,
              bus.link.chatStorage == .ready, !bus.link.chatCreating, bus.link.activeChat == nil,
              !bus.phoneCardVisible, !bus.phonePromptVisible, !bus.browserVisible,
              !bus.trainingVisible, bus.spokenPromptID == nil else { return false }
        return deviceAllowsInput
    }
}

extension MuseMedia {
    func cancelPendingAccess() {
        permissionID = UUID()
        permissionTask?.cancel()
        permissionTask = nil
        permissionWaiting = false
    }

    func leaveVoiceSettings() {
        if permissionWaiting && permissionFromSettings { cancelPendingAccess() }
        if testing { endTest(matched: false) }
    }

    func requestAccess(microphone: Bool, transcription: Bool,
                       then action: @escaping @MainActor () -> Void) {
        guard let bus, !permissionWaiting, hasCurrentOwner, let scope = owner, conditions.foreground,
              !conditions.modal || conditions.authorized,
              !conditions.pendingDecision, !conditions.phoneBusy, !bus.phoneBusy,
              !bus.phoneCardVisible, !conditions.manualRest, call == nil, !recordingNote,
              !testing, !practicing, training == nil else { return }
        let ticket = UUID()
        let presence = bus.chatPermissionRevision
        let selection = bus.shortcutDestinationRevision
        let inSettings = conditions.modal
        permissionID = ticket
        permissionFromSettings = inSettings
        permissionWaiting = true
        stopStandby()
        permissionTask = Task { @MainActor [weak self] in
            defer {
                if self?.permissionID == ticket {
                    self?.permissionTask = nil
                    self?.permissionWaiting = false
                }
            }
            guard !Task.isCancelled, self?.permissionID == ticket, self?.hasCurrentOwner == true else { return }
            if microphone {
                let granted = await DeviceAudio.requestMicrophone()
                guard let self, !Task.isCancelled, permissionID == ticket, self.owner == scope, self.hasCurrentOwner else { return }
                guard granted else {
                    self.permissionError(cabinText("Allow Microphone in iPad Settings. You can still type.",
                                                   "iPadの設定でマイクを許可してください。文字での会話は利用できます。",
                 "请在 iPad 设置中允许使用麦克风。你仍可打字。", "請在 iPad 設定中允許使用麥克風。你仍可打字。"))
                    return
                }
            }
            if transcription {
                let granted = await AppleListener.permission()
                guard let self, !Task.isCancelled, permissionID == ticket, self.owner == scope, self.hasCurrentOwner else { return }
                guard granted else {
                    self.permissionError(SpeechWarning.permission.message)
                    return
                }
            }
            // A system permission sheet briefly deactivates a scene. A real
            // background transition separately invalidates the ticket.
            for _ in 0..<20 where self?.bus != nil && self?.conditions.foreground == false {
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
            }
            guard let self, let bus = self.bus, !Task.isCancelled,
                  permissionID == ticket, self.owner == scope, self.hasCurrentOwner,
                  conditions.foreground, !interrupted, !conditions.phoneBusy, !bus.phoneBusy,
                  !bus.phoneCardVisible, !conditions.manualRest, !conditions.pendingDecision,
                  bus.chatPermissionRevision == presence, conditions.modal == inSettings,
                  (inSettings ? conditions.authorized : bus.shortcutDestinationRevision == selection) else { return }
            permissionWaiting = false
            warning = nil
            action()
        }
    }

    func permissionError(_ message: String) {
        warning = message
        bus?.notify(message)
    }

    func setWake(_ enabled: Bool) {
        guard enabled else {
            cancelPendingAccess()
            stopStandby()
            if sound?.invitation == true { cancelSound() }
            revoke([.wake])
            return
        }
        guard !damaged, choices.method != .paused else {
            warning = cabinText("Choose a working wake method first.", "呼びかけ方法を選択してください。",
                 "请先选择可用的唤醒方式。", "請先選擇可用的喚醒方式。")
            return
        }
        let local = choices.method == .practice || choices.method == .trained
        requestAccess(microphone: true, transcription: !local) { [weak self] in
            guard let self else { return }
            if self.choices.method == .trained {
                guard let approved = self.choices.trained, (try? approved.restore()) != nil else {
                    self.trainedUnavailable()
                    return
                }
            } else if local {
                guard self.choices.profile?.valid == true else { self.damaged = true; return }
            } else {
                let custom = self.choices.method == .text ? self.choices.personalText : nil
                guard AppleListener.supported(personal: custom) else {
                    self.permissionError(SpeechWarning.unavailable.message)
                    return
                }
            }
            var updated = self.choices
            updated.enabled = true
            guard self.save(updated, localDecision: true) else { return }
            self.recognitionFailures = 0
            self.refreshStandby()
        }
    }

    func chooseText(_ personal: String?) {
        let name = personal?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let name {
            guard (1...20).contains(name.count), !SpokenText.key(name).isEmpty,
                  name.rangeOfCharacter(from: .controlCharacters.union(.init(charactersIn: "<>|"))) == nil else {
                warning = cabinText("Choose a phrase of 1–20 characters.", "1〜20文字の言葉を選んでください。",
                 "请选择 1 至 20 个字符的短语。", "請選擇 1 至 20 個字元的詞語。")
                return
            }
        }
        requestAccess(microphone: false, transcription: true) { [weak self] in
            guard let self, self.conditions.authorized else { return }
            guard AppleListener.supported(personal: name) else {
                self.warning = SpeechWarning.unavailable.message
                return
            }
            var replacement = self.choices
            replacement.method = name == nil ? .standard : .text
            replacement.personalText = name ?? ""
            if self.save(replacement, recover: true) {
                self.stopStandby()
                self.recognitionFailures = 0
                self.warning = nil
                self.refreshStandby()
            }
        }
    }

    func deleteProfile() {
        stopStandby()
        cancelPractice()
        var next = choices
        if next.method == .practice || damaged { next.method = .paused; next.enabled = false }
        next.profile = nil
        if save(next, recover: true) { warning = nil }
    }

    func refreshStandby() {
        guard let bus else { return }
        if !canListen {
            if bus.media.wakeListening || bridge != nil { stopStandby() }
            return
        }
        guard !bus.media.wakeListening, bridge == nil else { return }
        var startingCapture = false
        do {
            switch choices.method {
            case .paused: return
            case .trained:
                guard let approved = choices.trained, let profile = try? approved.restore() else {
                    trainedUnavailable()
                    return
                }
                trainedListener = TrainedWakeListener(profile: profile, sensitivity: sensitivity)
            case .practice:
                guard let profile = choices.profile, profile.valid else { damaged = true; return }
                scanner = OfflineListener(profile: profile, sensitivity: sensitivity)
            case .standard, .text:
                let custom = choices.method == .text ? choices.personalText : nil
                guard AppleListener.supported(personal: custom) else {
                    recognitionFailures = 5
                    warning = SpeechWarning.unavailable.message
                    return
                }
                let admission = TextWakeAdmission(self)
                try speech.begin(personal: custom) { [weak self] in self?.heard($0, admission: admission) }
            }
            watchWakeInput()
            startingCapture = true
            try capture(WakeCapture.standby.purpose)
            inputRecovery.reset()
            if warning == inputUnavailableMessage { warning = nil }
            listeningStarted = now
            bus.media.wakeListening = true
        } catch {
            bus.stopTextListener = nil
            speech.stop()
            device.stop()
            scanner = nil
            trainedListener = nil
            if startingCapture {
                inputRecovery.failed(now)
                warning = inputUnavailableMessage
            } else {
                recognitionFailed()
            }
        }
    }

    /// The same cancellation applies to the speech recognizer, the two
    /// private detectors, and the brief input window after a match.
    func watchWakeInput() {
        let listening = listenerID
        bus?.stopTextListener = { [weak self] in
            guard let self, self.listenerID == listening else { return }
            self.stopStandby()
        }
    }

    func stopStandby(keepDevice: Bool = false) {
        listenerID = UUID()
        bus?.stopTextListener = nil
        let owned = bus?.media.wakeListening == true || bridge != nil || speech.active
        if bridge != nil { bus?.media.capturing = false }
        bridge = nil
        speech.stop()
        if !testing { scanner = nil }
        trainedListener = nil
        trainedInterval = TrainedWakeInterval()
        if owned && !keepDevice { device.stop() }
        if bus?.media.wakeListening == true { bus?.media.wakeListening = false }
    }

    private func recognitionFailed() {
        recognitionFailures += 1
        speechRetryAfter = now + min(60, pow(2.0, Double(recognitionFailures)))
        if recognitionFailures >= 5 {
            permissionError(SpeechWarning.paused.message)
        }
    }

    func heard(_ event: AppleListener.Result, admission: TextWakeAdmission) {
        guard let bus else { return }
        // A completion from an older recognizer cannot stop or activate its replacement.
        guard admission.listener == listenerID else { return }
        guard canListen, bus.media.wakeListening, admission.permits(self) else { stopStandby(); return }
        switch event {
        case .matched(let bridge): detected(bridge)
        case .request(let text):
            receivedWakeText(text, admission: admission)
        case .expired:
            stopStandby()
            if now - listeningStarted >= 30 {
                recognitionFailures = 0
                blockedUntil = now + 1
            } else { recognitionFailed() }
        case .failed:
            stopStandby()
            recognitionFailed()
        }
    }

    /// Apple supplied a complete post-phrase request. Consume this listener
    /// just once. A plain dismissal never opens the room or starts a chat.
    func receivedWakeText(_ text: String, admission: TextWakeAdmission) {
        guard let bus else { return }
        guard admission.listener == listenerID, bus.media.wakeListening else { return }
        if sound?.phase == .checking { cancelSound() }
        stopStandby()
        blockedUntil = now + 1
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !bus.link.sending, pendingAction == nil, admission.permits(self) else { return }
        let allowed: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return !Task.isCancelled && admission.permits(self) && self.bus?.wakeRoomActive() == true
        }
        // A one-breath request never constructs LiveAudioCall. Retire
        // old music receipts at this admission boundary as well.
        music.newConversation()
        // Both caption sources share the quotation rules. A successful
        // music stop still takes precedence over an unquoted “stop”.
        if tryShortcut(text, live: nil, wakeAllowed: allowed) { return }
        if SpokenText.goodbye(text, first: true) { return }
        guard let send = bus.sendWakeText, admission.permits(self),
              bus.revealWakeRequest(.chat), allowed() else { return }
        pendingAction = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, let action = self.pendingAction else { return }
            defer {
                if self.pendingAction == action {
                    self.pendingAction = nil
                    if !action.isCancelled, self.bus?.panel == .chat, self.bus?.wakeRoomActive() == true {
                        self.bus?.activity()
                    }
                }
            }
            // Link may evaluate this on a different task while the current
            // send is marked busy. Retain this task's cancellation identity.
            let writing: @MainActor () -> Bool = { [weak self] in
                guard let self else { return false }
                return self.pendingAction == action && !action.isCancelled && allowed() &&
                    self.bus?.panel == .chat && self.bus?.selectedWidget == nil
            }
            guard self.bus?.link.sending == false, writing() else { return }
            // Stopping audio cancels this request's write permission. It
            // must not cancel a read-only reply after its final byte was
            // submitted. Link still checks pairing, presence and destination.
            let delivery = Task { @MainActor in
                guard writing() else { throw CancellationError() }
                try await send(text, writing)
            }
            // A temporary interruption may keep reading a confirmed post.
            // A destroyed room or a change of owner retires that task too.
            let key = UUID()
            self.wakeDeliveries[key] = delivery
            defer { self.wakeDeliveries[key] = nil }
            do { try await delivery.value }
            catch {
                // A service drop also retires the write permission. The
                // same owner still needs to know that delivery is uncertain.
                let disconnected = self.bus?.link.waitingForService == true && self.physicalAccess &&
                    !self.conditions.autoRest && !self.conditions.modal && !self.conditions.pendingDecision &&
                    self.bus?.panel == .chat && self.bus?.selectedWidget == nil
                guard self.pendingAction == action, !action.isCancelled, writing() || disconnected else { return }
                self.bus?.notify(cabinText("Delivery uncertain. Check the chat before trying again.",
                                          "送信を確認できません。再試行前にチャットを確認してください。",
                 "无法确认是否已送达。再次发送前请检查聊天。", "無法確認是否已送達。再次傳送前請檢查聊天。"))
            }
        }
    }

    func detected(_ context: WakeBridge) {
        guard let bus else { return }
        guard bus.media.wakeListening, canListen else { stopStandby(); return }
        if sound?.phase == .checking { cancelSound() }
        let listening = listenerID
        bus.activity()
        guard listenerID == listening else { return }
        guard canListen else { stopStandby(); return }
        recognitionFailures = 0
        stopStandby(keepDevice: true)
        bridge = context
        watchWakeInput()
        bus.media.capturing = true
        admitWakeIfDecided()
    }

    func admitWakeIfDecided() {
        guard var opening = bridge, opening.decision != .waiting else { return }
        guard canListen else { stopStandby(); return }
        bus?.stopTextListener = nil
        bridge = nil
        bus?.media.capturing = false
        let cue = opening.decision == .cue
        startCall(.wake, cue: cue, initial: opening.take())
    }

    func startPractice(_ label: WakeLabel) {
        guard canPractice, !practicing, call == nil, !recordingNote, !testing else {
            practiceHint = cabinText("Unlock the microphone and return to Settings.",
                                     "マイクのロックを解除して設定に戻ってください。",
                 "请解锁麦克风，然后返回设置。", "請解鎖麥克風，然後返回設定。")
            return
        }
        requestAccess(microphone: true, transcription: false) { [weak self] in
            guard let self, self.canPractice else { return }
            self.stopStandby()
            self.practice = LocalPractice(label: label)
            self.practiceDeadline = self.now + 90
            self.practiceHint = cabinText("When ready, record one example at a time.",
                                          "準備ができたら、1回ずつ録音してください。",
                 "准备好后，每次录制一个样本。", "準備好後，每次錄製一個樣本。")
        }
    }

    func nextExample() {
        guard canPractice, practice?.finished == false, DeviceAudio.microphoneGranted,
              !practicing, !testing else { return }
        practiceSample = VoiceSample()
        do {
            try capture(WakeCapture.example.purpose)
            practicing = true
            sampleStarts = now + 0.55
            practiceHint = cabinText("A moment of quiet…", "少し静かにしてください…",
                 "请安静片刻…", "請安靜片刻…")
        } catch {
            device.stop()
            practiceHint = cabinText("Check your microphone and try again.", "マイクを確認して再試行してください。",
                 "请检查麦克风后重试。", "請檢查麥克風後重試。")
        }
    }
    func processPractice(_ block: [Int16]) {
        guard canPractice else { cancelPractice(); return }
        if now < sampleStarts {
            practiceSample.measureNoise(block)
            return
        }
        if sampleStarts > 0 {
            practiceHint = cabinText("Speak now", "話してください",
                 "现在请说话", "現在請說話")
            sampleStarts = 0
        }
        let outcome = practiceSample.append(block)
        if case .waiting = outcome { return }
        device.stop()
        practicing = false
        practiceSample = VoiceSample()
        switch outcome {
        case .waiting: break
        case .rejected(let reason):
            switch reason {
            case .short: practiceHint = cabinText("Too short. Say the full phrase naturally.", "短すぎます。最後まで自然に話してください。",
                 "太短了。请自然地说完整个短语。", "太短了。請自然地說完整個詞語。")
            case .long: practiceHint = cabinText("Too long. Pause after the phrase.", "長すぎます。言葉のあとに間を空けてください。",
                 "太长了。说完短语后请停顿。", "太長了。說完詞語後請停頓。")
            case .clipped: practiceHint = cabinText("Too loud. Move back a little.", "音が大きすぎます。少し離れてください。",
                 "声音太大。请离远一点。", "聲音太大。請離遠一點。")
            }
        case .accepted(let samples):
            practice?.submitRecording(samples, sensitivity: sensitivity)
            practiceDeadline = now + 90
            if let correct = practice?.lastCorrect {
                practiceHint = correct ? cabinText("Correct result", "正しく判定しました",
                 "结果正确", "結果正確")
                                       : cabinText("Unexpected match or miss", "誤反応または聞き逃し",
                 "误触发或未识别", "誤觸發或未辨識")
            } else {
                practiceHint = cabinText("Example accepted", "録音できました",
                 "已接受样本", "已接受樣本")
            }
        }
    }

    func usePractice() {
        guard canPractice, let profile = practice?.usable, profile.valid else { return }
        var update = choices
        update.method = .practice
        update.profile = profile
        if save(update, recover: true) {
            warning = nil
            recognitionFailures = 0
            cancelPractice()
        }
    }
    var privateTestRestriction: PrivateTestRestriction? {
        privateTestRestriction(microphoneDenied: DeviceAudio.microphoneDenied)
    }

    func privateTestRestriction(microphoneDenied: Bool) -> PrivateTestRestriction? {
        guard !testing else { return nil } // Stop must remain available.
        guard hasCurrentOwner, let bus else { return .unavailable }
        if conditions.muted { return .microphoneLocked }
        if call != nil || conditions.phoneBusy || bus.phoneBusy || conditions.preserveCall { return .call }
        if interrupted || systemMuted { return .inputUnavailable }
        if !bus.chatAllowed { return .phone }
        if permissionWaiting { return .waiting }
        if microphoneDenied { return .permission }
        guard canPractice, practice == nil, !practicing, !recordingNote, !bus.phoneCardVisible,
              choices.profile?.valid == true else { return .unavailable }
        return nil
    }

    func tryOffline() {
        guard !testing, practice == nil else { return }
        practiceHint = ""
        guard privateTestRestriction == nil, let profile = choices.profile else { return }
        requestAccess(microphone: true, transcription: false) { [weak self] in
            guard let self, !self.testing, self.privateTestRestriction == nil, self.choices.profile == profile else { return }
            do {
                self.scanner = OfflineListener(profile: profile, sensitivity: self.sensitivity)
                try self.capture(WakeCapture.privateTest.purpose)
                self.testing = true
                self.testDeadline = self.now + 15
                self.practiceHint = cabinText("Testing locally. Say your phrase.", "端末内でテスト中です。呼びかけてください。",
                 "正在设备上测试。请说出唤醒短语。", "正在裝置上測試。請說出喚醒詞。")
            } catch {
                self.scanner = nil
                self.device.stop()
                self.practiceHint = cabinText("Microphone unavailable", "マイクを利用できません",
                 "麦克风不可用", "麥克風無法使用")
            }
        }
    }
    func endTest(matched: Bool) {
        if testing {
            device.stop()
            scanner = nil
            testing = false
            practiceHint = matched ? cabinText("The last private test matched.", "前回の端末内テストでは一致しました",
                                               "上次设备端测试匹配成功", "上次裝置端測試比對成功")
                                   : cabinText("The last private test did not match.", "前回の端末内テストでは一致しませんでした",
                                               "上次设备端测试未匹配", "上次裝置端測試未符合")
        }
    }

    func cancelPractice() {
        guard practice != nil || testing else { return }
        if practicing || testing { device.stop() }
        practice = nil
        practicing = false
        testing = false
        scanner = nil
        practiceSample = VoiceSample()
        practiceHint = ""
    }
}
#endif
