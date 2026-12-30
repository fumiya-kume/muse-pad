import Foundation
import XCTest
@testable import MusePad

final class LinkEndOperationsTests: XCTestCase {
    private let wall = Date(timeIntervalSince1970: 1_790_000_000)

    private func notice(scope: String = "owner+vm") throws -> LinkEndNotice {
        let side = LinkDestination(name: "Study", id: UUID())
        let call = LinkAdmission(scope: scope, node: "unit", destination: side, now: wall.addingTimeInterval(-9))
        return try LinkEndNotice(call: call, thread: side.thread, now: wall)
    }

    private func success() throws -> LinkReply {
        LinkReply(status: 200, headers: [], body: try LinkWire.encode(["ok": true, "result": ["ok": true]]))
    }

    @MainActor func testSameOwnerCanMarkCallsAfterStorageRecoveryWithoutForgettingOldPause() async throws {
        for prior in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let marker = root.appendingPathComponent("wake-pause")
            if prior { try Data([1]).write(to: marker) }
            let ends = LinkEndOperations(now: { self.wall })
            var locked = true
            let archive = LinkWakeArchive(endings: ends) { owner in
                XCTAssertEqual(owner, "owner+vm")
                guard !locked else { throw LinkFailure.locked }
                return root
            }
            var observed = [Bool]()
            var active = false
            ends.onChange = { [weak archive] in
                guard let archive else { return }
                archive.clearIfResolved(active: active)
                observed.append(archive.paused)
            }
            archive.load("owner+vm")
            XCTAssertEqual(observed, [true])
            XCTAssertThrowsError(try archive.prepare("owner+vm"))
            XCTAssertThrowsError(try archive.markAdmission("owner+vm"))
            archive.explicitResume("owner+vm")
            XCTAssertTrue(archive.paused)
            XCTAssertEqual(FileManager.default.fileExists(atPath: marker.path), prior)
            locked = false
            try archive.prepare("owner+vm")
            XCTAssertEqual(archive.paused, prior)
            XCTAssertEqual(observed.last, prior)
            let first = try notice()
            active = true
            try archive.markAdmission(first.scope)
            XCTAssertEqual(try Data(contentsOf: marker), Data([1]))
            archive.load(first.scope)
            active = false
            XCTAssertTrue(ends.begin(first))
            XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
            ends.finish(first, reply: try success())
            // A later acknowledged call cannot clear a previous unknown end.
            XCTAssertEqual(archive.paused, prior)
            XCTAssertEqual(FileManager.default.fileExists(atPath: marker.path), prior)
            archive.explicitResume("other")
            XCTAssertEqual(archive.paused, prior)
            archive.explicitResume(first.scope)
            XCTAssertFalse(archive.paused)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
            XCTAssertEqual(observed.last, false)
        }
    }

    @MainActor func testLostFolderRetriesAdmissionAndKeepsExactOwnerCleanupIsolated() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("owner+vm")
        let oldMarker = first.appendingPathComponent("wake-pause")
        let ends = LinkEndOperations(now: { self.wall })
        var locked = Set<String>()
        let archive = LinkWakeArchive(endings: ends) { owner in
            guard !locked.contains(owner) else { throw LinkFailure.locked }
            let folder = root.appendingPathComponent(owner)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }
        ends.onChange = { [weak archive] in archive?.clearIfResolved(active: false) }
        let item = try notice()
        archive.load(item.scope)
        try FileManager.default.removeItem(at: first)
        XCTAssertThrowsError(try archive.markAdmission(item.scope))
        XCTAssertTrue(archive.paused)
        try archive.markAdmission(item.scope)
        XCTAssertFalse(archive.paused)
        XCTAssertTrue(ends.begin(item))
        ends.finish(item, reply: nil)
        XCTAssertTrue(archive.paused)
        XCTAssertEqual(ends.queue.pending, [item])
        archive.load(item.scope)
        XCTAssertEqual(ends.queue.pending, [item])
        XCTAssertEqual(try Data(contentsOf: oldMarker), Data([1]))
        locked.insert("other")
        archive.load("other")
        XCTAssertTrue(archive.paused)
        XCTAssertTrue(ends.queue.pending.isEmpty)
        XCTAssertThrowsError(try archive.markAdmission(item.scope))
        archive.explicitResume(item.scope)
        XCTAssertTrue(archive.paused)
        locked.remove("other")
        archive.load("other")
        XCTAssertFalse(archive.paused)
        try archive.markAdmission("other")
        XCTAssertEqual(try Data(contentsOf: oldMarker), Data([1]))
        archive.reset()
        XCTAssertThrowsError(try archive.prepare("other"))
        archive.load(item.scope)
        XCTAssertTrue(archive.paused)
        XCTAssertTrue(ends.queue.pending.isEmpty)
    }

    @MainActor func testAnUnreadablePauseMarkerIsNeverTreatedAsAnAbsentOne() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("wake-pause")
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: true)
        let archive = LinkWakeArchive(endings: LinkEndOperations()) { _ in root }
        archive.load("owner")
        archive.explicitResume("owner")
        XCTAssertTrue(archive.paused)
        XCTAssertThrowsError(try archive.markAdmission("owner"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        try FileManager.default.removeItem(at: marker)
        try Data([1]).write(to: marker)
        try archive.prepare("owner")
        XCTAssertTrue(archive.paused)
        try archive.markAdmission("owner")
        XCTAssertTrue(archive.paused)
    }

    @MainActor func testRecoveredPauseExpiresWithoutAcknowledgingOrRemovingAnotherCall() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = root.appendingPathComponent("wake-pause")
        try Data([1]).write(to: marker)
        let ends = LinkEndOperations(now: { self.wall })
        let archive = LinkWakeArchive(endings: ends) { _ in root }
        ends.onChange = { [weak archive] in archive?.clearIfResolved(active: false) }
        let other = try notice()
        archive.load(other.scope)
        let deadline = try XCTUnwrap(archive.restoredDeadline)
        archive.expireRecovered(at: deadline.addingTimeInterval(-0.1))
        XCTAssertTrue(archive.paused)
        XCTAssertTrue(ends.begin(other))
        ends.finish(other, reply: nil)
        archive.expireRecovered(at: deadline)
        XCTAssertEqual(ends.queue.resolution, .expired)
        XCTAssertEqual(ends.queue.pending, [other])
        XCTAssertTrue(archive.paused)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    @MainActor func testFourSlowRetriesAndFirstEndUseOneAbsoluteLocalDeadline() async throws {
        let base = ContinuousClock().now
        var instant = base
        var deadlines = [ContinuousClock.Instant]()
        let ends = LinkEndOperations(now: { self.wall }, instant: { instant }, sleep: { target in
            deadlines.append(target)
            instant = target
        })
        ends.load("owner+vm", restorePause: false)
        let peer = LinkTestService()
        defer { ends.reset(); peer.mux.close() }
        let retries = try (0..<4).map { _ in try notice() }
        for item in retries {
            XCTAssertTrue(ends.begin(item))
            ends.finish(item, reply: nil)
        }
        let latest = try notice()
        XCTAssertTrue(ends.begin(latest))
        let issued = expectation(description: "all four requests issued without waiting for each other")
        issued.expectedFulfillmentCount = retries.count
        peer.handle = { request in
            guard request.kind == 2 else { return }
            XCTAssertEqual(request.path, "/voice/end-call")
            XCTAssertTrue(retries.contains { $0.body == request.body })
            issued.fulfill()
        }
        instant = base.advanced(by: .seconds(2))
        try await ends.prepare(peer.mux, scope: latest.scope) { true }
        await fulfillment(of: [issued], timeout: 2)
        XCTAssertEqual(deadlines, [base.advanced(by: .seconds(8))])
        XCTAssertEqual(ends.retryCount, 4)
        XCTAssertTrue(ends.closing)
        XCTAssertTrue(ends.paused)
        try await ends.prepare(peer.mux, scope: latest.scope) { true }
        XCTAssertEqual(deadlines.count, 1)
        XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.count, 4)
        XCTAssertEqual(ends.queue.pending.map(\.retries), [1, 1, 1, 1])

        let done = expectation(description: "old acknowledgements processed")
        ends.onChange = { [weak ends] in
            if ends?.retryCount == 0 { done.fulfill() }
        }
        let reply = try success()
        for request in peer.seen.reversed() where request.kind == 2 {
            try peer.send(request.stream, status: 200, body: reply.body, end: true)
        }
        await fulfillment(of: [done], timeout: 2)
        ends.onChange = {}
        XCTAssertTrue(ends.queue.pending.isEmpty)
        XCTAssertFalse(ends.paused)
        XCTAssertTrue(ends.closing)
        ends.finish(latest, reply: nil)
        XCTAssertTrue(ends.paused)
        XCTAssertFalse(ends.closing)
        ends.finish(latest, reply: reply)
        XCTAssertTrue(ends.paused)
        XCTAssertEqual(ends.queue.pending, [latest])
    }

    @MainActor func testCancellationReleasesOnlyLocalWaitAndLateResultCannotReleaseNewCall() async throws {
        let entered = expectation(description: "waiting for end")
        let ends = LinkEndOperations(now: { self.wall }, sleep: { deadline in
            entered.fulfill()
            try await Task.sleep(until: deadline, clock: .continuous)
        })
        let peer = LinkTestService()
        defer { ends.reset(); peer.mux.close() }
        ends.load("owner+vm", restorePause: false)
        let first = try notice()
        XCTAssertTrue(ends.begin(first))
        let worker = Task { @MainActor in
            try await ends.prepare(peer.mux, scope: first.scope) { true }
        }
        await fulfillment(of: [entered], timeout: 2)
        worker.cancel()
        do { try await worker.value; XCTFail() } catch is CancellationError {}
        XCTAssertTrue(ends.inProgress(first))
        let current = try notice()
        XCTAssertTrue(ends.begin(current))
        ends.finish(first, reply: try success())
        XCTAssertTrue(ends.closing)
        XCTAssertTrue(ends.inProgress(current))
        ends.finish(first, reply: nil)
        XCTAssertFalse(ends.paused)
        ends.finish(current, reply: nil)
        XCTAssertTrue(ends.paused)
        XCTAssertEqual(ends.queue.pending, [current])
    }

    @MainActor func testReconnectReusesBodyAndIgnoresStaleTransportAcknowledgement() async throws {
        let ends = LinkEndOperations(now: { self.wall })
        let prior = LinkTestService()
        let next = LinkTestService()
        defer { ends.reset(); prior.mux.close(); next.mux.close() }
        let original = try notice()
        ends.load(original.scope, restorePause: false)
        XCTAssertTrue(ends.begin(original))
        ends.finish(original, reply: nil)
        ends.retry(prior.mux, scope: "different") { true }
        ends.retry(prior.mux, scope: original.scope) { false }
        XCTAssertEqual(ends.retryCount, 0)
        let initial = expectation(description: "prior registration")
        prior.handle = { if $0.kind == 2 { initial.fulfill() } }
        ends.retry(prior.mux, scope: original.scope) { true }
        await fulfillment(of: [initial], timeout: 2)
        ends.disconnectRetries()
        let restarted = expectation(description: "new registration")
        next.handle = { if $0.kind == 2 { restarted.fulfill() } }
        ends.retry(next.mux, scope: original.scope) { true }
        await fulfillment(of: [restarted], timeout: 2)
        let old = try XCTUnwrap(prior.seen.first)
        let fresh = try XCTUnwrap(next.seen.first)
        XCTAssertEqual(old.body, original.body)
        XCTAssertEqual(fresh.body, original.body)
        let valid = try success()
        try prior.send(old.stream, status: 200, body: valid.body, end: true)
        await Task.yield()
        XCTAssertTrue(ends.paused)
        XCTAssertEqual(ends.retryCount, 1)
        let completed = expectation(description: "only current transport accepted")
        ends.onChange = { completed.fulfill() }
        try next.send(fresh.stream, status: 200, body: valid.body, end: true)
        await fulfillment(of: [completed], timeout: 2)
        ends.onChange = {}
        XCTAssertFalse(ends.paused)
        XCTAssertEqual(ends.retryCount, 0)
    }

    @MainActor func testOwnerResetAndExplicitWakeDecisionRejectStaleResults() async throws {
        let ends = LinkEndOperations(now: { self.wall })
        let old = try notice()
        let replacement = try notice(scope: "other")
        ends.load(old.scope, restorePause: false)
        XCTAssertTrue(ends.begin(old))
        ends.load(replacement.scope, restorePause: true)
        XCTAssertFalse(ends.begin(old))
        ends.finish(old, reply: try success())
        XCTAssertTrue(ends.paused)
        XCTAssertTrue(ends.queue.pending.isEmpty)
        let peer = LinkTestService()
        defer { ends.reset(); peer.mux.close() }
        do { try await ends.prepare(peer.mux, scope: old.scope) { true }; XCTFail() } catch LinkFailure.closed {}
        XCTAssertTrue(peer.seen.isEmpty)
        ends.explicitResume()
        XCTAssertTrue(ends.begin(replacement))
        ends.finish(replacement, reply: nil)
        let sent = expectation(description: "retry dispatched")
        peer.handle = { if $0.kind == 2 { sent.fulfill() } }
        ends.retry(peer.mux, scope: replacement.scope) { true }
        await fulfillment(of: [sent], timeout: 2)
        ends.explicitResume()
        XCTAssertTrue(ends.paused, "A listening choice cannot resolve a retryable end")
        let completed = expectation(description: "failure processed")
        ends.onChange = { completed.fulfill() }
        try peer.send(XCTUnwrap(peer.seen.first).stream, status: 403, end: true)
        await fulfillment(of: [completed], timeout: 2)
        ends.onChange = {}
        XCTAssertTrue(ends.queue.pending.isEmpty)
        XCTAssertFalse(ends.paused)
    }

    @MainActor func testInitialClientErrorHeadPreventsReplayAfterLostBodyOrTimeout() async throws {
        enum Cut: CaseIterable { case reset, connection, timeout, overflow }
        for cut in Cut.allCases {
            let ends = LinkEndOperations(now: { self.wall })
            let source = LinkTestService(), restored = LinkTestService()
            defer { ends.reset(); source.mux.close(); restored.mux.close() }
            let original = try notice()
            ends.load(original.scope, restorePause: false)
            XCTAssertTrue(ends.begin(original))
            let rejection = LinkRejection()
            let status = cut == .reset ? 400 : cut == .connection ? 403 : cut == .timeout ? 429 : 499
            source.handle = { [weak source] request in
                guard let source, request.kind == 2 else { return }
                XCTAssertEqual(request.body, original.body)
                try source.send(request.stream, status: status, body: Data([123]))
                try source.send(request.stream, body: Data([34]))
                switch cut {
                case .connection: source.mux.close()
                case .reset:
                    let frame = LinkProto.number(1, request.stream) + LinkProto.bytes(5, LinkProto.number(1, 1))
                    try source.mux.receive(LinkProto.bytes(1, frame))
                case .timeout: break
                case .overflow: try source.send(request.stream, body: Data(count: 80))
                }
            }
            let reply = try? await source.mux.request(original.request, timeout: 0.04, cap: 64, rejection: rejection)
            XCTAssertNil(reply)
            XCTAssertEqual(rejection.status, status)
            ends.finish(original, reply: reply, rejection: rejection)
            XCTAssertFalse(ends.paused)
            XCTAssertEqual(ends.queue.resolution, .clientRefusal)
            XCTAssertFalse(ends.closing)
            XCTAssertTrue(ends.queue.pending.isEmpty)
            try await ends.prepare(restored.mux, scope: original.scope) { true }
            XCTAssertTrue(restored.seen.isEmpty)
            XCTAssertEqual(ends.retryCount, 0)
            XCTAssertFalse(ends.paused)
            XCTAssertEqual(ends.queue.resolution, .clientRefusal)
        }
    }

    @MainActor func testDisconnectImmediatelyAfterRejectionOnRetryCannotLoseTheHeader() async throws {
        let ends = LinkEndOperations(now: { self.wall })
        let source = LinkTestService(), restored = LinkTestService()
        defer { ends.reset(); source.mux.close(); restored.mux.close() }
        let original = try notice()
        ends.load(original.scope, restorePause: false)
        XCTAssertTrue(ends.begin(original))
        ends.finish(original, reply: nil)
        let handled = expectation(description: "disconnect without resuming the response parser")
        source.handle = { [weak source] request in
            guard let source, request.kind == 2 else { return }
            try source.send(request.stream, status: 409, body: Data([123]))
            source.mux.close()
            ends.disconnectRetries()
            handled.fulfill()
        }
        ends.retry(source.mux, scope: original.scope) { true }
        await fulfillment(of: [handled], timeout: 2)
        XCTAssertEqual(ends.retryCount, 0)
        XCTAssertTrue(ends.queue.pending.isEmpty)
        try await ends.prepare(restored.mux, scope: original.scope) { true }
        XCTAssertFalse(ends.paused)
        XCTAssertEqual(ends.queue.resolution, .clientRefusal)
        XCTAssertTrue(restored.seen.isEmpty)
        ends.explicitResume()
        XCTAssertFalse(ends.paused)
    }

    @MainActor func testIncompleteSuccessAndServerErrorStillNeedOriginalRetryBody() async throws {
        for status in [200, 500, 503] {
            let ends = LinkEndOperations(now: { self.wall })
            let source = LinkTestService(), restored = LinkTestService()
            defer { ends.reset(); source.mux.close(); restored.mux.close() }
            let original = try notice()
            ends.load(original.scope, restorePause: false)
            XCTAssertTrue(ends.begin(original))
            let rejection = LinkRejection()
            let body = try success().body
            source.handle = { [weak source] request in
                guard let source, request.kind == 2 else { return }
                try source.send(request.stream, status: status, body: body)
                // Even a parseable success cannot authorize wake until the
                // response has ended cleanly.
                source.mux.close()
            }
            let reply = try? await source.mux.request(original.request, timeout: 1, rejection: rejection)
            XCTAssertNil(reply)
            XCTAssertNil(rejection.status)
            ends.finish(original, reply: reply, rejection: rejection)
            XCTAssertTrue(ends.paused)
            XCTAssertEqual(ends.queue.pending, [original])
            let complete = expectation(description: "successful acknowledgement of original notice")
            ends.onChange = { [weak ends] in
                if ends?.paused == false { complete.fulfill() }
            }
            restored.handle = { [weak restored] request in
                guard request.kind == 2 else { return }
                XCTAssertEqual(request.body, original.body)
                try restored?.send(request.stream, status: 200, body: body, end: true)
            }
            ends.retry(restored.mux, scope: original.scope) { true }
            await fulfillment(of: [complete], timeout: 2)
            XCTAssertFalse(ends.paused)
            XCTAssertTrue(ends.queue.pending.isEmpty)
            XCTAssertEqual(restored.seen.filter { $0.kind == 2 }.count, 1)
        }
    }

    @MainActor func testExpiryNotifiesListenersAndOldResponsesCannotFreeOtherHolds() async throws {
        var clock = wall
        let ends = LinkEndOperations(now: { clock })
        let first = try notice()
        let second = try LinkEndNotice(
            call: LinkAdmission(scope: first.scope, node: "unit", destination: .main, now: wall),
            thread: nil, now: wall.addingTimeInterval(5))
        ends.load(first.scope, restorePause: false)
        var changes: [Bool] = []
        ends.onChange = { [weak ends] in if let ends { changes.append(ends.paused) } }
        XCTAssertTrue(ends.begin(first))
        ends.finish(first, reply: nil)
        XCTAssertFalse(ends.begin(first))
        XCTAssertTrue(ends.begin(second))
        ends.finish(second, reply: nil)
        clock = wall.addingTimeInterval(600)
        ends.expire()
        XCTAssertEqual(changes.last, true)
        XCTAssertEqual(ends.queue.pending, [second])
        ends.finish(first, reply: try success())
        XCTAssertTrue(ends.paused)
        clock.addTimeInterval(5)
        ends.expire()
        XCTAssertEqual(changes.last, false)
        XCTAssertEqual(ends.queue.resolution, .expired)
        XCTAssertTrue(ends.queue.pending.isEmpty)
    }
}
