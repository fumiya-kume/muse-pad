#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

/// No transport is installed. Every release read and device post is supplied
/// locally, including clock changes, cancellations and ambiguous delivery.
final class ReleaseServiceTests: XCTestCase {
    @MainActor private func expectFailure(_ command: RoomCommand, file: StaticString = #filePath,
                                          line: UInt = #line) async {
        do {
            _ = try await command.run([:])
            XCTFail("Interrupted or failed catalog read returned a result", file: file, line: line)
        } catch {}
    }

    @MainActor func testCurrentOfflineUnpublishedAndAvailableShareOnlyCompletedResults() async throws {
        var time = Date(timeIntervalSinceReferenceDate: 800)
        let installed = PublishedBuild(version: try XCTUnwrap(CabinVersion("1.2")), date: "2025-01-03", changes: [])
        let upgrade = PublishedBuild(version: try XCTUnwrap(CabinVersion("1.3")), date: "2025-02-05", changes: ["New"])
        var reads = 0
        let service = RoomReleases(current: "1.2.0", now: { time }, load: {
            reads += 1
            switch reads {
            case 1: return [installed]
            case 2: throw URLError(.notConnectedToInternet)
            case 3: return []
            default: return [upgrade, installed]
            }
        })
        let bus = RoomBus()
        service.install(in: bus)
        let update = try XCTUnwrap(bus.commands["muserooms.update"])
        let history = try XCTUnwrap(bus.commands["muserooms.history"])
        await expectFailure(update)
        XCTAssertEqual(service.state, .initial)
        XCTAssertEqual(reads, 0)
        bus.update(RoomConditions(foreground: true))
        let current = try await update.run([:])
        XCTAssertEqual(service.state, .current)
        XCTAssertEqual(current["current_date"] as? String, installed.date)
        XCTAssertTrue(current["available"] is NSNull)
        time.addTimeInterval(59)
        _ = try await history.run([:])
        XCTAssertEqual(reads, 1)
        time.addTimeInterval(1)
        await expectFailure(update)
        XCTAssertEqual(service.state, .unavailable)
        XCTAssertNil(service.installedDate)
        XCTAssertTrue(service.catalog.isEmpty)
        await expectFailure(history)
        XCTAssertEqual(reads, 2)
        time.addTimeInterval(60)
        let missing = try await update.run([:])
        XCTAssertEqual(service.state, .unpublished)
        XCTAssertTrue(missing["current_date"] is NSNull)
        time.addTimeInterval(60)
        let offered = try await update.run(["install": true])
        XCTAssertEqual(reads, 4)
        XCTAssertEqual(service.state, .newer)
        XCTAssertEqual(offered["available"] as? String, "1.3.0")
        XCTAssertEqual(offered["installing"] as? Bool, false)
        XCTAssertEqual(offered["automatic"] as? String, "off")
        XCTAssertTrue((offered["note"] as? String)?.contains("Xcode") == true)
        var external: [URL] = []
        service.openReleasePage { external.append($0) }
        bus.update(RoomConditions(foreground: true, inCall: true))
        service.openReleasePage { external.append($0) }
        bus.update(RoomConditions())
        service.openReleasePage { external.append($0) }
        XCTAssertEqual(external.map(\.absoluteString), [ReleaseCatalog.page])
        bus.update(RoomConditions(foreground: true))
        let past = try await history.run(["since": "v1.2"])
        let entries = try XCTUnwrap(past["versions"] as? [[String: Any]])
        XCTAssertEqual(entries.compactMap { $0["version"] as? String }, ["1.3.0"])
        XCTAssertEqual(reads, 4)
    }

    @MainActor func testBackgroundAndExplicitCancellationRejectLateResultsAndAllowImmediateRetry() async throws {
        let bus = RoomBus()
        let foreground = RoomConditions(foreground: true)
        bus.update(foreground)
        let current = PublishedBuild(version: try XCTUnwrap(CabinVersion("1.0")), date: "2025-01-04", changes: [])
        var attempts = 0
        var cancel: (() -> Void)?
        let service = RoomReleases(current: "1.0", load: {
            attempts += 1
            switch attempts {
            case 1: bus.update(RoomConditions())
            case 2: cancel?()
            case 3: throw URLError(.cancelled)
            case 4: bus.update(RoomConditions(foreground: true, inCall: true))
            default: break
            }
            return [current] // a late success from an already interrupted task
        })
        service.install(in: bus)
        cancel = { [weak service] in service?.cancelLookup() }
        let update = try XCTUnwrap(bus.commands["muserooms.update"])
        let history = try XCTUnwrap(bus.commands["muserooms.history"])
        for index in 1...4 {
            bus.update(foreground)
            await expectFailure(index.isMultiple(of: 2) ? history : update)
            XCTAssertEqual(attempts, index)
            XCTAssertEqual(service.state, .cancelled)
            XCTAssertTrue(service.catalog.isEmpty)
        }
        bus.update(foreground)
        let answer = try await update.run([:])
        XCTAssertEqual(service.state, .current)
        XCTAssertEqual(answer["current_date"] as? String, current.date)
        XCTAssertEqual(attempts, 5)
    }

