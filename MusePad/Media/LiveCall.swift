#if os(iOS)
import Foundation
import UIKit

@MainActor final class LiveAudioCall {
    enum Origin { case tap, wake, answer, greeting }
    let origin: Origin
    let video: Bool
    let start: Double
    let chat: String
    let thread: UUID?
    let chatGeneration: UInt64
    let previous: [RoomLine]
    var session: (any LinkVoiceSession)?
    var gate = PlaybackGate()
    var replyGapUntil = 0.0
    func speaking(at time: Double) -> Bool {
        gate.audibleSamples > 0 || time < replyGapUntil
    }
    func acceptsInput(at time: Double) -> Bool {
        !speaking(at: time) && gate.permits(time)
    }
    func permitsDecision(at time: Double) -> Bool {
        time >= cueEnds && acceptsInput(at: time) && gate.queuedSamples == 0
    }
    var pacer = FramePacer()
    var log = ConversationLog()
    var clock: CallClock
    var ready = false
    var privacyHeld = false
    let phoneVoice = PhoneVoiceInput { PhoneOnDevice($0) }
    let widgetVoice = PhoneVoiceInput { PhoneOnDevice(widget: true, $0) }
    var waitingAnswer: Bool
    var pending = false
    var thinking = false
    var voiced = false
    var preRoll = false
    var cueEnds = 0.0
    var firstLevel = 0.0
    var lastLevel = 0.0
    var drainUntil: Double?
    var transcriptIDs = [String]()
    var speechStarts = 0
    // A turn may be accepted without a start event or before its final
    // transcript. A later utterance must not inherit first-turn actions.
    var firstAcceptedAtStart: Int?
    private var openingRetired = false
    var openingUtterance: Bool {
        !openingRetired && transcriptIDs.isEmpty && speechStarts <= 1 &&
            (firstAcceptedAtStart == nil || firstAcceptedAtStart == speechStarts)
    }

    func retireOpeningInput() {
        openingRetired = true
        allowShortcuts = false
        intentUntil = nil
        actionScope = nil
        remoteSuccess = ExecutedShortcuts()
    }

    var spokenPromptAtStart: UUID?
    var widgetReply: WidgetSpeechReply?
    /// Local recognition evidence. A server item ID does not establish
    /// when its microphone input began on this iPad.
    var incomingSpeechID: String?
    var promptItemID: String?
    var deferredUntil: Double?
    var intentUntil: Double?
    var shortcutDestination: UInt64?
    var actionScope: ShortcutRequestScope?
    var remoteSuccess = ExecutedShortcuts()
    var allowShortcuts = false
    var bufferedAnswer: [LinkVoiceEvent] = []
    var awaitingNewAnswer = false
    var bufferedBytes = 0
    var bufferedText = 0
    var userSpeakingUntil = 0.0

    init(origin: Origin, video: Bool, now: Double, chat: String, previous: [RoomLine], wait: AnswerWait,
         thread: UUID? = nil, chatGeneration: UInt64 = 0) {
        self.origin = origin
        self.video = video
        start = now
        self.chat = chat
        self.thread = thread
        self.chatGeneration = chatGeneration
        self.previous = previous
        clock = CallClock(now: now, preset: wait)
        waitingAnswer = origin == .answer
        gate.video = video
    }
}

extension MuseMedia {
    private func reconnectForTap() {
        guard let bus else { return }
        guard physicalAccess, bus.link.waitingForService, bus.link.status != .offline else { return }
        bus.reconnect()
    }

    func tap() {
        guard let bus else { return }
        if call != nil { interruptReply(); return }
        if sound?.phase == .checking { cancelSound() }
        guard sound?.invitation != true, !recordingNote, practice == nil, !testing else { return }
        guard canCall else {
            reconnectForTap()
            bus.notify(cabinText("Check the microphone and connection, then tap again.",
                                 "マイクと接続を確認し、もう一度タップしてください。",
                 "请检查麦克风和连接，然后再次轻点。", "請檢查麥克風和連線，然後再點一下。"))
            return
        }
        let destination = bus.link.selection
        let thread = bus.link.selectionID
        let revision = bus.link.chatGeneration
        requestAccess(microphone: true, transcription: false) { [weak self] in
            guard let self, let bus = self.bus, self.call == nil, bus.link.selection == destination,
                  bus.link.selectionID == thread, bus.link.chatGeneration == revision else { return }
            guard self.canCall else {
                self.reconnectForTap()
                bus.notify(cabinText("Voice is not ready yet. Tap again when connected.",
                                          "接続を確認しています。接続後にもう一度タップしてください。",
                 "语音尚未就绪。连接后请再次轻点。", "語音尚未就緒。連線後請再點一下。"))
                return
            }
            self.startCall(.tap, cue: true)
        }
    }

