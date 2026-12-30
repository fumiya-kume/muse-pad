import Foundation
import XCTest
@testable import MusePad

#if os(iOS)
@MainActor private final class ShortcutClosingSession: LinkVoiceSession {
    let onClose: @MainActor () -> Void
    init(_ onClose: @escaping @MainActor () -> Void) { self.onClose = onClose }
    func close() { onClose() }
    func send(_ frame: Data) { XCTFail("Unexpected capture") }
    func interrupt() {}
}
#endif

final class ShortcutCompletionTests: XCTestCase {
    func testQueriesFailedControlsAndMismatchesDoNotCount() {
        XCTAssertNil(ShortcutCompletion("media.queue", arguments: [:], result: ["available": true]))
        XCTAssertNil(ShortcutCompletion("media.now_playing", arguments: [:], result: ["state": "playing"]))
        XCTAssertNil(ShortcutCompletion("media.show_queue", arguments: [:], result: ["available": false]))
        XCTAssertNil(ShortcutCompletion("widget.hide", arguments: [:], result: ["hidden": false]))
        XCTAssertNil(ShortcutCompletion("media.next", arguments: [:], result: ["already_done": true]))
        XCTAssertNil(ShortcutCompletion("audio.set_volume", arguments: ["percent": 50], result: ["percent": 51]))
        XCTAssertNil(ShortcutCompletion("media.play_item", arguments: ["index": 2], result: ["index": 1, "result": "sent"]))
        XCTAssertNotNil(ShortcutCompletion("media.play_item", arguments: ["index": 2], result: ["index": 2, "result": "sent"]))
        XCTAssertNotNil(ShortcutCompletion("widget.hide", arguments: [:], result: ["hidden": true]))
    }

    func testSoftenersDoNotRepeatASuccessfulMusicChange() throws {
        let book = QuickBook()
        let requests: [(String, SpokenAction)] = [
            ("ちょっと次の曲にして", .next), ("少し前の曲にして", .previous),
            ("音楽ちょっと止めて", .pause), ("play music a bit", .play),
            ("ちょっと最初から", .restart), ("ちょっと再生リストを見せて", .queue)
        ]
        for (phrase, action) in requests {
            let steps = try XCTUnwrap(book.match(phrase, widget: { _ in nil }))
            XCTAssertEqual(steps, [QuickStep(action: action)], phrase)
            let result: RoomCommand.Object = action == .queue ? ["result": "shown", "count": 4] : ["result": "sent"]
            var receipts = ExecutedShortcuts()
            receipts.add(try XCTUnwrap(ShortcutCompletion(action.rawValue, arguments: [:], result: result)), now: 1)
            XCTAssertTrue(receipts.remaining(steps, now: 2).isEmpty, phrase)
            XCTAssertEqual(receipts.remaining(steps + steps, now: 2), steps, phrase)
        }
        XCTAssertEqual(book.match("音量を少し下げて", widget: { _ in nil }),
                       [QuickStep(action: .quieter, small: true)])
        XCTAssertEqual(book.match("ちょっと画面を明るくして", widget: { _ in nil }),
                       [QuickStep(action: .brighter, small: true)])
    }

    func testOnlyExactCompletedStepsAreRemovedOnceAndInOrder() throws {
        let actions: [QuickStep] = [.init(action: .next), .init(action: .brightness, percent: 42),
                                    .init(action: .next), .init(action: .show, name: "Sky"),
                                    .init(action: .brightness, percent: 51)]
        var done = ExecutedShortcuts()
        done.add(try XCTUnwrap(ShortcutCompletion("media.next", arguments: [:], result: ["result": "sent"])), now: 1)
        done.add(try XCTUnwrap(ShortcutCompletion("display.set_brightness", arguments: ["percent": 51],
                                                result: ["percent": 51])), now: 1)
        XCTAssertEqual(done.remaining(actions, now: 2), Array(actions[1...3]))
        done.add(try XCTUnwrap(ShortcutCompletion("widget.show", arguments: ["name": "Sky"],
                                                result: ["showing": "Sky", "seconds": 30])), now: 1)
        XCTAssertEqual(done.remaining(actions, now: 2), Array(actions[1...3]))
        done.add(try XCTUnwrap(ShortcutCompletion("widget.show", arguments: ["name": "Sky", "minutes": 1],
                                                result: ["showing": "Sky", "seconds": 60])), now: 1)
        XCTAssertEqual(done.remaining(actions, now: 11), Array(actions[1...2]))
        XCTAssertFalse(done.hasSuccess(now: 11.01))
        XCTAssertEqual(done.remaining(actions, now: 11.01), actions)
    }

