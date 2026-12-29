#if os(iOS)
import UIKit
import XCTest
@testable import MusePad

/// A real removal journal with a test-only marker. No Keychain, account,
/// network or storage belonging to the other modules participates.
@MainActor private final class ContentRemovalSequence {
    let marker: URL
    private(set) var discards = 0
    private(set) var attempts = 0
    private(set) var completions = 0

    init(_ folder: URL) {
        marker = folder.appendingPathComponent("removal")
    }

    func journal(_ bus: RoomBus) -> LinkEraseJournal {
        let marker = self.marker
        return LinkEraseJournal(.init(
            readFile: {
                do { return try LinkReset.decode(Data(contentsOf: marker)) }
                catch let failure as CocoaError where failure.code == .fileReadNoSuchFile { return nil }
            },
            markFile: { try Data([$0.rawValue]).write(to: marker, options: [.atomic, .completeFileProtection]) },
            clearFile: { try FileManager.default.removeItem(at: marker) },
            readBackup: { nil },
            markBackup: { _, _ in XCTFail("The synthetic marker should be writable") },
            clearBackup: {}, eraseRegistration: {}, eraseOwner: {},
            eraseOwnerData: {
                self.attempts += 1
                try bus.eraseOwnerData()
            },
            finish: { _ in
                self.completions += 1
                return LinkIdentity()
            }
        ))
    }

    func complete(_ journal: LinkEraseJournal, bus: RoomBus, afterDiscard: () -> Void = {}) throws {
        _ = try journal.complete {
            discards += 1
            bus.discardOwner()
            afterDiscard()
            var blocked = RoomLinkState()
            blocked.vaultAccess = .locked
            blocked.status = .unavailable
            bus.link = blocked
        }
    }
}

final class ContentEraseTests: XCTestCase {
    private func sandbox() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    @MainActor
    func testManualRetryErasesCopiesAndDecisionsAfterOnlyOneMemoryReset() async throws {
        let folder = try sandbox()
        let original = folder.appendingPathComponent("original.png")
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 160)
        let pixels = UIGraphicsImageRenderer(size: bounds.size).pngData { context in
            UIColor.orange.setFill()
            context.fill(bounds)
        }
        try pixels.write(to: original, options: [.atomic, .completeFileProtection])

