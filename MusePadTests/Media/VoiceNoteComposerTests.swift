#if os(iOS)
import AVFoundation
import SwiftUI
import UIKit
import XCTest
@testable import MusePad

/// No service, microphone or authorization alert is installed. A simulated
/// permission return enters the same capture gate as the visible controls.
@MainActor private final class NoteRoom {
    let suite: String
    let preferences: UserDefaults
    let room: RoomController
    let media: MuseMedia
    var bus: RoomBus { room.bus }
    let owner = "test-note-owner"
    let voice = [Int16](repeating: 500, count: 480)
    let silence = [Int16](repeating: 0, count: 480)
    var started = 0
    var posted: [Data] = []
    var aloud: [Bool] = []

    init() throws {
        let suite = "VoiceNoteComposerTests." + UUID().uuidString
        self.suite = suite
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        self.preferences = preferences
        let room = RoomController(defaults: preferences, installFeatures: { _, _ in })
        self.room = room
        let media = MuseMedia(bus: room.bus)
        self.media = media
        room.foreground = true
        bus.link.vaultAccess = .ready
        bus.link.owner = owner
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: owner))
        room.move(to: .chat)
        media.owner = owner
        bus.voiceNote = { AnyView(NoteButtons(media: media)) }
        bus.linkAudio.sendNote = { [weak self] data, spoken, authorized in
            guard let self else { return }
            self.bus.link.sending = true
            defer { self.bus.link.sending = false }
            XCTAssertTrue(authorized(), "The note must not reject its own sending state")
            self.posted.append(data)
            self.aloud.append(spoken)
        }
    }

    func close() {
        media.stopNote(send: false)
        media.noteTask?.cancel()
        room.phaseChanged(.background, protectedData: true)
        preferences.removePersistentDomain(forName: suite)
    }

    func request() throws -> VoiceNoteDestination {
        let composer = try XCTUnwrap(VoiceNoteComposer(room: room))
        return VoiceNoteDestination(owner: owner, bus: bus, generation: media.generation, composer: composer,
                                    speechGrant: media.noteSpeechGrant)
    }

    func granted(_ request: VoiceNoteDestination) {
        media.startNote(request) { started += 1 }
    }

    func rightWidget() {
        bus.widgets = [RoomWidget(id: "right", name: "Example", right: true)]
        room.open("right", deliberate: false)
        XCTAssertEqual(bus.panel, .chat)
        XCTAssertTrue(room.rightWidget)
    }

    func speak() {
        for _ in 0..<4 { media.record(voice) }
        XCTAssertTrue(media.note.spoke)
    }

    func syntheticReply() throws -> (UUID, LocalSpeechFeed) {
        try Self.syntheticReply(on: media)
    }

    static func syntheticReply(on media: MuseMedia) throws -> (UUID, LocalSpeechFeed) {
        let id = UUID()
        let feed = LocalSpeechFeed()
        media.choices.spokenNotes = true
        media.choices.syntheticBackup = true
        media.speechID = id
        media.localSpeech = feed
        media.announce(true)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let sample = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1))
        sample.frameLength = 1
        for level: Float in [0.25, 0, -0.125] {
            sample.floatChannelData?[0][0] = level
            feed.receiver(sample)
        }
        sample.frameLength = 0
        feed.receiver(sample)
        return (id, feed)
    }
}

final class VoiceNoteComposerTests: XCTestCase {
    @MainActor func testVisibleReplyVolumeRequiresCurrentOwnerButStoppingIsAlwaysAvailable() throws {
        let f = try NoteRoom()
        let old = UserDefaults.standard.object(forKey: "voice.gain")
        defer {
            f.media.stopReply()
            f.close()
            UserDefaults.standard.set(old, forKey: "voice.gain")
        }
        f.bus.passcodeSet = true
        f.bus.trustedDevicePresent = true
        f.bus.link.sending = true
        f.media.applyGain(30, feedback: false)
        let (id, _) = try f.syntheticReply()
        let composer = try XCTUnwrap(VoiceNoteComposer(room: f.room))
        @MainActor func review() throws -> ReplyVolumeAccess {
            try XCTUnwrap(ReplyVolumeAccess(reply: id, composer: composer, room: f.room, media: f.media))
        }
        let access = try review()
        access.change(31, room: f.room, media: f.media)
        XCTAssertEqual(f.media.volume, 31)
        XCTAssertFalse(f.media.choices.allowVolume, "A direct adjustment must not grant remote access")
        for value in [Double.nan, -1, 101] { access.change(value, room: f.room, media: f.media) }
        XCTAssertEqual(f.media.volume, 31)
        f.bus.trustedDevicePresent = false
        XCTAssertFalse(access.canAdjust(f.room, f.media))
        f.bus.trustedDevicePresent = true
        access.change(32, room: f.room, media: f.media)
        XCTAssertEqual(f.media.volume, 31, "A reconnected phone cannot validate the old sheet")
        let restored = try review()
        restored.change(32, room: f.room, media: f.media)
        XCTAssertEqual(f.media.volume, 32)
        f.bus.trustedDevicePresent = false
        let locked = try review()
        locked.change(70, room: f.room, media: f.media)
        XCTAssertEqual(f.media.volume, 32)
        var cancellations = 0
        f.bus.linkAudio.stopSpeech = { cancellations += 1 }
        locked.stop(room: f.room, media: f.media)
        locked.stop(room: f.room, media: f.media)
        XCTAssertEqual(cancellations, 1)
        XCTAssertNil(f.media.speechID)
        XCTAssertEqual(f.media.volume, 32)
    }