    func startCall(_ origin: LiveAudioCall.Origin, cue: Bool, initial: [[Int16]] = []) {
        guard let bus else { return }
        guard canCall, DeviceAudio.microphoneGranted, call == nil, !recordingNote,
              !testing, practice == nil, !bus.link.sending else {
            if origin == .tap && bus.link.sending {
                bus.notify(cabinText("Wait for the current message to finish.", "今のメッセージが完了してからお試しください。",
                 "请等待当前消息发送完毕。", "請等待目前的訊息傳送完畢。"))
            }
            if origin == .answer { settleInvitation(.missed) }
            if call == nil && !recordingNote && !practicing && !testing { device.stop() }
            return
        }
        let video = prefersVideo && (origin == .tap || origin == .wake)
        if video && installedVideo?.available != true {
            device.stop()
            reportVideoFailure()
            return
        }
        if origin == .wake { stopStandby(keepDevice: true) } else { stopStandby() }
        if sound != nil && origin != .answer { cancelSound() }
        bus.linkAudio.stopSpeech()
        stopReply()
        device.stopEffect()
        closingCueUntil = 0
        let run = LiveAudioCall(origin: origin, video: video, now: now, chat: bus.link.selection,
                                previous: bus.priorLines(in: bus.link.selection), wait: wait,
                                thread: bus.link.selectionID, chatGeneration: bus.link.chatGeneration)
        run.allowShortcuts = origin == .wake && choices.shortcuts.enabled && !video
        run.preRoll = origin == .wake && !initial.isEmpty
        for frame in initial.prefix(50) { run.pacer.add(frame, buffered: true) }
        call = run
        attachPhoneVoice(to: run)
        bus.activity()
        let deferred = run.allowShortcuts && bus.panel != .chat
        var state = bus.media
        state.phase = origin == .answer ? .incoming : .connect
        state.capturing = false
        state.deferringCard = deferred
        state.video = video
        state.announcement = false
        state.countdown = nil
        bus.media = state
        if !deferred && origin != .answer { bus.panel = .chat }
        bus.lineDestination = run.chat
        bus.lines = origin == .answer ? run.previous : []
        if cue {
            let duration = device.cue()
            run.cueEnds = PlaybackGate.cueRelease(now: now, duration: duration, outputLatency: device.outputLatency)
            device.discardCaptured(before: run.cueEnds)
        }
        do {
            let events: LinkAudioPort.Events = { [weak self, weak run] event in
                guard let self, let run, self.call === run else { return }
                self.event(event, for: run)
            }
            let opened: any LinkVoiceSession
            bus.linkAudio.manualCall = origin == .tap
            defer { bus.linkAudio.manualCall = false }
            if video, let adapter = installedVideo {
                bus.videoSurface = { adapter.surface() }
                opened = try adapter.open(events: events)
            } else if let open = bus.linkAudio.openVoice {
                opened = try open(origin == .greeting, events)
            } else {
                throw RoomFailure("Voice unavailable.")
            }
            if call === run { run.session = opened } else { opened.close() }
        } catch {
            if video { reportVideoFailure() }
            else { bus.notify(cabinText("Could not open voice. Check your chat and connection.",
                                        "通話を開始できません。チャットと接続を確認してください。",
                 "无法开始语音对话。请检查聊天和连接。", "無法開始語音對話。請檢查聊天和連線。")) }
            finishCall(cue: false)
        }
    }

    func reportVideoFailure() {
        guard let bus else { return }
        bus.browserVideoFailure?()
        bus.notify(cabinText("Video unavailable. Choose Voice in Conversation settings.",
                             "ビデオを利用できません。会話の設定で音声を選択してください。",
                 "视频不可用。请在“对话”设置中选择“语音”。", "視訊無法使用。請在「對話」設定中選擇「語音」。"))
    }

