import Foundation

struct VoiceNoteBuffer {
    private(set) var samples = [Int16]()
    private var activity = 0
    private var quiet = 0
    private(set) var spoke = false
    var seconds: Int { samples.count / 24_000 }

    mutating func append(_ frame: [Int16]) -> Bool {
        guard frame.count == 480, samples.count <= 24_000 * 55 - 480 else { return true }
        samples += frame
        if VoicePCM.rms(frame) >= 120 {
            quiet = 0
            activity += 1
            if activity >= 4 { spoke = true }
        } else {
            activity = 0
            quiet += 1
        }
        return seconds == 55 || (spoke && quiet >= 50)
    }
}

#if os(iOS)
import AVFoundation
import SwiftUI

/// One appearance of the recorder. A view returning to the same destination
/// cannot reinstate a permission request or a queued recording from an old view.
@MainActor final class VoiceNoteComposer: Equatable {
    private weak var room: RoomController?
    private let destination: DraftDestination

    init?(room: RoomController) {
        guard let destination = room.draftDestination else { return nil }
        self.room = room
        self.destination = destination
    }

    func visible(in bus: RoomBus) -> Bool {
        guard let room, room.bus === bus, room.draftDestination == destination else { return false }
        return bus.panel == .chat && bus.selectedWidget == nil && !room.rightWidget &&
            !room.editingDraft && !room.rightOccupied && !room.deciding && !room.muted &&
            room.resting == .awake && room.overlay == nil && !bus.browserVisible && !bus.phoneBusy
    }

    func invalidate() { room = nil }

    nonisolated static func == (lhs: VoiceNoteComposer, rhs: VoiceNoteComposer) -> Bool { lhs === rhs }
}

struct VoiceNoteDestination: Equatable {
    let owner: String
    let chat: String
    let thread: UUID?
    let chatGeneration: UInt64
    private let selectionRevision: UInt64
    let permission: UInt64
    let generation: UUID
    let composer: VoiceNoteComposer?
    let speechGrant: UUID?

    @MainActor init(owner: String, bus: RoomBus, generation: UUID, composer: VoiceNoteComposer? = nil,
                    speechGrant: UUID? = nil) {
        self.composer = composer
        self.speechGrant = speechGrant
        self.owner = owner
        self.generation = generation
        chat = bus.link.selection
        thread = bus.link.selectionID
        chatGeneration = bus.link.chatGeneration
        // Bind the first tap, including any system permission wait and all
        // silent intervals before recording ends, to one uninterrupted route.
        selectionRevision = bus.shortcutDestinationRevision
        permission = bus.chatPermissionRevision
    }
    @MainActor func matches(_ bus: RoomBus, generation: UUID) -> Bool {
        !bus.link.sending && mayContinueUpload(bus, generation: generation)
    }

    /// Link sets sending for this very note while it waits for the subscription
    /// and queues body chunks. All other origin and privacy checks still apply.
    @MainActor func mayContinueUpload(_ bus: RoomBus, generation: UUID) -> Bool {
        generation == self.generation && bus.panel == .chat && bus.link.verifiedMediaOwner == owner &&
        bus.link.status == .ready && !bus.link.chatCreating && bus.link.activeChat == nil &&
        bus.selectedWidget == nil && composer?.visible(in: bus) != false &&
        bus.conditions.owner == owner && bus.link.selection == chat && bus.link.selectionID == thread &&
        bus.link.chatStorage == .ready && bus.link.chatGeneration == chatGeneration &&
        bus.shortcutDestinationRevision == selectionRevision &&
        bus.chatAllowed && bus.chatPermissionRevision == permission &&
        !bus.browserVisible && !bus.phoneCardVisible && !bus.trainingVisible &&
        !bus.phonePromptVisible && bus.spokenPromptID == nil && !bus.conditions.autoRest
    }
}

extension MuseMedia {
    func beginNote(from composer: VoiceNoteComposer) {
        guard let bus else { return }
        guard let owner, canCall, !recordingNote, call == nil, sound == nil, speechID == nil,
              !permissionWaiting, noteTask == nil, bus.linkAudio.sendNote != nil else {
            bus.notify(cabinText("Voice notes unavailable. Check your connection and microphone.",
                                 "音声メモを使えません。接続とマイクを確認してください。",
                 "语音留言不可用。请检查连接和麦克风。", "語音留言無法使用。請檢查連線和麥克風。"))
            return
        }
        let target = VoiceNoteDestination(owner: owner, bus: bus, generation: generation, composer: composer,
                                          speechGrant: noteSpeechGrant)
        guard target.matches(bus, generation: generation) else { return }
        requestAccess(microphone: true, transcription: false) { [weak self] in
            guard let self else { return }
            self.startNote(target) { try self.capture(.recording) }
        }
    }