        var blocked = true
        var removal = RoomArchive.Erasure()
        removal.remove = { url in
            if blocked { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(at: url)
        }
        let room = RoomFixture(erasure: removal)
        defer { blocked = false; room.close() }
        let bus = room.bus
        let model = room.model
        let archive = try XCTUnwrap(model.archive)
        let image = try await model.receive(.day, source: .picker(original))
        let copy = archive.file(image)
        XCTAssertNotEqual(original, copy)
        XCTAssertEqual(try Data(contentsOf: copy), pixels)
        try model.pin("残さない伝言")
        room.source["panel.html"] = Data("<p>予定</p>".utf8)
        _ = try await room.command(.save, [
            "name": "plan", "path": "panel.html", "hosts": ["a.example.org", "b.example.org"]
        ])
        let first = try XCTUnwrap(model.library.panel("plan"))
        try await model.setAccess(.remember, panel: first, host: "a.example.org")
        let live = try XCTUnwrap(model.library.panel("plan"))
        let pending = try XCTUnwrap(model.prompt)
        model.promptAppeared(pending)
        XCTAssertTrue(model.network.permits(live))
        let notice = try PanelNotice(["name": "plan", "request": "朝の準備", "time": "08:00"], at: Date())
        try model.commit {
            try $0.put(notice)
            $0.deviceChat = UUID()
            $0.attempted["plan"] = 20281103
        }
        let orphan = try archive.stage(Data([1, 4, 7]), as: UUID(), movie: true)
        let token = try model.begin(slot: "night", remote: true)
        let oldEditor = try XCTUnwrap(bus.saveMemo)
        let listing = try XCTUnwrap(bus.commands[SpaceOperation.notices.rawValue])
        let reply = try await listing.prepare([:])
        defer { reply.finish() }
        XCTAssertTrue(reply.authorized)

        let sequence = ContentRemovalSequence(folder)
        let journal = sequence.journal(bus)
        try journal.commitLocal(.remove)
        XCTAssertThrowsError(try sequence.complete(journal, bus: bus) {
            // The old transport state still says ready during this callback.
            model.retry()
            XCTAssertNil(model.archive)
            XCTAssertEqual(model.library, RoomLibrary())
            XCTAssertTrue(bus.memo.isEmpty && bus.widgets.isEmpty)
            XCTAssertFalse(bus.customScene)
            XCTAssertNil(bus.spokenPromptID)
            XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        })
        XCTAssertEqual(sequence.discards, 1)
        XCTAssertEqual(sequence.completions, 0)
        XCTAssertEqual(journal.pending, .remove)
        XCTAssertTrue(room.preferences.bool(forKey: "content.pendingErase"))
        XCTAssertTrue(model.problem)
        XCTAssertNil(model.transfer)
        XCTAssertFalse(reply.authorized)
        XCTAssertFalse(model.network.permits(live))
        XCTAssertThrowsError(try model.verify(token))
        XCTAssertEqual(try Data(contentsOf: copy), pixels)
        XCTAssertEqual(try Data(contentsOf: orphan), Data([1, 4, 7]))
        XCTAssertEqual(try Data(contentsOf: original), pixels)
        XCTAssertNil(try journal.registration { XCTFail("Read during removal"); return 1 })

        blocked = false
        try sequence.complete(journal, bus: bus)
        XCTAssertEqual(sequence.discards, 1)
        XCTAssertEqual(sequence.attempts, 2)
        XCTAssertEqual(sequence.completions, 1)
        XCTAssertNil(journal.pending)
        XCTAssertFalse(room.preferences.bool(forKey: "content.pendingErase"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: room.root.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["original.png"])
        XCTAssertEqual(try Data(contentsOf: original), pixels)
        room.change(owner: "two")
        bus.link.vaultAccess = .ready
        model.retry()
        XCTAssertTrue(model.available)
        XCTAssertEqual(model.library, RoomLibrary())
        XCTAssertFalse(reply.authorized)
        model.choose(.remember, for: pending)
        XCTAssertNil(model.prompt)
        XCTAssertFalse(model.network.permits(live))
        do {
            try await oldEditor("stale")
            XCTFail("Retired editor wrote into the next account")
        } catch is RoomFailure {}
        try model.pin("new")
        XCTAssertEqual(bus.memo, "new")
    }

    @MainActor
    func testRestartFinishesConfirmedRemovalBeforeOpeningDamagedLibrary() async throws {
        let folder = try sandbox()
        let root = folder.appendingPathComponent("private", isDirectory: true)
        let suite = "EraseTests." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let store = RoomArchive(root: root, scope: "previous")
        _ = try store.load()
        let movie = try store.stage(Data([2, 3, 9]), as: UUID(), movie: true)
        let index = root.appendingPathComponent("Library.plist")
        try Data([1, 0, 2]).write(to: index, options: [.atomic, .completeFileProtection])
        XCTAssertThrowsError(try store.load())

        do {
            let bus = RoomBus()
            var denied = RoomArchive.Erasure()
            denied.inspect = { _ in throw CocoaError(.fileReadNoPermission) }
            let model = MuseContent(root: root, defaults: preferences, erasure: denied)
            model.install(in: bus)
            RoomFixture.isolateContent(in: bus)
            let first = ContentRemovalSequence(folder)
            let journal = first.journal(bus)
            journal.confirmRemote(repair: true, installation: UUID())
            XCTAssertThrowsError(try first.complete(journal, bus: bus))
            XCTAssertEqual(first.completions, 0)
            XCTAssertNil(model.archive)
            XCTAssertEqual(try Data(contentsOf: movie), Data([2, 3, 9]))
            XCTAssertEqual(try LinkReset.decode(Data(contentsOf: first.marker)), .revoked)
        }

        // Create a new bus, service and journal using only persisted state.
        let bus = RoomBus()
        let model = MuseContent(root: root, defaults: preferences)
        model.install(in: bus)
        RoomFixture.isolateContent(in: bus)
        let restart = ContentRemovalSequence(folder)
        let journal = restart.journal(bus)
        XCTAssertNil(try journal.registration { XCTFail("A pending erase permitted restore"); return 1 })
        XCTAssertEqual(journal.pending, .revoked)
        XCTAssertFalse(bus.conditions.foreground)
        XCTAssertNil(model.archive)
        try restart.complete(journal, bus: bus)
        XCTAssertEqual(restart.completions, 1)
        XCTAssertNil(journal.pending)
        XCTAssertFalse(preferences.bool(forKey: "content.pendingErase"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        // Another area could have failed after Content succeeded. Its retry
        // must also work without mounting or manufacturing a new directory.
        try bus.eraseOwnerData()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        XCTAssertNil(model.archive)
    }

    @MainActor
    func testFirstPairingCannotAdoptLocalFilesAfterAPartialDelete() async throws {
        var partial = true
        var attempts = 0
        var erase = RoomArchive.Erasure()
        erase.remove = { url in
            attempts += 1
            if partial {
                if attempts == 1 {
                    try FileManager.default.removeItem(at: url.appendingPathComponent("Library.plist"))
                    throw CocoaError(.fileNoSuchFile)
                }
                return
            }
            try FileManager.default.removeItem(at: url)
        }
        let room = RoomFixture(local: true, erasure: erase)
        defer { partial = false; room.close() }
        let store = try XCTUnwrap(room.model.archive)
        let image = RoomAsset(.image, bytes: 3)
        let file = try store.stage(Data([3, 8, 7]), as: image.id)
        try room.model.commit {
            $0.memo = "offline"
            $0.day = image
        }
        room.bus.link.status = .enrolling
        room.bus.link.status = .unpaired
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(room.bus.memo, "offline")
        room.change(owner: "paired")
        XCTAssertTrue(room.model.problem)
        XCTAssertFalse(room.model.available)
        XCTAssertTrue(room.preferences.bool(forKey: "content.pendingErase"))
        XCTAssertTrue(room.bus.memo.isEmpty)
        XCTAssertThrowsError(try room.model.pin("too early"))
        room.model.retry()
        XCTAssertEqual(attempts, 2)
        XCTAssertNil(room.model.archive)
        XCTAssertEqual(try Data(contentsOf: file), Data([3, 8, 7]))
        partial = false
        room.model.retry()
        XCTAssertEqual(attempts, 3)
        XCTAssertTrue(room.model.available)
        XCTAssertEqual(room.model.owner, "paired")
        XCTAssertEqual(room.model.library, RoomLibrary())
        XCTAssertFalse(room.preferences.bool(forKey: "content.pendingErase"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: room.root.path).isEmpty)
    }

    @MainActor
    func testOlderPendingEraseWaitsForVerifiedRegistrationAndRunsOnlyOnce() throws {
        let folder = try sandbox()
        let root = folder.appendingPathComponent("private", isDirectory: true)
        let suite = "OldErase." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let store = RoomArchive(root: root, scope: nil)
        var library = try store.load()
        library.memo = "unpaired earlier"
        try store.publish(library)
        preferences.set(true, forKey: "content.pendingErase")

        let bus = RoomBus()
        let model = MuseContent(root: root, defaults: preferences)
        model.install(in: bus)
        RoomFixture.isolateContent(in: bus)
        defer {
            bus.discardOwner()
            XCTAssertNoThrow(try bus.eraseOwnerData())
            bus.update(RoomConditions())
        }
        bus.link.vaultAccess = .locked
        bus.update(RoomConditions(foreground: true))
        model.retry()
        XCTAssertTrue(preferences.bool(forKey: "content.pendingErase"))
        XCTAssertNil(model.archive)
        XCTAssertEqual(try store.load(), library)
        bus.link.vaultAccess = .ready
        model.retry()
        XCTAssertTrue(model.available)
        XCTAssertFalse(preferences.bool(forKey: "content.pendingErase"))
        XCTAssertEqual(model.library, RoomLibrary())
        try model.pin("after recovery")
        model.retry()
        XCTAssertEqual(bus.memo, "after recovery")
    }
}
#endif
