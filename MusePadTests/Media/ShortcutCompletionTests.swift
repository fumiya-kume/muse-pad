import Foundation
import XCTest
@testable import MusePad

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
    @MainActor private func wake(_ media: MuseMedia) -> LiveAudioCall {
        media.bus.link.vaultAccess = .ready
        media.bus.link.owner = "owner"
        media.bus.link.status = .ready
        media.bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: "owner"))
        media.owner = "owner"
        let call = LiveAudioCall(origin: .wake, video: false, now: media.now, chat: "Main", previous: [], wait: .standard)
        call.allowShortcuts = true
        call.speechStarts = 1
        media.call = call
        return call
    }

    @MainActor func testACompletionIsBoundToOneCallPairingAndUtterance() async throws {
        let bus = RoomBus()
        let media = MuseMedia(bus: bus)
        let first = wake(media)
        let obsolete = try XCTUnwrap(media.observeRemoteAction("media.next", input: [:]))
        media.finishCall(cue: false)
        let second = wake(media)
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
        let last = wake(media)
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
        let media = MuseMedia(bus: bus)
        let call = wake(media)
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
    #endif
}