    /// The system permission sheet may leave time to focus the editor, switch
    /// panes, or open a right-side widget while the panel is still called chat.
    func startNote(_ target: VoiceNoteDestination, start: () throws -> Void) {
        guard let bus else { return }
        guard target.composer != nil, target.matches(bus, generation: generation), owner == target.owner,
              !recordingNote, call == nil, sound == nil, speechID == nil,
              noteTask == nil, bus.linkAudio.sendNote != nil else { return }
        guard canCall else {
            bus.notify(cabinText("Tap again after the connection returns.", "接続後にもう一度タップしてください。",
                 "连接恢复后请再次轻点。", "連線恢復後請再點一下。"))
            return
        }
        stopStandby()
        note = VoiceNoteBuffer()
        noteSeconds = 0
        do {
            try start()
            noteTarget = target
            recordingNote = true
            bus.media.noteRecording = true
            bus.media.capturing = true
            bus.activity()
        } catch {
            device.stop()
            bus.notify(cabinText("Microphone unavailable.", "マイクを利用できません。",
                 "麦克风不可用。", "麥克風無法使用。"))
        }
    }

    func dismissNote(_ composer: VoiceNoteComposer) {
        composer.invalidate()
        if noteTarget?.composer === composer { stopNote(send: false) }
    }

    func record(_ frame: [Int16]) {
        guard recordingNote else { return }
        guard let bus, noteTarget?.matches(bus, generation: generation) == true else { stopNote(send: false); return }
        let stop = note.append(frame)
        if noteSeconds != note.seconds { noteSeconds = note.seconds }
        if stop { stopNote(send: true) }
    }
    func stopNote(send: Bool) {
        guard recordingNote else { return }
        recordingNote = false
        bus?.media.noteRecording = false
        bus?.media.capturing = false
        device.stop()
        blockedUntil = now + 1
        let capture = note
        note = VoiceNoteBuffer()
        let original = noteTarget
        noteTarget = nil
        guard let bus, send, canCall, let deliver = bus.linkAudio.sendNote else { return }
        guard let original, original.matches(bus, generation: generation) else {
            bus.notify(cabinText("Chat changed. Recording discarded.", "チャットが変わったため録音を破棄しました。",
                 "聊天已切换。录音已丢弃。", "聊天已切換。錄音已捨棄。"))
            return
        }
        guard capture.spoke else {
            bus.notify(cabinText("No speech detected. Nothing sent.", "声を検出できなかったため送信しませんでした。",
                 "未检测到语音。未发送任何内容。", "未偵測到語音。未傳送任何內容。"))
            return
        }
        let current = generation
        // An interruption can retire this upload without changing the
        // registration or the visible chat. Never reuse a write decision.
        let upload = UUID()
        noteUploadID = upload
        let mayWrite: @MainActor () -> Bool = { [weak self] in
            guard let self, self.noteUploadID == upload, self.noteTask?.isCancelled == false,
                  let bus = self.bus, self.canCall else { return false }
            return original.mayContinueUpload(bus, generation: self.generation)
        }
        noteTask = Task { @MainActor [weak self] in
            defer {
                if self?.noteUploadID == upload {
                    self?.noteUploadID = nil
                    self?.noteTask = nil
                }
            }
            guard mayWrite() else { return }
            let wave = await Task.detached(priority: .userInitiated) { VoicePCM.note(capture.samples) }.value
            guard mayWrite(), self?.bus?.link.sending == false,
                  let wave, wave.count <= 2_097_152 else { return }
            do {
                // Keep the WAV and text reply even when the owner muted the
                // request or revoked playback during capture or encoding.
                // Link separately invalidates speech once delivery begins.
                let aloud = original.speechGrant != nil && original.speechGrant == self?.noteSpeechGrant
                try await deliver(wave, aloud, mayWrite)
            } catch {
                if !Task.isCancelled, self?.generation == current, self?.noteUploadID == upload {
                    self?.bus?.notify(cabinText("Delivery uncertain. Check the chat before trying again.",
                                              "送信を確認できません。再試行前にチャットを確認してください。",
                 "无法确认是否已送达。再次发送前请检查聊天。", "無法確認是否已送達。再次傳送前請檢查聊天。"))
                }
            }
        }
    }

