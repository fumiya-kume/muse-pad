#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

/// Each launch has fresh command registrations and no transport. Only this
/// temporary directory and the test's private defaults suite survive a restart.
@MainActor private final class ConsentSandbox {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var record: URL { directory.appending(path: "consent.json") }
    let suite: String
    let preferences: UserDefaults
    let owner = "local-test-owner"
    var posts = [UUID]()
    var notices = [String]()

    init() throws {
        let suite = "ReleaseConsentTests." + UUID().uuidString
        self.suite = suite
        preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    func dispose() {
        preferences.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    func launch(_ version: String, connected: Bool = true,
                remove: @escaping RoomReleases.Remove = { try FileManager.default.removeItem(at: $0) })
        -> (bus: RoomBus, releases: RoomReleases) {
        let bus = RoomBus()
        let releases = RoomReleases(current: version, record: record, preferences: preferences,
                                    remove: remove, load: { [] })
        releases.install(in: bus)
        XCTAssertEqual(bus.ownerEraseAreas, [.updates])
        for area in RoomBus.OwnerDataArea.allCases where area != .updates { bus.onOwnerErase(area) {} }
        bus.retain(releases)
        bus.postDevice = { [weak self] _, id in self?.posts.append(id) }
        bus.notify = { [weak self] in self?.notices.append($0) }
        if connected { connect(bus) }
        return (bus, releases)
    }

    func connect(_ bus: RoomBus) {
        bus.link.owner = owner
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, authorized: true, linked: true, ready: true, owner: owner))
    }

    func thread() throws -> String {
        let data = try Data(contentsOf: record)
        let saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(saved["thread"] as? String)
    }
}

final class ReleaseConsentTests: XCTestCase {
    @MainActor func testOffCancelsQueuedPostAndSurvivesFailedDeletionAndSettingsDismissal() async throws {
        let store = try ConsentSandbox()
        defer { store.dispose() }
        let original = store.launch("1.0")
        original.releases.optIn(true)
        let id = try store.thread()
        let previous = try Data(contentsOf: store.record)
        original.bus.update(RoomConditions())

        let upgrade = store.launch("1.1", remove: { _ in throw CocoaError(.fileWriteNoPermission) })
        XCTAssertTrue(upgrade.releases.refreshOptIn)
        // Turn off while the version-only post is still queued on the main actor.
        upgrade.releases.optIn(false)
        XCTAssertFalse(upgrade.releases.refreshOptIn)
        XCTAssertTrue(upgrade.releases.cleanupPending)
        XCTAssertEqual(store.notices, [upgrade.releases.cleanupMessage])
        let residual = try Data(contentsOf: store.record)
        XCTAssertNil(residual.range(of: Data(id.utf8)))
        XCTAssertNil(residual.range(of: Data(store.owner.utf8)))
        var settings = upgrade.bus.conditions
        settings.modal = true
        upgrade.bus.update(settings)
        store.connect(upgrade.bus)
        upgrade.releases.optIn(true)
        XCTAssertFalse(upgrade.releases.refreshOptIn)
        upgrade.bus.update(RoomConditions())
        store.connect(upgrade.bus)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(store.posts.isEmpty)
        upgrade.bus.update(RoomConditions())

        // A stale positive file becoming visible again must not override the
        // independent revocation flag, even on a later version and same owner.
        try previous.write(to: store.record, options: .atomic)
        let restarted = store.launch("2.0")
        XCTAssertTrue(restarted.releases.cleanupPending)
        XCTAssertFalse(restarted.releases.refreshOptIn)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(store.posts.isEmpty)
        restarted.releases.optIn(false)
        XCTAssertFalse(restarted.releases.cleanupPending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
        restarted.releases.optIn(true)
        XCTAssertTrue(restarted.releases.refreshOptIn)
        XCTAssertNotEqual(try store.thread(), id)
        XCTAssertTrue(store.posts.isEmpty)
    }

    @MainActor func testOwnerErasureChecksAbsenceAndRetriesFromColdStartBeforeOwnerLoad() async throws {
        let store = try ConsentSandbox()
        defer { store.dispose() }
        // A remover claiming success without actually removing the item.
        let original = store.launch("1.0", remove: { _ in })
        original.releases.optIn(true)
        let previous = try Data(contentsOf: store.record)
        original.bus.discardOwner()
        XCTAssertFalse(original.releases.refreshOptIn)
        XCTAssertEqual(try Data(contentsOf: store.record), previous)
        original.bus.update(RoomConditions())
        store.connect(original.bus)
        XCTAssertFalse(original.releases.refreshOptIn)
        XCTAssertThrowsError(try original.bus.eraseOwnerData())
        XCTAssertTrue(original.releases.cleanupPending)
        XCTAssertNotEqual(try Data(contentsOf: store.record), previous)
        original.bus.update(RoomConditions())

        let cold = store.launch("1.1", connected: false)
        XCTAssertNil(cold.bus.link.owner)
        XCTAssertFalse(cold.releases.refreshOptIn)
        try cold.bus.eraseOwnerData()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
        try cold.bus.eraseOwnerData()
        store.connect(cold.bus)
        XCTAssertFalse(cold.releases.cleanupPending)
        XCTAssertFalse(cold.releases.refreshOptIn)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(store.posts.isEmpty)
        cold.releases.optIn(true)
        XCTAssertTrue(cold.releases.refreshOptIn)
    }

    @MainActor func testMissingRecordSucceedsButUnexpectedDirectoryIsNeverRemoved() throws {
        let store = try ConsentSandbox()
        defer { store.dispose() }
        let cold = store.launch("1.0", connected: false)
        try cold.bus.eraseOwnerData()
        try FileManager.default.createDirectory(at: store.record, withIntermediateDirectories: true)
        let unrelated = store.record.appending(path: "unrelated")
        try Data([42]).write(to: unrelated)
        XCTAssertThrowsError(try cold.bus.eraseOwnerData())
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([42]))
    }
}
#endif
