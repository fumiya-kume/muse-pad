#if os(iOS)
import AVFoundation
import Foundation

@MainActor final class SoundOperation {
    enum Decision: String {
        case accepted, declined, unclear, missed = "no_answer"
        var note: String {
            switch self {
            case .accepted: return "Continue in the current chat."
            case .declined: return "Declined. Do not repeat this invitation."
            case .unclear: return "Three replies were unclear. Do not repeat this invitation."
            case .missed: return "No answer. Leave a message instead of calling again."
            }
        }
    }
    enum Phase { case checking, preparing, playing, answering, connecting }
    let command: String
    let started: Double
    let chat: String
    let pairing: UUID
    var announcement: Bool { command == "sound.speak" }
    var invitation: Bool { command == "muserooms.call" }
    var phase = Phase.preparing
    var playsUntil = 0.0
    var window = InvitationWindow()
    var handoff: InvitationHandoff?
    var currentDestination: () -> Bool = { true }
    var localPermission: RoomBus.AnnouncementCheck = { true }

    func preparationExpired(at time: Double) -> Bool {
        (phase == .checking || phase == .preparing) && time - started >= 45
    }

    func expired(at time: Double) -> Bool {
        // Bound actual incoming operations. No answer window exists during
        // preparation, playback, or the handoff to a greeting.
        time - started >= 119 || (phase == .answering && window.expired(at: time))
    }

    var task: Task<Void, Never>?
    var result: Result<RoomCommand.Object, RoomFailure>?

    init(_ name: String, started: Double, chat: String, pairing: UUID) {
        command = name
        self.started = started
        self.chat = chat
        self.pairing = pairing
    }

    func resolve(_ outcome: Result<RoomCommand.Object, RoomFailure>) {
        if result == nil { result = outcome }
    }
}

extension MuseMedia {
    func registerSounds() {
        guard let bus else { return }
        for command in ["sound.play", "sound.speak", "muserooms.call"] {
            let invitation = command == "muserooms.call"
            var fields: [String: RoomCommand.Field] = ["path": .init(.string, "Workspace MP3, 512 KiB maximum.")]
            if invitation { fields["topic"] = .init(.string, "Short subject of the invitation.") }
            let help = invitation ? "Invite the owner after writing to the selected chat. Await one decision."
                : (command == "sound.play" ? "Play a short effect." : "Speak an announcement while idle.")
            bus.register(mediaCommand(command, help, required: fields, timeoutMS: invitation ? 120_000 : 55_000) {
                [weak self] params in
                guard let self else { throw RoomFailure("Audio unavailable.") }
                return try await self.receiveSound(command, params)
            })
        }
    }

    private var availableForSound: Bool {
        call == nil && speechID == nil && practice == nil && !practicing && !testing &&
            bus?.link.sending == false && !recordingNote && bridge == nil && !permissionWaiting &&
            pendingAction == nil && training == nil && bus?.trainingVisible == false
    }