    func event(_ event: LinkVoiceEvent, for run: LiveAudioCall) {
        guard let bus else { return }
        guard call === run, run.drainUntil == nil else { return }
        if run.waitingAnswer {
            guard let op = sound, op.invitation, op.phase != .connecting, op.result == nil else { return }
            guard op.currentDestination(), op.phase != .answering || !op.expired(at: now) else {
                settleInvitation(.missed)
                return
            }
            if run.awaitingNewAnswer {
                switch event {
                case .speechStarted: run.awaitingNewAnswer = false
                case .transcript(let id, let text):
                    guard !run.transcriptIDs.contains(id),
                          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    run.awaitingNewAnswer = false
                case .audio, .response, .supplemental, .pending, .thinking: return
                default: break
                }
            }
            switch event {
            case .audio(let bytes): run.bufferedBytes += bytes.count
            case .response(_, let text, _), .supplemental(_, let text): run.bufferedText += text.utf8.count
            default: break
            }
            if run.bufferedBytes > 240_000 || run.bufferedText > 65_536 || run.bufferedAnswer.count >= 512 {
                finishCall(cue: false)
                return
            }
            switch event {
            case .audio, .response, .supplemental:
                run.bufferedAnswer.append(event)
                return
            default: break
            }
        }
        switch event {
        case .ready:
            guard canCall, !run.ready, DeviceAudio.microphoneGranted else { finishCall(cue: false); return }
            do { try capture(.conversation) }
            catch {
                bus.notify(cabinText("Microphone unavailable. You can still type.",
                                     "マイクを利用できません。文字で会話できます。",
                 "麦克风不可用。你仍可打字。", "麥克風無法使用。你仍可打字。"))
                finishCall(cue: false)
                return
            }
            // A newly installed tap has a fresh capture timeline. Reapply
            // the cue boundary even when admission took longer than the cue.
            device.discardCaptured(before: run.cueEnds)
            run.gate.inputLatency = device.inputLatency
            run.gate.outputLatency = device.outputLatency
            run.ready = true
            if run.waitingAnswer {
                sound?.window.ready(at: now)
                bus.media.invitationDetail = cabinText("Listening for your answer", "お返事を聞いています",
                 "正在聆听回复", "正在聆聽回覆")
            }
        case .audio(let data):
            guard run.ready else { finishCall(cue: false); return }
            play(data, in: run)
        case .hold(let held):
            if held { run.phoneVoice.playback(); run.widgetVoice.playback() }
            run.gate.held = held
            if held { run.pacer.discard() }
            else { device.discardCaptured(before: now) }
        case .speechStarted:
            guard !run.speaking(at: now) else { run.pacer.discard(); return }
            if run.waitingAnswer { sound?.window.speech(at: now) }
            run.speechStarts += 1
            if !run.privacyHeld { beginWidgetUtterance(run) }
            if !run.openingUtterance {
                run.retireOpeningInput()
                expand(run)
            }
            run.clock.activity()
            run.log.started()
            if run.gate.queuedSamples > 0 { flush(run) }
        case .inputRetired:
            run.retireOpeningInput()
            if run.deferredUntil != nil { scheduleCard(run, speech: true) }
        case .transcript(let id, let text):
            ownerCaption(text, id: id, in: run)
        case .response(let id, let text, let final):
            let previous = run.log.lines
            run.log.response(id: id, text: text, final: final) { run.clock.caption($0) }
            if previous != run.log.lines {
                updateLines(run)
                scheduleCard(run)
            }
        case .supplemental(let id, let text):
            let previous = run.log.lines
            run.log.supplemental(id: id, text: text, now: now) { run.clock.caption($0) }
            if previous != run.log.lines {
                updateLines(run)
                scheduleCard(run)
            }
        case .pending(let pending):
            run.pending = pending
            if run.waitingAnswer { sound?.window.work(pending || run.thinking, at: now) }
        case .thinking(let thinking):
            run.thinking = thinking
            if run.waitingAnswer { sound?.window.work(thinking || run.pending, at: now) }
            if thinking {
                // Link emits thinking(true) for an accepted turn. Pending
                // work alone may instead be an unconfirmed reply or greeting.
                if run.firstAcceptedAtStart == nil {
                    run.firstAcceptedAtStart = run.speechStarts
                } else {
                    // Only a new, accepted turn emits this event a second
                    // time. VAD may not have reported its leading edge.
                    run.retireOpeningInput()
                    expand(run)
                }
                scheduleCard(run)
            }
        case .remoteStop: drain(run)
        case .ended(let error):
            if error == nil && run.ready { drain(run) }
            else {
                if run.video { reportVideoFailure() }
                else if !run.waitingAnswer {
                    bus.notify(cabinText("Voice disconnected. Tap to try again.", "通話が切れました。タップして再試行できます。",
                 "语音连接已断开。轻点即可重试。", "語音連線已中斷。點一下即可重試。"))
                }
                finishCall(cue: false)
            }
        }
    }