    private func mayPlayReply(_ id: UUID?) -> Bool {
        speechID == id && canCall && choices.spokenNotes && volume > 0 && call == nil &&
            sound == nil && !recordingNote && practice == nil
    }

    func playReply(_ data: Data?, text: String) async {
        guard mayPlayReply(nil), !Task.isCancelled else { return }
        let clip = data.flatMap { $0.count <= 8_388_608 ? Self.mp3($0) : nil }
        guard clip != nil || (choices.syntheticBackup && !text.isEmpty) else {
            bus?.notify(cabinText("Spoken reply unavailable. Read the caption.", "音声を再生できません。字幕をご覧ください。",
                 "无法播放语音回复。请查看字幕。", "無法播放語音回覆。請查看字幕。"))
            return
        }
        stopStandby()
        let id = UUID()
        speechID = id
        announce(true)
        defer { if speechID == id { stopReply() } }
        do {
            if let clip {
                var output = clip
                if let data, clip.duration <= 180,
                   let wave = await RecordedSpeech.wave(data, maximumSeconds: 180, allowPrefix: false),
                   let adjusted = try? AVAudioPlayer(data: wave) {
                    output = adjusted
                }
                guard mayPlayReply(id), !Task.isCancelled else { return }
                try device.playClip(output, purpose: .reply)
                while device.effectPlaying && mayPlayReply(id) && !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
            } else {
                let feed = LocalSpeechFeed()
                localSpeech = feed
                bus?.notify(cabinText("Reading aloud with the iPad voice.", "iPadの合成音声で読み上げます。",
                 "正在使用 iPad 的合成语音朗读。", "正在使用 iPad 的合成語音朗讀。"))
                try device.prepareSpeech()
                // Render once. Only the player applies the current owner
                // gain, including to audio rendered before a slider change.
                synthesizer.write(Self.utterance(text), toBufferCallback: feed.receiver)
                try await playLocalReply(feed, id: id, output: device.playSpeech)
            }
        } catch {
            if !Task.isCancelled && speechID == id {
                bus?.notify(cabinText("Could not play audio. The message is still visible.",
                                     "音声を再生できません。メッセージは表示されています。",
                 "无法播放音频。仍可查看文字消息。", "無法播放音訊。仍可查看文字訊息。"))
            }
        }
    }

    static func utterance(_ text: String) -> AVSpeechUtterance {
        let message = AVSpeechUtterance(string: String(text.prefix(4_000)))
        message.volume = 1
        let language = CabinLanguage.current.recognitionLanguage(for: text)
        message.voice = AVSpeechSynthesisVoice(language: language.speechIdentifier)
        return message
    }

    func playLocalReply(_ feed: LocalSpeechFeed, id: UUID,
                        output: (AVAudioPCMBuffer, @escaping @MainActor () -> Void) throws -> Void) async throws {
        var burst = 0
        while mayPlayReply(id), localSpeech === feed, choices.syntheticBackup {
            try Task.checkCancellation()
            switch try feed.next(at: now, latency: device.outputLatency) {
            case .play(let packet):
                let length = packet.frameLength
                try output(packet) {
                    feed.played(frames: length, at: ProcessInfo.processInfo.systemUptime)
                }
                burst += 1
                if burst == 8 {
                    // Even a stream of very small packets must leave room
                    // for touch, phone and route-change events.
                    burst = 0
                    await Task.yield()
                }
            case .wait:
                burst = 0
                try await Task.sleep(for: .milliseconds(15))
            case .finished:
                return
            }
        }
    }

    func stopReply() {
        guard speechID != nil else { return }
        speechID = nil
        localSpeech?.stop()
        localSpeech = nil
        device.stop()
        _ = synthesizer.stopSpeaking(at: .immediate)
        announce(false)
        blockedUntil = now + 1
    }
}

