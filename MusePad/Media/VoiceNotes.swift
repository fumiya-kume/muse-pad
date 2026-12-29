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

struct VoiceNoteDestination: Equatable {
    let owner: String
    let chat: String
    let thread: UUID?
    let chatGeneration: UInt64
    let permission: UInt64
    let generation: UUID

    @MainActor init(owner: String, bus: RoomBus, generation: UUID) {
        self.owner = owner
        self.generation = generation
        chat = bus.link.selection
        thread = bus.link.selectionID
        chatGeneration = bus.link.chatGeneration
        permission = bus.chatPermissionRevision
    }
    @MainActor func matches(_ bus: RoomBus, generation: UUID) -> Bool {
        generation == self.generation && bus.panel == .chat && bus.link.verifiedMediaOwner == owner &&
        bus.link.status == .ready &&
        bus.conditions.owner == owner && bus.link.selection == chat && bus.link.selectionID == thread &&
        bus.link.chatStorage == .ready && bus.link.chatGeneration == chatGeneration &&
        bus.chatAllowed && bus.chatPermissionRevision == permission && !bus.link.sending &&
        !bus.browserVisible && !bus.phoneCardVisible && !bus.trainingVisible &&
        !bus.phonePromptVisible && bus.spokenPromptID == nil && !bus.conditions.autoRest
    }
}

extension MuseMedia {
    func beginNote() {
        guard let owner, canCall, !recordingNote, call == nil, sound == nil, speechID == nil,
              bus.panel == .chat, !bus.link.sending, noteTask == nil, bus.linkAudio.sendNote != nil else {
            bus.notify(cabinText("Voice notes unavailable. Check your connection and microphone.",
                                 "音声メモを使えません。接続とマイクを確認してください。"))
            return
        }
        let target = VoiceNoteDestination(owner: owner, bus: bus, generation: generation)
        guard target.matches(bus, generation: generation) else { return }
        requestAccess(microphone: true, transcription: false) { [weak self] in
            guard let self, self.call == nil, self.sound == nil, self.speechID == nil,
                  self.noteTask == nil, self.bus.linkAudio.sendNote != nil, self.owner == owner,
                  target.matches(self.bus, generation: self.generation) else { return }
            guard self.canCall else {
                self.bus.notify(cabinText("Tap again after the connection returns.", "接続後にもう一度タップしてください。"))
                return
            }
            self.stopStandby()
            self.note = VoiceNoteBuffer()
            self.noteTarget = target
            self.noteSeconds = 0
            do {
                try self.capture(duck: true)
                self.recordingNote = true
                self.bus.media.noteRecording = true
                self.bus.media.capturing = true
                self.bus.activity()
            } catch {
                self.device.stop()
                self.bus.notify(cabinText("Microphone unavailable.", "マイクを利用できません。"))
            }
        }
    }
    func record(_ frame: [Int16]) {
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
            do { try await deliver(wave, aloud) }
            catch {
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
                try device.playClip(clip)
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

struct NoteButtons: View {
    @ObservedObject var media: MuseMedia
    @State private var review = false
    var body: some View {
        if media.recordingNote {
            Button { media.stopNote(send: true) } label: {
                Label("\(media.noteSeconds)s", systemImage: "stop.circle.fill")
                    .font(.callout.monospacedDigit()).frame(minHeight: 44)
            }
            .accessibilityLabel(cabinText("Send voice note", "音声メモを送る"))
            Button { media.stopNote(send: false) } label: {
                Image(systemName: "xmark.circle").frame(width: 44, height: 44)
            }.accessibilityLabel(cabinText("Discard recording", "録音を破棄"))
        } else {
            Button { review = true } label: {
                Image(systemName: "waveform.badge.plus").frame(width: 44, height: 44)
            }
            .accessibilityLabel(cabinText("Record voice note", "音声メモを録音"))
            .confirmationDialog(cabinText("Record a voice note?", "音声メモを録音しますか？"),
                                isPresented: $review, titleVisibility: .visible) {
                Button(cabinText("Start recording", "録音を開始")) { media.beginNote() }
                Button(cabinText("Cancel", "キャンセル"), role: .cancel) {}
            } message: {
                Text(cabinText("Sends one recording to the selected chat after 1 second of silence or 55 seconds. Tap × to discard.",
                               "話したあと1秒間の無音、または55秒で選択中のチャットへ送信します。×で破棄できます。"))
            }
        }
    }
}
#endif
