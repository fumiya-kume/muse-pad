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
    let permission: UInt64
    let generation: UUID
    let composer: VoiceNoteComposer?

    @MainActor init(owner: String, bus: RoomBus, generation: UUID, composer: VoiceNoteComposer? = nil) {
        self.composer = composer
        self.owner = owner
        self.generation = generation
        chat = bus.link.selection
        thread = bus.link.selectionID
        chatGeneration = bus.link.chatGeneration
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
        bus.chatAllowed && bus.chatPermissionRevision == permission &&
        !bus.browserVisible && !bus.phoneCardVisible && !bus.trainingVisible &&
        !bus.phonePromptVisible && bus.spokenPromptID == nil && !bus.conditions.autoRest
    }
}

extension MuseMedia {
    func beginNote(from composer: VoiceNoteComposer) {
        guard let owner, canCall, !recordingNote, call == nil, sound == nil, speechID == nil,
              !permissionWaiting, noteTask == nil, bus.linkAudio.sendNote != nil else {
            bus.notify(cabinText("Voice notes unavailable. Check your connection and microphone.",
                                 "音声メモを使えません。接続とマイクを確認してください。"))
            return
        }
        let target = VoiceNoteDestination(owner: owner, bus: bus, generation: generation, composer: composer)
        guard target.matches(bus, generation: generation) else { return }
        requestAccess(microphone: true, transcription: false) { [weak self] in
            guard let self else { return }
            self.startNote(target) { try self.capture(.recording) }
        }
    }

    /// The system permission sheet may leave time to focus the editor, switch
    /// panes, or open a right-side widget while the panel is still called chat.
    func startNote(_ target: VoiceNoteDestination, start: () throws -> Void) {
        guard target.composer != nil, target.matches(bus, generation: generation), owner == target.owner,
              !recordingNote, call == nil, sound == nil, speechID == nil,
              noteTask == nil, bus.linkAudio.sendNote != nil else { return }
        guard canCall else {
            bus.notify(cabinText("Tap again after the connection returns.", "接続後にもう一度タップしてください。"))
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
            bus.notify(cabinText("Microphone unavailable.", "マイクを利用できません。"))
        }
    }

    func dismissNote(_ composer: VoiceNoteComposer) {
        composer.invalidate()
        if noteTarget?.composer === composer { stopNote(send: false) }
    }

    func record(_ frame: [Int16]) {
        guard recordingNote else { return }
        guard noteTarget?.matches(bus, generation: generation) == true else { stopNote(send: false); return }
        let stop = note.append(frame)
        if noteSeconds != note.seconds { noteSeconds = note.seconds }
        if stop { stopNote(send: true) }
    }
    func stopNote(send: Bool) {
        guard recordingNote else { return }
        recordingNote = false
        bus.media.noteRecording = false
        bus.media.capturing = false
        device.stop()
        blockedUntil = now + 1
        let capture = note
        note = VoiceNoteBuffer()
        let original = noteTarget
        noteTarget = nil
        guard send, canCall, let deliver = bus.linkAudio.sendNote else { return }
        guard let original, original.matches(bus, generation: generation) else {
            bus.notify(cabinText("Chat changed. Recording discarded.", "チャットが変わったため録音を破棄しました。"))
            return
        }
        guard capture.spoke else {
            bus.notify(cabinText("No speech detected. Nothing sent.", "声を検出できなかったため送信しませんでした。"))
            return
        }
        let current = generation
        let aloud = choices.spokenNotes
        noteTask = Task { @MainActor [weak self] in
            let wave = await Task.detached(priority: .userInitiated) { VoicePCM.note(capture.samples) }.value
            guard let self, self.generation == current else { return }
            defer { self.noteTask = nil }
            guard !Task.isCancelled, self.canCall, original.matches(self.bus, generation: self.generation),
                  let wave, wave.count <= 2_097_152 else { return }
            do {
                try await deliver(wave, aloud) { [weak self] in
                    guard let self, self.canCall else { return false }
                    return original.mayContinueUpload(self.bus, generation: self.generation)
                }
            } catch {
                if !Task.isCancelled && self.generation == current {
                    self.bus.notify(cabinText("Delivery uncertain. Check the chat before trying again.",
                                              "送信を確認できません。再試行前にチャットを確認してください。"))
                }
            }
        }
    }

