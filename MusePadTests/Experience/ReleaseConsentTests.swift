#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

/// Each launch has fresh command registrations and no transport. Only this
/// temporary directory and the test's private defaults suite survive a restart.
@MainActor private final class ConsentSandbox {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var record: URL { directory.appending(path: "consent.json") }
    var receipts: URL { record.appendingPathExtension("versions") }
    var staging: URL { record.appendingPathExtension("pending") }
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

    func launch(_ version: String, connected: Bool = true, now: @escaping () -> Date = { Date() },
                uptime: @escaping () -> TimeInterval = { LinkInstant.uptime },
                metadata: RoomReleases.Metadata? = nil,
                remove: @escaping RoomReleases.Remove = { try FileManager.default.removeItem(at: $0) })
        -> (bus: RoomBus, releases: RoomReleases) {
        let bus = RoomBus()
        let releases = RoomReleases(current: version, record: record, preferences: preferences,
                                    remove: remove, metadata: metadata, now: now, uptime: uptime, load: { [] })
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
    func grant() throws -> ReleaseConsent {
        try JSONDecoder().decode(ReleaseConsent.self, from: Data(contentsOf: record))
    }

    static func protect(_ url: URL) throws {
        var file = url
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try file.setResourceValues(flags)
    }

    func reconnect(_ bus: RoomBus) async {
        bus.link.status = .reconnecting
        bus.link.status = .ready
        for _ in 0..<8 { await Task.yield() }
    }

    /// Follow the production callback order: releases, link, then phone.
    /// Only transport and the phone's device interfaces are simulated.
    func roomWithPhone(_ source: RegistrationFixture, now: @escaping () -> Date = { Date() },
                       uptime: @escaping () -> TimeInterval = { LinkInstant.uptime },
                       remove: @escaping RoomReleases.Remove = { try FileManager.default.removeItem(at: $0) },
                       metadata: RoomReleases.Metadata? = nil) -> (RoomController, RoomReleases) {
        source.record?.owner = owner
        let service = RoomReleases(current: "1.2", record: record, preferences: preferences,
                                   remove: remove, metadata: metadata, now: now, uptime: uptime, load: { [] })
        let room = RoomController(defaults: preferences, installFeatures: { bus, _ in
            service.install(in: bus)
            bus.retain(service)
            bus.link.owner = self.owner
            bus.link.vaultAccess = .ready
            bus.link.status = .ready
            bus.onChange { [weak bus] conditions in
                if !conditions.foreground, bus?.link.status == .ready { bus?.link.status = .reconnecting }
            }
            bus.retain(source.installPhone(in: bus))
        })
        return (room, service)
    }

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

    @MainActor func testOfflineIntermediateLaunchSuppliesPreviousVersionWithoutPostingAStaleUpdate() async throws {
        let store = try ConsentSandbox()
        defer { store.dispose() }
        try store.grantOriginalVersion()
        let thread = try store.thread()
        var notifications = [String]()
        for version in ["1.1", "1.2", "1.2"] {
            let launch = store.launch(version, connected: false)
            let bus = launch.bus
            bus.link.owner = store.owner
            bus.link.vaultAccess = .ready
            bus.link.status = .offline
            bus.update(RoomConditions(foreground: true, linked: true, owner: store.owner))
            XCTAssertTrue(launch.releases.refreshOptIn)
            XCTAssertEqual(try store.lastVersion(), "1.0")
            XCTAssertTrue(store.posts.isEmpty)
            bus.update(RoomConditions())
        }
        let latest = store.launch("1.3", connected: false)
        let delivery = expectation(description: "Only the installed version is announced")
        latest.bus.postUpdate = { message, id, allowed, commit in
            XCTAssertTrue(allowed())
            XCTAssertEqual(id.uuidString, thread)
            try commit()
            notifications.append(message)
            delivery.fulfill()
            throw URLError(.networkConnectionLost)
        }
        store.connect(latest.bus)
        await fulfillment(of: [delivery], timeout: 2)
        latest.bus.update(RoomConditions())
        XCTAssertEqual(try store.lastVersion(), "1.3")
        XCTAssertEqual(notifications, [
            "MusePad 1.3 (previously 1.2). Please check device.guide again for supported capabilities."
        ])
        let again = store.launch("1.3")
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(store.posts.isEmpty)
        again.bus.update(RoomConditions())
    }

    @MainActor func testOffAndBackOnAcrossColdStartsOnlyRepeatsACertainlyDeclinedVersion() async throws {
        enum Outcome: CaseIterable, Equatable { case accepted, unknown, declined }
        for outcome in Outcome.allCases {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            try store.grantOriginalVersion()
            let oldID = try store.thread()
            let first = store.launch("1.1", connected: false)
            let attempted = expectation(description: "Writer submitted 1.1")
            first.bus.postUpdate = { _, id, allowed, submitted in
                XCTAssertTrue(allowed())
                XCTAssertEqual(id.uuidString, oldID)
                try submitted()
                attempted.fulfill()
                switch outcome {
                case .accepted: return
                case .unknown: throw URLError(.networkConnectionLost)
                case .declined: throw LinkFailure.http(403, nil)
                }
            }
            store.connect(first.bus)
            await fulfillment(of: [attempted], timeout: 2)
            for _ in 0..<6 { await Task.yield() }
            XCTAssertEqual(try store.lastVersion(), outcome == .declined ? "1.0" : "1.1")
            first.releases.optIn(false)
            XCTAssertFalse(first.releases.refreshOptIn)
            XCTAssertFalse(first.releases.cleanupPending)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
            if outcome == .declined {
                XCTAssertFalse(FileManager.default.fileExists(atPath: store.receipts.path))
            } else {
                let data = try Data(contentsOf: store.receipts)
                let past = try LinkWire.object(data)
                XCTAssertEqual(Set(past.keys), ["registration", "receipts"])
                XCTAssertNil(data.range(of: Data(store.owner.utf8)))
                XCTAssertNil(data.range(of: Data(oldID.utf8)))
                let receipts = try XCTUnwrap(past["receipts"] as? LinkObject)
                XCTAssertEqual(Set(receipts.keys), ["versions"])
                XCTAssertEqual(receipts["versions"] as? [String], ["1.1.0"])
                let flags = try store.receipts.resourceValues(forKeys: [.isExcludedFromBackupKey])
                XCTAssertEqual(flags.isExcludedFromBackup, true)
            }
            first.bus.link.status = .reconnecting
            first.bus.link.status = .ready
            for _ in 0..<6 { await Task.yield() }
            first.bus.update(RoomConditions())

            // Launching another build with sharing off cannot observe an
            // upgrade, create a conversation, or authorize any old work.
            let disabled = store.launch("1.9")
            for _ in 0..<6 { await Task.yield() }
            XCTAssertFalse(disabled.releases.refreshOptIn)
            XCTAssertTrue(store.posts.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
            disabled.bus.update(RoomConditions())
            let enabled = store.launch("1.1")
            enabled.releases.optIn(true)
            XCTAssertTrue(enabled.releases.refreshOptIn)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.receipts.path))
            let freshID = try store.thread()
            XCTAssertNotEqual(freshID, oldID)
            XCTAssertEqual(try store.lastVersion(), "1.1")
            XCTAssertTrue(store.posts.isEmpty)
            enabled.bus.update(RoomConditions())

            let upgrade = store.launch("1.2", connected: false)
            let sent = expectation(description: "New version, fresh destination")
            upgrade.bus.postUpdate = { text, thread, allowed, submit in
                XCTAssertTrue(allowed())
                XCTAssertEqual(thread.uuidString, freshID)
                XCTAssertTrue(text.contains("1.2 (previously 1.1)"))
                try submit()
                store.posts.append(thread)
                sent.fulfill()
            }
            store.connect(upgrade.bus)
            await fulfillment(of: [sent], timeout: 2)
            upgrade.bus.update(RoomConditions())
            let rollback = store.launch("1.1", connected: false)
            let retry = outcome == .declined ? expectation(description: "A previously refused version may post") : nil
            rollback.bus.postUpdate = { text, thread, allowed, submit in
                XCTAssertEqual(outcome, .declined)
                XCTAssertTrue(allowed())
                XCTAssertEqual(thread.uuidString, freshID)
                XCTAssertTrue(text.contains("1.1 (previously 1.2)"))
                try submit()
                store.posts.append(thread)
                retry?.fulfill()
            }
            store.connect(rollback.bus)
            if let retry { await fulfillment(of: [retry], timeout: 2) }
            for _ in 0..<6 { await Task.yield() }
            XCTAssertEqual(try store.lastVersion(), "1.1")
            rollback.bus.update(RoomConditions())
            let restarted = store.launch("v1.1.0")
            for _ in 0..<6 { await Task.yield() }
            XCTAssertEqual(store.posts.count, outcome == .declined ? 2 : 1)
            XCTAssertTrue(store.posts.allSatisfy { $0.uuidString == freshID })
            restarted.bus.update(RoomConditions())
        }
    }