    #if os(iOS)
    @MainActor private func wake(_ media: MuseMedia) throws -> LiveAudioCall {
        let bus = try XCTUnwrap(media.bus)
        bus.link.vaultAccess = .ready
        bus.link.owner = "owner"
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: "owner"))
        media.owner = "owner"
        let call = LiveAudioCall(origin: .wake, video: false, now: media.now, chat: "Main", previous: [], wait: .standard)
        call.allowShortcuts = true
        call.speechStarts = 1
        media.call = call
        return call
    }

    @MainActor func testACompletionIsBoundToOneCallPairingAndUtterance() async throws {
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        let media = MuseMedia(bus: bus)
        let first = try wake(media)
        let obsolete = try XCTUnwrap(media.observeRemoteAction("media.next", input: [:]))
        media.finishCall(cue: false)
        let second = try wake(media)
        second.intentUntil = media.now + 8
        obsolete(["result": "sent"])
        XCTAssertTrue(media.call === second)
        XCTAssertFalse(first.remoteSuccess.hasSuccess(now: media.now))
        let paired = try XCTUnwrap(media.observeRemoteAction("media.next", input: [:]))
        bus.link.owner = "other"
        paired(["result": "sent"])
        XCTAssertTrue(media.call === second)
        bus.link.owner = "owner"
        let earlier = try XCTUnwrap(media.observeRemoteAction("media.next", input: [:]))
        second.speechStarts += 1
        earlier(["result": "sent"])
        XCTAssertTrue(media.call === second)
        media.finishCall(cue: false)
        let last = try wake(media)
        last.intentUntil = media.now + 8
        XCTAssertNil(media.observeRemoteAction("media.queue", input: [:]))
        media.observeRemoteAction("widget.hide", input: [:])?(["hidden": false])
        media.observeRemoteAction("media.show_queue", input: [:])?(["available": false])
        XCTAssertTrue(media.call === last)
        media.observeRemoteAction("widget.hide", input: [:])?(["hidden": true])
        XCTAssertNil(media.call)
    }

    @MainActor func testOneRemoteStepDoesNotDiscardTheRestOfTheSequence() async throws {
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        let media = MuseMedia(bus: bus)
        let call = try wake(media)
        var changes = [Int]()
        bus.setBrightness = { changes.append($0); return $0 }
        let steps: [RoomCommand.Object] = [10, 30, 20, 30, 50].map {
            ["command": "display.set_brightness", "params": ["percent": $0]]
        }
        _ = try media.choices.shortcuts.register("夕方の用意", rules: steps, widgets: [])
        media.observeRemoteAction("display.set_brightness", input: ["percent": 30])?(["percent": 30])
        media.ownerCaption("夕方の用意", id: "first", in: call)
        await media.pendingAction?.value
        XCTAssertEqual(changes, [10, 20, 30, 50])
        XCTAssertNil(media.call)
    }

    @MainActor private func repeatedSteps(_ media: MuseMedia) throws {
        let steps: [RoomCommand.Object] = [10, 30, 30, 20].map {
            ["command": "display.set_brightness", "params": ["percent": $0]]
        }
        _ = try media.choices.shortcuts.register("夕方の用意", rules: steps, widgets: [])
    }

    @MainActor func testOnlyAConnectionClosingOnTheSameDestinationCanCompleteRepeatedSteps() async throws {
        enum Change: CaseIterable { case same, nextChat, roundTrip, sameNameOtherThread, repair, reconnect }
        for change in Change.allCases {
            let bus = RoomBus()
            defer { withExtendedLifetime(bus) {} }
            let media = MuseMedia(bus: bus)
            let call = try wake(media)
            bus.link.activeChat = "Main"
            var changes = [Int]()
            bus.setBrightness = { changes.append($0); return $0 }
            try repeatedSteps(media)
            call.session = ShortcutClosingSession { [weak bus] in
                guard let bus else { return XCTFail("The test room must stay live while closing the call") }
                bus.link.activeChat = nil
                switch change {
                case .same: break
                case .nextChat: bus.link.selection = "Other"
                case .roundTrip: bus.link.selection = "Other"; bus.link.selection = "Main"
                case .sameNameOtherThread: bus.link.selectionID = UUID(); bus.link.selectionID = nil
                case .repair: bus.link.chatGeneration &+= 1
                case .reconnect: bus.link.status = .reconnecting; bus.link.status = .ready
                }
            }
            media.ownerCaption("夕方の用意。", id: "first", in: call)
            await media.pendingAction?.value
            XCTAssertEqual(changes, change == .same ? [10, 30, 30, 20] : [10], String(describing: change))
            XCTAssertNil(media.pendingAction)
            XCTAssertNil(media.call)
        }
    }

    @MainActor func testUnstartedStepsRetireOnCancellationOrAChangedAndRestoredDecision() async throws {
        enum Change: CaseIterable {
            case canceled, replacedCall, presence, destination, ownerGeneration, playback, volume
            case brightness, master, disabled, removed, listening
        }
        for change in Change.allCases {
            let bus = RoomBus()
            defer { withExtendedLifetime(bus) {} }
            let media = MuseMedia(bus: bus)
            let call = try wake(media)
            var changes = [Int]()
            bus.setBrightness = { changes.append($0); return $0 }
            media.choices.allowVolume = true
            media.choices.controlMusic = true
            media.choices.enabled = true
            try repeatedSteps(media)
            media.ownerCaption("夕方の用意", id: "first", in: call)
            let action = try XCTUnwrap(media.pendingAction)
            switch change {
            case .canceled: action.cancel()
            case .replacedCall: _ = try wake(media)
            case .presence: bus.presenceAllowed = false; bus.presenceAllowed = true
            case .destination: bus.link.selectionID = UUID(); bus.link.selectionID = nil
            case .ownerGeneration: media.generation = UUID()
            case .playback: media.choices.controlMusic = false; media.choices.controlMusic = true
            case .volume: media.choices.allowVolume = false; media.choices.allowVolume = true
            case .brightness: bus.brightnessPermissionRevision &+= 2
            case .master: media.choices.shortcuts.enabled = false; media.choices.shortcuts.enabled = true
            case .disabled:
                media.choices.shortcuts.setEnabled(false, phrase: "夕方の用意")
                media.choices.shortcuts.setEnabled(true, phrase: "夕方の用意")
            case .removed: _ = try media.choices.shortcuts.remove("夕方の用意")
            case .listening: media.choices.enabled = false; media.choices.enabled = true
            }
            await action.value
            XCTAssertEqual(changes, [10], String(describing: change))
            XCTAssertNil(media.pendingAction)
            if change == .replacedCall { media.finishCall(cue: false) }
        }
    }

    @MainActor func testLateRemoteReceiptsAndQuestionCannotSilentlyFinishAShortRequest() throws {
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        let media = MuseMedia(bus: bus)
        let call = try wake(media)
        try repeatedSteps(media)
        var changes = [Int]()
        bus.setBrightness = { changes.append($0); return $0 }
        let completion = try XCTUnwrap(media.observeRemoteAction("display.set_brightness", input: ["percent": 30]))
        bus.brightnessPermissionRevision &+= 2
        completion(["percent": 30])
        XCTAssertFalse(call.remoteSuccess.hasSuccess(now: media.now))
        media.ownerCaption("夕方の用意？", id: "first", in: call)
        XCTAssertTrue(changes.isEmpty)
        XCTAssertNil(call.intentUntil)
        XCTAssertTrue(media.call === call)
        media.finishCall(cue: false)

        let changed = try wake(media)
        let stale = try XCTUnwrap(media.observeRemoteAction("media.next", input: [:]))
        bus.link.selectionID = UUID()
        bus.link.selectionID = nil
        stale(["result": "sent"])
        XCTAssertFalse(changed.remoteSuccess.hasSuccess(now: media.now))
        media.ownerCaption("夕方の用意", id: "first", in: changed)
        XCTAssertTrue(changes.isEmpty)
        XCTAssertTrue(media.call === changed)
        XCTAssertNil(changed.intentUntil)
        media.finishCall(cue: false)
    }
    #endif
}
