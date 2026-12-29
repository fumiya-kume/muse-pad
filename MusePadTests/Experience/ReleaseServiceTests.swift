#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

/// No transport is installed. Every release read and device post is supplied
/// locally, including clock changes, cancellations and ambiguous delivery.
final class ReleaseServiceTests: XCTestCase {
    @MainActor private func pairedBus(_ owner: String = "synthetic-owner") -> RoomBus {
        let bus = RoomBus()
        bus.link.owner = owner
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: owner))
        return bus
    }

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
        let bus = pairedBus()
        let online = bus.conditions
        let first = RoomReleases(current: "1.0", record: record, load: { [] })
        var posts: [(String, UUID)] = []
        let posted = expectation(description: "Version dispatch")
        bus.postDevice = { text, thread in
            posts.append((text, thread))
            posted.fulfill()
            throw URLError(.networkConnectionLost)
        }
        first.install(in: bus)
        first.optIn(true)
        XCTAssertTrue(first.refreshOptIn)
        let same = RoomReleases(current: "1.0.0", record: record, load: { [] })
        same.install(in: bus)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(same.refreshOptIn)
        XCTAssertTrue(posts.isEmpty)

        let wrongBus = pairedBus("other-owner")
        wrongBus.postDevice = bus.postDevice
        let unrelated = RoomReleases(current: "1.1", record: record, load: { [] })
        unrelated.install(in: wrongBus)
        XCTAssertFalse(unrelated.refreshOptIn)
        let changed = RoomReleases(current: "1.1", record: record, load: { [] })
        changed.install(in: bus)
        var interrupted = online
        interrupted.foreground = false
        bus.update(interrupted)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(posts.isEmpty)
        var blocked = online
        blocked.phoneBusy = true
        bus.update(blocked)
        blocked.phoneBusy = false
        blocked.presenceAllowed = false
        bus.update(blocked)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(posts.isEmpty)
        bus.update(online)
        await fulfillment(of: [posted], timeout: 2)
        XCTAssertEqual(posts.map { $0.0 }, ["MusePad 1.1"])
        bus.update(interrupted)
        bus.update(online)
        let reopened = RoomReleases(current: "1.1", record: record, load: { [] })
        reopened.install(in: bus)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(posts.count, 1)
        reopened.optIn(false)
        let afterRevocation = RoomReleases(current: "2.0", record: record, load: { [] })
        afterRevocation.install(in: bus)
        XCTAssertFalse(afterRevocation.refreshOptIn)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(posts.count, 1)
    }
}
#endif
