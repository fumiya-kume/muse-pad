#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

@MainActor private final class RegistrationSession: LinkVoiceSession {
    unowned let bus: RoomBus
    var closed = 0
    var discarded = 0
    init(_ bus: RoomBus) { self.bus = bus }
    func send(_ frame: Data) { XCTFail("Unexpected microphone packet") }
    func interrupt() { XCTFail("Unexpected interruption") }
    func discardInput() { discarded += 1 }
    func close() {
        closed += 1
        // The transport releases its chat synchronously on close.
        bus.link.activeChat = nil
    }
}

final class MediaRegistrationTests: XCTestCase {
    @MainActor private func room(_ path: URL) throws -> (RoomBus, MuseMedia, MediaChoices) {
        let bus = RoomBus()
        let owner = UUID().uuidString
        let media = MuseMedia(bus: bus, storage: MediaStorage(container: path))
        var saved = MediaChoices()
        saved.method = .text
        saved.personalText = "Sample phrase"
        saved.allowVolume = true
        try media.storage.save(saved, owner: owner)
        bus.retain(media)
        media.bind()
        media.registerCommands()
        bus.link.owner = owner
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, authorized: true, linked: true, ready: true, owner: owner))
        return (bus, media, saved)
    }

    @MainActor func testUnverifiedOwnerCannotMountOrOverwritePreferences() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, saved) = try room(path)
        let owner = try XCTUnwrap(bus.link.owner)
        bus.conditions.modal = true
        bus.registeredTraining = ["wakeword.status"]
        for access in [LinkVaultAccess.checking, .corrupt, .locked] {
            bus.link.vaultAccess = access
            media.reconcile(bus.conditions)
            XCTAssertNil(media.owner)
            XCTAssertFalse(media.canPractice)
            XCTAssertFalse(media.canCall)
            XCTAssertFalse(media.music.hasCurrentOwner)
            XCTAssertFalse(media.save(MediaChoices(), recover: true))
            XCTAssertThrowsError(try media.authorizedCommand())
            XCTAssertTrue(bus.availableTraining().isEmpty)
            XCTAssertFalse(bus.canRefreshTraining)
            XCTAssertEqual(try media.storage.read(owner: owner), saved)
        }
        // A verified offline owner may practice. A stale ready bit in the
        // last frame cannot open a remote call before connectivity returns.
        bus.link.status = .offline
        bus.link.vaultAccess = .ready
        XCTAssertEqual(media.choices, saved)
        XCTAssertTrue(media.canPractice)
        XCTAssertFalse(media.canCall)
        XCTAssertThrowsError(try media.authorizedCommand())
        bus.conditions.modal = false
        XCTAssertFalse(media.canCall)
        bus.link.status = .ready
        XCTAssertTrue(media.canCall)
        XCTAssertNoThrow(try media.authorizedCommand())
    }

    @MainActor func testServiceOutageKeepsLocalPracticeButCannotStartAConversationOrRecord() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, saved) = try room(path)
        let owner = try XCTUnwrap(bus.link.owner)
        bus.conditions.modal = true
        bus.link.vaultAccess = .ready
        let epoch = media.generation
        var requests = 0
        bus.reconnect = { requests += 1 }
        for status in [LinkStatus.serviceUnavailable, .reconnecting, .offline, .serviceUnavailable] {
            bus.link.status = status
            var state = bus.conditions
            state.ready = false
            bus.update(state)
            XCTAssertEqual(media.owner, owner)
            XCTAssertEqual(media.generation, epoch)
            XCTAssertTrue(media.canPractice)
            XCTAssertFalse(media.canCall)
            XCTAssertFalse(media.canListen)
            XCTAssertEqual(media.choices, saved)
            XCTAssertEqual(try media.storage.read(owner: owner), saved)
            XCTAssertThrowsError(try media.authorizedCommand())
        }
        bus.conditions.modal = false
        media.tap()
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(media.permissionWaiting)
        XCTAssertNil(media.call)
        XCTAssertFalse(media.device.capturing)
        bus.link.status = .ready
        bus.conditions.ready = true
        XCTAssertTrue(media.canCall)
        XCTAssertNil(media.call)
        XCTAssertFalse(media.device.capturing)
        bus.link.status = .unavailable
        XCTAssertNil(media.owner)
        XCTAssertFalse(media.canPractice)
        XCTAssertEqual(try media.storage.read(owner: owner), saved)
        bus.update(RoomConditions())
    }

    @MainActor func testImmediateRetirementDropsPrivateResultsAndClosesOnceBeforeReconciliation() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, saved) = try room(path)
        bus.link.vaultAccess = .ready
        let status = try XCTUnwrap(bus.commands["wakeword.status"])
        for access in [LinkVaultAccess.checking, .locked, .corrupt] {
            let response = try await status.prepare([:])
            defer { response.finish() }
            XCTAssertTrue(response.authorized)
            let original = media.generation
            let call = LiveAudioCall(origin: .wake, video: false, now: media.now, chat: "Main",
                                     previous: [], wait: .standard)
            let wire = RegistrationSession(bus)
            call.session = wire
            call.ready = true
            media.call = call
            bus.link.activeChat = call.chat
            bus.media.phase = .listen
            bus.media.capturing = true
            call.pacer.add([Int16](repeating: 321, count: 480))
            media.event(.response(id: "one", text: "Sample", final: true), for: call)
            XCTAssertFalse(bus.lines.isEmpty)
            media.music.title = "Sample track"
            media.music.artist = "Sample artist"
            bus.media.playerTitle = "Sample track"
            let queue = media.music.queueRevision

            // Neither loss nor restoration needs a new SwiftUI frame.
            bus.link.vaultAccess = access
            XCTAssertNotNil(bus.link.owner)
            XCTAssertNil(media.owner)
            XCTAssertFalse(response.authorized)
            XCTAssertNotEqual(original, media.generation)
            XCTAssertNil(media.call)
            XCTAssertTrue(bus.lines.isEmpty)
            XCTAssertNil(bus.link.activeChat)
            XCTAssertFalse(bus.media.capturing)
            XCTAssertFalse(bus.media.wakeListening)
            XCTAssertEqual(call.pacer.count, 0)
            XCTAssertNil(media.music.title)
            XCTAssertNil(media.music.artist)
            XCTAssertNil(bus.media.playerTitle)
            XCTAssertNotEqual(media.music.queueRevision, queue)
            media.receive([Int16](repeating: 321, count: 480))
            bus.enforcePhonePriority()
            bus.link.vaultAccess = .ready
            media.event(.ready, for: call)
            media.event(.response(id: "two", text: "Stale", final: true), for: call)
            XCTAssertFalse(response.authorized)
            XCTAssertEqual(wire.closed, 1)
            XCTAssertEqual(wire.discarded, 1)
            XCTAssertEqual(media.choices, saved)
            XCTAssertNil(media.call)
            XCTAssertFalse(bus.media.capturing)
            XCTAssertTrue(bus.lines.isEmpty)
        }
    }

    @MainActor func testSystemLockCancelsPracticeAndPendingPermissionBeforeVaultStatusChanges() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, saved) = try room(path)
        bus.conditions.modal = true
        bus.link.vaultAccess = .ready
        XCTAssertTrue(media.canPractice)
        let phrase = try XCTUnwrap(WakeLabel("練習", reading: "れんしゅう"))
        media.practice = LocalPractice(label: phrase)
        media.practicing = true
        media.practiceDeadline = media.now + 90
        for _ in 0..<3 { _ = media.practiceSample.append([Int16](repeating: 600, count: 480)) }
        XCTAssertTrue(media.practiceSample.detecting)
        let generation = media.generation
        media.protectionChanged(locked: true)
        XCTAssertFalse(media.canPractice)
        XCTAssertNil(media.practice)
        XCTAssertFalse(media.practicing)
        XCTAssertFalse(media.practiceSample.detecting)
        XCTAssertNotEqual(media.generation, generation)
        bus.link.vaultAccess = .locked
        media.protectionChanged(locked: false)
        XCTAssertNil(media.owner)
        bus.link.vaultAccess = .ready
        XCTAssertEqual(media.choices, saved)
        XCTAssertNil(media.practice)
        XCTAssertFalse(media.device.capturing)

        var callbacks = 0
        // Exercise the deferred continuation without asking for OS access.
        media.requestAccess(microphone: false, transcription: false) { callbacks += 1 }
        let pending = media.permissionID
        XCTAssertTrue(media.permissionWaiting)
        bus.link.vaultAccess = .checking
        bus.link.vaultAccess = .ready
        await Task.yield()
        XCTAssertNotEqual(media.permissionID, pending)
        XCTAssertFalse(media.permissionWaiting)
        XCTAssertEqual(callbacks, 0)
        XCTAssertFalse(bus.media.capturing)
    }

    @MainActor func testNeitherActiveNorQueuedVoiceNoteSurvivesLossOfRegistration() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, _) = try room(path)
        bus.link.vaultAccess = .ready
        bus.panel = .chat
        let owner = try XCTUnwrap(bus.link.owner)
        var sent = 0
        bus.linkAudio.sendNote = { _, _, _ in sent += 1 }
        for queued in [false, true] {
            let target = VoiceNoteDestination(owner: owner, bus: bus, generation: media.generation)
            XCTAssertTrue(target.matches(bus, generation: media.generation))
            media.noteTarget = target
            media.recordingNote = true
            bus.media.noteRecording = true
            for _ in 0..<5 { _ = media.note.append([Int16](repeating: 600, count: 480)) }
            XCTAssertTrue(media.note.spoke)
            if queued { media.stopNote(send: true) }
            let preparation = media.noteTask
            XCTAssertEqual(preparation != nil, queued)
            bus.link.vaultAccess = .corrupt
            XCTAssertNil(media.noteTask)
            XCTAssertFalse(media.recordingNote)
            XCTAssertFalse(bus.media.noteRecording)
            XCTAssertTrue(media.note.samples.isEmpty)
            XCTAssertNil(media.noteTarget)
            XCTAssertFalse(target.matches(bus, generation: target.generation))
            bus.link.vaultAccess = .ready
            await preparation?.value
            XCTAssertFalse(target.matches(bus, generation: media.generation))
            XCTAssertEqual(sent, 0)
        }
    }
}
#endif