    func attachPhoneVoice(to run: LiveAudioCall) {
        guard let bus else { return }
        run.phoneVoice.discardBefore = { [weak self] in self?.device.discardCaptured(before: $0) }
        attachWidgetVoice(to: run)
        run.phoneVoice.onVisibility = { [weak self, weak run] visible in
            guard let self, let run, self.call === run else { return }
            if visible {
                self.synchronizePrivacy(run, held: true)
                run.spokenPromptAtStart = nil
                run.allowShortcuts = false
                run.intentUntil = nil
            }
            // Neither the previous turn nor the tail of a private answer
            // belongs to the new microphone destination.
            self.device.discardCaptured(before: self.now + (visible ? 0.10 : 0.35))
        }
        run.phoneVoice.readiness = { [weak self, weak run] in
            guard let self, let bus = self.bus, let run, self.call === run, bus.phoneVoiceInput === run.phoneVoice,
                  !run.video, run.ready, run.session != nil, !run.waitingAnswer, run.drainUntil == nil,
                  self.canCall, self.device.capturing, DeviceAudio.microphoneGranted,
                  bus.phonePromptVisible, !bus.passcodeSet, !bus.trainingVisible,
                  !bus.phoneBusy, !bus.browserVisible, bus.spokenPromptID == nil,
                  bus.media.inCall, !bus.media.announcement, bus.media.invitation == nil,
                  bus.link.activeChat == run.chat, bus.link.activeChatID == run.thread else { return .blocked }
            let instant = self.now
            guard self.conditions.pendingDecision, self.conditions.holdInput, run.privacyHeld,
                  run.permitsDecision(at: instant),
                  !bus.media.playing, bus.media.phase != .speak,
                  !self.device.effectPlaying else { return .waiting }
            return .ready
        }
        bus.phoneVoiceInput = run.phoneVoice
    }

    private func beginWidgetUtterance(_ run: LiveAudioCall) {
        guard let bus else { return }
        run.spokenPromptAtStart = bus.spokenPromptID
        run.promptItemID = run.incomingSpeechID
        run.incomingSpeechID = nil
        run.widgetReply = nil
        guard let token = run.spokenPromptAtStart, run.promptItemID != nil,
              run.ready, !run.video, !run.waitingAnswer, !bus.trainingVisible, !bus.phonePromptVisible,
              bus.prepareWidgetAnswer == nil || canCall else { return }
        run.widgetReply = bus.beginWidgetAnswer(token)
    }

    private func attachWidgetVoice(to run: LiveAudioCall) {
        guard let bus else { return }
        bus.widgetVoiceInput = run.widgetVoice
        run.widgetVoice.discardBefore = { [weak self] in self?.device.discardCaptured(before: $0) }
        run.widgetVoice.readiness = { [weak self, weak run] in
            guard let self, let bus = self.bus, let run, self.call === run, bus.widgetVoiceInput === run.widgetVoice,
                  bus.spokenPromptID != nil, run.ready, !run.video, !run.waitingAnswer,
                  run.session != nil, run.drainUntil == nil, self.canCall, self.device.capturing,
                  DeviceAudio.microphoneGranted, AppleListener.authorized, !UIAccessibility.isVoiceOverRunning,
                  WidgetAuthority(bus, on: .prompt)?.canGrant == true, bus.media.inCall, bus.link.activeChat == run.chat, bus.link.activeChatID == run.thread, !bus.phonePromptVisible,
                  !bus.trainingVisible, !bus.browserVisible, !bus.phoneCardVisible,
                  bus.media.invitation == nil, !self.conditions.modal, !self.conditions.holdInput
            else { return .blocked }
            guard self.conditions.pendingDecision, run.privacyHeld, run.permitsDecision(at: self.now),
                  !bus.media.playing, bus.media.phase != .speak, !self.device.effectPlaying
            else { return .waiting }
            return .ready
        }
        run.widgetVoice.onVisibility = { [weak self, weak run] visible in
            guard let self, let bus = self.bus, let run, self.call === run else { return }
            self.synchronizePrivacy(run, held: self.conditions.holdInput || bus.trainingVisible)
            self.device.discardCaptured(before: self.now + 0.35)
            run.allowShortcuts = false
            run.intentUntil = nil
            run.widgetReply = nil
            run.promptItemID = nil
            run.spokenPromptAtStart = nil
            guard visible, let token = bus.spokenPromptID else { return }
            let appearance = bus.widgetPromptRevision
            let deadline = self.now + 40
            let utterance = UUID().uuidString
            run.widgetVoice.displayed(token, permitted: { [weak self, weak run] in
                guard let self, let run, self.call === run, self.now < deadline else { return false }
                return self.bus?.spokenPromptID == token && self.bus?.widgetPromptRevision == appearance
            }) { [weak self, weak run] event in
                guard let self, let bus = self.bus, let run, self.call === run, bus.spokenPromptID == token else { return }
                bus.widgetVoiceStatus = event
                switch event {
                case .listening:
                    run.incomingSpeechID = utterance
                    self.beginWidgetUtterance(run)
                case .widget(let choice):
                    guard run.promptItemID == utterance, run.spokenPromptAtStart == token,
                          let answer = run.widgetReply else { return }
                    run.widgetReply = nil
                    run.promptItemID = nil
                    _ = answer(choice.rawValue)
                case .touch:
                    run.widgetReply = nil
                    run.promptItemID = nil
                default: break
                }
            }
        }
    }

