import Foundation
import XCTest
@testable import MusePad

final class MediaDisclosureTests: XCTestCase {
    func testReadAndControlPermissionsRemainSeparateThroughFinalDelivery() {
        var permissions = MusicPermissions()
        let queue = UUID()
        let names: RoomCommand.Object = ["title": "Sample", "artist": "Example"]
        let read = MusicDisclosure(command: "media.now_playing", result: names,
                                   permissions: permissions, queue: queue)
        let move = MusicDisclosure(command: "media.previous", result: ["result": "sent"],
                                   permissions: permissions, queue: queue)
        let labeled = MusicDisclosure(command: "media.next", result: names,
                                      permissions: permissions, queue: queue)
        func permitted(_ reply: MusicDisclosure, library: Bool = true, share: Bool = true,
                       control: Bool = true, connected: Bool = true) -> Bool {
            reply.permits(permissions, queue: queue, connected: connected, library: library,
                          sharing: share, playback: control)
        }
        XCTAssertTrue(permitted(read, control: false))
        XCTAssertTrue(permitted(move, share: false))
        XCTAssertFalse(permitted(labeled, share: false))
        XCTAssertFalse(permitted(labeled, control: false))
        XCTAssertTrue(permitted(labeled))
        for result in [read, move, labeled] {
            XCTAssertFalse(permitted(result, library: false))
            XCTAssertFalse(permitted(result, connected: false))
        }
        // Even after restoring the switch, the previous grant stays retired.
        permissions.change(connection: false, sharing: true, playback: false)
        permissions.change(connection: false, sharing: true, playback: false)
        XCTAssertFalse(permitted(read))
        XCTAssertFalse(permitted(labeled))
        XCTAssertTrue(permitted(move))
        permissions.change(connection: false, sharing: false, playback: true)
        XCTAssertFalse(permitted(move))
    }

    func testQueueReplacementInvalidatesRowsButNotAnExecutedSelection() {
        var permissions = MusicPermissions()
        let original = UUID()
        let rows = MusicDisclosure(command: "media.queue", result: ["available": true, "count": 12],
                                   permissions: permissions, queue: original)
        let selection = MusicDisclosure(command: "media.play_item", result: ["result": "sent", "index": 3],
                                        permissions: permissions, queue: original)
        func allows(_ response: MusicDisclosure, queue: UUID) -> Bool {
            response.permits(permissions, queue: queue, connected: true, library: true,
                             sharing: true, playback: true)
        }
        XCTAssertTrue(allows(rows, queue: original))
        XCTAssertFalse(allows(rows, queue: UUID()))
        XCTAssertTrue(allows(selection, queue: original))
        XCTAssertTrue(allows(selection, queue: UUID()))
        permissions.change(connection: true, sharing: false, playback: false)
        XCTAssertFalse(allows(rows, queue: original))
        XCTAssertFalse(allows(selection, queue: original))
    }