    func playReply(_ data: Data?, text: String) async {
        guard canCall, volume > 0, !Task.isCancelled, call == nil, sound == nil, !recordingNote,
              speechID == nil, practice == nil else { return }
        let clip = data.flatMap { $0.count <= 8_388_608 ? Self.mp3($0) : nil }
        guard clip != nil || (choices.syntheticBackup && !text.isEmpty) else {
            bus.notify(cabinText("Spoken reply unavailable. Read the caption.", "音声を再生できません。字幕をご覧ください。"))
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
                guard speechID == id, !Task.isCancelled, volume > 0, canCall, call == nil,
                      sound == nil, !recordingNote, practice == nil else { return }
                try device.playClip(output, purpose: .reply)
                while device.effectPlaying && speechID == id && !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
            } else {
                localRead = true
                bus.notify(cabinText("Reading aloud with the iPad voice.", "iPadの合成音声で読み上げます。"))
                try device.prepareSpeech()
                let message = AVSpeechUtterance(string: String(text.prefix(4_000)))
                message.volume = device.gain
                let japanese = text.unicodeScalars.contains { (0x3040...0x9fff).contains($0.value) }
                message.voice = AVSpeechSynthesisVoice(language: japanese ? "ja-JP" : "en-US")
                synthesizer.speak(message)
                repeat { try await Task.sleep(nanoseconds: 50_000_000) }
                while synthesizer.isSpeaking && speechID == id && !Task.isCancelled
            }
        } catch {
            if !Task.isCancelled && speechID == id {
                bus.notify(cabinText("Could not play audio. The message is still visible.",
                                     "音声を再生できません。メッセージは表示されています。"))
            }
        }
    }

    func stopReply() {
        guard speechID != nil else { return }
        speechID = nil
        localRead = false
        _ = synthesizer.stopSpeaking(at: .immediate)
        device.stop()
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
            .accessibilityLabel(cabinText("Recording voice note", "音声メモを録音中"))
            .accessibilityValue(Duration.seconds(seconds).formatted(.units(allowed: [.seconds])))
            .accessibilityIdentifier("note.duration")
            .accessibilityFocused($recordingFocused)
            Spacer(minLength: 0)
            Button(action: discard) {
                Image(systemName: "xmark.circle").font(.system(size: 24, weight: .medium))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(cabinText("Discard recording", "録音を破棄"))
            .accessibilityIdentifier("note.discard")
            .keyboardShortcut(.cancelAction)
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(CabinPaint.honey)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(cabinText("Send voice note", "音声メモを送る"))
            .accessibilityIdentifier("note.send")
        }
        .buttonStyle(.plain)
        .onAppear { recordingFocused = true }
    }
}

struct NoteButtons: View {
    @ObservedObject var media: MuseMedia
    @EnvironmentObject private var room: RoomController
    @State private var composer: VoiceNoteComposer?
    @State private var review = false

    var body: some View {
        HStack(spacing: 0) {
            if media.recordingNote {
                VoiceNoteActions(seconds: media.noteSeconds,
                                 discard: { media.stopNote(send: false) },
                                 send: { media.stopNote(send: true) })
            } else {
                Button { review = true } label: {
                    Image(systemName: "waveform.badge.plus").font(.system(size: 21, weight: .medium))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(media.permissionWaiting)
                .accessibilityLabel(cabinText("Record voice note", "音声メモを録音"))
                .accessibilityIdentifier("note.record")
            }
        }
        .onAppear { if composer == nil { composer = VoiceNoteComposer(room: room) } }
        .onDisappear {
            if let composer { media.dismissNote(composer) }
            composer = nil
            review = false
        }
        .confirmationDialog(cabinText("Record a voice note?", "音声メモを録音しますか？"),
                            isPresented: $review, titleVisibility: .visible) {
            Button(cabinText("Start recording", "録音を開始")) {
                if let composer { media.beginNote(from: composer) }
            }
            Button(cabinText("Cancel", "キャンセル"), role: .cancel) {}
        } message: {
            Text(cabinText("Sends one recording to the selected chat after 1 second of silence or 55 seconds. Tap × to discard.",
                           "話したあと1秒間の無音、または55秒で選択中のチャットへ送信します。×で破棄できます。"))
        }
    }
}
#endif