    func synchronizePrivacy(_ run: LiveAudioCall, held requested: Bool) {
        guard let bus else { return }
        let held = requested || bus.phonePromptVisible || bus.spokenPromptID != nil
        guard call === run, run.privacyHeld != held else { return }
        run.privacyHeld = held
        run.pacer.discard()
        run.session?.discardInput()
        run.firstLevel = 0
        run.preRoll = false
        run.incomingSpeechID = nil
        run.promptItemID = nil
        run.widgetReply = nil
        device.discardCaptured(before: now)
        if held {
            bus.media.capturing = false
            bus.media.level = 0
            bus.media.countdown = nil
        }
    }

    /// A frame can arrive or leave the pacer before the next invitation
    /// timer check. Retire stale input at both boundaries. Once accepted, a
    /// normal call keeps its original thread when the next chat changes.
    private func ownsInput(_ run: LiveAudioCall, at time: Double) -> Bool {
        guard call === run else { return false }
        guard run.waitingAnswer else { return true }
        guard let op = sound, op.invitation, op.pairing == generation, op.result == nil,
              op.phase == .answering, op.currentDestination(), !op.expired(at: time) else {
            run.session?.discardInput()
            finishCall(cue: false)
            return false
        }
        return true
    }

    func microphone(_ frame: [Int16], in run: LiveAudioCall) {
        guard let bus, ownsInput(run, at: now) else { return }
        if bus.spokenPromptID != nil {
            run.pacer.discard()
            if call === run && run.privacyHeld && !bus.phonePromptVisible { run.widgetVoice.route(frame) }
            return
        }
        if bus.phonePromptVisible {
            run.pacer.discard()
            if call === run && run.privacyHeld && conditions.holdInput { run.phoneVoice.route(frame) }
            return
        }
        let instant = now
        guard !conditions.holdInput, !run.privacyHeld, run.drainUntil == nil,
              instant >= run.cueEnds, run.acceptsInput(at: instant) else {
            run.pacer.discard()
            return
        }
        if !run.ready {
            if run.preRoll && run.pacer.count < 50 { run.pacer.add(frame, buffered: true) }
            return
        }
        let level = VoicePCM.rms(frame)
        if !run.pending && !run.thinking { run.clock.meter(level: level, samples: frame.count) }
        if level >= 120 {
            if run.firstLevel == 0 { run.firstLevel = instant }
            if instant - run.firstLevel >= 0.06 {
                run.userSpeakingUntil = instant + 0.20
                if run.waitingAnswer { sound?.window.speech(at: instant) }
            }
        } else { run.firstLevel = 0 }
        if instant - run.lastLevel >= 0.08 {
            run.lastLevel = instant
            bus.media.level = min(1, level / 5_000)
        }
        run.pacer.add(frame)
    }

    func play(_ bytes: Data, in run: LiveAudioCall) {
        play(bytes, in: run, schedule: device.playPCM)
    }