struct VoiceNoteActions: View {
    let seconds: Int
    let discard: () -> Void
    let send: () -> Void
    @AccessibilityFocusState private var recordingFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(.red).frame(width: 11, height: 11)
                Text(String(format: "0:%02d", seconds))
                    .font(.title3.bold().monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.45)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(cabinText("Recording voice note", "音声メモを録音中",
                 "正在录制语音留言", "正在錄製語音留言"))
            .accessibilityValue(Duration.seconds(seconds).formatted(.units(allowed: [.seconds])))
            .accessibilityIdentifier("note.duration")
            .accessibilityFocused($recordingFocused)
            Spacer(minLength: 0)
            Button(action: discard) {
                Image(systemName: "xmark.circle").font(.system(size: 24, weight: .medium))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(cabinText("Discard recording", "録音を破棄",
                 "丢弃录音", "捨棄錄音"))
            .accessibilityIdentifier("note.discard")
            .keyboardShortcut(.cancelAction)
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(CabinPaint.honey)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(cabinText("Send voice note", "音声メモを送る",
                 "发送语音留言", "傳送語音留言"))
            .accessibilityIdentifier("note.send")
        }
        .buttonStyle(.plain)
        .onAppear { recordingFocused = true }
    }
}

/// A popover may outlive its presenter. Tie each touch to the original
/// composer, reply, registration and access decision. Stopping the visible
/// reply remains possible even when the settings are locked.
@MainActor final class ReplyVolumeAccess: Identifiable {
    let id = UUID()
    private let reply: UUID
    private let target: VoiceNoteDestination
    private let session: UUID
    private let permission: TrainingReviewAccess?
    private var active = true

    init?(reply: UUID, composer: VoiceNoteComposer, room: RoomController, media: MuseMedia) {
        guard media.bus === room.bus, let owner = media.owner else { return nil }
        self.reply = reply
        session = room.accessSession
        target = VoiceNoteDestination(owner: owner, bus: room.bus, generation: media.generation, composer: composer)
        permission = room.settingsAllowed
            ? TrainingReviewAccess(room.bus, locallyUnlocked: room.unlocked, settingsSession: room.accessSession) : nil
        guard visible(room, media) else { return nil }
    }

    func visible(_ room: RoomController, _ media: MuseMedia) -> Bool {
        active && room.foreground && room.accessSession == session && media.speechID == reply &&
            media.owner == target.owner && media.canCall && media.call == nil && media.sound == nil &&
            room.bus.media.announcement && target.mayContinueUpload(room.bus, generation: media.generation)
    }

    func canAdjust(_ room: RoomController, _ media: MuseMedia) -> Bool {
        guard visible(room, media), room.settingsAllowed, let permission else { return false }
        return permission == TrainingReviewAccess(room.bus, locallyUnlocked: room.unlocked, settingsSession: session)
    }

    func change(_ level: Double, room: RoomController, media: MuseMedia) {
        guard level.isFinite, (0...100).contains(level), canAdjust(room, media) else { return }
        media.applyGain(Int(level.rounded()), feedback: false)
    }

    func stop(room: RoomController, media: MuseMedia) {
        guard visible(room, media) else { return }
        invalidate()
        room.bus.linkAudio.stopSpeech()
        if media.speechID == reply { media.stopReply() }
    }

    func invalidate() { active = false }
}