    @MainActor func testOneVersionOnlyRequestPerRealChangeAndOwnerAfterForegroundReentry() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = directory.appending(path: "consent.json")
        let suite = "ReleaseServiceTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var posts: [(String, UUID)] = []
        let firstPost = expectation(description: "First real version change")
        let secondPost = expectation(description: "Next real version change")

        // Each process has its own controller, bus and command registrations.
        // Only the isolated consent record and preferences survive these launches.
        @MainActor func launch(_ version: String, owner: String = "synthetic-owner")
            -> (room: RoomController, service: RoomReleases) {
            let service = RoomReleases(current: version, record: record, preferences: defaults, load: { [] })
            let room = RoomController(defaults: defaults, installFeatures: { bus, _ in
                service.install(in: bus)
                bus.retain(service)
                bus.postUpdate = { text, thread, authorized, markSubmitted in
                    XCTAssertTrue(authorized())
                    try markSubmitted()
                    XCTAssertTrue(authorized())
                    posts.append((text, thread))
                    switch posts.count {
                    case 1: firstPost.fulfill()
                    case 2: secondPost.fulfill()
                    default: XCTFail("Unexpected additional version dispatch")
                    }
                    // A lost acknowledgement must not cause an automatic replay.
                    throw URLError(.networkConnectionLost)
                }
            })
            XCTAssertEqual(room.bus.commands.keys.sorted(), ["muserooms.history", "muserooms.update"])
            room.phaseChanged(.active, protectedData: true)
            room.bus.link.owner = owner
            room.bus.link.vaultAccess = .ready
            room.bus.link.status = .ready
            PhonePriority.apply(PhoneArchive(owner: owner), liveProof: false, busy: false, to: room.bus)
            room.sync()
            return (room, service)
        }

        do {
            let first = launch("1.0")
            defer { first.room.phaseChanged(.background, protectedData: true) }
            first.service.optIn(true)
            XCTAssertTrue(first.service.refreshOptIn)
            XCTAssertTrue(posts.isEmpty)
        }
        do {
            let same = launch("1.0.0")
            defer { same.room.phaseChanged(.background, protectedData: true) }
            for _ in 0..<5 { await Task.yield() }
            XCTAssertTrue(same.service.refreshOptIn)
            XCTAssertTrue(posts.isEmpty)
        }
        do {
            let unrelated = launch("1.1", owner: "other-owner")
            defer { unrelated.room.phaseChanged(.background, protectedData: true) }
            for _ in 0..<5 { await Task.yield() }
            XCTAssertFalse(unrelated.service.refreshOptIn)
            XCTAssertTrue(posts.isEmpty)
        }
        do {
            let changed = launch("1.1")
            let room = changed.room
            defer { room.phaseChanged(.background, protectedData: true) }
            XCTAssertTrue(changed.service.refreshOptIn)
            // Leave before the queued post can run. Resume this same process,
            // keeping its original command handlers and honoring both gates.
            room.phaseChanged(.background, protectedData: true)
            for _ in 0..<5 { await Task.yield() }
            XCTAssertTrue(posts.isEmpty)
            room.bus.phoneBusy = true
            room.phaseChanged(.active, protectedData: true)
            for _ in 0..<5 { await Task.yield() }
            XCTAssertTrue(posts.isEmpty)
            room.bus.presenceAllowed = false
            room.bus.phoneBusy = false
            room.sync()
            for _ in 0..<5 { await Task.yield() }
            XCTAssertTrue(posts.isEmpty)
            room.bus.presenceAllowed = true
            room.sync()
            await fulfillment(of: [firstPost], timeout: 2)
            XCTAssertEqual(posts.map { $0.0 }, ["MusePad 1.1"])
            room.phaseChanged(.background, protectedData: true)
            room.phaseChanged(.active, protectedData: true)
            for _ in 0..<5 { await Task.yield() }
            XCTAssertEqual(posts.count, 1)
            XCTAssertEqual(room.bus.commands.keys.sorted(), ["muserooms.history", "muserooms.update"])
        }
        do {
            let reopened = launch("1.1")
            defer { reopened.room.phaseChanged(.background, protectedData: true) }
            for _ in 0..<5 { await Task.yield() }
            XCTAssertTrue(reopened.service.refreshOptIn)
            XCTAssertEqual(posts.count, 1)
        }
        do {
            let upgraded = launch("1.2")
            defer { upgraded.room.phaseChanged(.background, protectedData: true) }
            await fulfillment(of: [secondPost], timeout: 2)
            XCTAssertEqual(posts.map { $0.0 }, ["MusePad 1.1", "MusePad 1.2"])
            XCTAssertEqual(Set(posts.map { $0.1 }).count, 1)
            upgraded.service.optIn(false)
            XCTAssertFalse(upgraded.service.refreshOptIn)
        }
        let afterRevocation = launch("2.0")
        defer { afterRevocation.room.phaseChanged(.background, protectedData: true) }
        XCTAssertFalse(afterRevocation.service.refreshOptIn)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(posts.count, 2)
    }
}
#endif