#if os(iOS)
extension MediaRegistrationTests {
    @MainActor func testEndingPendingAccessRetiresBothTheRequestAndConcurrentStart() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, _) = try room(path)
        defer { bus.update(RoomConditions()) }
        bus.link.vaultAccess = .ready
        var started = [String]()
        media.requestAccess(microphone: false, transcription: false) { started.append("first") }
        let ticket = media.permissionID
        media.requestAccess(microphone: false, transcription: false) { started.append("second") }
        XCTAssertEqual(media.permissionID, ticket)
        XCTAssertTrue(media.permissionWaiting)
        media.endTapped()
        XCTAssertFalse(media.permissionWaiting)
        XCTAssertNotEqual(media.permissionID, ticket)
        await Task.yield()
        XCTAssertTrue(started.isEmpty)
        XCTAssertFalse(media.device.capturing)
        XCTAssertNil(media.call)
    }

    @MainActor func testPrivatePracticeRejectsExternalSoundsAsBusyBeforeDownloading() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, _) = try room(path)
        defer { bus.update(RoomConditions()) }
        bus.conditions.modal = true
        bus.link.vaultAccess = .ready
        media.practice = LocalPractice(label: try XCTUnwrap(WakeLabel("練習", reading: "れんしゅう")))
        media.practiceDeadline = media.now + 90
        var downloads = 0
        bus.download = { _, _ in downloads += 1; return Data() }
        for key in ["sound.play", "sound.speak", "muserooms.call"] {
            let command = try XCTUnwrap(bus.commands[key])
            do {
                let response = try await command.prepare(["path": "test.mp3", "topic": "Practice"])
                response.finish()
                XCTFail("An external sound was accepted during private practice.")
            } catch let failure as RoomFailure {
                XCTAssertTrue(failure.reason.lowercased().contains("busy"), failure.reason)
            }
        }
        XCTAssertEqual(downloads, 0)
        XCTAssertNotNil(media.practice)
        XCTAssertNil(media.sound)
    }
}
#endif

