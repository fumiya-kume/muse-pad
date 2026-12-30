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
        bus.postDevice = { _, _, _, _ in XCTFail("Updates must use the checked posting path") }
        bus.postUpdate = { [weak self] _, id, allowed, markSubmitted in
            XCTAssertTrue(allowed())
            try markSubmitted()
            XCTAssertTrue(allowed())
            self?.posts.append(id)
        }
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

    func thread() throws -> String { try field("thread") }
    func lastVersion() throws -> String { try field("last") }

    private func field(_ name: String) throws -> String {
        let data = try Data(contentsOf: record)
        let saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(saved[name] as? String)
    }

    func grantOriginalVersion() throws {
        let original = launch("1.0")
        original.releases.optIn(true)
        XCTAssertEqual(try lastVersion(), "1.0")
        original.bus.update(RoomConditions())
    }
}

final class ReleaseConsentTests: XCTestCase {
    @MainActor func testRepairWithoutConnectionChangeReleasesExactlyOnePendingVersion() async throws {
        for blocked in [LinkChatStorage.State.missing, .damaged, .unknownSelection, .unavailable] {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            try store.grantOriginalVersion()
            let original = try store.thread()
            let upgrade = store.launch("1.1", connected: false)
            let bus = upgrade.bus
            let submitted = expectation(description: "One update on chat repair")
            bus.postUpdate = { text, id, allowed, markSubmitted in
                XCTAssertTrue(allowed())
                XCTAssertEqual(text, "MusePad 1.1 (previously 1.0). Please check device.guide again for supported capabilities.")
                XCTAssertEqual(id.uuidString, original)
                XCTAssertEqual(try store.lastVersion(), "1.0")
                try markSubmitted()
                XCTAssertTrue(allowed())
                XCTAssertThrowsError(try markSubmitted())
                XCTAssertEqual(try store.lastVersion(), "1.1")
                store.posts.append(id)
                submitted.fulfill()
                throw URLError(.networkConnectionLost)
            }
            bus.link.chatStorage = blocked
            store.connect(bus)
            let connection = bus.conditions
            for _ in 0..<5 { await Task.yield() }
            XCTAssertTrue(upgrade.releases.refreshOptIn)
            XCTAssertTrue(store.posts.isEmpty)
            XCTAssertEqual(try store.lastVersion(), "1.0")

            // The selected local destination can change independently of the
            // dedicated update conversation. No RoomConditions event follows.
            if blocked == .damaged { bus.link.chatGeneration &+= 1 }
            bus.link.chatCreating = blocked == .unknownSelection
            bus.link.sending = blocked == .unavailable
            bus.link.chatStorage = .ready
            if bus.link.chatCreating || bus.link.sending {
                for _ in 0..<5 { await Task.yield() }
                XCTAssertTrue(store.posts.isEmpty)
                XCTAssertEqual(try store.lastVersion(), "1.0")
                bus.link.chatCreating = false
                bus.link.sending = false
            }
            await fulfillment(of: [submitted], timeout: 2)
            XCTAssertEqual(bus.conditions, connection)
            XCTAssertEqual(store.posts.count, 1)
            bus.link.chatStorage = .unavailable
            bus.link.chatStorage = .ready
            for _ in 0..<5 { await Task.yield() }
            bus.update(RoomConditions())
            let restarted = store.launch("1.1")
            for _ in 0..<5 { await Task.yield() }
            XCTAssertEqual(store.posts.count, 1)
            restarted.bus.update(RoomConditions())
        }
    }

    @MainActor func testPreflightFailureDoesNotConsumeGrantAndColdStartCanRetry() async throws {
        let store = try ConsentSandbox()
        defer { store.dispose() }
        try store.grantOriginalVersion()
        let upgrade = store.launch("1.1", connected: false)
        let bus = upgrade.bus
        let refused = expectation(description: "Storage disappeared during preflight")
        bus.postUpdate = { [weak bus] _, _, allowed, markSubmitted in
            XCTAssertTrue(allowed())
            bus?.link.chatStorage = .missing
            XCTAssertFalse(allowed())
            XCTAssertThrowsError(try markSubmitted())
            refused.fulfill()
            throw URLError(.cannotOpenFile)
        }
        store.connect(bus)
        await fulfillment(of: [refused], timeout: 2)
        XCTAssertEqual(try store.lastVersion(), "1.0")
        XCTAssertTrue(store.posts.isEmpty)
        bus.update(RoomConditions())
        let restored = store.launch("1.1", connected: false)
        let sent = expectation(description: "Repaired launch notified the same owner")
        restored.bus.postUpdate = { _, thread, allowed, markSubmitted in
            XCTAssertTrue(allowed())
            try markSubmitted()
            store.posts.append(thread)
            sent.fulfill()
        }
        store.connect(restored.bus)
        await fulfillment(of: [sent], timeout: 2)
        XCTAssertEqual(store.posts.count, 1)
        XCTAssertEqual(try store.lastVersion(), "1.1")
    }

