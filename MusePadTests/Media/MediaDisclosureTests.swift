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
    @MainActor private func room(_ directory: URL) -> (RoomBus, MuseMedia) {
        let bus = RoomBus()
        let owner = UUID().uuidString
        bus.link.vaultAccess = .ready
        bus.link.owner = owner
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: owner))
        let media = MuseMedia(bus: bus, storage: MediaStorage(container: directory))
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