struct ReplyVolumePanel: View {
    let volume: Binding<Double>?
    let stop: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Button(role: .destructive, action: stop) {
                    Label(cabinText("Stop", "停止", "停止", "停止"), systemImage: "stop.fill")
                        .font(.headline).lineLimit(1).minimumScaleFactor(0.65)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(cabinText("Stop reading aloud", "読み上げを停止", "停止朗读", "停止朗讀"))
                .accessibilityIdentifier("note.reply.stop")
                Spacer(minLength: 4)
                Button(action: close) {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 24))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(cabinText("Close", "閉じる", "关闭", "關閉"))
                .accessibilityIdentifier("note.reply.close")
                .keyboardShortcut(.cancelAction)
            }
            ViewThatFits(in: .vertical) {
                adjustment.fixedSize(horizontal: false, vertical: true)
                ScrollView { adjustment }
            }
        }
        .padding(12)
        .frame(width: 238)
        .presentationCompactAdaptation(.popover)
    }

    @ViewBuilder private var adjustment: some View {
        if let volume {
            let title = cabinText("MusePad volume", "MusePadの音量", "MusePad 音量", "MusePad 音量")
            VStack(spacing: 2) {
                HStack(spacing: 7) {
                    Text(title).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Text("\(Int(volume.wrappedValue))%").monospacedDigit().lineLimit(1)
                        .minimumScaleFactor(0.65).layoutPriority(1)
                }
                .font(.subheadline)
                Slider(value: volume, in: 0...100, step: 1)
                    .frame(minHeight: 44)
                    .accessibilityLabel(title)
                    .accessibilityValue("\(Int(volume.wrappedValue))%")
                    .accessibilityIdentifier("note.reply.volume")
            }
        } else {
            Text(cabinText("Volume settings are locked.", "音量設定はロックされています。",
                           "音量设置已锁定。", "音量設定已鎖定。"))
                .font(.subheadline).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ReplyVolumeReview: View {
    @ObservedObject var media: MuseMedia
    @ObservedObject var room: RoomController
    @ObservedObject var bus: RoomBus
    let access: ReplyVolumeAccess
    let close: () -> Void

    var body: some View {
        ReplyVolumePanel(volume: gain, stop: {
            access.stop(room: room, media: media)
            close()
        }, close: close)
        .onChange(of: access.visible(room, media), initial: true) { _, valid in if !valid { close() } }
        .onDisappear { access.invalidate() }
    }

    private var gain: Binding<Double>? {
        guard access.canAdjust(room, media) else { return nil }
        return Binding(get: { access.canAdjust(room, media) ? Double(media.volume) : 0 },
                       set: { access.change($0, room: room, media: media) })
    }
}

struct NoteButtons: View {
    @ObservedObject var media: MuseMedia
    @EnvironmentObject private var room: RoomController
    @State private var composer: VoiceNoteComposer?
    @State private var review = false
    @State private var replyAccess: ReplyVolumeAccess?

    var body: some View {
        HStack(spacing: 0) {
            if media.recordingNote {
                VoiceNoteActions(seconds: media.noteSeconds,
                                 discard: { media.stopNote(send: false) },
                                 send: { media.stopNote(send: true) })
            } else if let id = media.speechID {
                Button {
                    guard let composer, replyAccess == nil else { return }
                    replyAccess = ReplyVolumeAccess(reply: id, composer: composer, room: room, media: media)
                } label: {
                    Image(systemName: "speaker.wave.2.fill").font(.system(size: 21, weight: .medium))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(cabinText("Reply volume and stop", "返信の音量と読み上げ停止",
                                             "回复音量和停止朗读", "回覆音量和停止朗讀"))
                .accessibilityIdentifier("note.reply.controls")
                .popover(item: $replyAccess) { access in
                    ReplyVolumeReview(media: media, room: room, bus: room.bus, access: access) {
                        dismiss(access)
                    }
                }
                .id(id)
            } else {
                Button { review = true } label: {
                    Image(systemName: "waveform.badge.plus").font(.system(size: 21, weight: .medium))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(media.permissionWaiting)
                .accessibilityLabel(cabinText("Record voice note", "音声メモを録音",
                 "录制语音留言", "錄製語音留言"))
                .accessibilityIdentifier("note.record")
            }
        }
        .onAppear { if composer == nil { composer = VoiceNoteComposer(room: room) } }
        .onChange(of: media.speechID) { _, _ in
            if let replyAccess { dismiss(replyAccess) }
            review = false
        }
        .onChange(of: room.foreground) { _, active in
            if !active, let replyAccess { dismiss(replyAccess) }
        }
        .onDisappear {
            if let replyAccess { dismiss(replyAccess) }
            if let composer { media.dismissNote(composer) }
            composer = nil
            review = false
        }
        .confirmationDialog(cabinText("Record a voice note?", "音声メモを録音しますか？",
                 "录制语音留言？", "要錄製語音留言嗎？"),
                            isPresented: $review, titleVisibility: .visible) {
            Button(cabinText("Start recording", "録音を開始",
                 "开始录音", "開始錄音")) {
                if let composer { media.beginNote(from: composer) }
            }
            Button(cabinText("Cancel", "キャンセル",
                 "取消", "取消"), role: .cancel) {}
        } message: {
            Text(cabinText("Sends one recording to the selected chat after 1 second of silence or 55 seconds. Tap × to discard.",
                           "話したあと1秒間の無音、または55秒で選択中のチャットへ送信します。×で破棄できます。",
                 "静音 1 秒或录满 55 秒后，会向选中的聊天发送一条录音。轻点 × 即可丢弃。", "靜默 1 秒或錄滿 55 秒後，會將一則錄音傳送至所選聊天。點一下 × 即可捨棄。"))
        }
    }

    private func dismiss(_ access: ReplyVolumeAccess) {
        access.invalidate()
        if replyAccess === access { replyAccess = nil }
    }
}
#endif