    #if os(iOS)
    @MainActor private func room(_ directory: URL, storage: MediaStorage? = nil) -> (RoomBus, MuseMedia) {
        let bus = RoomBus()
        let owner = UUID().uuidString
        bus.link.vaultAccess = .ready
        bus.link.owner = owner
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: owner))
        let media = MuseMedia(bus: bus, storage: storage ?? MediaStorage(container: directory))
        media.owner = owner
        bus.retain(media)
        media.bind()
        media.registerCommands()
        return (bus, media)
    }

    @MainActor func testDirectOwnerChangeClearsLocalPresentationAndRetiresTheQueue() {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media) = room(path)
        defer { withExtendedLifetime(bus) {} }
        let previous = media.music.queueRevision
        media.music.title = "Sample"
        media.music.artist = "Example"
        bus.media.playerTitle = "Sample"
        XCTAssertTrue(media.music.hasCurrentOwner)
        // Link publishes the new identity ahead of the conditions snapshot.
        let replacement = UUID().uuidString
        bus.link.owner = replacement
        XCTAssertFalse(media.music.hasCurrentOwner)
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: replacement))
        XCTAssertTrue(media.music.hasCurrentOwner)
        XCTAssertNil(media.music.title)
        XCTAssertNil(media.music.artist)
        XCTAssertNil(bus.media.playerTitle)
        XCTAssertNotEqual(media.music.queueRevision, previous)
        XCTAssertFalse(media.choices.musicConnected)
    }

    @MainActor func testSavedAndDeletedPhrasesProtectTheRightRevision() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media) = room(path)
        defer { withExtendedLifetime(bus) {} }
        let add = try XCTUnwrap(bus.commands["quick.add"])
        let list = try XCTUnwrap(bus.commands["quick.list"])
        let remove = try XCTUnwrap(bus.commands["quick.remove"])
        let created = try await add.prepare(["phrase": "遠い空", "steps": [["command": "media.next"]]])
        defer { created.finish() }
        XCTAssertTrue(created.isProtected && created.authorized)
        let snapshot = try await list.prepare([:])
        defer { snapshot.finish() }
        XCTAssertTrue(snapshot.isProtected && snapshot.authorized)
        let removed = try await remove.prepare(["phrase": "遠い空"])
        defer { removed.finish() }
        XCTAssertTrue(media.choices.shortcuts.saved.isEmpty)
        XCTAssertFalse(created.authorized)
        XCTAssertFalse(snapshot.authorized)
        XCTAssertTrue(removed.authorized)
        XCTAssertEqual(removed.payload["removed"] as? String, "遠い空")
        bus.link.owner = UUID().uuidString
        XCTAssertFalse(removed.authorized)
    }

    @MainActor func testJoinedWakeUsesOneSavedRowForReceiptsAndDeniedExecution() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media) = room(path)
        defer { withExtendedLifetime(bus) {} }
        let add = try XCTUnwrap(bus.commands["quick.add"])
        let list = try XCTUnwrap(bus.commands["quick.list"])
        let remove = try XCTUnwrap(bus.commands["quick.remove"])
        let first = try await add.prepare(["phrase": "次", "steps": [["command": "media.restart"]]])
        defer { first.finish() }
        let steps = [["command": "audio.volume_up"], ["command": "widget.hide"]]
        let replaced = try await add.run(["phrase": "ミューズ次", "steps": steps])
        XCTAssertFalse(first.authorized)
        XCTAssertEqual(replaced["steps"] as? Int, 2)
        let display = try XCTUnwrap(replaced["saved"] as? String)
        let snapshot = try await list.prepare([:])
        defer { snapshot.finish() }
        let rows = try XCTUnwrap(snapshot.payload["actions"] as? [RoomCommand.Object])
        XCTAssertEqual(rows.compactMap { $0["phrase"] as? String }, [display])
        let actions = try XCTUnwrap(rows.first?["steps"] as? [RoomCommand.Object])
        XCTAssertEqual(actions.compactMap { $0["command"] as? String }, ["audio.volume_up", "widget.hide"])

        var notices = [String]()
        var hidden = false
        bus.notify = { notices.append($0) }
        bus.hideWidget = { hidden = true; return true }
        let volume = media.volume
        XCTAssertTrue(media.canCall)
        XCTAssertFalse(media.choices.allowVolume)
        for phrase in ["ミューズ次", "次"] {
            XCTAssertFalse(media.tryShortcut(phrase, live: nil))
            XCTAssertEqual(notices.count, 1, phrase)
            notices.removeAll()
            XCTAssertEqual(media.volume, volume)
            XCTAssertFalse(hidden)
            XCTAssertNil(media.pendingAction)
        }
        let removed = try await remove.run(["phrase": "ミューズ次お願いします"])
        XCTAssertEqual(removed["removed"] as? String, display)
        XCTAssertFalse(snapshot.authorized)
        let empty = try await list.run([:])
        XCTAssertEqual((empty["actions"] as? [RoomCommand.Object])?.count, 0)
        XCTAssertEqual(media.choices.shortcuts.match("ミューズ次", widget: media.widgetForPhrase)?.first?.action, .next)
        do {
            _ = try await remove.run(["phrase": "次"])
            XCTFail("An already deleted phrase must be reported as missing.")
        } catch let failure as RoomFailure {
            XCTAssertEqual(failure.reason, "No matching saved phrase.")
        }
    }

    @MainActor func testLongerWidgetAliasCannotReplaceOrRemoveAShorterSavedRequest() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media) = room(path)
        defer { withExtendedLifetime(bus) {} }
        let add = try XCTUnwrap(bus.commands["quick.add"])
        let remove = try XCTUnwrap(bus.commands["quick.remove"])
        let short = "ニュースを出して"
        let long = "ミューズ" + short
        bus.widgets = [RoomWidget(id: "first", name: "News"),
                       RoomWidget(id: "second", name: "Digest", words: ["ミューズニュース"])]
        bus.resolveWidget = { $0 == "みゅーずにゅーす" ? "Digest" : nil }
        _ = try await add.run(["phrase": short, "steps": [["command": "media.pause"]]])
        _ = try await add.run(["phrase": long, "steps": [["command": "media.restart"]]])
        XCTAssertEqual(media.choices.shortcuts.saved.map(\.phrase), [short, long])
        let removed = try await remove.run(["phrase": long])
        XCTAssertEqual(removed["removed"] as? String, long)
        XCTAssertEqual(media.choices.shortcuts.match(long, widget: media.widgetForPhrase)?.first?.name, "Digest")
        do {
            _ = try await remove.run(["phrase": long])
            XCTFail("The shorter saved request belongs to a different name.")
        } catch let failure as RoomFailure {
            XCTAssertEqual(failure.reason, "No matching saved phrase.")
        }
        XCTAssertEqual(media.choices.shortcuts.saved.map(\.phrase), [short])
        XCTAssertEqual(media.choices.shortcuts.match("ミューズ、" + short, widget: media.widgetForPhrase)?.first?.action,
                       .pause)
    }

    @MainActor func testFailedWakeVariantReplacementCannotPersistADeletion() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let failing = MediaStorage(container: path, commit: { _, _ in throw LinkFailure.storage })
        let (bus, media) = room(path, storage: failing)
        defer { withExtendedLifetime(bus) {} }
        let owner = try XCTUnwrap(media.owner)
        var original = MediaChoices()
        for name in ["First", "青空", "Last"] {
            _ = try original.shortcuts.register(name, rules: [["command": "media.previous"]], widgets: [])
        }
        original.shortcuts.setEnabled(false, phrase: "青空")
        try MediaStorage(container: path).save(original, owner: owner)
        media.choices = original
        let add = try XCTUnwrap(bus.commands["quick.add"])
        var proposed = original
        _ = try proposed.shortcuts.register("ミューズ青空", rules: [["command": "media.next"]], widgets: [])
        XCTAssertEqual(proposed.shortcuts.saved.count, 3)
        XCTAssertEqual(proposed.shortcuts.saved[1].steps.map(\.action), [.next])
        XCTAssertEqual(proposed.shortcuts.saved[1].disabled, true)
        XCTAssertTrue(MediaRevocations(from: original, to: proposed).isEmpty)
        do {
            _ = try await add.run(["phrase": "ミューズ青空", "steps": [["command": "media.next"]]])
            XCTFail("The interrupted replacement must not be acknowledged.")
        } catch let failure as RoomFailure {
            XCTAssertEqual(failure.reason, "Cannot save the shortcut.")
        }
        XCTAssertEqual(media.choices, original)
        XCTAssertEqual(try MediaStorage(container: path).read(owner: owner), original)
    }

    @MainActor func testFailedMixedWakeEditsRestrictOnlyTheSelectedWordBoundaryOnRestart() async throws {
        let joined = "你好 MusePad"
        let separate = "你好 Muse, pad"
        for (target, retained) in [(joined, separate), (separate, joined)] {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: path) }
            let failing = MediaStorage(container: path, commit: { _, _ in throw LinkFailure.storage })
            let (bus, media) = room(path, storage: failing)
            defer { withExtendedLifetime(bus) {} }
            let owner = try XCTUnwrap(media.owner)
            var original = MediaChoices()
            _ = try original.shortcuts.register(joined, rules: [["command": "media.next"]], widgets: [])
            _ = try original.shortcuts.register(separate, rules: [["command": "media.pause"]], widgets: [])
            XCTAssertEqual(original.shortcuts.saved.map(\.phrase), [joined, separate])
            try MediaStorage(container: path).save(original, owner: owner)
            media.choices = original
            media.edit { $0.shortcuts.setEnabled(false, phrase: target) }
            let narrowed = try MediaStorage(container: path).read(owner: owner)
            XCTAssertEqual(narrowed, media.choices)
            XCTAssertNil(narrowed.shortcuts.match(target, widget: { _ in nil }))
            XCTAssertEqual(narrowed.shortcuts.match(retained, widget: { _ in nil })?.first?.action,
                           retained == joined ? .next : .pause)
            let remove = try XCTUnwrap(bus.commands["quick.remove"])
            do {
                _ = try await remove.run(["phrase": target])
                XCTFail("A failed primary save must not produce a success receipt.")
            } catch let failure as RoomFailure {
                XCTAssertEqual(failure.reason, "Cannot remove the shortcut.")
            }
            let reopened = try MediaStorage(container: path).read(owner: owner)
            XCTAssertEqual(reopened, media.choices)
            XCTAssertEqual(reopened.shortcuts.saved.map(\.phrase), [retained])
            XCTAssertNil(reopened.shortcuts.match(target, widget: { _ in nil }))
        }
    }

    @MainActor func testPriorRemovalAndDisableKeysStillApplyToMixedWakeNames() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let owner = UUID().uuidString
        let storage = MediaStorage(container: path)
        var choices = MediaChoices()
        for phrase in ["你好 MusePad", "嘿 Muse, cloud", "Morning"] {
            _ = try choices.shortcuts.register(phrase, rules: [["command": "media.previous"]], widgets: [])
        }
        try storage.save(choices, owner: owner)
        var legacy = MediaRevocations()
        legacy.removed = ["你好musepad"]
        legacy.disabled = ["嘿musecloud"]
        try storage.restrict(legacy, owner: owner)
        let restored = try MediaStorage(container: path).read(owner: owner)
        XCTAssertEqual(restored.shortcuts.saved.map(\.phrase), ["嘿 Muse, cloud", "Morning"])
        XCTAssertEqual(restored.shortcuts.saved.first?.disabled, true)
        XCTAssertNil(restored.shortcuts.match("cloud", widget: { _ in nil }))
        XCTAssertNil(restored.shortcuts.match("你好 MusePad", widget: { _ in nil }))
        XCTAssertEqual(restored.shortcuts.match("Morning", widget: { _ in nil })?.first?.action, .previous)
    }

    @MainActor func testWakeLabelsAndCompletedInvitationsNeverCrossPairings() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media) = room(path)
        defer { withExtendedLifetime(bus) {} }
        media.choices.method = .text
        media.choices.personalText = "Morning test"
        let status = try XCTUnwrap(bus.commands["wakeword.status"])
        let before = try await status.prepare([:])
        defer { before.finish() }
        XCTAssertTrue(before.isProtected && before.authorized)
        media.choices.personalText = "Evening test"
        media.choices.personalText = "Morning test"
        XCTAssertFalse(before.authorized)
        media.choices.enabled = true
        let answered = media.mediaCommand("muserooms.call", "Synthetic invitation") { _ in
            bus.media.invitation = nil
            bus.link.activeChat = "Main"
            bus.media.phase = .listen
            return ["answer": "accepted"]
        }
        let response = try await answered.prepare([:])
        defer { response.finish() }
        XCTAssertTrue(response.authorized)
        bus.link.activeChat = nil
        bus.media.phase = .idle
        XCTAssertTrue(response.authorized)
        bus.presenceAllowed = false
        bus.presenceAllowed = true
        XCTAssertFalse(response.authorized)
        let after = try await status.prepare([:])
        defer { after.finish() }
        XCTAssertTrue(after.authorized)
        media.generation = UUID()
        XCTAssertFalse(after.authorized)
    }
    #endif
}