#if os(iOS)
extension MediaRegistrationTests {
    @MainActor func testWakeDataRetriesWithoutChangingMethodOrBlockingManualCalls() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, saved) = try room(path)
        defer { bus.update(RoomConditions()) }
        let owner = try XCTUnwrap(bus.link.owner)
        bus.link.vaultAccess = .ready
        let failed = media.now
        media.damaged = true
        let first = try XCTUnwrap(media.wakeReload.next)
        XCTAssertEqual(first, failed + 5, accuracy: 0.1)
        XCTAssertTrue(bus.media.wakeUnavailable)
        XCTAssertTrue(media.canCall)
        XCTAssertFalse(media.canListen)
        try media.storage.erase()
        media.retryWakeData(at: first)
        XCTAssertEqual(media.wakeReload.next, first + 60)
        XCTAssertTrue(media.damaged)
        XCTAssertEqual(media.choices.method, .text)
        try media.storage.save(saved, owner: owner)
        media.retryWakeData(at: first + 59.9)
        XCTAssertTrue(media.damaged)
        media.retryWakeData(at: first + 60)
        XCTAssertFalse(media.damaged)
        XCTAssertNil(media.wakeReload.next)
        XCTAssertFalse(bus.media.wakeUnavailable)
        XCTAssertEqual(media.choices, saved)
        XCTAssertFalse(media.device.capturing)
        XCTAssertNil(media.call)
    }
}
#endif

#if os(iOS)
extension MediaRegistrationTests {
    @MainActor func testInterruptedShortcutReplacementRetainsTheLastCommittedBookOnRelaunch() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let original = MediaStorage(container: path)
        var before = MediaChoices()
        for name in ["one", "two", "three"] {
            _ = try before.shortcuts.register(name, rules: [["command": "media.next"]], widgets: [])
        }
        try original.save(before, owner: "sample")
        var updated = before
        _ = try updated.shortcuts.register("two", rules: [["command": "media.pause"]], widgets: [])
        let interrupted = MediaStorage(container: path, commit: { bytes, url in
            // Simulate an interrupted staging write, before atomic replacement.
            try bytes.prefix(20).write(to: url.appendingPathExtension("partial"))
            throw LinkFailure.storage
        })
        XCTAssertThrowsError(try interrupted.save(updated, owner: "sample"))
        let reopened = MediaStorage(container: path)
        XCTAssertEqual(try reopened.read(owner: "sample"), before)
        try reopened.save(updated, owner: "sample")
        XCTAssertEqual(try reopened.read(owner: "sample"), updated)
        XCTAssertEqual(updated.shortcuts.saved.map(\.phrase), ["one", "two", "three"])
    }
}
#endif