    func play(_ bytes: Data, in run: LiveAudioCall,
              schedule: ([Int16], @escaping @MainActor () -> Void) throws -> Void) {
        guard let bus else { return }
        guard call === run else { return }
        guard bytes.count <= 192_000, bytes.count.isMultiple(of: 2), !bytes.isEmpty else {
            finishCall(cue: false)
            return
        }
        // Never enqueue a muted waveform. A later gain change must not
        // expose old buffered speech outside the half-duplex gate.
        guard volume > 0, device.gain > 0 else { return }
        run.phoneVoice.playback()
        run.widgetVoice.playback()
        let pcm = VoicePCM.samples(bytes)
        // Use exactly the same blocks as the output level adjustment.
        // A short word in a long quiet delta can otherwise be amplified
        // while whole-delta RMS still says it is safe to listen.
        let step = VoicePCM.block
        let portions = stride(from: 0, to: pcm.count, by: step).map { offset in
            let part = pcm.count <= step ? pcm : Array(pcm[offset..<min(offset + step, pcm.count)])
            return (samples: part, audible: VoicePCM.rms(part) >= 300)
        }
        let audibleCount = portions.reduce(0) { $0 + ($1.audible ? $1.samples.count : 0) }
        let audible = audibleCount > 0
        if audible && run.gate.permits(now) { run.session?.discardInput() }
        guard let id = run.gate.enqueue(samples: pcm.count, audibleCount: audibleCount) else {
            finishCall(cue: false)
            return
        }
        run.clock.replyAudio(audible: audible)
        if audible {
            run.voiced = true
            run.intentUntil = nil
            run.pacer.discard()
            run.allowShortcuts = false
            scheduleCard(run, speech: true)
        }
        // Reserve the entire delta before playing any part of it. Account for
        // progress in 20 ms steps from the player’s actual playback callbacks.
        // A stalled device cannot make room merely by the passage of time.
        do {
            for (part, hasVoice) in portions {
                guard call === run, run.gate.epoch == id else { return }
                let count = part.count
                var retired = false
                try schedule(part) { [weak self, weak run] in
                    guard let self, let run, self.call === run, run.gate.epoch == id, !retired else { return }
                    retired = true
                    run.gate.played(samples: count, audible: hasVoice, epoch: id, now: self.now)
                    if hasVoice {
                        // Preserve a short pause between sentences even when
                        // playback has consumed the last network buffer.
                        run.replyGapUntil = self.now + 0.55
                        self.device.heardReply(release: run.gate.releaseTime, gap: run.replyGapUntil)
                    }
                }
            }
        } catch {
            bus.notify(cabinText("Voice output unavailable. Check your audio route.",
                                 "音声を再生できません。接続先を確認してください。",
                 "无法播放语音。请检查音频输出设备。", "無法播放語音。請檢查音訊輸出裝置。"))
            finishCall(cue: false)
        }
    }

    func advance(_ run: LiveAudioCall, now instant: Double) {
        guard let bus else { return }
        guard ownsInput(run, at: instant) else { return }
        if let deadline = run.drainUntil {
            if instant >= deadline || (run.gate.queuedSamples == 0 && instant >= run.gate.releaseTime) {
                finishCall(cue: true)
            }
            return
        }
        guard canCall && DeviceAudio.microphoneGranted else { finishCall(cue: false); return }
        if !run.ready {
            if instant - run.start >= 88 { finishCall(cue: false) }
            return
        }
        synchronizePrivacy(run, held: conditions.holdInput || bus.trainingVisible)
        let safe = !run.privacyHeld && run.acceptsInput(at: instant) && instant >= run.cueEnds
        if safe {
            if let frame = run.pacer.packet(now: instant) { run.session?.send(frame) }
        } else {
            run.pacer.discard()
            if run.video, let silence = run.pacer.packet(now: instant, silence: true) {
                run.session?.send(silence)
            }
        }
        let speaking = run.speaking(at: instant)
        if run.log.drain(now: instant, speaking: speaking, report: { run.clock.caption($0) }) != nil {
            updateLines(run)
            scheduleCard(run)
        }
        if let deadline = run.deferredUntil, instant >= deadline { expand(run) }
        var state = bus.media
        state.capturing = safe
        if !safe { state.level = 0 }
        if !run.waitingAnswer {
            let busy = speaking || run.thinking || run.pending
            if speaking { state.phase = .speak }
            else if run.thinking { state.phase = .think }
            else if !safe || run.pending { state.phase = .wait }
            else { state.phase = .listen }
            // Block only the idle interval during a private decision. The
            // ceiling and its reply-only grace period remain in CallClock.
            let available = safe && !conditions.pendingDecision && instant >= run.userSpeakingUntil
            switch run.clock.check(now: instant, available: available, busy: busy) {
            case .finish: finishCall(cue: true); return
            case .waiting(let tick): state.countdown = tick
            }
        }
        if state != bus.media { bus.media = state }
    }

