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

extension ShortcutCompletionTests {
    func testRemoteIntentCountsOnlyTheRequestAfterARecognizedWake() {
        let phrase = "Set the volume to sixty percent"
        let normalized = SpokenText.key(phrase)
        XCTAssertEqual(normalized.count, 26)
        for wake in ["", "Hey Muse, ", "Muse, ", "ねえミューズ、", "ミューズ", "ねえ Muse, ",
                     "ヘイ Muse、", "你好 Muse, ", "嘿 Muse，", "你好缪斯，", "你好繆斯，", "缪斯，请", "繆斯，請"] {
            XCTAssertEqual(QuickBook.key(wake + phrase), normalized, wake)
            XCTAssertEqual(QuickBook.key(wake + phrase + " here").count, 30, wake)
            XCTAssertEqual(QuickBook.key(wake + phrase + " there").count, 31, wake)
        }
        for empty in ["", "。。。", "Hey Muse", "Muse, please", "ねえ Muse、", "ミューズお願いします",
                      "你好缪斯，请", "你好繆斯，請", "缪斯", "繆斯"] {
            XCTAssertTrue(QuickBook.key(empty).isEmpty, empty)
        }
        XCTAssertEqual(QuickBook.key("MusePad"), "musepad")
        XCTAssertEqual(QuickBook.key("heymusenext"), "heymusenext")
        XCTAssertEqual(QuickBook.key("ねえ Muse, Show Please"), "showplease")
    }

    #if os(iOS)
    @MainActor func testRegisteredVolumeReceiptCanFinishTheSameRequestWithOrWithoutAWake() async throws {
        let previous = UserDefaults.standard.object(forKey: "voice.gain")
        defer { UserDefaults.standard.set(previous, forKey: "voice.gain") }
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        let media = MuseMedia(bus: bus)
        media.registerCommands()
        let volume = try XCTUnwrap(bus.commands["audio.set_volume"])
        let input: RoomCommand.Object = ["percent": 60]
        media.choices.allowVolume = true
        for wake in ["", "ねえ Muse, ", "你好缪斯，", "繆斯，請"] {
            let run = try self.wake(media)
            media.volume = 35
            bus.media.deferringCard = true
            let phrase = wake + "Set the volume to sixty percent"
            let before = media.now
            media.event(.transcript(id: "first", text: phrase), for: run)
            let deadline = try XCTUnwrap(run.intentUntil, phrase)
            let deferred = try XCTUnwrap(run.deferredUntil, phrase)
            XCTAssertGreaterThanOrEqual(deadline, before + 10)
            XCTAssertLessThanOrEqual(deadline, media.now + 10)
            XCTAssertEqual(deadline - deferred, 6.5, accuracy: 0.00001)
            XCTAssertTrue(bus.media.deferringCard)
            let deliver = try XCTUnwrap(media.observeRemoteAction(volume.name, input: input))
            let actual = try await volume.run(input)
            XCTAssertEqual(actual["percent"] as? Int, 60)
            XCTAssertEqual(actual["level"] as? Int, 60)
            XCTAssertEqual(actual["max_level"] as? Int, 100)
            XCTAssertEqual(media.volume, 60)
            let receipt = try XCTUnwrap(ShortcutCompletion.localReceipt(volume.name, arguments: input, result: actual))
            deliver(receipt)
            XCTAssertNil(media.call, phrase)
            XCTAssertFalse(bus.media.deferringCard)
            XCTAssertTrue(bus.lines.isEmpty)
        }
    }

    @MainActor func testEmptyLongQuotedOrQuestionTurnsCannotAcceptEarlyOrLateSuccess() throws {
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        let media = MuseMedia(bus: bus)
        media.choices.allowVolume = true
        let input: RoomCommand.Object = ["percent": 60]
        for phrase in ["Hey Muse", "ねえ Muse、", "ミューズお願いします", "你好缪斯，请", "你好繆斯，請", "。。。",
                       "ねえ Muse, Set the volume to sixty percent there",
                       "ねえ Muse, Set the volume to sixty percent?",
                       "你好 Muse, “Set the volume to sixty percent”", "缪斯，为什么调高音量", "繆斯，「調低音量」"] {
            for early in [true, false] {
                let run = try wake(media)
                let receipt = try XCTUnwrap(media.observeRemoteAction("audio.set_volume", input: input))
                if early { receipt(input) }
                media.event(.transcript(id: "first", text: phrase), for: run)
                if !early { receipt(input) }
                XCTAssertTrue(media.call === run, phrase)
                XCTAssertNil(run.intentUntil, phrase)
                XCTAssertNil(media.observeRemoteAction("audio.set_volume", input: input), phrase)
                XCTAssertEqual(bus.lines.last?.text, phrase)
                media.finishCall(cue: false)
            }
        }
    }