    @MainActor private func previousSubmission(in store: ConsentSandbox, generation: UUID? = nil) throws -> String {
        let original = ReleaseConsent(owner: store.owner, last: "1.0", thread: UUID(), deviceChatGeneration: generation)
        let sent = try XCTUnwrap(original.submitted("1.1"))
        let pending = sent.observing("1.2")
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(pending).write(to: store.record, options: .atomic)
        return original.thread.uuidString
    }

    @MainActor func testOnlyFullBookRepairChangesTheSavedReleaseDestinationBeforeSubscription() async throws {
        for damage in [LinkChatStorage.State.missing, .damaged, .unknownSelection] {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            var book = damage == .missing ? LinkChatBook() : LinkChatBook.replacingDamagedBook()
            let previous = try previousSubmission(in: store, generation: book.deviceChatGeneration)
            let old = try XCTUnwrap(UUID(uuidString: previous))
            XCTAssertTrue(try book.claimDeviceChat(old))
            var bytes: Data?
            if damage == .unknownSelection {
                var fields = try LinkWire.object(book.serialized())
                fields["selected"] = UUID().uuidString
                bytes = try LinkWire.encode(fields)
            } else if damage == .damaged { bytes = Data([0xff]) }
            let chats = LinkChatStorage(read: { bytes }, write: { bytes = $0 })
            chats.load()
            XCTAssertEqual(chats.state, damage)
            let app = store.launch("1.2", connected: false)
            let bus = app.bus
            let peer = LinkTestService()
            defer { bus.update(RoomConditions()); peer.mux.close() }
            let client = LinkChatClient(mux: peer.mux, node: "release-test")
            let fresh = damage != .unknownSelection
            var posts = [UUID]()
            let sent = expectation(description: "Only the authorized destination received the update")
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                let fields = try LinkWire.object(request.body)
                let text = try XCTUnwrap(fields["session_id"] as? String)
                let id = try XCTUnwrap(UUID(uuidString: text))
                let saved = try store.grant()
                XCTAssertEqual(saved.thread, id)
                XCTAssertEqual(saved.deviceChatGeneration, chats.book?.deviceChatGeneration)
                XCTAssertEqual(id != old, fresh)
                if request.path == "/chat/subscribe" {
                    let missing = fresh && posts.isEmpty
                    try peer.send(request.stream, status: missing ? 404 : 200, end: missing)
                } else {
                    XCTAssertEqual(request.path, "/chat/stream")
                    XCTAssertEqual(saved.last, "1.2")
                    XCTAssertNil(saved.submitted("1.1"))
                    posts.append(id)
                    let receipt: LinkObject = ["message_id": "version", "session_id": text, "is_thread": true]
                    try peer.send(request.stream, status: 200, body: LinkWire.encode(receipt), end: true)
                }
            }
            bus.postUpdate = { [weak bus] message, id, allowed, submit in
                XCTAssertEqual(message, "MusePad 1.2 (previously 1.1). Please check device.guide again for supported capabilities.")
                try await chats.postUpdate(message, thread: id, generation: bus?.link.deviceChatGeneration,
                                           client: client, authorized: allowed, beforePost: submit)
                sent.fulfill()
            }
            bus.link.chatStorage = chats.state
            store.connect(bus)
            let cancelled = try await chats.review { true }
            XCTAssertThrowsError(try chats.repair(cancelled, approved: false))
            XCTAssertTrue(peer.seen.isEmpty)
            XCTAssertEqual(try store.thread(), previous)
            let approved = try await chats.review { true }
            try chats.repair(approved, approved: true)
            let generation = try XCTUnwrap(chats.book?.deviceChatGeneration)
            XCTAssertEqual(generation != book.deviceChatGeneration, fresh)
            var ready = bus.link
            ready.chatStorage = .ready
            ready.deviceChatGeneration = generation
            bus.link = ready
            await fulfillment(of: [sent], timeout: 2)
            let submitted = try store.grant()
            XCTAssertEqual(posts, [submitted.thread])
            XCTAssertEqual(try chats.active(), .main)
            bus.update(RoomConditions())

            let cold = store.launch("1.3", connected: false)
            store.connect(cold.bus)
            // A nil observation cannot undo a known repair or authorize a
            // subscription. Only the matching restored book may resume.
            for _ in 0..<6 { await Task.yield() }
            XCTAssertTrue(store.posts.isEmpty)
            XCTAssertEqual(try store.grant().deviceChatGeneration, generation)
            let restored = expectation(description: "Same repaired book uses its existing destination")
            cold.bus.postUpdate = { _, id, _, submit in
                XCTAssertEqual(id, submitted.thread)
                try submit()
                restored.fulfill()
            }
            cold.bus.link.deviceChatGeneration = generation
            await fulfillment(of: [restored], timeout: 2)
            XCTAssertEqual(try store.lastVersion(), "1.3")
            cold.bus.update(RoomConditions())
        }
    }

    @MainActor func testRepairedReleaseRouteMustBeDurableAndKeepTheOriginalRetryDeadline() async throws {
        let store = try ConsentSandbox()
        defer { store.dispose() }
        let previous = try previousSubmission(in: store)
        let change = try store.grant()
        let submitted = try XCTUnwrap(change.submitted("1.2"))
        let wall = Date(timeIntervalSinceReferenceDate: 1_000)
        let waiting = try XCTUnwrap(change.recovering("1.2", saved: submitted,
                                                      failure: LinkFailure.http(429, 90), now: wall, uptime: 2_000))
        let original = try JSONEncoder().encode(waiting)
        try original.write(to: store.record, options: [.atomic, .completeFileProtection])
        let generation = UUID()
        let blocked = store.launch("1.2", connected: false, now: { wall }, uptime: { 2_000 },
                                   metadata: { _ in throw CocoaError(.fileWriteNoPermission) })
        blocked.bus.link.deviceChatGeneration = generation
        store.connect(blocked.bus)
        XCTAssertEqual(try Data(contentsOf: store.record), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.staging.path))
        XCTAssertTrue(store.posts.isEmpty)
        blocked.bus.update(RoomConditions())
        let repaired = store.launch("1.2", connected: false, now: { wall }, uptime: { 2_030 })
        repaired.bus.link.deviceChatGeneration = generation
        store.connect(repaired.bus)
        let next = try store.grant()
        XCTAssertNotEqual(next.thread.uuidString, previous)
        XCTAssertEqual(next.deviceChatGeneration, generation)
        XCTAssertEqual(next.receipts, waiting.receipts)
        XCTAssertEqual(next.retryAfter, waiting.retryAfter)
        XCTAssertEqual(next.retryWait(at: .init(wall: wall, elapsed: 2_030)), 60)
        for _ in 0..<6 { await Task.yield() }
        XCTAssertTrue(store.posts.isEmpty)
        repaired.bus.update(RoomConditions())
        let ready = store.launch("1.2", connected: false, now: { wall }, uptime: { 2_091 })
        ready.bus.link.deviceChatGeneration = generation
        let posted = expectation(description: "Only the repaired route after the original wait")
        ready.bus.postUpdate = { _, thread, _, submit in
            XCTAssertEqual(thread, next.thread)
            try submit()
            posted.fulfill()
        }
        store.connect(ready.bus)
        await fulfillment(of: [posted], timeout: 2)
        let final = try store.grant()
        XCTAssertNil(final.submitted("1.1"))
        XCTAssertEqual(final.last, "1.2")
        ready.bus.update(RoomConditions())
    }

    @MainActor func testMissingOrWithdrawnReleaseAuthorityCannotBeRecreatedByChatRepair() async throws {
        for field in ["sharing", "deviceChatGeneration"] {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            _ = try previousSubmission(in: store)
            var record = try LinkWire.object(Data(contentsOf: store.record))
            if field == "sharing" { record[field] = false }
            else { record[field] = NSNull() }
            let disabled = try LinkWire.encode(record)
            try disabled.write(to: store.record, options: [.atomic, .completeFileProtection])
            let app = store.launch("1.2", connected: false)
            app.bus.link.chatStorage = .damaged
            store.connect(app.bus)
            app.bus.link.deviceChatGeneration = UUID()
            app.bus.link.chatStorage = .ready
            for _ in 0..<6 { await Task.yield() }
            XCTAssertFalse(app.releases.refreshOptIn)
            XCTAssertTrue(app.releases.cleanupPending)
            XCTAssertTrue(store.posts.isEmpty)
            XCTAssertEqual(try Data(contentsOf: store.record), disabled)
            app.releases.optIn(false)
            XCTAssertFalse(app.releases.cleanupPending)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
            app.releases.optIn(true)
            let fresh = try store.grant()
            XCTAssertNil(fresh.submitted("1.1"))
            XCTAssertEqual(fresh.last, "1.2")
            XCTAssertNotEqual(fresh.thread.uuidString, record["thread"] as? String)
            app.bus.update(RoomConditions())
        }

        let store = try ConsentSandbox()
        defer { store.dispose() }
        let app = store.launch("1.0")
        app.bus.link.chatStorage = .missing
        app.releases.optIn(true)
        XCTAssertFalse(app.releases.refreshOptIn)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
        let generation = UUID()
        app.bus.link.deviceChatGeneration = generation
        app.bus.link.chatStorage = .ready
        app.releases.optIn(true)
        XCTAssertEqual(try store.grant().deviceChatGeneration, generation)
        app.bus.link.chatStorage = .unavailable
        app.releases.optIn(false)
        XCTAssertFalse(app.releases.refreshOptIn)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
        app.bus.update(RoomConditions())
    }

    @MainActor func testDamagedReleaseDestinationRequiresDeletionAndFreshConsentWithoutRepeatingAVersion() async throws {
        for field in ["thread", "deviceChatGeneration"] {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            let old = try previousSubmission(in: store, generation: UUID())
            let history = try store.grant().receipts
            var fields = try LinkWire.object(Data(contentsOf: store.record))
            fields[field] = "invalid"
            let damaged = try LinkWire.encode(fields)
            try damaged.write(to: store.record, options: [.atomic, .completeFileProtection])
            let app = store.launch("1.2")
            let repairedBook = UUID()
            app.bus.link.deviceChatGeneration = repairedBook
            await store.reconnect(app.bus)
            XCTAssertFalse(app.releases.refreshOptIn)
            XCTAssertTrue(app.releases.cleanupPending)
            XCTAssertTrue(app.releases.needsRemovalConfirmation)
            XCTAssertFalse(app.releases.cannotCheckSharing)
            app.releases.optIn(true)
            XCTAssertEqual(try Data(contentsOf: store.record), damaged)
            XCTAssertTrue(store.posts.isEmpty)

            app.releases.optIn(false)
            XCTAssertFalse(app.releases.cleanupPending)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
            let retained = try LinkWire.object(Data(contentsOf: store.receipts))
            XCTAssertEqual(Set(retained.keys), ["registration", "receipts"])
            app.releases.optIn(true)
            let fresh = try store.grant()
            XCTAssertTrue(app.releases.refreshOptIn)
            XCTAssertNotEqual(fresh.thread.uuidString, old)
            XCTAssertEqual(fresh.deviceChatGeneration, repairedBook)
            XCTAssertEqual(fresh.receipts, history)
            XCTAssertNil(fresh.submitted("1.1"))
            XCTAssertEqual(fresh.last, "1.2")
            app.bus.update(RoomConditions())

            let rollback = store.launch("1.1", connected: false)
            rollback.bus.link.deviceChatGeneration = repairedBook
            store.connect(rollback.bus)
            await store.reconnect(rollback.bus)
            XCTAssertTrue(store.posts.isEmpty)
            rollback.bus.update(RoomConditions())
            let upgrade = store.launch("1.3", connected: false)
            upgrade.bus.link.deviceChatGeneration = repairedBook
            let posted = expectation(description: "Only a later version to the new destination")
            upgrade.bus.postUpdate = { _, id, allowed, submit in
                XCTAssertTrue(allowed())
                XCTAssertEqual(id, fresh.thread)
                try submit()
                store.posts.append(id)
                posted.fulfill()
            }
            store.connect(upgrade.bus)
            await fulfillment(of: [posted], timeout: 2)
            await store.reconnect(upgrade.bus)
            XCTAssertEqual(store.posts, [fresh.thread])
            upgrade.bus.update(RoomConditions())
        }
    }

    @MainActor func testUnverifiedReleaseSettingsCannotBeDeletedOrOverwrittenDuringRecovery() async throws {
        enum Damage: CaseIterable { case differentOwner, invalidHistory, replacementDuringDeletion, newGrant, observation }
        for damage in Damage.allCases {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            _ = try previousSubmission(in: store)
            var fields = try LinkWire.object(Data(contentsOf: store.record))
            let foreign = try JSONEncoder().encode(ReleaseConsent(owner: "other", last: "1.0", thread: UUID()))
            fields["thread"] = "invalid"
            let recoverable = try LinkWire.encode(fields)
            fields["announced"] = ["invalid"]
            let unreadable = damage == .invalidHistory ? try LinkWire.encode(fields) : foreign
            switch damage {
            case .differentOwner, .invalidHistory:
                try unreadable.write(to: store.record, options: [.atomic, .completeFileProtection])
            case .replacementDuringDeletion:
                try recoverable.write(to: store.record, options: [.atomic, .completeFileProtection])
            case .newGrant:
                try FileManager.default.removeItem(at: store.record)
            case .observation: break
            }
            var replace = damage == .replacementDuringDeletion || damage == .newGrant || damage == .observation
            let app = store.launch(damage == .observation ? "1.3" : "1.2", metadata: { url in
                if replace {
                    replace = false
                    try foreign.write(to: store.record, options: [.atomic, .completeFileProtection])
                }
                try ConsentSandbox.protect(url)
            })
            if damage == .replacementDuringDeletion {
                XCTAssertTrue(app.releases.needsRemovalConfirmation)
                app.releases.optIn(false)
            } else if damage == .newGrant {
                app.releases.optIn(true)
            }
            await store.reconnect(app.bus)
            XCTAssertTrue(app.releases.cannotCheckSharing)
            XCTAssertFalse(app.releases.refreshOptIn)
            let message = app.releases.cleanupMessage
            app.releases.optIn(false)
            app.releases.optIn(true)
            app.releases.recheckSharing()
            XCTAssertTrue(app.releases.cannotCheckSharing)
            XCTAssertEqual(try Data(contentsOf: store.record), unreadable)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.staging.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.receipts.path))
            XCTAssertTrue(store.posts.isEmpty)

            try recoverable.write(to: store.record, options: [.atomic, .completeFileProtection])
            app.releases.recheckSharing()
            XCTAssertFalse(app.releases.cannotCheckSharing)
            XCTAssertTrue(app.releases.cleanupPending)
            XCTAssertNotEqual(app.releases.cleanupMessage, message)
            app.releases.optIn(false)
            XCTAssertFalse(app.releases.cleanupPending)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.receipts.path))
            app.bus.update(RoomConditions())
        }
    }

    @MainActor func testUnsentReleaseRetainsItsGrantAndFirstPostUntilHandoff() async throws {
        enum Stop: CaseIterable { case protectedChat, withdrawn, metadata, changedBytes, lastCheck }
        for stop in Stop.allCases {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            let previous = try previousSubmission(in: store)
            let thread = try XCTUnwrap(UUID(uuidString: previous))
            let original = try Data(contentsOf: store.record)
            let choice = try JSONDecoder().decode(ReleaseConsent.self, from: original)
            let submitted = try XCTUnwrap(choice.submitted("1.2"))
            var blocked = true
            var permitted = true
            var locked = false
            var preparations = 0
            let app = store.launch("1.2", connected: false, metadata: { url in
                preparations += 1
                XCTAssertEqual(url, store.staging)
                XCTAssertEqual(try Data(contentsOf: store.record), original)
                XCTAssertEqual(try JSONDecoder().decode(ReleaseConsent.self, from: Data(contentsOf: url)), submitted)
                if blocked, stop == .metadata { throw CocoaError(.fileWriteNoPermission) }
                if blocked, stop == .changedBytes { try Data([0]).write(to: url) }
                if blocked, stop == .lastCheck { permitted = false }
                try ConsentSandbox.protect(url)
            })
            let bus = app.bus
            defer { bus.update(RoomConditions()) }
            var chatFile: Data?
            let chats = LinkChatStorage(read: {
                if locked { throw LinkFailure.locked }
                return chatFile
            }, write: { chatFile = $0 })
            chats.load(newPairing: true)
            // A locked existing chat and a brand new 404 conversation have
            // distinct reservation rules. Neither should consume the version.
            let existing = stop == .protectedChat
            if existing { XCTAssertTrue(try chats.claimDeviceChat(thread)) }
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let client = LinkChatClient(mux: peer.mux, node: "update-test")
            var posts = 0
            var subscriptions = 0
            let stopped = expectation(description: "Local failure before handoff")
            let sent = expectation(description: "Exactly one POST after recovery")
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                let fields = try LinkWire.object(request.body)
                let destination = try XCTUnwrap(fields["session_id"] as? String)
                XCTAssertEqual(UUID(uuidString: destination), thread)
                if request.path == "/chat/subscribe" {
                    subscriptions += 1
                    let missing = !existing && posts == 0
                    try peer.send(request.stream, status: missing ? 404 : 200, end: missing)
                    return
                }
                XCTAssertEqual(request.path, "/chat/stream")
                XCTAssertFalse(blocked)
                XCTAssertEqual(try JSONDecoder().decode(ReleaseConsent.self, from: Data(contentsOf: store.record)), submitted)
                posts += 1
                let receipt: LinkObject = ["message_id": "version", "session_id": destination, "is_thread": true]
                try peer.send(request.stream, status: 200, body: LinkWire.encode(receipt), end: true)
            }
            bus.postUpdate = { message, id, authorized, submit in
                XCTAssertEqual(message, choice.notice("1.2"))
                XCTAssertEqual(id, thread)
                do {
                    try await chats.postUpdate(message, thread: id, client: client,
                                               authorized: { permitted && authorized() }) {
                        try submit()
                        XCTAssertEqual(try Data(contentsOf: store.record), original)
                        if blocked, stop == .protectedChat { locked = true }
                        if blocked, stop == .withdrawn { permitted = false }
                    }
                    sent.fulfill()
                } catch {
                    if blocked { stopped.fulfill() } else { XCTFail("Retry failed for \(stop)") }
                    throw error
                }
            }
            store.connect(bus)
            await fulfillment(of: [stopped], timeout: 2)
            XCTAssertEqual(posts, 0)
            XCTAssertEqual(subscriptions, 1)
            XCTAssertEqual(preparations, stop == .protectedChat || stop == .withdrawn ? 0 : 1)
            XCTAssertEqual(try Data(contentsOf: store.record), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.staging.path))
            XCTAssertTrue(app.releases.refreshOptIn)
            locked = false
            permitted = true
            blocked = false
            chats.load()
            XCTAssertEqual(try chats.active(), .main)
            XCTAssertEqual(try XCTUnwrap(chats.book).needsDeviceChat(thread), !existing)
            bus.link.status = .reconnecting
            bus.link.status = .ready
            await fulfillment(of: [sent], timeout: 2)
            XCTAssertEqual(posts, 1)
            XCTAssertEqual(subscriptions, existing ? 2 : 3)
            XCTAssertFalse(try XCTUnwrap(chats.book).needsDeviceChat(thread))
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.staging.path))
            XCTAssertEqual(try store.record.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            let attributes = try FileManager.default.attributesOfItem(atPath: store.record.path)
            if let protection = attributes[.protectionKey] as? FileProtectionType {
                XCTAssertEqual(protection, .complete)
            }
            bus.update(RoomConditions())
            let cold = store.launch("1.2")
            for _ in 0..<6 { await Task.yield() }
            XCTAssertTrue(cold.releases.refreshOptIn)
            XCTAssertTrue(store.posts.isEmpty)
            XCTAssertEqual(try JSONDecoder().decode(ReleaseConsent.self, from: Data(contentsOf: store.record)), submitted)
            cold.bus.update(RoomConditions())
        }
    }

    @MainActor func testLockedFirstReservationRechecksIts404BeforeCreatingANewDestination() async throws {
        let store = try ConsentSandbox()
        defer { store.dispose() }
        try store.grantOriginalVersion()
        let original = try store.thread()
        let app = store.launch("1.1", connected: false)
        let bus = app.bus
        defer { bus.update(RoomConditions()) }
        var bytes: Data?
        var locked = false
        let chats = LinkChatStorage(read: {
            if locked { throw LinkFailure.locked }
            return bytes
        }, write: { bytes = $0 })
        chats.load(newPairing: true)
        let peer = LinkTestService()
        defer { peer.mux.close() }
        let client = LinkChatClient(mux: peer.mux, node: "update-test")
        var subscriptions = [String]()
        var posts = [String]()
        let stopped = expectation(description: "Reservation inaccessible before POST")
        let checked = expectation(description: "Same destination is missing")
        let delivered = expectation(description: "Fresh destination confirmed")
        peer.handle = { [weak peer] request in
            guard let peer, request.kind == 2 else { return }
            let fields = try LinkWire.object(request.body)
            let id = try XCTUnwrap(fields["session_id"] as? String)
            if request.path == "/chat/subscribe" {
                subscriptions.append(id.uppercased())
                try peer.send(request.stream, status: posts.isEmpty ? 404 : 200, end: posts.isEmpty)
            } else {
                XCTAssertEqual(request.path, "/chat/stream")
                posts.append(id.uppercased())
                let receipt: LinkObject = ["message_id": "version", "session_id": id, "is_thread": true]
                try peer.send(request.stream, status: 200, body: LinkWire.encode(receipt), end: true)
            }
        }
        bus.postUpdate = { message, id, authorized, submit in
            do {
                try await chats.postUpdate(message, thread: id, client: client, authorized: authorized) {
                    try submit()
                    if subscriptions.count == 1 { locked = true }
                }
                delivered.fulfill()
            } catch {
                if locked { stopped.fulfill() }
                else if case LinkFailure.http(404, _) = error { checked.fulfill() }
                else { XCTFail("Unexpected failure after unlocking") }
                throw error
            }
        }
        store.connect(bus)
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertEqual(try store.lastVersion(), "1.0")
        XCTAssertEqual(subscriptions, [original])
        XCTAssertTrue(posts.isEmpty)
        locked = false
        chats.load()
        let id = try XCTUnwrap(UUID(uuidString: original))
        XCTAssertFalse(try XCTUnwrap(chats.book).needsDeviceChat(id))
        bus.link.status = .reconnecting
        bus.link.status = .ready
        await fulfillment(of: [checked], timeout: 2)
        XCTAssertEqual(try store.lastVersion(), "1.0")
        XCTAssertEqual(subscriptions, [original, original])
        XCTAssertTrue(posts.isEmpty)
        let replacement = try store.thread()
        XCTAssertNotEqual(replacement, original)
        bus.link.status = .reconnecting
        bus.link.status = .ready
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(posts, [replacement])
        XCTAssertEqual(subscriptions, [original, original, replacement, replacement])
        XCTAssertEqual(try store.lastVersion(), "1.1")
        XCTAssertEqual(try chats.active(), .main)
    }

    @MainActor func testInterruptedStageIsDiscardedBeforeRestoreAndIncludedInOwnerErasure() async throws {
        let store = try ConsentSandbox()
        defer { store.dispose() }
        let thread = try previousSubmission(in: store)
        let previous = try Data(contentsOf: store.record)
        let choice = try JSONDecoder().decode(ReleaseConsent.self, from: previous)
        let submitted = try XCTUnwrap(choice.submitted("1.2"))
        let staged = try JSONEncoder().encode(submitted)
        try staged.write(to: store.staging, options: .completeFileProtection)
        let app = store.launch("1.2", connected: false)
        app.bus.update(RoomConditions(foreground: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.staging.path))
        XCTAssertEqual(try Data(contentsOf: store.record), previous)
        let sent = expectation(description: "The unpublished receipt cannot suppress delivery")
        app.bus.postUpdate = { _, id, authorized, submit in
            XCTAssertTrue(authorized())
            XCTAssertEqual(id.uuidString, thread)
            try submit()
            sent.fulfill()
        }
        store.connect(app.bus)
        await fulfillment(of: [sent], timeout: 2)
        XCTAssertEqual(try store.lastVersion(), "1.2")
        app.releases.optIn(false)
        app.bus.update(RoomConditions())
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.receipts.path))

        // A second interruption left a partial grant. Erase on a cold start
        // with no owner and prove no other path is stranded by a locked file.
        try previous.write(to: store.staging, options: .completeFileProtection)
        let blocked = store.launch("1.3", connected: false, remove: { url in
            if url == store.staging { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(at: url)
        })
        XCTAssertThrowsError(try blocked.bus.eraseOwnerData())
        XCTAssertTrue(blocked.releases.cleanupPending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.receipts.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.staging.path))
        let retry = store.launch("1.3", connected: false)
        try retry.bus.eraseOwnerData()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).isEmpty)
        store.connect(retry.bus)
        XCTAssertFalse(retry.releases.refreshOptIn)
        XCTAssertTrue(store.posts.isEmpty)
        retry.bus.update(RoomConditions())
    }

    @MainActor func testFailedWithdrawalMetadataCannotReactivateGrantAndCleanupKeepsOnlyEarlierSubmissions() async throws {
        let store = try ConsentSandbox()
        defer { store.dispose() }
        let previous = try previousSubmission(in: store)
        let original = try Data(contentsOf: store.record)
        let app = store.launch("1.2", metadata: { _ in throw CocoaError(.fileWriteNoPermission) })
        app.releases.optIn(false)
        XCTAssertTrue(app.releases.cleanupPending)
        XCTAssertFalse(app.releases.refreshOptIn)
        XCTAssertEqual(try Data(contentsOf: store.record), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.staging.path))
        app.bus.update(RoomConditions())
        let cold = store.launch("1.3")
        XCTAssertTrue(cold.releases.cleanupPending)
        cold.releases.optIn(true)
        XCTAssertFalse(cold.releases.refreshOptIn)
        for _ in 0..<6 { await Task.yield() }
        XCTAssertTrue(store.posts.isEmpty)
        cold.releases.optIn(false)
        XCTAssertFalse(cold.releases.cleanupPending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.receipts.path))
        cold.releases.optIn(true)
        let fresh = try JSONDecoder().decode(ReleaseConsent.self, from: Data(contentsOf: store.record))
        XCTAssertEqual(fresh.owner, store.owner)
        XCTAssertNotEqual(fresh.thread.uuidString, previous)
        XCTAssertNil(fresh.submitted("1.1"))
        XCTAssertNotNil(fresh.submitted("1.2"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.staging.path))
        cold.bus.update(RoomConditions())
    }

    @MainActor func testDisabledReceiptCannotSuppressAnotherRegistrationOrSurviveOwnerErasure() async throws {
        for erase in [false, true] {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            let previous = try previousSubmission(in: store)
            let first = store.launch("1.2")
            first.releases.optIn(false)
            XCTAssertFalse(first.releases.refreshOptIn)
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.receipts.path))
            if erase {
                first.bus.discardOwner()
                try first.bus.eraseOwnerData()
                XCTAssertFalse(FileManager.default.fileExists(atPath: store.receipts.path))
            }
            first.bus.update(RoomConditions())
            // A fresh registration must not inherit an opt-in or receipt.
            // After erasure even an identical owner value starts empty.
            let registration = erase ? store.owner : "another-registration"
            @MainActor func connect(_ bus: RoomBus) {
                bus.link.owner = registration
                bus.link.vaultAccess = .ready
                bus.link.status = .ready
                bus.update(RoomConditions(foreground: true, authorized: true, linked: true,
                                          ready: true, owner: registration))
            }
            let replacement = store.launch("1.0", connected: false)
            connect(replacement.bus)
            XCTAssertFalse(replacement.releases.refreshOptIn)
            replacement.releases.optIn(true)
            XCTAssertTrue(replacement.releases.refreshOptIn)
            let current = try store.thread()
            XCTAssertNotEqual(previous, current)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.receipts.path))
            replacement.bus.update(RoomConditions())
            let next = store.launch("1.1", connected: false)
            let posted = expectation(description: "A different registration may share this version")
            next.bus.postUpdate = { message, thread, allowed, mark in
                XCTAssertTrue(allowed())
                XCTAssertEqual(thread.uuidString, current)
                XCTAssertTrue(message.contains("1.1 (previously 1.0)"))
                try mark()
                posted.fulfill()
            }
            connect(next.bus)
            await fulfillment(of: [posted], timeout: 2)
            XCTAssertTrue(store.posts.isEmpty)
            next.bus.update(RoomConditions())
        }
    }

    @MainActor func testInterruptedOffLeavesOnlyReceiptsAndRevocationUntilCleanupOrErasure() async throws {
        let store = try ConsentSandbox()
        defer { store.dispose() }
        let previous = try previousSubmission(in: store)
        try FileManager.default.createDirectory(at: store.receipts, withIntermediateDirectories: false)
        let blocked = store.launch("1.2")
        blocked.releases.optIn(false)
        XCTAssertTrue(blocked.releases.cleanupPending)
        XCTAssertFalse(blocked.releases.refreshOptIn)
        let residual = try Data(contentsOf: store.record)
        XCTAssertEqual(Set(try LinkWire.object(residual).keys), ["registration", "receipts"])
        XCTAssertNil(residual.range(of: Data(store.owner.utf8)))
        XCTAssertNil(residual.range(of: Data(previous.utf8)))
        XCTAssertNil(residual.range(of: Data("1.2".utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(ReleaseConsent.self, from: residual))
        blocked.bus.update(RoomConditions())

        let cold = store.launch("1.3")
        cold.releases.optIn(true)
        XCTAssertTrue(cold.releases.cleanupPending)
        XCTAssertFalse(cold.releases.refreshOptIn)
        try FileManager.default.removeItem(at: store.receipts)
        cold.releases.optIn(false)
        XCTAssertFalse(cold.releases.cleanupPending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
        let saved = try Data(contentsOf: store.receipts)
        try Data([0]).write(to: store.receipts, options: .atomic)
        cold.releases.optIn(true)
        XCTAssertFalse(cold.releases.refreshOptIn)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
        try saved.write(to: store.receipts, options: .atomic)
        cold.releases.optIn(true)
        XCTAssertTrue(cold.releases.refreshOptIn)
        XCTAssertEqual(try store.lastVersion(), "1.3")
        XCTAssertNotEqual(try store.thread(), previous)
        let fresh = try JSONDecoder().decode(ReleaseConsent.self, from: Data(contentsOf: store.record))
        XCTAssertNil(fresh.submitted("1.1"))
        XCTAssertNotNil(fresh.submitted("1.2"))
        cold.releases.optIn(false)
        cold.bus.update(RoomConditions())
        let erasing = store.launch("1.4", remove: { _ in throw CocoaError(.fileWriteNoPermission) })
        erasing.bus.discardOwner()
        XCTAssertThrowsError(try erasing.bus.eraseOwnerData())
        XCTAssertTrue(erasing.releases.cleanupPending)
        XCTAssertFalse(erasing.releases.refreshOptIn)
        erasing.bus.update(RoomConditions())
        let retry = store.launch("1.5", connected: false)
        try retry.bus.eraseOwnerData()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.receipts.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
        store.connect(retry.bus)
        for _ in 0..<6 { await Task.yield() }
        XCTAssertFalse(retry.releases.refreshOptIn)
        XCTAssertTrue(store.posts.isEmpty)
        retry.bus.update(RoomConditions())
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

    @MainActor func testLateRefusalBeforeHandoffCannotUndoANewerSuccessfulPost() async throws {
        let store = try ConsentSandbox()
        defer { store.dispose() }
        try store.grantOriginalVersion()
        let original = try store.thread()
        let app = store.launch("1.1", connected: false)
        let bus = app.bus
        defer { bus.update(RoomConditions()) }
        let queued = expectation(description: "First subscription pending")
        let sent = expectation(description: "New connection delivered")
        let returned = expectation(description: "Old subscription returned a refusal")
        var delayed: CheckedContinuation<Void, Never>?
        var attempts = 0
        bus.postUpdate = { _, id, authorized, submit in
            attempts += 1
            XCTAssertEqual(id.uuidString, original)
            if attempts == 1 {
                await withCheckedContinuation { waiting in
                    delayed = waiting
                    queued.fulfill()
                }
                XCTAssertFalse(authorized())
                returned.fulfill()
                throw LinkFailure.http(410, nil)
            }
            XCTAssertEqual(attempts, 2)
            try submit()
            sent.fulfill()
        }
        store.connect(bus)
        await fulfillment(of: [queued], timeout: 2)
        bus.link.status = .reconnecting
        bus.link.status = .ready
        await fulfillment(of: [sent], timeout: 2)
        delayed?.resume()
        await fulfillment(of: [returned], timeout: 2)
        for _ in 0..<6 { await Task.yield() }
        XCTAssertEqual(try store.lastVersion(), "1.1")
        XCTAssertEqual(try store.thread(), original)
        bus.link.status = .reconnecting
        bus.link.status = .ready
        for _ in 0..<6 { await Task.yield() }
        XCTAssertEqual(attempts, 2)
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

#if os(iOS)
extension ReleaseConsentTests {
    @MainActor func testDefiniteRefusalSurvivesTemporaryReadOrWriteFailureOnTheSameGrant() async throws {
        enum Failure: CaseIterable { case write, read, delayed }
        for failure in Failure.allCases {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            let old = try previousSubmission(in: store)
            let first = try store.grant()
            let submitted = try XCTUnwrap(first.submitted("1.2"))
            let hidden = store.directory.appending(path: "inaccessible")
            let wall = Date(timeIntervalSinceReferenceDate: 1_000)
            var elapsed: TimeInterval = 2_000
            var blocked = false
            var blockedWrites = 0
            let failedSave = failure == .read ? nil : expectation(description: "Refusal could not be saved")
            let app = store.launch("1.2", connected: false, now: { wall }, uptime: { elapsed }, metadata: { url in
                if blocked {
                    blockedWrites += 1
                    if blockedWrites == 1 { failedSave?.fulfill() }
                    throw CocoaError(.fileWriteNoPermission)
                }
                try ConsentSandbox.protect(url)
            })
            let bus = app.bus
            defer { bus.update(RoomConditions()) }
            let refused = expectation(description: "Refused after the durable submission")
            let delivered = expectation(description: "Retried after the setting recovered")
            var attempts = [UUID]()
            bus.postUpdate = { text, id, permitted, submit in
                XCTAssertTrue(permitted())
                XCTAssertTrue(text.contains("1.2 (previously 1.1)"))
                attempts.append(id)
                if attempts.count == 1 {
                    XCTAssertEqual(id.uuidString, old)
                    try submit()
                    XCTAssertEqual(try store.grant(), submitted)
                    if failure == .read {
                        try FileManager.default.moveItem(at: store.record, to: hidden)
                        try FileManager.default.createDirectory(at: store.record, withIntermediateDirectories: false)
                    } else {
                        blocked = true
                    }
                    refused.fulfill()
                    if failure == .delayed { throw LinkFailure.http(429, 90) }
                    throw LinkFailure.http(410, nil)
                }
                XCTAssertEqual(attempts.count, 2)
                XCTAssertFalse(blocked)
                let restored = try store.grant()
                XCTAssertEqual(restored.thread, id)
                XCTAssertEqual(restored.receipts, first.receipts)
                if failure == .delayed {
                    XCTAssertEqual(id.uuidString, old)
                    XCTAssertGreaterThanOrEqual(elapsed, 2_090)
                } else {
                    XCTAssertNotEqual(id.uuidString, old)
                }
                try submit()
                delivered.fulfill()
            }
            store.connect(bus)
            await fulfillment(of: [refused], timeout: 2)
            if let failedSave { await fulfillment(of: [failedSave], timeout: 2) }
            await store.reconnect(bus)
            XCTAssertEqual(attempts.count, 1)
            if failure == .read {
                try FileManager.default.removeItem(at: store.record)
                try FileManager.default.moveItem(at: hidden, to: store.record)
            } else {
                XCTAssertGreaterThanOrEqual(blockedWrites, 2)
                blocked = false
            }
            XCTAssertEqual(try store.grant(), submitted)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.staging.path))
            if failure == .delayed {
                elapsed += 30
                await store.reconnect(bus)
                XCTAssertEqual(attempts.count, 1)
                let waiting = try store.grant()
                XCTAssertEqual(waiting.retryAfter, wall.addingTimeInterval(90))
                XCTAssertEqual(waiting.retryWait(at: .init(wall: wall, elapsed: elapsed)), 60)
                elapsed += 60
            }
            await store.reconnect(bus)
            await fulfillment(of: [delivered], timeout: 2)
            await store.reconnect(bus)
            XCTAssertEqual(attempts.count, 2)
            let saved = try store.grant()
            XCTAssertEqual(saved.receipts, submitted.receipts)
            XCTAssertEqual(saved.last, "1.2")
            XCTAssertEqual(saved.thread, attempts.last)
        }
    }

    @MainActor func testDefiniteRefusalWaitsForTheSamePhonePolicyAcrossForegroundReentry() async throws {
        enum Timing: CaseIterable {
            case failedSave, protectedStaging, whileAway, afterReturn, delayed, beforePost, unreadablePhone
        }
        for timing in Timing.allCases {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            let original = try previousSubmission(in: store)
            let before = try store.grant()
            let source = RegistrationFixture()
            let policy = UUID()
            source.record?.noticePolicyID = policy
            let wall = Date(timeIntervalSinceReferenceDate: 3_000)
            var elapsed: TimeInterval = 5_000
            var blockOnce = false
            var stagingLocked = false
            let failWrite = timing == .failedSave || timing == .delayed ||
                timing == .unreadablePhone || timing == .protectedStaging
            let failed = failWrite ? expectation(description: "Only the refusal save failed") : nil
            let (room, _) = store.roomWithPhone(source, now: { wall }, uptime: { elapsed }, remove: { url in
                if stagingLocked && url == store.staging { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.removeItem(at: url)
            }, metadata: { url in
                if blockOnce {
                    blockOnce = false
                    stagingLocked = timing == .protectedStaging
                    failed?.fulfill()
                    throw CocoaError(.fileWriteNoPermission)
                }
                try ConsentSandbox.protect(url)
            })
            let bus = room.bus
            var waiting: CheckedContinuation<Void, Never>?
            defer {
                room.phaseChanged(.background, protectedData: true)
                waiting?.resume()
            }
            let first = expectation(description: "First attempt")
            let refused = expectation(description: "First attempt explicitly rejected")
            let delivered = expectation(description: "Only the new writer can send")
            var oldAllowed: (@MainActor () -> Bool)?
            var oldSubmit: (@MainActor () throws -> Void)?
            var posts = [UUID]()
            bus.postUpdate = { [weak bus] _, id, allowed, submit in
                XCTAssertTrue(allowed())
                XCTAssertEqual(bus?.noticePolicyID, policy)
                XCTAssertEqual(bus?.noticePermissionPending, false)
                posts.append(id)
                if posts.count == 1 {
                    XCTAssertEqual(id.uuidString, original)
                    oldAllowed = allowed
                    oldSubmit = submit
                    if timing != .beforePost { try submit() }
                    if failWrite {
                        blockOnce = true
                        first.fulfill()
                    } else {
                        await withCheckedContinuation { resume in
                            waiting = resume
                            first.fulfill()
                        }
                        XCTAssertFalse(allowed())
                    }
                    refused.fulfill()
                    if timing == .delayed { throw LinkFailure.http(429, 90) }
                    throw LinkFailure.http(410, nil)
                }
                XCTAssertEqual(posts.count, 2)
                XCTAssertEqual(oldAllowed?(), false)
                XCTAssertThrowsError(try oldSubmit?())
                let restored = try store.grant()
                XCTAssertEqual(restored.thread, id)
                XCTAssertEqual(restored.receipts, before.receipts)
                if timing == .delayed {
                    XCTAssertEqual(id.uuidString, original)
                    XCTAssertGreaterThanOrEqual(elapsed, 5_090)
                } else {
                    XCTAssertNotEqual(id.uuidString, original)
                }
                try submit()
                delivered.fulfill()
            }

            room.phaseChanged(.active, protectedData: true)
            room.sync()
            await fulfillment(of: [first], timeout: 2)
            if let failed { await fulfillment(of: [failed], timeout: 2) }
            let saved = try Data(contentsOf: store.record)
            let oldPermission = bus.chatPermissionRevision
            let revision = bus.noticePermissionRevision
            room.phaseChanged(.background, protectedData: true)
            XCTAssertTrue(bus.noticePermissionPending)
            XCTAssertFalse(bus.chatAllowed)
            XCTAssertNotEqual(bus.chatPermissionRevision, oldPermission)
            XCTAssertEqual(oldAllowed?(), false)
            if timing != .afterReturn {
                waiting?.resume()
                waiting = nil
                await fulfillment(of: [refused], timeout: 2)
                for _ in 0..<6 { await Task.yield() }
            }
            XCTAssertEqual(try Data(contentsOf: store.record), saved)
            if timing == .unreadablePhone {
                source.failLoad = true
                room.phaseChanged(.active, protectedData: true)
                room.sync()
                XCTAssertTrue(bus.noticePermissionPending)
                XCTAssertFalse(bus.chatAllowed)
                XCTAssertEqual(try Data(contentsOf: store.record), saved)
                room.phaseChanged(.background, protectedData: true)
                source.failLoad = false
            }
            elapsed += 30
            room.phaseChanged(.active, protectedData: true)
            XCTAssertTrue(bus.noticePermissionPending)
            XCTAssertFalse(bus.chatAllowed)
            XCTAssertEqual(try Data(contentsOf: store.record), saved)
            if timing == .protectedStaging {
                XCTAssertTrue(FileManager.default.fileExists(atPath: store.staging.path))
                stagingLocked = false
            }
            room.sync()
            XCTAssertFalse(bus.noticePermissionPending)
            XCTAssertTrue(bus.chatAllowed)
            XCTAssertEqual(bus.noticePermissionRevision, revision)
            XCTAssertEqual(posts.count, 1)
            bus.link.status = .ready
            room.sync()
            if timing == .afterReturn {
                for _ in 0..<6 { await Task.yield() }
                XCTAssertEqual(posts.count, 1)
                waiting?.resume()
                waiting = nil
                await fulfillment(of: [refused], timeout: 2)
            } else if timing == .delayed {
                for _ in 0..<6 { await Task.yield() }
                let delayed = try store.grant()
                XCTAssertEqual(posts.count, 1)
                XCTAssertEqual(delayed.retryAfter, wall.addingTimeInterval(90))
                XCTAssertEqual(delayed.retryWait(at: .init(wall: wall, elapsed: elapsed)), 60)
                elapsed += 60
                await store.reconnect(bus)
            }
            await fulfillment(of: [delivered], timeout: 2)
            await store.reconnect(bus)
            XCTAssertEqual(posts.count, 2)
            XCTAssertEqual(try store.grant().receipts, before.submitted("1.2")?.receipts)
            XCTAssertEqual(try store.lastVersion(), "1.2")
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.staging.path))
        }
    }

    @MainActor func testReentryCannotReuseARefusalAcrossPolicyGrantOrRegistrationChanges() async throws {
        enum Change: CaseIterable { case policy, requiredPhone, grant, registration, uncertain }
        for change in Change.allCases {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            _ = try previousSubmission(in: store)
            let source = RegistrationFixture()
            source.record?.noticePolicyID = UUID()
            let (room, service) = store.roomWithPhone(source)
            let bus = room.bus
            let submitted = expectation(description: "Sent before leaving")
            let returned = expectation(description: "Old response arrived")
            var waiting: CheckedContinuation<Void, Never>?
            defer {
                room.phaseChanged(.background, protectedData: true)
                waiting?.resume()
            }
            var attempts = 0
            bus.postUpdate = { _, _, allowed, submit in
                attempts += 1
                guard attempts == 1 else { XCTFail("Obsolete retry"); return }
                try submit()
                await withCheckedContinuation { resume in
                    waiting = resume
                    submitted.fulfill()
                }
                XCTAssertFalse(allowed())
                XCTAssertThrowsError(try submit())
                returned.fulfill()
                throw LinkFailure.http(change == .uncertain ? 503 : 410, nil)
            }
            room.phaseChanged(.active, protectedData: true)
            room.sync()
            await fulfillment(of: [submitted], timeout: 2)
            let receipt = try store.grant()
            let revision = bus.noticePermissionRevision
            let policy = bus.noticePolicyID
            room.phaseChanged(.background, protectedData: true)
            switch change {
            case .policy: source.record?.noticePolicyID = UUID()
            case .requiredPhone: source.record?.preferences.requiresPhone = true
            case .registration:
                bus.link.owner = "another-registration"
                bus.link.owner = store.owner
            case .grant, .uncertain: break
            }
            room.phaseChanged(.active, protectedData: true)
            room.sync()
            if change == .requiredPhone {
                XCTAssertFalse(bus.chatAllowed)
                XCTAssertNotEqual(bus.noticePermissionRevision, revision)
                // Even a later return to the original settings cannot
                // restore the authorization of the interrupted writer.
                room.phaseChanged(.background, protectedData: true)
                source.record?.preferences.requiresPhone = false
                room.phaseChanged(.active, protectedData: true)
                room.sync()
            }
            if change == .policy {
                XCTAssertEqual(bus.noticePermissionRevision, revision)
                XCTAssertNotEqual(bus.noticePolicyID, policy)
            }
            if change == .grant {
                service.optIn(false)
                XCTAssertFalse(service.refreshOptIn)
                service.optIn(true)
                XCTAssertNotEqual(try store.grant().thread, receipt.thread)
            }
            XCTAssertTrue(bus.chatAllowed)
            XCTAssertTrue(service.refreshOptIn)
            bus.link.status = .ready
            room.sync()
            let expected = try store.grant()
            if change != .grant { XCTAssertEqual(expected, receipt) }
            waiting?.resume()
            waiting = nil
            await fulfillment(of: [returned], timeout: 2)
            await store.reconnect(bus)
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(try store.grant(), expected)
            XCTAssertNil(try store.grant().submitted("1.1"))
            XCTAssertNil(try store.grant().submitted("1.2"))
        }
    }

    @MainActor func testLostOrObsoleteRefusalCannotUndoTheStoredReceipt() async throws {
        enum Stop: CaseIterable { case uncertain, replaced, withdrawn, permission, requiredProofLost, owner, restart }
        for stop in Stop.allCases {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            _ = try previousSubmission(in: store)
            var blocked = false
            let app = store.launch("1.2", connected: false, metadata: { url in
                if blocked { throw CocoaError(.fileWriteNoPermission) }
                try ConsentSandbox.protect(url)
            })
            let bus = app.bus
            defer { bus.update(RoomConditions()) }
            let first = expectation(description: "First submission")
            var requiredPhone: PhoneArchive?
            if stop == .requiredProofLost {
                var archive = try XCTUnwrap(RegistrationFixture().record)
                archive.owner = store.owner
                archive.preferences.requiresPhone = true
                requiredPhone = archive
            }
            var attempts = 0
            bus.postUpdate = { _, _, _, submit in
                attempts += 1
                try submit()
                blocked = true
                first.fulfill()
                throw LinkFailure.http(stop == .uncertain ? 503 : 410, nil)
            }
            store.connect(bus)
            if let requiredPhone {
                PhonePriority.apply(requiredPhone, liveProof: true, busy: false, to: bus)
                XCTAssertTrue(bus.chatAllowed)
            }
            await fulfillment(of: [first], timeout: 2)
            for _ in 0..<6 { await Task.yield() }
            let original = try Data(contentsOf: store.record)
            XCTAssertEqual(try store.lastVersion(), "1.2")
            blocked = false
            switch stop {
            case .uncertain: break
            case .replaced:
                var other = try store.grant()
                other.thread = UUID()
                let bytes = try JSONEncoder().encode(other)
                try bytes.write(to: store.record, options: [.atomic, .completeFileProtection])
                await store.reconnect(bus)
                XCTAssertEqual(try Data(contentsOf: store.record), bytes)
                try original.write(to: store.record, options: [.atomic, .completeFileProtection])
            case .withdrawn:
                app.releases.optIn(false)
                XCTAssertFalse(app.releases.refreshOptIn)
                app.releases.optIn(true)
                XCTAssertTrue(app.releases.refreshOptIn)
                XCTAssertNotEqual(try Data(contentsOf: store.record), original)
            case .permission:
                bus.presenceAllowed = false
                bus.presenceAllowed = true
            case .requiredProofLost:
                let phone = try XCTUnwrap(requiredPhone)
                let oldPermission = bus.noticePermissionRevision
                var background = bus.conditions
                background.foreground = false
                bus.update(background)
                PhonePriority.apply(phone, liveProof: false, busy: false, to: bus)
                XCTAssertFalse(bus.noticePermissionPending)
                XCTAssertFalse(bus.chatAllowed)
                XCTAssertNotEqual(bus.noticePermissionRevision, oldPermission)
                PhonePriority.apply(phone, liveProof: true, busy: false, to: bus)
                store.connect(bus)
                XCTAssertTrue(bus.chatAllowed)
            case .owner:
                bus.link.owner = "other-registration"
                bus.link.owner = store.owner
            case .restart:
                bus.update(RoomConditions())
                let cold = store.launch("1.2")
                await store.reconnect(cold.bus)
                XCTAssertTrue(store.posts.isEmpty)
                cold.bus.update(RoomConditions())
                XCTAssertEqual(try Data(contentsOf: store.record), original)
                continue
            }
            await store.reconnect(bus)
            XCTAssertEqual(attempts, 1)
            if stop != .withdrawn { XCTAssertEqual(try Data(contentsOf: store.record), original) }
            XCTAssertNil(try store.grant().submitted("1.1"))
            XCTAssertNil(try store.grant().submitted("1.2"))
        }
    }

    @MainActor func testApplicationRefusalCanRestoreOnlyTheSameAuthorizedUpgrade() async throws {
        enum Outcome: CaseIterable { case refused, delayed, withdrawn, conflicting }
        for outcome in Outcome.allCases {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            try store.grantOriginalVersion()
            var wall = Date(timeIntervalSinceReferenceDate: 500)
            var uptime: TimeInterval = 2_000
            let app = store.launch("1.1", connected: false, now: { wall }, uptime: { uptime })
            let retryable = outcome == .refused || outcome == .delayed
            let bus = app.bus
            let peer = LinkTestService()
            defer { peer.mux.close(); bus.update(RoomConditions()) }
            var chatFile: Data?
            let chats = LinkChatStorage(read: { chatFile }, write: { chatFile = $0 })
            chats.load(newPairing: true)
            let client = LinkChatClient(mux: peer.mux, node: "release-test")
            let first = expectation(description: "Received first application response")
            let accepted = retryable ? expectation(description: "One retry accepted") : nil
            var posts: [String] = []
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                if request.path == "/chat/subscribe" {
                    try peer.send(request.stream, status: 200)
                    return
                }
                XCTAssertEqual(request.path, "/chat/stream")
                let fields = try LinkWire.object(request.body)
                let thread = try XCTUnwrap(fields["session_id"] as? String)
                posts.append(thread)
                var response: LinkObject = ["accepted": false]
                if outcome == .conflicting { response["message_id"] = "already-received" }
                if posts.count > 1 {
                    response = ["message_id": "received", "session_id": thread, "is_thread": true]
                }
                let headers = outcome == .delayed && posts.count == 1
                    ? [("Date", "Thu, 01 Jan 2026 00:00:00 GMT"), ("Retry-After", "Thu, 01 Jan 2026 00:01:30 GMT")]
                    : []
                try peer.send(request.stream, status: 200, body: LinkWire.encode(response), headers: headers, end: true)
            }
            bus.postUpdate = { [weak releases = app.releases] message, thread, allowed, submit in
                defer {
                    if posts.count == 1 {
                        if outcome == .withdrawn { releases?.optIn(false) }
                        first.fulfill()
                    }
                }
                try await chats.postUpdate(message, thread: thread, client: client,
                                           authorized: allowed, beforePost: submit)
                accepted?.fulfill()
            }
            store.connect(bus)
            await fulfillment(of: [first], timeout: 2)
            for _ in 0..<8 { await Task.yield() }
            if outcome == .withdrawn {
                XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
            } else {
                XCTAssertEqual(try store.lastVersion(), retryable ? "1.0" : "1.1")
            }
            if outcome == .delayed {
                let saved = try JSONDecoder().decode(ReleaseConsent.self, from: Data(contentsOf: store.record))
                XCTAssertEqual(saved.retryAfter, wall.addingTimeInterval(90))
                wall.addTimeInterval(7200)
                uptime += 89
                bus.link.status = .reconnecting
                bus.link.status = .ready
                for _ in 0..<8 { await Task.yield() }
                XCTAssertEqual(posts.count, 1)
                uptime += 1
            }
            bus.link.status = .reconnecting
            bus.link.status = .ready
            if let accepted { await fulfillment(of: [accepted], timeout: 2) }
            for _ in 0..<8 { await Task.yield() }
            bus.link.status = .reconnecting
            bus.link.status = .ready
            for _ in 0..<8 { await Task.yield() }
            XCTAssertEqual(posts.count, retryable ? 2 : 1)
            XCTAssertEqual(Set(posts).count, 1)
            XCTAssertEqual(try chats.active(), .main)
            if outcome == .withdrawn { XCTAssertFalse(app.releases.refreshOptIn) }
            else { XCTAssertEqual(try store.lastVersion(), "1.1") }
        }
    }

    @MainActor func testDeviceTransportRetriesOnlyRefusedVersionsOnAnAuthorizedNewConnection() async throws {
        for code in [403, 410, 429, 200, 409, 503, 0] {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            try store.grantOriginalVersion()
            var clock = Date(timeIntervalSinceReferenceDate: 500)
            var elapsed: TimeInterval = 2_000
            let upgrade = store.launch("1.1", connected: false, now: { clock }, uptime: { elapsed })
            let bus = upgrade.bus
            var chatFile: Data?
            let chats = LinkChatStorage(read: { chatFile }, write: { chatFile = $0 })
            chats.load(newPairing: true)
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let client = LinkChatClient(mux: peer.mux, node: "update-test")
            let declined = expectation(description: "First attempt complete")
            let retryable = [403, 410, 429].contains(code)
            let delivered = retryable ? expectation(description: "Second attempt accepted") : nil
            var threads = [String]()
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                let fields = try LinkWire.object(request.body)
                let thread = try XCTUnwrap(fields["session_id"] as? String)
                if request.path == "/chat/subscribe" {
                    try peer.send(request.stream, status: 200)
                    return
                }
                XCTAssertEqual(request.path, "/chat/stream")
                XCTAssertEqual(try store.lastVersion(), "1.1")
                threads.append(thread)
                if code == 0 { peer.mux.close(); return }
                if threads.count == 1 {
                    try peer.send(request.stream, status: code, body: Data("{}".utf8),
                                  headers: [("Retry-After", "90")], end: true)
                } else {
                    let receipt: LinkObject = ["message_id": "version", "session_id": thread, "is_thread": true]
                    try peer.send(request.stream, status: 200, body: LinkWire.encode(receipt), end: true)
                }
            }
            bus.postUpdate = { message, thread, allowed, submit in
                defer { if threads.count == 1 { declined.fulfill() } }
                try await chats.postUpdate(message, thread: thread, client: client,
                                           authorized: allowed, beforePost: submit)
                delivered?.fulfill()
            }
            store.connect(bus)
            await fulfillment(of: [declined], timeout: 2)
            for _ in 0..<6 { await Task.yield() }
            XCTAssertEqual(try store.lastVersion(), retryable ? "1.0" : "1.1")
            if code == 429 {
                let record = try JSONDecoder().decode(ReleaseConsent.self, from: Data(contentsOf: store.record))
                XCTAssertEqual(record.retryAfter, clock.addingTimeInterval(90))
                bus.link.status = .reconnecting
                bus.link.status = .ready
                for _ in 0..<6 { await Task.yield() }
                XCTAssertEqual(threads.count, 1)
                clock.addTimeInterval(91)
                elapsed += 91
            }
            bus.link.status = .reconnecting
            bus.link.status = .ready
            if let delivered { await fulfillment(of: [delivered], timeout: 2) }
            for _ in 0..<6 { await Task.yield() }
            XCTAssertEqual(threads.count, retryable ? 2 : 1)
            XCTAssertEqual(threads.first == threads.last, code != 410)
            XCTAssertEqual(try store.lastVersion(), "1.1")
            XCTAssertEqual(try chats.active(), .main)
            bus.update(RoomConditions())
        }
    }
}
#endif