    func receiveSound(_ command: String, _ params: RoomCommand.Object) async throws -> RoomCommand.Object {
        // A private recording session may also make canCall false.
        // Report busy first and never queue a download for later.
        guard practice == nil, !practicing, !testing, training == nil, bus?.trainingVisible == false else {
            throw RoomFailure("Audio busy. Private practice or recording is in progress.")
        }
        guard let raw = params["path"] as? String else { throw RoomFailure("Missing audio path.") }
        let path = try AudioInput.path(raw)
        guard volume > 0 && !conditions.muted else { throw RoomFailure("Audio muted.") }
        guard canCall, let download = bus?.download, let selection = bus?.link.selection else { throw RoomFailure("Device unavailable.") }
        if command == "sound.speak" && call != nil { throw RoomFailure("Busy. Write in the active chat.") }
        guard sound == nil, availableForSound else { throw RoomFailure("Audio busy.") }
        let op = SoundOperation(command, started: now, chat: selection, pairing: generation)
        var invitationTopic: String?
        if op.invitation {
            guard choices.enabled, !cleanupPending, DeviceAudio.microphoneGranted, !damaged,
                  choices.method != .paused, now >= blockedUntil else { throw RoomFailure("Invitations unavailable.") }
            guard let raw = params["topic"] as? String else { throw RoomFailure("Missing invitation subject.") }
            let topic = raw.components(separatedBy: .controlCharacters).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !topic.isEmpty else { throw RoomFailure("Missing invitation subject.") }
            invitationTopic = String(topic.prefix(40))
        }
        let topic = invitationTopic
        let prepare = op.announcement || op.invitation ? bus?.prepareAnnouncement : nil
        if let bus, op.announcement || op.invitation {
            let revision = bus.link.chatGeneration
            let gate = bus.chatPermissionRevision
            let route = bus.shortcutDestinationRevision
            let invitations = revisions.invitation
            op.currentDestination = { [weak self, weak op] in
                guard let self, let bus = self.bus, let op, self.canCall, bus.link.selection == op.chat,
                      bus.link.chatGeneration == revision, bus.shortcutDestinationRevision == route,
                      bus.chatPermissionRevision == gate else { return false }
                return !op.invitation || (self.choices.enabled && self.revisions.invitation == invitations &&
                                          !self.damaged && DeviceAudio.microphoneGranted)
            }
        }
        // Reserve the request before ranging. Mute, a phone call, a new
        // conversation or a timeout can now retire it even while suspended.
        // Do not stop standby or publish an offer until local approval.
        if prepare != nil {
            op.phase = .checking
            sound = op
        } else {
            stageSound(op, invitationTopic: topic)
        }
        let worker = Task { @MainActor [weak self, weak op] in
            if let prepare {
                guard !Task.isCancelled, op?.phase == .checking, self?.sound === op else { return }
                let permission = await prepare()
                guard let self, let op, self.sound === op, op.phase == .checking, !Task.isCancelled else { return }
                guard permission(), self.availableForSound, op.currentDestination(), op.pairing == self.generation,
                      self.volume > 0, !op.preparationExpired(at: self.now),
                      !op.invitation || (!self.cleanupPending && self.now >= self.blockedUntil) else {
                    self.cancelSound(error: RoomFailure("Announcement unavailable. Do not repeat."))
                    return
                }
                op.localPermission = permission
                op.phase = .preparing
                self.stageSound(op, invitationTopic: topic)
            }
            guard !Task.isCancelled, op?.phase == .preparing, self?.sound === op else { return }
            do {
                let data = try await download(path, 524_288)
                guard let self, let op, self.sound === op, op.phase == .preparing, !Task.isCancelled else { return }
                try await self.beginSound(data, for: op)
            } catch {
                guard let self, let op, self.sound === op, op.phase == .preparing, !Task.isCancelled else { return }
                let safe = (error as? RoomFailure) ?? RoomFailure("Audio download failed.")
                self.cancelSound(error: safe)
            }
        }
        op.task = worker
        await withTaskCancellationHandler {
            while op.result == nil && !Task.isCancelled {
                if sound === op && op.preparationExpired(at: now) {
                    cancelSound(error: RoomFailure("Audio preparation timed out."))
                    break
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        } onCancel: {
            worker.cancel()
        }
        if Task.isCancelled && sound === op { cancelSound() }
        guard let result = op.result else { throw RoomFailure("Playback cancelled.") }
        return try result.get()
    }

    /// Called only after admission. The user can answer immediately while
    /// the request for the invitation clip is still in progress.
    func stageSound(_ op: SoundOperation, invitationTopic: String?) {
        guard let bus else { return }
        stopStandby()
        bus.linkAudio.stopSpeech()
        device.stop()
        sound = op
        if op.invitation, let invitationTopic {
            // A decline needs the same offer and its original authority,
            // never another request for microphone access.
            let admitted = op.currentDestination
            let offeredOwner = owner
            let registration = bus.link.verifiedMediaOwner
            let chat = op.chat
            let thread = bus.link.selectionID
            let revision = bus.link.chatGeneration
            let route = bus.shortcutDestinationRevision
            let permission = bus.chatPermissionRevision
            let invitations = revisions.invitation
            op.currentDestination = { [weak self] in
                guard let self, let bus = self.bus, admitted(), self.owner == offeredOwner,
                      bus.link.verifiedMediaOwner == registration, !bus.link.suspended,
                      !bus.phoneBusy, !bus.phoneCardVisible else { return false }
                return bus.link.selection == chat && bus.link.selectionID == thread &&
                    bus.link.chatGeneration == revision && bus.chatPermissionRevision == permission &&
                    bus.shortcutDestinationRevision == route && self.revisions.invitation == invitations &&
                    (self.call?.waitingAnswer != true || self.choices.handsFree)
            }
            // Install the operation before publishing the card. Its answer
            // is bound to this object even when two subjects are identical.
            bus.media.invitationPresentation = .normal
            bus.media.invitation = invitationTopic
            bus.media.invitationDetail = cabinText("Preparing invitation", "お誘いを準備中",
                 "正在准备邀请", "正在準備邀請")
            bus.panel = .chat
            bus.activity()
        }
    }

    func beginSound(_ data: Data, for op: SoundOperation) async throws {
        guard !Task.isCancelled, op.pairing == generation, sound === op, op.phase == .preparing,
              !op.preparationExpired(at: now), canCall, op.localPermission(), op.currentDestination(),
              !op.invitation || (choices.enabled && bus?.link.selection == op.chat) else {
            throw RoomFailure("Audio session changed.")
        }
        guard volume > 0 else { throw RoomFailure("Audio muted.") }
        guard data.count <= 524_288 else { throw RoomFailure("Audio file too large.") }
        guard let player = Self.mp3(data) else { throw RoomFailure("Provide a playable MP3 of at least 11 kHz.") }
        let length = min(30, player.duration)
        let spoken = op.announcement || op.invitation
        var output = player
        if spoken, let wave = await RecordedSpeech.wave(data, maximumSeconds: 30, allowPrefix: true),
           let adjusted = try? AVAudioPlayer(data: wave) {
            output = adjusted
        }
        guard !Task.isCancelled, op.pairing == generation, sound === op, op.phase == .preparing,
              !op.preparationExpired(at: now), canCall, volume > 0, op.localPermission(), op.currentDestination(),
              !op.invitation || choices.enabled else {
            throw RoomFailure("Audio session changed.")
        }
        try device.playClip(output, purpose: op.invitation ? .invitation : op.announcement ? .announcement : .effect)
        op.phase = .playing
        op.playsUntil = now + length
        if op.invitation {
            bus?.media.invitationDetail = cabinText("Playing invitation · microphone off", "お誘いを再生中・マイクはオフ",
                 "正在播放邀请 · 麦克风已关闭", "正在播放邀請 · 麥克風已關閉")
        } else {
            if op.announcement { announce(true) }
            op.resolve(.success(["queued": true, "bytes": data.count,
                                 "duration_ms": max(1, Int((length * 1000).rounded())),
                                 "truncated": player.duration > 30]))
        }
    }

    /// MP3 is a single elementary audio stream. Exclude video and playlist
    /// containers as well as files supplied with a misleading filename.
    static func mp3(_ bytes: Data) -> AVAudioPlayer? {
        guard bytes.count >= 4 else { return nil }
        let data = [UInt8](bytes)
        var index = 0
        if data.starts(with: [73, 68, 51]) {
            guard data.count > 10, data[6...9].allSatisfy({ $0 < 128 }) else { return nil }
            let tagSize = data[6...9].reduce(0) { $0 * 128 + Int($1) }
            index = 10 + tagSize + (data[5] & 0x10 != 0 ? 10 : 0)
        }
        guard index <= data.count - 4, data[index] == 0xff,
              data[index + 1] & 0xe6 == 0xe2, data[index + 1] & 0x18 != 0x08,
              data[index + 2] & 0x0c != 0x0c, data[index + 2] & 0xf0 != 0xf0,
              let clip = try? AVAudioPlayer(data: bytes, fileTypeHint: AVFileType.mp3.rawValue),
              clip.duration.isFinite, clip.duration > 0, clip.format.sampleRate >= 11_000,
              (1...2).contains(clip.numberOfChannels) else { return nil }
        return clip
    }

    func advance(_ op: SoundOperation, now instant: Double) {
        guard let bus else { return }
        guard sound === op else { return }
        guard op.pairing == generation, canCall, volume > 0,
              !op.invitation || (choices.enabled && op.currentDestination() && bus.link.selection == op.chat) else { cancelSound(); return }
        if op.invitation && op.expired(at: instant) { settleInvitation(.missed); return }
        switch op.phase {
        case .checking, .preparing:
            guard op.currentDestination(), op.localPermission() else { cancelSound(); return }
            if op.preparationExpired(at: instant) { cancelSound(error: RoomFailure("Audio preparation timed out.")) }
        case .playing:
            guard !device.effectPlaying || instant >= op.playsUntil else { return }
            device.stop()
            if !op.invitation {
                finishSound(op)
                return
            }
            op.phase = .answering
            if choices.handsFree && DeviceAudio.microphoneGranted {
                bus.media.invitationDetail = cabinText("Connecting for your answer", "お返事を聞くために接続中",
                 "正在连接以听取回复", "正在連線以聆聽回覆")
                startCall(.answer, cue: false)
            } else {
                bus.media.invitationDetail = cabinText("Use the buttons · microphone off", "ボタンでお返事ください・マイクはオフ",
                 "请使用按钮回复 · 麦克风已关闭", "請使用按鈕回覆 · 麥克風已關閉")
                op.window.ready(at: instant)
            }
        case .answering:
            if call?.waitingAnswer == true && !choices.handsFree { settleInvitation(.missed) }
        case .connecting:
            completeHandoff(op, at: instant)
        }
    }

    private var displayedInvitation: SoundOperation? {
        guard let op = sound, op.invitation, op.phase != .checking, op.phase != .connecting, op.result == nil,
              op.pairing == generation, bus?.media.invitation != nil else { return nil }
        return op
    }

    func invitationAnswer() -> RoomBus.InvitationAnswerAction? {
        guard let offered = displayedInvitation else { return nil }
        return { [weak self, weak offered] accept in
            guard let self, let offered, self.displayedInvitation === offered else { return }
            self.answerByTouch(accept)
        }
    }

    func answerByTouch(_ accept: Bool) {
        guard let bus else { return }
        guard let op = sound, op.invitation, op.phase != .checking, op.phase != .connecting, op.result == nil else { return }
        if bus.phoneBusy || bus.phoneCardVisible || conditions.phoneBusy { interruptForPhone(); return }
        guard op.pairing == generation, op.currentDestination(), bus.link.selection == op.chat,
              !op.expired(at: now) else { settleInvitation(.missed); return }
        if !accept { settleInvitation(.declined); return }
        guard canCall, DeviceAudio.microphoneGranted, choices.enabled else {
            settleInvitation(.missed)
            return
        }
        op.phase = .connecting
        op.handoff = InvitationHandoff(at: now)
        op.task?.cancel()
        op.task = nil
        bus.media.invitationPresentation = .connecting
        bus.media.invitationDetail = cabinText("Connecting · microphone off", "接続中・マイクはオフ",
                 "正在连接 · 麦克风已关闭", "正在連線 · 麥克風已關閉")
        if let run = call, run.waitingAnswer {
            // Consume the button before close() can deliver callbacks.
            run.waitingAnswer = false
            finishCall(cue: false, preserve: true)
        } else {
            device.stop()
        }
        completeHandoff(op, at: now)
    }

    func completeHandoff(_ op: SoundOperation, at time: Double) {
        guard let bus else { return }
        guard sound === op, op.phase == .connecting, op.result == nil else { return }
        let closing = waitingForClose || bus.link.activeChat != nil
        switch op.handoff?.next(at: time, closing: closing) {
        case .open: break
        case .expired: settleInvitation(.missed); return
        case .wait, .inactive, nil: return
        }
        guard op.pairing == generation, op.currentDestination(), canCall, choices.enabled,
              !op.expired(at: time), !bus.link.sending, !bus.link.chatCreating,
              bus.link.selection == op.chat, call == nil, DeviceAudio.microphoneGranted else {
            settleInvitation(.missed)
            return
        }
        settleInvitation(.accepted)
        startCall(.greeting, cue: false)
    }

    func settleInvitation(_ decision: SoundOperation.Decision, keepSession: Bool = false) {
        guard let op = sound, op.invitation, op.result == nil else { return }
        op.resolve(.success(["answer": decision.rawValue, "note": decision.note]))
        finishSound(op, keepSession: keepSession)
    }

    /// A system call conveys no decision from the invited owner.
    func interruptForPhone(observed: Bool = true) {
        if let op = sound, op.invitation, op.result == nil {
            let reason = observed ? "Interrupted by a phone call." : "Interrupted by phone or system audio."
            op.resolve(.success(["answer": SoundOperation.Decision.missed.rawValue,
                                 "note": reason + " Do not retry this invitation."]))
            finishSound(op)
        }
    }

    func cancelSound(error: RoomFailure = RoomFailure("Playback cancelled.")) {
        guard let op = sound else { return }
        op.resolve(.failure(error))
        finishSound(op)
    }

    private func finishSound(_ op: SoundOperation, keepSession: Bool = false) {
        guard sound === op else { return }
        sound = nil
        op.task?.cancel()
        op.task = nil
        guard op.phase != .checking else { return }
        if op.invitation {
            bus?.media.invitation = nil
            bus?.media.invitationDetail = nil
            bus?.media.invitationPresentation = .normal
            if !keepSession && call?.waitingAnswer == true { finishCall(cue: false) }
        }
        if op.announcement { announce(false) }
        if !keepSession && call == nil { device.stop() }
        blockedUntil = now + 1
    }

    func announce(_ active: Bool) {
        guard let bus else { return }
        var state = bus.media
        state.announcement = active
        state.phase = active ? .speak : .idle
        bus.media = state
    }
}
#endif