    @MainActor func testDismissedControlsCannotChangeOrStopAnotherReply() throws {
        let f = try NoteRoom()
        let old = UserDefaults.standard.object(forKey: "voice.gain")
        defer {
            f.media.stopReply()
            f.close()
            UserDefaults.standard.set(old, forKey: "voice.gain")
        }
        f.bus.passcodeSet = false
        f.media.applyGain(70, feedback: false)
        let (id, _) = try f.syntheticReply()
        let composer = try XCTUnwrap(VoiceNoteComposer(room: f.room))
        let access = try XCTUnwrap(ReplyVolumeAccess(reply: id, composer: composer, room: f.room, media: f.media))
        f.media.stopReply()
        let (next, _) = try f.syntheticReply()
        XCTAssertNil(ReplyVolumeAccess(reply: id, composer: composer, room: f.room, media: f.media))
        access.change(0, room: f.room, media: f.media)
        access.stop(room: f.room, media: f.media)
        XCTAssertEqual(f.media.speechID, next)
        let current = try XCTUnwrap(ReplyVolumeAccess(reply: next, composer: composer, room: f.room, media: f.media))
        XCTAssertTrue(current.canAdjust(f.room, f.media))
        current.invalidate()
        current.change(0, room: f.room, media: f.media)
        let reopened = try XCTUnwrap(ReplyVolumeAccess(reply: next, composer: composer, room: f.room, media: f.media))
        f.room.foreground = false
        reopened.change(1, room: f.room, media: f.media)
        f.media.dismissNote(composer)
        f.room.foreground = true
        reopened.change(2, room: f.room, media: f.media)
        reopened.stop(room: f.room, media: f.media)
        XCTAssertEqual(f.media.speechID, next)
        XCTAssertEqual(f.media.volume, 70)
        let visible = try XCTUnwrap(VoiceNoteComposer(room: f.room))
        let fresh = try XCTUnwrap(ReplyVolumeAccess(reply: next, composer: visible, room: f.room, media: f.media))
        fresh.change(0, room: f.room, media: f.media)
        XCTAssertNil(f.media.speechID)
        XCTAssertEqual(f.media.volume, 0)
    }

    @MainActor func testReplyControlsReuseTheNoteButtonAndFitNarrowLargeType() throws {
        let f = try NoteRoom()
        defer { f.media.stopReply(); f.close() }
        _ = try f.syntheticReply()
        let button = NoteButtons(media: f.media).environmentObject(f.room)
            .environment(\.dynamicTypeSize, .accessibility5)
        let host = UIHostingController(rootView: button)
        host.safeAreaRegions = []
        let size = host.sizeThatFits(in: CGSize(width: 44, height: 44))
        XCTAssertEqual(size.width, 44, accuracy: 0.5)
        XCTAssertEqual(size.height, 44, accuracy: 0.5)
        for permitted in [true, false] {
            let controls = ReplyVolumePanel(volume: permitted ? .constant(100) : nil, stop: {}, close: {})
                .environment(\.dynamicTypeSize, .accessibility5)
            let panel = UIHostingController(rootView: controls)
            panel.safeAreaRegions = []
            let fitted = panel.sizeThatFits(in: CGSize(width: 240, height: 184))
            XCTAssertLessThanOrEqual(fitted.width, 240)
            XCTAssertGreaterThanOrEqual(fitted.height, 44)
            XCTAssertLessThanOrEqual(fitted.height, 184.5)
        }
    }