#if os(iOS)
extension ReleaseConsentTests {
    @MainActor func testColdUpdateLaunchSavesTheRemainingWaitAndKeepsExactlyOneRecipient() async throws {
        enum Start: CaseIterable, Equatable { case reopen, reboot, oldFormat }
        for start in Start.allCases {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            try store.grantOriginalVersion()
            let wall = Date(timeIntervalSinceReferenceDate: 1_000)
            let original = try JSONDecoder().decode(ReleaseConsent.self, from: Data(contentsOf: store.record))
            let sent = try XCTUnwrap(original.submitted("1.1"))
            let refused = try XCTUnwrap(original.recovering("1.1", saved: sent, failure: LinkFailure.http(429, 90),
                                                           now: wall, uptime: 50))
            var encoded = try JSONEncoder().encode(refused)
            if start == .oldFormat {
                var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
                fields.removeValue(forKey: "serviceDelay")
                encoded = try JSONSerialization.data(withJSONObject: fields)
            }
            try encoded.write(to: store.record, options: .atomic)
            let firstUptime: TimeInterval = start == .reboot ? 5 : 55
            let firstWall = wall.addingTimeInterval(start == .oldFormat ? 5 : 3600)
            let waiting = store.launch("1.1", now: { firstWall }, uptime: { firstUptime })
            for _ in 0..<8 { await Task.yield() }
            XCTAssertTrue(waiting.releases.refreshOptIn)
            XCTAssertTrue(store.posts.isEmpty)
            let saved = try JSONDecoder().decode(ReleaseConsent.self, from: Data(contentsOf: store.record))
            let expectedStart: TimeInterval = start == .reboot ? 0 : (start == .oldFormat ? 55 : 50)
            XCTAssertEqual(saved.serviceDelay?.start, expectedStart)
            XCTAssertEqual(saved.retryWait(at: .init(wall: firstWall, elapsed: firstUptime)), 85)
            XCTAssertEqual(saved.thread, original.thread)
            waiting.bus.update(RoomConditions())

            let corrected = wall.addingTimeInterval(-7200)
            let ready = store.launch("1.1", connected: false, now: { corrected }, uptime: { firstUptime + 85 })
            let received = expectation(description: "One retry after relaunch")
            ready.bus.postUpdate = { _, id, allowed, submit in
                XCTAssertTrue(allowed())
                XCTAssertEqual(id, original.thread)
                try submit()
                store.posts.append(id)
                received.fulfill()
            }
            store.connect(ready.bus)
            await fulfillment(of: [received], timeout: 2)
            ready.bus.update(RoomConditions())
            let again = store.launch("1.1")
            for _ in 0..<8 { await Task.yield() }
            XCTAssertEqual(store.posts, [original.thread])
            XCTAssertEqual(try store.lastVersion(), "1.1")
            again.bus.update(RoomConditions())
        }
    }