    @MainActor func testWithdrawalInvalidatesPendingAndAlreadyQueuedUpdateWriters() async throws {
        enum Withdrawal: CaseIterable { case replaceGrant, presence, changeOwner, remove }
        for queued in [false, true] {
            for loss in Withdrawal.allCases {
                let store = try ConsentSandbox()
                defer { store.dispose() }
                try store.grantOriginalVersion()
                let upgrade = store.launch("1.1", connected: false)
                let bus = upgrade.bus
                let releases = upgrade.releases
                let verified = expectation(description: "Old update authorization expired")
                bus.postUpdate = { [weak bus, weak releases] _, id, allowed, markSubmitted in
                    guard let bus, let releases else { return }
                    XCTAssertTrue(allowed())
                    if queued {
                        try markSubmitted()
                        XCTAssertTrue(allowed())
                    }
                    switch loss {
                    case .replaceGrant:
                        releases.optIn(false)
                        XCTAssertFalse(allowed())
                        releases.optIn(true)
                        XCTAssertNotEqual(try store.thread(), id.uuidString)
                    case .presence:
                        bus.presenceAllowed = false
                        XCTAssertFalse(allowed())
                        bus.presenceAllowed = true
                    case .changeOwner:
                        var next = bus.conditions
                        next.owner = "another-owner"
                        bus.link.owner = next.owner
                        bus.update(next)
                        XCTAssertFalse(releases.refreshOptIn)
                    case .remove:
                        bus.discardOwner()
                        try bus.eraseOwnerData()
                        XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
                    }
                    XCTAssertFalse(allowed())
                    XCTAssertThrowsError(try markSubmitted())
                    verified.fulfill()
                }
                store.connect(bus)
                await fulfillment(of: [verified], timeout: 2)
                XCTAssertTrue(store.posts.isEmpty)
                bus.update(RoomConditions())
            }
        }
    }

    @MainActor func testRepairAfterOptOutCannotRestoreTheOldGrant() async throws {
        let store = try ConsentSandbox()
        defer { store.dispose() }
        try store.grantOriginalVersion()
        let upgrade = store.launch("1.1", connected: false)
        let bus = upgrade.bus
        bus.link.chatStorage = .damaged
        store.connect(bus)
        XCTAssertTrue(upgrade.releases.refreshOptIn)
        upgrade.releases.optIn(false)
        bus.link.chatStorage = .ready
        for _ in 0..<5 { await Task.yield() }
        XCTAssertFalse(upgrade.releases.refreshOptIn)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
        XCTAssertTrue(store.posts.isEmpty)
    }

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

#if os(iOS)
extension ReleaseConsentTests {
    @MainActor func testUnsubmittedNoticeRetriesAfterFastReconnectButNotOrdinaryChatActivity() async throws {
        let store = try ConsentSandbox()
        defer { store.dispose() }
        try store.grantOriginalVersion()
        let original = try store.thread()
        let upgrade = store.launch("1.1", connected: false)
        let bus = upgrade.bus
        let refused = expectation(description: "Disconnected before submission")
        let sent = expectation(description: "Retry after fast reconnect")
        var attempts = 0
        bus.postUpdate = { _, thread, authorized, submitted in
            attempts += 1
            XCTAssertTrue(authorized())
            XCTAssertEqual(thread.uuidString, original)
            if attempts == 1 {
                refused.fulfill()
                throw URLError(.notConnectedToInternet)
            }
            XCTAssertEqual(attempts, 2)
            try submitted()
            sent.fulfill()
        }
        store.connect(bus)
        await fulfillment(of: [refused], timeout: 2)
        let conditions = bus.conditions
        bus.link.sending = true
        bus.link.sending = false
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(try store.lastVersion(), "1.0")
        bus.link.status = .reconnecting
        bus.link.status = .ready
        await fulfillment(of: [sent], timeout: 2)
        XCTAssertEqual(bus.conditions, conditions)
        XCTAssertEqual(try store.lastVersion(), "1.1")
        bus.update(RoomConditions())
    }

    @MainActor func testExplicitThreadRefusalRotatesOnlyTheDedicatedThreadOnReconnect() async throws {
        for previouslySubmitted in [true, false] {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            try store.grantOriginalVersion()
            let original = try store.thread()
            let upgrade = store.launch("1.1", connected: false)
            let bus = upgrade.bus
            bus.link.selection = "Private"
            bus.link.selectionID = UUID()
            let selection = bus.link.selectionID
            var requests = 0
            let refusal = expectation(description: "Explicit refusal")
            let recovery = expectation(description: "New device thread")
            bus.postUpdate = { _, thread, authorized, submitted in
                requests += 1
                XCTAssertTrue(authorized())
                if requests == 1 {
                    XCTAssertEqual(thread.uuidString, original)
                    if previouslySubmitted { try submitted() }
                    refusal.fulfill()
                    throw LinkFailure.http(410, nil)
                }
                XCTAssertEqual(requests, 2)
                XCTAssertNotEqual(thread.uuidString, original)
                XCTAssertNotEqual(thread, selection)
                try submitted()
                recovery.fulfill()
            }
            store.connect(bus)
            await fulfillment(of: [refusal], timeout: 2)
            XCTAssertEqual(try store.lastVersion(), "1.0")
            XCTAssertNotEqual(try store.thread(), original)
            bus.link.status = .reconnecting
            bus.update(RoomConditions(foreground: true, linked: true, ready: false, owner: store.owner))
            store.connect(bus)
            await fulfillment(of: [recovery], timeout: 2)
            XCTAssertEqual(try store.lastVersion(), "1.1")
            XCTAssertEqual(bus.link.selectionID, selection)
            bus.update(RoomConditions())
        }
    }
}
#endif
