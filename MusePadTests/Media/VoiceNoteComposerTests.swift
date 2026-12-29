#if os(iOS)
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
        return VoiceNoteDestination(owner: owner, bus: bus, generation: media.generation, composer: composer)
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
}

final class VoiceNoteComposerTests: XCTestCase {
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