    @MainActor func testMixedWakeDoesNotOutliveAnotherUtteranceReplyOrGrant() throws {
        enum Change: CaseIterable { case speech, reply, permission, destination }
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        let media = MuseMedia(bus: bus)
        media.choices.allowVolume = true
        let input: RoomCommand.Object = ["percent": 60]
        for change in Change.allCases {
            let run = try wake(media)
            media.event(.transcript(id: "first", text: "ねえ Muse, Set the volume to sixty percent"), for: run)
            XCTAssertNotNil(run.intentUntil)
            let receipt = try XCTUnwrap(media.observeRemoteAction("audio.set_volume", input: input))
            switch change {
            case .speech:
                media.event(.speechStarted, for: run)
                XCTAssertNil(run.intentUntil)
            case .reply:
                media.volume = 80
                media.device.gain = 0.8
                let audio = VoicePCM.bytes([Int16](repeating: 500, count: VoicePCM.block))
                media.play(audio, in: run) { _, done in done() }
                XCTAssertTrue(run.voiced)
                XCTAssertNil(run.intentUntil)
            case .permission:
                media.choices.allowVolume = false
                media.choices.allowVolume = true
            case .destination:
                bus.link.selection = "Other"
                bus.link.selection = "Main"
            }
            receipt(input)
            XCTAssertTrue(media.call === run, String(describing: change))
            XCTAssertNil(media.observeRemoteAction("audio.set_volume", input: input))
            media.finishCall(cue: false)
        }
    }
    #endif
}

#if os(iOS)
extension ShortcutCompletionTests {
    @MainActor func testThirtyCharacterWakeUsesTheReceiptInstantThroughTenSeconds() throws {
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        let media = MuseMedia(bus: bus)
        media.choices.allowVolume = true
        let input: RoomCommand.Object = ["percent": 60]
        for elapsed in [2.0, 3.5, 8.0, 10.0, 10.001] {
            let run = try wake(media)
            bus.media.deferringCard = true
            let request = "ねえ Muse, Set the volume to sixty percent here"
            media.event(.transcript(id: "first", text: request), for: run)
            let deadline = try XCTUnwrap(run.intentUntil)
            let deferred = try XCTUnwrap(run.deferredUntil)
            let received = deadline - (10 - elapsed)
            if received >= deferred { media.expand(run) }
            let deliver = try XCTUnwrap(media.observeRemoteAction("audio.set_volume", input: input,
                                                                  receiptTime: { received }))
            deliver(["percent": 59])
            XCTAssertTrue(media.call === run)
            deliver(input)
            if elapsed <= 10 {
                XCTAssertNil(media.call, "Elapsed \(elapsed)")
                XCTAssertTrue(bus.lines.isEmpty)
            } else {
                XCTAssertTrue(media.call === run)
                XCTAssertEqual(bus.lines.last?.text, request)
                media.finishCall(cue: false)
            }
        }
    }

    @MainActor func testMixedWakeChecksAgeOfASuccessThatPrecededTheCaption() throws {
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        let media = MuseMedia(bus: bus)
        media.choices.allowVolume = true
        let input: RoomCommand.Object = ["percent": 60]
        for recent in [true, false] {
            let run = try wake(media)
            let at = media.now - (recent ? 2 : 11)
            let deliver = try XCTUnwrap(media.observeRemoteAction("audio.set_volume", input: input,
                                                                  receiptTime: { at }))
            deliver(input)
            XCTAssertTrue(media.call === run)
            media.event(.transcript(id: "first", text: "ねえ Muse, Set the volume to sixty percent"), for: run)
            if recent {
                XCTAssertNil(media.call)
            } else {
                XCTAssertTrue(media.call === run)
                XCTAssertNotNil(run.intentUntil)
                media.finishCall(cue: false)
            }
        }
    }
}
#endif