    @MainActor func testUpdateRetryAfterUsesElapsedTimeAcrossReconnectionsAndWithdrawal() async throws {
        for withdrawn in [false, true] {
            let store = try ConsentSandbox()
            defer { store.dispose() }
            try store.grantOriginalVersion()
            let origin: TimeInterval = 2_000
            var elapsed = origin
            var wall = Date(timeIntervalSinceReferenceDate: 100_000)
            let upgrade = store.launch("1.1", connected: false, now: { wall }, uptime: { elapsed })
            let bus = upgrade.bus
            let refused = expectation(description: "Server requested a delay")
            let delivered = withdrawn ? nil : expectation(description: "Allowed after the requested wait")
            var attempts = 0
            bus.postUpdate = { _, _, allowed, submit in
                XCTAssertTrue(allowed())
                attempts += 1
                try submit()
                if attempts == 1 {
                    refused.fulfill()
                    throw LinkFailure.http(429, 90)
                }
                XCTAssertFalse(withdrawn)
                XCTAssertGreaterThanOrEqual(elapsed, origin + 90)
                delivered?.fulfill()
            }
            store.connect(bus)
            await fulfillment(of: [refused], timeout: 2)
            for _ in 0..<8 { await Task.yield() }
            elapsed = origin + 5
            wall.addTimeInterval(3600)
            bus.link.status = .reconnecting
            bus.link.status = .ready
            for _ in 0..<8 { await Task.yield() }
            XCTAssertEqual(attempts, 1)
            if withdrawn { upgrade.releases.optIn(false) }
            elapsed = origin + 90
            wall.addTimeInterval(-7200)
            bus.link.status = .reconnecting
            bus.link.status = .ready
            if let delivered { await fulfillment(of: [delivered], timeout: 2) }
            for _ in 0..<8 { await Task.yield() }
            XCTAssertEqual(attempts, withdrawn ? 1 : 2)
            XCTAssertEqual(upgrade.releases.refreshOptIn, !withdrawn)
            bus.update(RoomConditions())
        }
    }

    @MainActor func testLateDefiniteRefusalCannotRecreateWithdrawnPermission() async throws {
        let store = try ConsentSandbox()
        defer { store.dispose() }
        try store.grantOriginalVersion()
        let upgrade = store.launch("1.1", connected: false)
        let releases = upgrade.releases
        let bus = upgrade.bus
        let returned = expectation(description: "Response after withdrawal")
        var sends = 0
        bus.postUpdate = { [weak releases] _, _, allowed, submitted in
            sends += 1
            try submitted()
            releases?.optIn(false)
            XCTAssertFalse(allowed())
            returned.fulfill()
            throw LinkFailure.http(429, 60)
        }
        store.connect(bus)
        await fulfillment(of: [returned], timeout: 2)
        bus.link.status = .reconnecting
        bus.link.status = .ready
        for _ in 0..<6 { await Task.yield() }
        XCTAssertEqual(sends, 1)
        XCTAssertFalse(releases.refreshOptIn)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.record.path))
        bus.update(RoomConditions())
    }
}
#endif