    func ownerCaption(_ text: String, id: String, in run: LiveAudioCall) {
        guard let bus else { return }
        let phrase = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard call === run, run.drainUntil == nil, !phrase.isEmpty, !run.transcriptIDs.contains(id) else { return }
        let first = run.openingUtterance
        run.transcriptIDs.append(id)
        if run.transcriptIDs.count > 128 { run.transcriptIDs.removeFirst() }
        if run.waitingAnswer {
            guard let op = sound, op.invitation, op.result == nil, op.phase != .connecting,
                  op.currentDestination() else { return }
            if op.phase == .answering && op.expired(at: now) { settleInvitation(.missed); return }
            switch InvitationAnswer.classify(phrase) {
            case .no:
                settleInvitation(.declined)
                return
            case .unclear:
                guard op.window.retry(at: now) else { settleInvitation(.unclear); return }
                // The next answer has its own reply. Drop the previous one
                // both here and at the transport before inviting more input.
                run.awaitingNewAnswer = true
                run.bufferedAnswer.removeAll()
                run.bufferedBytes = 0
                run.bufferedText = 0
                run.pending = false
                run.thinking = false
                run.firstLevel = 0
                run.userSpeakingUntil = 0
                run.pacer.discard()
                run.log = ConversationLog()
                run.session?.interrupt()
                guard call === run, sound === op else { return }
                device.discardCaptured(before: now)
                bus.media.invitationPresentation = .clarify
                bus.media.invitationDetail = cabinText(
                    "I couldn’t tell. Say “yes” or “no”, or use the buttons. Try \(op.window.retries + 1) of 3.",
                    "お返事がわかりませんでした。「はい」「いいえ」と話すか、ボタンを選んでください（\(op.window.retries + 1)/3回目）。",
                 "我没听清。请说“是”或“否”，或使用按钮。第 \(op.window.retries + 1) 次，共 3 次。", "我沒聽清楚。請說「是」或「否」，或使用按鈕。第 \(op.window.retries + 1) 次，共 3 次。")
                return
            case .yes: break
            }
            run.waitingAnswer = false
            settleInvitation(.accepted, keepSession: true)
            guard call === run else { return }
            run.clock.activity()
            run.log.owner(id: id, text: phrase)
            updateLines(run)
            let waiting = run.bufferedAnswer
            run.bufferedAnswer.removeAll()
            for event in waiting { self.event(event, for: run) }
            return
        }
        if bus.trainingVisible || bus.phonePromptVisible || run.privacyHeld {
            run.allowShortcuts = false
            run.intentUntil = nil
            return
        }
        if run.spokenPromptAtStart != nil || bus.spokenPromptID != nil {
            let pending = run.spokenPromptAtStart
            let answer = run.widgetReply
            run.spokenPromptAtStart = nil
            run.widgetReply = nil
            run.intentUntil = nil
            run.allowShortcuts = false
            if let pending, pending == bus.spokenPromptID, run.promptItemID == id,
               bus.prepareWidgetAnswer == nil || canCall {
                _ = answer?(phrase)
            }
            interruptReply()
            return
        }
        if first && run.allowShortcuts {
            if tryShortcut(phrase, live: run) { return }
            // A remote success may arrive on either side of the caption.
            // Apply the same intent check before letting it close the call.
            if run.allowShortcuts && SpokenText.permitsShortcut(phrase) &&
                (1...30).contains(QuickBook.key(phrase).count) {
                let received = now
                run.actionScope = ShortcutRequestScope(self)
                run.intentUntil = received + 10
                if run.remoteSuccess.hasSuccess(now: received) { finishCall(cue: false, preserve: true); return }
                if bus.media.deferringCard { run.deferredUntil = received + 3.5 }
            }
        } else {
            run.intentUntil = nil
            if !first { expand(run) }
        }
        run.allowShortcuts = false
        if SpokenText.goodbye(phrase, first: first) {
            finishCall(cue: true)
            return
        }
        let late = run.log.owner(id: id, text: phrase)
        run.clock.ownerTranscript(beforeFinalAnswer: late)
        updateLines(run)
        scheduleCard(run)
    }