    @MainActor func testLocalReplyKeepsVoiceAndAdjustsOnlyTheCurrentPlayer() async throws {
        let f = try NoteRoom()
        let old = UserDefaults.standard.object(forKey: "voice.gain")
        defer {
            f.media.stopReply()
            f.close()
            UserDefaults.standard.set(old, forKey: "voice.gain")
        }
        for text in ["Read this", "読み上げます", "你好", String(repeating: "聲", count: 4_001)] {
            let utterance = MuseMedia.utterance(text)
            XCTAssertEqual(utterance.speechString, String(text.prefix(4_000)))
            XCTAssertEqual(utterance.volume, 1)
            let language = CabinLanguage.current.recognitionLanguage(for: text)
            if let voice = AVSpeechSynthesisVoice(language: language.speechIdentifier) {
                XCTAssertEqual(utterance.voice?.language, voice.language)
            }
        }
        let (id, feed) = try f.syntheticReply()
        f.media.applyGain(85, feedback: false)
        // The same node and gain setter as live output. No hardware, session
        // activation, speech generation, microphone, or network request.
        let graph = AVAudioEngine()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1_024)
        let speaker = f.media.device.installSpeaker(on: graph, format: format)
        XCTAssertEqual(speaker.volume, 0.85, accuracy: 0.001)
        var levels = [Float]()
        try await f.media.playLocalReply(feed, id: id) { packet, done in
            levels.append(try XCTUnwrap(packet.floatChannelData?[0][0]))
            let gain = levels.count == 1 ? 10 : (levels.count == 2 ? 11 : 70)
            f.media.applyGain(gain, feedback: false)
            XCTAssertEqual(speaker.volume, Float(gain) / 100, accuracy: 0.001)
            XCTAssertEqual(f.media.speechID, id)
            done()
        }
        XCTAssertEqual(levels, [0.25, 0, -0.125])
        XCTAssertEqual(f.media.volume, 70)
        XCTAssertTrue(f.posted.isEmpty)
    }

    @MainActor func testReleasingTheRoomDuringPlaybackStopsTheCurrentReplyBeforeTheNextBuffer() async throws {
        var bus: RoomBus? = RoomBus()
        let live = { [weak bus] in bus }
        let owner = UUID().uuidString
        bus?.link.owner = owner
        bus?.link.vaultAccess = .ready
        bus?.link.status = .ready
        bus?.update(RoomConditions(foreground: true, linked: true, ready: true, owner: owner))
        let media = MuseMedia(bus: try XCTUnwrap(bus))
        media.owner = owner
        media.volume = 45
        let (id, feed) = try NoteRoom.syntheticReply(on: media)
        var scheduled = 0
        try await media.playLocalReply(feed, id: id) { _, played in
            scheduled += 1
            XCTAssertEqual(live()?.link.verifiedMediaOwner, owner)
            XCTAssertTrue(media.bus === bus)
            XCTAssertEqual(media.speechID, id)
            XCTAssertTrue(media.localSpeech === feed)
            bus = nil
            XCTAssertNil(live())
            XCTAssertNil(media.bus)
            played()
        }
        XCTAssertEqual(scheduled, 1)
        for _ in 0..<100 where media.owner != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(media.owner)
        XCTAssertNil(media.speechID)
        XCTAssertFalse(media.localRead)
        XCTAssertThrowsError(try feed.next(at: media.now))
        try await media.playLocalReply(feed, id: id) { _, _ in XCTFail("No room to receive a late reply") }
        XCTAssertNil(live())
        XCTAssertNil(media.speechID)
    }

    @MainActor func testMuteLossOfOutputPhoneAndConsentCannotRequeueAReply() async throws {
        let f = try NoteRoom()
        let old = UserDefaults.standard.object(forKey: "voice.gain")
        defer {
            f.media.stopReply()
            f.close()
            UserDefaults.standard.set(old, forKey: "voice.gain")
        }
        for interruption in 0...4 {
            let (id, feed) = try f.syntheticReply()
            f.media.applyGain(65, feedback: false)
            var scheduled = 0
            try await f.media.playLocalReply(feed, id: id) { _, done in
                scheduled += 1
                switch interruption {
                case 0:
                    f.media.applyGain(0, feedback: false)
                    f.media.applyGain(65, feedback: false)
                case 1: f.media.audioRouteChanged()
                case 2:
                    f.media.interrupted = true
                    f.media.halt()
                    f.media.interrupted = false
                case 3:
                    f.media.choices.syntheticBackup = false
                    f.media.choices.syntheticBackup = true
                default:
                    f.media.choices.spokenNotes = false
                    f.media.choices.spokenNotes = true
                }
                done()
            }
            XCTAssertEqual(scheduled, 1)
            XCTAssertNil(f.media.speechID)
            XCTAssertFalse(f.media.localRead)
            XCTAssertFalse(f.bus.media.announcement)
            XCTAssertThrowsError(try feed.next(at: f.media.now))
            let (next, _) = try f.syntheticReply()
            try await f.media.playLocalReply(feed, id: id) { _, _ in XCTFail("Late reply") }
            XCTAssertEqual(f.media.speechID, next)
            f.media.stopReply()
        }
    }

    @MainActor func testLatePermissionCannotStartBehindEditorOrReplacedControls() throws {
        let f = try NoteRoom()
        defer { f.close() }
        let destination = try XCTUnwrap(f.room.draftDestination)
        let editor = UUID()
        let first = try f.request()
        f.room.editorChanged(editor, destination: destination, active: true)
        f.granted(first)
        XCTAssertEqual(f.started, 0)
        f.media.dismissNote(try XCTUnwrap(first.composer))
        f.room.editorChanged(editor, destination: destination, active: false)
        f.granted(first)
        XCTAssertEqual(f.started, 0)

        let second = try f.request()
        f.rightWidget()
        f.granted(second)
        XCTAssertEqual(f.started, 0)
        f.media.dismissNote(try XCTUnwrap(second.composer))
        f.room.move(to: .chat)
        f.granted(second)
        XCTAssertFalse(f.bus.media.noteRecording)
        XCTAssertEqual(f.started, 0)

        let current = try f.request()
        f.granted(current)
        XCTAssertEqual(f.started, 1)
        XCTAssertTrue(f.bus.media.noteRecording)
        f.media.dismissNote(try XCTUnwrap(second.composer))
        XCTAssertTrue(f.bus.media.noteRecording)
        f.media.dismissNote(try XCTUnwrap(current.composer))
        XCTAssertFalse(f.bus.media.noteRecording)
        XCTAssertFalse(f.bus.media.capturing)
        XCTAssertTrue(f.posted.isEmpty)
    }

    @MainActor func testHiddenRecordingDiscardsFinalFrameAndQueuedWaveEvenOnSameChat() async throws {
        let f = try NoteRoom()
        defer { f.close() }
        f.granted(try f.request())
        f.speak()
        for _ in 0..<49 { f.media.record(f.silence) }
        XCTAssertTrue(f.media.recordingNote)
        f.rightWidget()
        f.media.record(f.silence)
        XCTAssertFalse(f.media.recordingNote)
        XCTAssertTrue(f.media.note.samples.isEmpty)
        XCTAssertNil(f.media.noteTask)

        f.room.move(to: .chat)
        let current = try f.request()
        f.granted(current)
        f.speak()
        f.media.stopNote(send: true)
        let encoding = try XCTUnwrap(f.media.noteTask)
        f.media.dismissNote(try XCTUnwrap(current.composer))
        await encoding.value
        XCTAssertTrue(f.posted.isEmpty)
        XCTAssertNil(f.media.noteTask)
    }

    @MainActor func testVisibleDiscardAndNormalAutomaticDeliveryBySilenceAndTimeLimit() async throws {
        let f = try NoteRoom()
        defer { f.close() }
        f.media.volume = 80
        f.media.choices.spokenNotes = true
        let request = try f.request()
        f.granted(request)
        f.speak()
        f.media.stopNote(send: false)
        XCTAssertNil(f.media.noteTask)
        XCTAssertTrue(f.posted.isEmpty)
        f.granted(request)
        f.speak()
        for _ in 0..<50 { f.media.record(f.silence) }
        let first = try XCTUnwrap(f.media.noteTask)
        await first.value
        XCTAssertEqual(f.posted.count, 1)
        XCTAssertFalse(f.media.recordingNote)
        f.granted(request)
        for _ in 0..<2_749 { f.media.record(f.voice) }
        XCTAssertTrue(f.media.recordingNote)
        XCTAssertEqual(f.media.noteSeconds, 54)
        f.media.record(f.voice)
        let second = try XCTUnwrap(f.media.noteTask)
        await second.value
        XCTAssertEqual(f.posted.count, 2)
        XCTAssertEqual(f.posted.last?.count, 44 + 55 * 16_000 * 2)
        XCTAssertEqual(f.aloud, [true, true])
        XCTAssertFalse(f.bus.media.noteRecording)
        XCTAssertFalse(f.bus.media.capturing)
    }

    @MainActor func testMutedNoteStillDeliversOnceAndOnlyANewRequestCanSpeak() async throws {
        let f = try NoteRoom()
        let old = UserDefaults.standard.object(forKey: "voice.gain")
        defer {
            f.close()
            UserDefaults.standard.set(old, forKey: "voice.gain")
        }
        f.media.choices.spokenNotes = true
        for edge in ["permission", "send", "capture", "encoding", "consent", "fresh"] {
            f.media.applyGain(edge == "permission" || edge == "send" ? 0 : 80, feedback: false)
            let request = try f.request()
            if edge == "permission" { f.media.applyGain(80, feedback: false) }
            f.granted(request)
            f.speak()
            if edge == "capture" {
                f.media.applyGain(0, feedback: false)
                f.media.applyGain(80, feedback: false)
            }
            f.media.stopNote(send: true)
            let task = try XCTUnwrap(f.media.noteTask)
            // The MainActor task has not started encoding or handed off to
            // Link. No sleep or microphone timing determines this ordering.
            if edge == "encoding" { f.media.applyGain(0, feedback: false) }
            if edge == "consent" {
                f.media.choices.spokenNotes = false
                f.media.choices.spokenNotes = true
            }
            f.media.applyGain(80, feedback: false)
            await task.value
            XCTAssertEqual(f.posted.count, f.started, edge)
            XCTAssertEqual(f.aloud.last, edge == "fresh", edge)
            XCTAssertNil(f.media.noteTask, edge)
            XCTAssertNil(f.media.noteUploadID, edge)
        }
        XCTAssertEqual(f.aloud, [false, false, false, false, false, true])
        XCTAssertEqual(f.posted.count, 6)
        let first = try XCTUnwrap(f.posted.first)
        XCTAssertEqual(String(data: first.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertTrue(f.posted.allSatisfy { $0 == first })
    }

    @MainActor func testInterruptedUploadCannotAuthorizeAgainOrReleaseTheNextUpload() async throws {
        let f = try NoteRoom()
        defer { f.close() }
        var firstCheck: (@MainActor () -> Bool)?
        var secondCheck: (@MainActor () -> Bool)?
        var next: Task<Void, Never>?
        f.bus.linkAudio.sendNote = { [weak f] _, _, allowed in
            guard let f else { return XCTFail("Room released during the simulated upload") }
            XCTAssertTrue(allowed())
            if let firstCheck {
                XCTAssertFalse(firstCheck())
                XCTAssertNotNil(f.media.noteTask, "The previous completion cannot release this task")
                XCTAssertNil(secondCheck)
                secondCheck = allowed
                return
            }
            firstCheck = allowed
            f.media.halt()
            XCTAssertFalse(allowed())
            XCTAssertNil(f.media.noteTask)
            // A fresh request in the same room before the old completion returns.
            f.granted(try f.request())
            f.speak()
            f.media.stopNote(send: true)
            next = try XCTUnwrap(f.media.noteTask)
            XCTAssertFalse(allowed())
        }
        f.granted(try f.request())
        f.speak()
        f.media.stopNote(send: true)
        let first = try XCTUnwrap(f.media.noteTask)
        await first.value
        XCTAssertTrue(first.isCancelled)
        let second = try XCTUnwrap(next)
        await second.value
        XCTAssertFalse(second.isCancelled)
        XCTAssertFalse(try XCTUnwrap(firstCheck)())
        XCTAssertFalse(try XCTUnwrap(secondCheck)())
        XCTAssertNil(f.media.noteTask)
        XCTAssertNil(f.media.noteUploadID)
        XCTAssertEqual(f.started, 2)
    }

    @MainActor func testSameNameSwitchDuringPermissionWaitOrQuietRecordingRetiresOnlyThatNote() async throws {
        let f = try NoteRoom()
        defer { f.close() }
        @MainActor func changeThreadAndReturn() {
            let original = f.bus.link.selectionID
            f.bus.link.selectionID = UUID()
            f.bus.link.selectionID = original
        }
        let waiting = try f.request()
        f.media.requestAccess(microphone: false, transcription: false) { f.granted(waiting) }
        let permission = try XCTUnwrap(f.media.permissionTask)
        changeThreadAndReturn()
        await permission.value
        XCTAssertEqual(f.started, 0)
        XCTAssertFalse(f.media.recordingNote)
        XCTAssertFalse(waiting.matches(f.bus, generation: f.media.generation))

        for finishByButton in [false, true] {
            let request = try f.request()
            f.granted(request)
            f.speak()
            XCTAssertTrue(f.media.recordingNote)
            changeThreadAndReturn() // No microphone callbacks during the change.
            if finishByButton {
                f.media.stopNote(send: true)
            } else {
                f.media.record(f.voice)
                XCTAssertFalse(f.media.recordingNote, "Discard before accepting the next sample")
                f.media.stopNote(send: true)
            }
            XCTAssertFalse(f.media.recordingNote)
            XCTAssertFalse(f.bus.media.capturing)
            XCTAssertTrue(f.media.note.samples.isEmpty)
            XCTAssertNil(f.media.noteTarget)
            XCTAssertNil(f.media.noteTask)
            XCTAssertTrue(f.posted.isEmpty)
        }
        f.granted(try f.request())
        f.speak()
        f.media.stopNote(send: true)
        let fresh = try XCTUnwrap(f.media.noteTask)
        await fresh.value
        XCTAssertEqual(f.posted.count, 1)
        changeThreadAndReturn()
        f.media.stopNote(send: true)
        XCTAssertNil(f.media.noteTask)
        XCTAssertEqual(f.posted.count, 1)
    }

    @MainActor func testQueuedNoteCannotFollowARoundTripThroughAnotherChat() async throws {
        let f = try NoteRoom()
        defer { f.close() }
        f.granted(try f.request())
        f.speak()
        f.media.stopNote(send: true)
        let queued = try XCTUnwrap(f.media.noteTask)
        let original = f.bus.link.selectionID
        f.bus.link.selectionID = UUID()
        f.bus.link.selectionID = original
        await queued.value
        XCTAssertTrue(f.posted.isEmpty)
        XCTAssertNil(f.media.noteTask)
        f.granted(try f.request())
        f.speak()
        f.media.stopNote(send: true)
        let fresh = try XCTUnwrap(f.media.noteTask)
        await fresh.value
        XCTAssertEqual(f.posted.count, 1)
    }

    @MainActor func testHidingTheComposerRevokesEvenAnUploadWaitingToWrite() async throws {
        let f = try NoteRoom()
        defer { f.close() }
        var attempted = false
        f.bus.linkAudio.sendNote = { [weak f] _, _, allowed in
            guard let f else { return }
            f.bus.link.sending = true
            defer { f.bus.link.sending = false }
            attempted = true
            XCTAssertTrue(allowed())
            f.rightWidget()
            XCTAssertFalse(allowed())
        }
        f.granted(try f.request())
        f.speak()
        f.media.stopNote(send: true)
        let upload = try XCTUnwrap(f.media.noteTask)
        await upload.value
        XCTAssertTrue(attempted)
        XCTAssertTrue(f.posted.isEmpty)
    }

    @MainActor func testRecordingTakesPriorityOverFocusAndFitsNarrowPaneAtLargestText() throws {
        XCTAssertEqual(ConversationInput(focused: true, recording: false), .editing)
        XCTAssertEqual(ConversationInput(focused: false, recording: false), .idle)
        for focused in [false, true] {
            XCTAssertEqual(ConversationInput(focused: focused, recording: true), .recording)
        }
        let f = try NoteRoom()
        defer { f.close() }
        let target = try XCTUnwrap(f.room.draftDestination)
        f.room.editDraft("下書き", for: target)
        f.granted(try f.request())
        let layout = RoomPaneLayout(size: CGSize(width: 320, height: 320), room: f.room, largeText: true)
        let controls = VoiceNoteActions(seconds: 54, discard: {}, send: {})
            .environment(\.dynamicTypeSize, .accessibility5)
        let host = UIHostingController(rootView: controls)
        host.safeAreaRegions = []
        let width = layout.paneSize.width - 48
        let size = host.sizeThatFits(in: CGSize(width: width, height: 84))
        XCTAssertLessThanOrEqual(size.width, width + 0.5)
        XCTAssertGreaterThanOrEqual(size.width, 44 * 2 + 8 * 3 + 44)
        XCTAssertGreaterThanOrEqual(size.height, 44)
        XCTAssertLessThanOrEqual(size.height, 84)
        f.media.stopNote(send: false)
        XCTAssertEqual(f.room.draft(for: target)?.text, "下書き")
    }
}
#endif
