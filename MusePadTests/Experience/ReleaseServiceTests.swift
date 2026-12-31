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

    @MainActor func testIncompletePagesShareFailureAcrossLookupAndHistoryWithoutPublishingPartialResults() async throws {
        func metadata(_ tag: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: [[
                "tag_name": tag, "published_at": "2026-01-01T12:00:00Z",
                "html_url": ReleaseCatalog.page + "/tag/" + tag,
                "draft": false, "prerelease": false, "body": "A change"
            ] as [String: Any]])
        }
        let installed = try metadata("v1")
        let newer = try metadata("v2")
        let next = "<\(ReleaseCatalog.endpoint)&page=2>; rel=\"next\""
        let bus = RoomBus()
        var reads = 0
        var instant = ContinuousClock.now
        let service = RoomReleases(current: "1", instant: { instant }, load: {
            reads += 1
            var scan = ReleaseCatalog.Scan()
            XCTAssertNil(try scan.include(installed, link: next))
            let page = reads == 1 ? Data("[]".utf8) : newer
            if reads == 2 { bus.update(RoomConditions(foreground: true, phoneBusy: true)) }
            guard let all = try scan.include(page, link: nil) else { throw RoomFailure("Incomplete") }
            return all
        })
        service.install(in: bus)
        let update = try XCTUnwrap(bus.commands["muserooms.update"])
        let history = try XCTUnwrap(bus.commands["muserooms.history"])
        let foreground = RoomConditions(foreground: true)
        bus.update(foreground)
        await service.lookup()
        XCTAssertEqual(service.state, .unavailable)
        XCTAssertTrue(service.catalog.isEmpty)
        XCTAssertNil(service.installedDate)
        await expectFailure(update)
        await expectFailure(history)
        XCTAssertEqual(reads, 1)
        instant = instant.advanced(by: .seconds(60))
        await expectFailure(update)
        XCTAssertEqual(service.state, .cancelled)
        XCTAssertTrue(service.catalog.isEmpty)
        bus.update(foreground)
        let result = try await update.run([:])
        XCTAssertEqual(result["available"] as? String, "2.0.0")
        XCTAssertEqual(result["installing"] as? Bool, false)
        let versions = try await history.run(["since": "1"])
        let entries = try XCTUnwrap(versions["versions"] as? [[String: Any]])
        XCTAssertEqual(entries.compactMap { $0["version"] as? String }, ["2.0.0"])
        XCTAssertEqual(reads, 3)
    }

    @MainActor func testCurrentOfflineUnpublishedAndAvailableShareOnlyCompletedResults() async throws {
        var time = Date(timeIntervalSinceReferenceDate: 800)
        var instant = ContinuousClock.now
        let installed = PublishedBuild(version: try XCTUnwrap(CabinVersion("1.2")), date: "2025-01-03", changes: [])
        let upgrade = PublishedBuild(version: try XCTUnwrap(CabinVersion("1.3")), date: "2025-02-05", changes: ["New"])
        var reads = 0
        let service = RoomReleases(current: "1.2.0", now: { time }, instant: { instant }, load: {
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
        instant = instant.advanced(by: .seconds(59))
        _ = try await history.run([:])
        XCTAssertEqual(reads, 1)
        time.addTimeInterval(1)
        instant = instant.advanced(by: .seconds(1))
        await expectFailure(update)
        XCTAssertEqual(service.state, .unavailable)
        XCTAssertEqual(service.nextAutomaticCheck, time.addingTimeInterval(600))
        XCTAssertEqual(service.nextCheck, time.addingTimeInterval(60))
        XCTAssertNil(service.installedDate)
        XCTAssertTrue(service.catalog.isEmpty)
        await expectFailure(history)
        XCTAssertEqual(reads, 2)
        time.addTimeInterval(60)
        instant = instant.advanced(by: .seconds(60))
        let missing = try await update.run([:])
        XCTAssertEqual(service.state, .unpublished)
        XCTAssertTrue(missing["current_date"] is NSNull)
        time.addTimeInterval(60)
        instant = instant.advanced(by: .seconds(60))
        let offered = try await update.run(["install": true])
        XCTAssertEqual(reads, 4)
        XCTAssertEqual(service.state, .newer)
        XCTAssertEqual(service.nextAutomaticCheck, time.addingTimeInterval(21_600))
        XCTAssertEqual(offered["available"] as? String, "1.3.0")
        XCTAssertEqual(offered["installing"] as? Bool, false)
        XCTAssertEqual(offered["automatic"] as? String, "off")
        XCTAssertTrue((offered["note"] as? String)?.contains("Xcode") == true)
        var external: [URL] = []
        service.requestPage(authorized: { true }) { url, complete in external.append(url); complete(true) }
        bus.update(RoomConditions(foreground: true, inCall: true))
        service.requestPage(authorized: { true }) { url, complete in external.append(url); complete(true) }
        bus.update(RoomConditions())
        service.requestPage(authorized: { true }) { url, complete in external.append(url); complete(true) }
        XCTAssertEqual(external.map(\.absoluteString), [ReleaseCatalog.page])
        bus.update(RoomConditions(foreground: true))
        let past = try await history.run(["since": "v1.2"])
        let entries = try XCTUnwrap(past["versions"] as? [[String: Any]])
        XCTAssertEqual(entries.compactMap { $0["version"] as? String }, ["1.3.0"])
        XCTAssertEqual(reads, 4)
    }

    @MainActor func testElapsedTimeKeepsAutomaticChecksAndSharedOutcomesOnScheduleAfterClockCorrections() async throws {
        var wall = Date(timeIntervalSinceReferenceDate: 10_000)
        let launch = ContinuousClock.now
        var instant = launch
        let failed = expectation(description: "First automatic check after launch")
        let retried = expectation(description: "Automatic retry after ten elapsed minutes")
        let repeated = expectation(description: "Automatic check after six elapsed hours")
        var reads = 0
        let bus = RoomBus()
        let record = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let service = RoomReleases(current: "1", record: record, now: { wall }, instant: { instant }, load: {
            reads += 1
            switch reads {
            case 1: failed.fulfill(); throw URLError(.notConnectedToInternet)
            case 2: retried.fulfill()
            case 3: repeated.fulfill()
            default: XCTFail("Repeated release check")
            }
            return []
        })
        service.install(in: bus)
        defer { bus.update(RoomConditions()) }
        let update = try XCTUnwrap(bus.commands["muserooms.update"])
        let history = try XCTUnwrap(bus.commands["muserooms.history"])
        bus.link.owner = "clock"
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        let active = RoomConditions(foreground: true, linked: true, ready: true, owner: "clock")
        var away = active
        away.foreground = false
        bus.update(active)
        XCTAssertEqual(service.nextAutomaticCheck, wall.addingTimeInterval(180))
        bus.update(away)
        wall.addTimeInterval(3600)
        instant = launch.advanced(by: .seconds(5))
        bus.update(active)
        XCTAssertEqual(service.nextAutomaticCheck, wall.addingTimeInterval(175))
        XCTAssertEqual(reads, 0)
        bus.update(away)
        instant = launch.advanced(by: .seconds(180))
        wall.addTimeInterval(-7200)
        bus.update(active)
        await fulfillment(of: [failed], timeout: 2)
        await expectFailure(history)
        XCTAssertEqual(service.state, .unavailable)
        wall.addTimeInterval(3600)
        instant = launch.advanced(by: .seconds(185))
        await expectFailure(update)
        XCTAssertEqual(service.nextCheck, wall.addingTimeInterval(55))
        XCTAssertEqual(service.nextAutomaticCheck, wall.addingTimeInterval(595))
        wall.addTimeInterval(-7200)
        instant = launch.advanced(by: .seconds(239))
        await expectFailure(history)
        XCTAssertEqual(service.nextCheck, wall.addingTimeInterval(1))
        XCTAssertEqual(reads, 1)
        bus.update(away)
        instant = launch.advanced(by: .seconds(780))
        bus.update(active)
        await fulfillment(of: [retried], timeout: 2)
        _ = try await update.run([:])
        XCTAssertEqual(service.state, .unpublished)
        instant = launch.advanced(by: .seconds(785))
        for adjustment in [3600.0, -7200.0] {
            wall.addTimeInterval(adjustment)
            _ = try await history.run([:])
            XCTAssertEqual(reads, 2)
            XCTAssertEqual(service.nextCheck, wall.addingTimeInterval(55))
            XCTAssertEqual(service.nextAutomaticCheck, wall.addingTimeInterval(21_595))
        }
        bus.update(away)
        instant = launch.advanced(by: .seconds(780 + 21_600))
        bus.update(active)
        await fulfillment(of: [repeated], timeout: 2)
        _ = try await update.run([:])
        XCTAssertEqual(reads, 3)
    }

    @MainActor func testExternalPageCallbackCannotRemainOrCrossOwnersAfterReset() throws {
        let service = RoomReleases(current: "1", load: { [] })
        let bus = RoomBus()
        service.install(in: bus)
        bus.link.owner = "first"
        bus.update(RoomConditions(foreground: true, owner: "first"))
        var first: (@MainActor (Bool) -> Void)?
        service.requestPage(authorized: { true }) { _, complete in first = complete }
        let old = try XCTUnwrap(first)
        XCTAssertEqual(service.pageState, .opening)
        bus.link.owner = "second"
        bus.update(RoomConditions(foreground: true, owner: "second"))
        XCTAssertEqual(service.pageState, .idle)
        var next: (@MainActor (Bool) -> Void)?
        service.requestPage(authorized: { true }) { _, complete in next = complete }
        let current = try XCTUnwrap(next)
        old(false)
        XCTAssertEqual(service.pageState, .opening)
        // Going to the browser normally deactivates the app for the same owner.
        bus.update(RoomConditions(owner: "second"))
        current(true)
        bus.update(RoomConditions(foreground: true, owner: "second"))
        XCTAssertEqual(service.pageState, .opened)
        var last: (@MainActor (Bool) -> Void)?
        service.requestPage(authorized: { true }) { _, complete in last = complete }
        let afterReset = try XCTUnwrap(last)
        bus.discardOwner()
        XCTAssertEqual(service.pageState, .idle)
        afterReset(true)
        XCTAssertEqual(service.pageState, .idle)
        bus.update(RoomConditions())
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
            XCTAssertEqual(posts.map { $0.0 }, [
                "MusePad 1.1 (previously 1.0). Please check device.guide again for supported capabilities."
            ])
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
            XCTAssertEqual(posts.map { $0.0 }, [
                "MusePad 1.1 (previously 1.0). Please check device.guide again for supported capabilities.",
                "MusePad 1.2 (previously 1.1). Please check device.guide again for supported capabilities."
            ])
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

#if os(iOS)
extension ReleaseServiceTests {
    @MainActor func testPageWaitsForAllCurrentHoldsAndKeepsCancellationFinal() async throws {
        let bus = RoomBus()
        let service = RoomReleases(current: "1", load: { [] })
        service.install(in: bus)
        bus.update(RoomConditions(foreground: true))
        var requests = 0
        let blockers: [@MainActor (Bool) -> Void] = [
            { bus.link.closingCall = $0 }, { bus.link.awaitingCallEnd = $0 },
            { bus.phoneBusy = $0 }, { bus.phonePromptVisible = $0 }, { bus.phoneCardVisible = $0 },
            { bus.media.announcement = $0 }, { bus.trainingVisible = $0 }, { bus.media.noteRecording = $0 },
            { bus.media.capturing = $0 }, { bus.media.phase = $0 ? .incoming : .idle },
            { bus.media.invitation = $0 ? "invitation" : nil },
            { bus.media.phase = $0 ? .connect : .idle },
            { bus.update(RoomConditions(foreground: true, pendingDecision: $0)) },
            { bus.update(RoomConditions(foreground: true, preparingConversation: $0)) }
        ]
        for block in blockers {
            block(true)
            service.requestPage(authorized: { true }) { _, accepted in requests += 1; accepted(true) }
            XCTAssertEqual(service.pageState, .waiting)
            service.cancelPage()
            block(false)
            XCTAssertEqual(service.pageState, .cancelled)
        }
        XCTAssertEqual(requests, 0)
        bus.link.closingCall = true
        let opened = expectation(description: "Deferred external handoff only after the next call")
        service.requestPage(authorized: { true }) { url, accepted in
            XCTAssertEqual(url.absoluteString, ReleaseCatalog.page)
            requests += 1
            accepted(false)
            opened.fulfill()
        }
        bus.media.phase = .listen
        bus.link.closingCall = false
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(requests, 0)
        bus.media.phase = .idle
        await fulfillment(of: [opened], timeout: 2)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(service.pageState, .failed)
        bus.update(RoomConditions())
    }
}
#endif
