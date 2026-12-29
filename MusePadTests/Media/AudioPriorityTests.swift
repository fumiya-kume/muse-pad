#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

@MainActor private final class PrivacyTestCall: LinkVoiceSession {
    var discarded = 0
    var ended = 0
    var interrupts = 0
    func discardInput() { discarded += 1 }
    func send(_ frame: Data) { XCTFail("Unexpected input") }
    func close() { ended += 1 }
    func interrupt() { interrupts += 1 }
}

final class AudioPriorityTests: XCTestCase {
    @MainActor func testNoteCannotBeginAfterLosingChatOrOwner() async {
        let bus = RoomBus()
        let id = UUID()
        let target = VoiceNoteDestination(owner: "scope", bus: bus, generation: id)
        bus.panel = .chat
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.link.owner = "scope"
        bus.update(RoomConditions(owner: "scope"))
        XCTAssertTrue(target.matches(bus, generation: id))
        bus.panel = .center
        XCTAssertFalse(target.matches(bus, generation: id))
        bus.panel = .chat
        bus.link.selection = "other"
        XCTAssertFalse(target.matches(bus, generation: id))
        bus.link.selection = "Main"
        bus.link.owner = "replacement"
        XCTAssertFalse(target.matches(bus, generation: id))
        bus.link.owner = "scope"
        XCTAssertFalse(target.matches(bus, generation: UUID()))
        bus.trainingVisible = true
        XCTAssertFalse(target.matches(bus, generation: id))
        bus.trainingVisible = false
        bus.presenceAllowed = false
        XCTAssertFalse(target.matches(bus, generation: id))
        bus.presenceAllowed = true
        XCTAssertFalse(target.matches(bus, generation: id))
        bus.link.selection = "Other"
        bus.link.selectionID = UUID()
        let fresh = VoiceNoteDestination(owner: "scope", bus: bus, generation: id)
        XCTAssertTrue(fresh.matches(bus, generation: id))
        bus.link.selectionID = UUID()
        XCTAssertFalse(fresh.matches(bus, generation: id))
        bus.link.selectionID = fresh.thread
        bus.link.chatGeneration &+= 1
        XCTAssertFalse(fresh.matches(bus, generation: id))
    }

    @MainActor func testPrivatePromptFlushesBothInputQueuesWithoutInterruptingReply() async {
        for video in [true, false] {
            let bus = RoomBus()
            let media = MuseMedia(bus: bus)
            let run = LiveAudioCall(origin: .wake, video: video, now: 0, chat: "Main", previous: [], wait: .standard)
            let wire = PrivacyTestCall()
            media.call = run
            run.session = wire
            run.preRoll = true
            let sample = [Int16](repeating: 650, count: 480)
            run.pacer.add(sample)
            media.synchronizePrivacy(run, held: true)
            media.synchronizePrivacy(run, held: true)
            XCTAssertEqual(wire.discarded, 1)
            XCTAssertFalse(run.preRoll)
            media.microphone(sample, in: run)
            XCTAssertEqual(run.pacer.count, 0)
            media.synchronizePrivacy(run, held: false)
            XCTAssertEqual(wire.discarded, 2)
            XCTAssertEqual(wire.interrupts, 0)
            XCTAssertEqual(wire.ended, 0)
            XCTAssertEqual(run.pacer.packet(now: 1), Data(count: 1_920))
        }
    }

    @MainActor func testClosingGuardDoesNotReportFailureOrPreventAnExplicitCall() {
        let bus = RoomBus()
        let media = MuseMedia(bus: bus)
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.link.owner = "scope"
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: "scope"))
        media.owner = "scope"
        media.bind()
        var warnings = [String]()
        bus.notify = { warnings.append($0) }
        bus.linkAudio.wakeClosing(true)
        XCTAssertTrue(media.waitingForClose)
        XCTAssertFalse(media.cleanupPending)
        XCTAssertTrue(media.canCall)
        XCTAssertTrue(warnings.isEmpty)
        bus.linkAudio.wakeClosing(false)
        XCTAssertFalse(media.waitingForClose)
        XCTAssertTrue(warnings.isEmpty)
        bus.linkAudio.wakeClosing(true)
        bus.linkAudio.wakePaused(true)
        bus.linkAudio.wakeClosing(false)
        XCTAssertTrue(media.cleanupPending)
        XCTAssertTrue(media.canCall)
        XCTAssertEqual(warnings.count, 1)
        bus.link.owner = "different"
        XCTAssertFalse(media.canCall)
    }

    @MainActor func testPhoneRevokesBeforeViewRefresh() async {
        let bus = RoomBus()
        let media = MuseMedia(bus: bus)
        media.bind()
        let wire = PrivacyTestCall()
        let call = LiveAudioCall(origin: .tap, video: false, now: 0, chat: "Main", previous: [], wait: .standard)
        media.call = call
        call.session = wire
        media.permissionWaiting = true
        let pending = media.permissionID
        bus.phoneBusy = true
        bus.enforcePhonePriority()
        XCTAssertEqual(wire.ended, 1)
        XCTAssertNil(media.call)
        XCTAssertFalse(media.permissionWaiting)
        XCTAssertNotEqual(media.permissionID, pending)
        XCTAssertFalse(bus.media.capturing)
    }

    func testPhonePauseRequiresOwnedAuthorizedPlayingItemAndUnchangedPosition() throws {
        let owner = UUID()
        let queue = UUID()
        func receipt(_ owned: Bool, _ permitted: Bool, _ playing: Bool) -> MusicPauseReceipt? {
            MusicPauseReceipt(owner: owner, queue: queue, song: 71, index: 1, position: 50,
                              owned: owned, permitted: permitted, playing: playing, now: 0)
        }
        XCTAssertNil(receipt(false, true, true))
        XCTAssertNil(receipt(true, false, true))
        XCTAssertNil(receipt(true, true, false))
        let pause = try XCTUnwrap(receipt(true, true, true))
        XCTAssertTrue(pause.matches(owner: owner, queue: queue, song: 71, index: 1, position: 50.05))
        XCTAssertFalse(pause.matches(owner: owner, queue: UUID(), song: 71, index: 1, position: 50))
        XCTAssertFalse(pause.matches(owner: owner, queue: queue, song: 72, index: 1, position: 50))
        XCTAssertFalse(pause.matches(owner: owner, queue: queue, song: 71, index: 1, position: 64))
        XCTAssertFalse(pause.matches(owner: UUID(), queue: queue, song: 71, index: 1, position: 50))
    }
}
#endif
