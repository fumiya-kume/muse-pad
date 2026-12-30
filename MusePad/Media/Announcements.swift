#if os(iOS)
import AVFoundation
import Foundation

@MainActor final class SoundOperation {
    enum Decision: String {
        case accepted, declined, missed = "no_answer"
        var note: String {
            switch self {
            case .accepted: return "Continue in the current chat."
            case .declined: return "Declined. Do not repeat this invitation."
            case .missed: return "No answer. Leave a message instead of calling again."
            }
        }
    }
    enum Phase { case preparing, playing, answering }
    let command: String
    let started: Double
    let chat: String
    let pairing: UUID
    var announcement: Bool { command == "sound.speak" }
    var invitation: Bool { command == "muserooms.call" }
    var phase = Phase.preparing
    var playsUntil = 0.0
    var responseDue: Double?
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

    func receiveSound(_ command: String, _ params: RoomCommand.Object) async throws -> RoomCommand.Object {
        // A private recording session may also make canCall false.
        // Report busy first and never queue a download for later.
        guard practice == nil, !practicing, !testing, training == nil, !bus.trainingVisible else {
            throw RoomFailure("Audio busy. Private practice or recording is in progress.")
        }
        guard let raw = params["path"] as? String else { throw RoomFailure("Missing audio path.") }
        let path = try AudioInput.path(raw)
        guard volume > 0 && !conditions.muted else { throw RoomFailure("Audio muted.") }
        guard canCall, let download = bus.download else { throw RoomFailure("Device unavailable.") }
        if command == "sound.speak" && call != nil { throw RoomFailure("Busy. Write in the active chat.") }
        guard sound == nil, call == nil, speechID == nil, practice == nil, !bus.link.sending,
              !recordingNote, !testing, bridge == nil, !permissionWaiting, pendingAction == nil else {
            throw RoomFailure("Audio busy.")
        }
        let op = SoundOperation(command, started: now, chat: bus.link.selection, pairing: generation)
        if op.invitation {
            guard choices.enabled, !cleanupPending, DeviceAudio.microphoneGranted, !damaged,
                  choices.method != .paused, now >= blockedUntil else { throw RoomFailure("Invitations unavailable.") }
            guard let raw = params["topic"] as? String else { throw RoomFailure("Missing invitation subject.") }
            let topic = raw.components(separatedBy: .controlCharacters).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !topic.isEmpty else { throw RoomFailure("Missing invitation subject.") }
            bus.media.invitation = String(topic.prefix(40))
            bus.media.invitationDetail = cabinText("Preparing invitation", "お誘いを準備中")
            bus.panel = .chat
            bus.activity()
        }
        stopStandby()
        device.stop()
        sound = op
        op.task = Task { @MainActor [weak self, weak op] in
            do {
                let data = try await download(path, 524_288)
                guard let self, let op, self.sound === op, !Task.isCancelled else { return }
                try self.beginSound(data, for: op)
            } catch {
                guard let self, let op, self.sound === op else { return }
                let safe = (error as? RoomFailure) ?? RoomFailure("Audio download failed.")
                self.cancelSound(error: safe)
            }
        }
        while op.result == nil {
            if Task.isCancelled {
                if sound === op { cancelSound() }
                throw RoomFailure("Playback cancelled.")
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard let result = op.result else { throw RoomFailure("Playback cancelled.") }
        return try result.get()
    }

    func beginSound(_ data: Data, for op: SoundOperation) throws {
        guard op.pairing == generation, sound === op, canCall,
              !op.invitation || (choices.enabled && bus.link.selection == op.chat) else {
            throw RoomFailure("Audio session changed.")
        }
        guard volume > 0 else { throw RoomFailure("Audio muted.") }
        guard data.count <= 524_288 else { throw RoomFailure("Audio file too large.") }
        guard let player = Self.mp3(data) else { throw RoomFailure("Provide a playable MP3 of at least 11 kHz.") }
        let length = min(30, player.duration)
        try device.playClip(player, duck: op.announcement || op.invitation)
        op.phase = .playing
        op.playsUntil = now + length
        if op.invitation {
            bus.media.invitationDetail = cabinText("Playing invitation · microphone off", "お誘いを再生中・マイクはオフ")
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
        guard sound === op else { return }
        guard op.pairing == generation, canCall, volume > 0,
              !op.invitation || (choices.enabled && bus.link.selection == op.chat) else { cancelSound(); return }
        if op.invitation && instant - op.started >= 119 { settleInvitation(.missed); return }
        switch op.phase {
        case .preparing:
            if instant - op.started >= 45 { cancelSound(error: RoomFailure("Audio download timed out.")) }
        case .playing:
            guard !device.effectPlaying || instant >= op.playsUntil else { return }
            device.stop()
            if !op.invitation {
                finishSound(op)
                return
            }
            op.phase = .answering
            if choices.handsFree && DeviceAudio.microphoneGranted {
                bus.media.invitationDetail = cabinText("Connecting for your answer", "お返事を聞くために接続中")
                startCall(.answer, cue: false)
            } else {
                bus.media.invitationDetail = cabinText("Use the buttons · microphone off", "ボタンでお返事ください・マイクはオフ")
                op.responseDue = instant + 15
            }
        case .answering:
            if let deadline = op.responseDue, instant >= deadline { settleInvitation(.missed) }
        }
    }

    func answerByTouch(_ accept: Bool) {
        guard let op = sound, op.invitation, op.result == nil else { return }
        if !accept { settleInvitation(.declined); return }
        guard canCall, DeviceAudio.microphoneGranted, choices.enabled, bus.link.selection == op.chat else {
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
        if op.invitation {
            bus.media.invitation = nil
            bus.media.invitationDetail = nil
            if !keepSession && call?.waitingAnswer == true { finishCall(cue: false) }
        }
        if op.announcement { announce(false) }
        if !keepSession && call == nil { device.stop() }
        blockedUntil = now + 1
    }

    func announce(_ active: Bool) {
        var state = bus.media
        state.announcement = active
        state.phase = active ? .speak : .idle
        bus.media = state
    }
}
#endif