    func updateLines(_ run: LiveAudioCall) {
        guard let bus else { return }
        guard call === run, !run.waitingAnswer else { return }
        bus.lineDestination = run.chat
        bus.lines = run.log.lines.map(convert)
    }
    func convert(_ line: ConversationLog.Line) -> RoomLine {
        RoomLine(id: line.id, speaker: line.role == .owner ? .owner : .muse, text: line.text, partial: line.partial)
    }
    func scheduleCard(_ run: LiveAudioCall, speech: Bool = false) {
        guard let bus else { return }
        guard bus.media.deferringCard else { return }
        if run.deferredUntil == nil || speech {
            run.deferredUntil = min(run.deferredUntil ?? .infinity, now + 0.8)
        }
    }
    func expand(_ run: LiveAudioCall) {
        guard let bus else { return }
        run.deferredUntil = nil
        if bus.media.deferringCard {
            bus.media.deferringCard = false
            bus.panel = .chat
        }
    }
    func flush(_ run: LiveAudioCall) {
        let instant = now
        run.replyGapUntil = 0
        run.gate.flush(now: instant)
        device.interruptReply(at: instant, release: run.gate.releaseTime)
        run.pacer.discard()
        device.flush()
    }
    func interruptReply() {
        guard let run = call, run.ready, !run.waitingAnswer else { return }
        if run.drainUntil != nil {
            // The peer has finished. Retire the local tail before stopping
            // the device, without cancelling a turn or reopening input.
            run.replyGapUntil = 0
            run.gate.flush(now: now)
            finishCall(cue: false)
            return
        }
        // Interrupting the owner's current input suppresses it in Link.
        // Interrupting an initial greeting leaves the first turn available.
        if run.speechStarts > 0 || run.firstAcceptedAtStart != nil || !run.transcriptIDs.isEmpty {
            run.retireOpeningInput()
        }
        run.session?.interrupt()
        flush(run)
        run.pending = false
        run.thinking = false
        run.log.interrupt()
        run.clock.activity()
        run.intentUntil = nil
        updateLines(run)
    }
    func drain(_ run: LiveAudioCall) {
        run.phoneVoice.cancel()
        run.widgetVoice.cancel()
        guard run.ready, !run.waitingAnswer else { finishCall(cue: false); return }
        let instant = now
        run.drainUntil = instant + 5.2 + device.outputLatency
        run.pacer.discard()
        run.session?.discardInput()
        device.stopInput()
        // Audio and the end event can arrive before the next display tick.
        // Keep the room tap available while the final reply is audible.
        guard let bus else { return }
        var state = bus.media
        state.phase = run.speaking(at: instant) ? .speak : .wait
        state.capturing = false
        state.level = 0
        state.countdown = nil
        bus.media = state
    }
    func endTapped() {
        if permissionWaiting { cancelPendingAccess() }
        // Generic stop is also used by microphone lock and system handoff.
        // Only the offer's own Decline button or the owner's answer refuses it.
        if sound?.invitation == true {
            if bus?.phoneBusy == true || bus?.phoneCardVisible == true || conditions.phoneBusy {
                interruptForPhone()
            } else { settleInvitation(.missed) }
            return
        }
        if call != nil { finishCall(cue: true) }
        else if recordingNote { stopNote(send: false) }
        else { stopReply() }
    }

    func finishCall(cue: Bool, preserve: Bool = false) {
        guard let run = call else { return }
        run.phoneVoice.cancel()
        run.widgetVoice.cancel()
        if bus?.widgetVoiceInput === run.widgetVoice { bus?.widgetVoiceInput = nil; bus?.widgetVoiceStatus = nil }
        if bus?.phoneVoiceInput === run.phoneVoice { bus?.phoneVoiceInput = nil }
        call = nil
        blockedUntil = now + 1
        run.pacer.discard()
        run.bufferedAnswer.removeAll()
        device.stop()
        run.session?.close()
        run.session = nil
        guard let bus else { return }
        bus.videoSurface = nil
        var state = bus.media
        state.phase = .idle
        state.capturing = false
        state.level = 0
        state.video = false
        state.deferringCard = false
        state.countdown = nil
        bus.media = state
        let exchange = run.log.lastExchange.map(convert)
        // close() may have synchronously switched the room to its next
        // chat. Never restore these captions under a different destination.
        if bus.link.selection == run.chat && bus.link.selectionID == run.thread &&
            bus.link.chatGeneration == run.chatGeneration {
            bus.lineDestination = run.chat
            bus.lines = preserve || exchange.isEmpty ? run.previous : exchange
        } else if bus.lineDestination != bus.link.selection || bus.lineThread != bus.link.selectionID {
            bus.lineDestination = bus.link.selection
            bus.lines = []
        }
        if run.waitingAnswer { settleInvitation(.missed) }
        if cue && physicalAccess && conditions.foreground && !conditions.modal && volume > 0 {
            let duration = device.cue(ending: true)
            closingCueUntil = now + duration + device.outputLatency + 0.1
        }
    }
}
#endif
