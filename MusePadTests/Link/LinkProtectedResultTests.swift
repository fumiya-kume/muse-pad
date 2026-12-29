import Foundation
import XCTest
@testable import MusePad

final class LinkProtectedResultTests: XCTestCase {
    private enum Change: CaseIterable {
        case unchanged, withdrawnInQueue, sourceDeleted, withdrawnDuringLookup, deadline, closed
    }

    /// A first request deliberately holds the writer while the control reader
    /// receives two copies of the same contact invocation. No timer race is
    /// needed to know the private answer actually reached the queue.
    @MainActor private func verify(_ change: Change) async throws {
        let peer = LinkTestService()
        var stream: UInt64 = 0
        var calls = 0
        var checks = 0
        var refreshes = 0
        var retired = 0
        var granted = true
        var responses = [LinkObject]()
        let token = "private-synthetic-data"
        let request = try LinkRecords.encode(["id": "phone", "method": "link.invoke", "command": "phone.contacts",
                                              "params": ["query": "sample"],
                                              "timeout_ms": change == .deadline ? 250 : 5_000])
        let first = RoomCommand(protected: "unit.hold", "Test queue") { _ in
            RoomReply([:], authorized: { true }, revalidate: {
                do { try peer.send(stream, body: request + request) }
                catch { XCTFail("Unable to simulate control input"); return false }
                let end = ContinuousClock.now.advanced(by: .seconds(2))
                while checks == 0 && ContinuousClock.now < end { await Task.yield() }
                XCTAssertGreaterThan(checks, 0, "Private result was never queued")
                if change == .withdrawnInQueue { granted = false }
                if change == .deadline { try? await Task.sleep(for: .milliseconds(300)) }
                if change == .closed { peer.mux.close() }
                return true
            })
        }
        let commands = PhoneOperation.commands { operation in
            XCTAssertEqual(operation, .contacts(query: "sample"))
            calls += 1
            return RoomReply(["sample": token], authorized: {
                checks += 1
                return granted
            }, revalidate: {
                refreshes += 1
                await Task.yield()
                if change == .withdrawnDuringLookup { granted = false }
                return change != .sourceDeleted
            }, retire: { retired += 1 })
        } + [first]
        let control = LinkControl(commands: Dictionary(uniqueKeysWithValues: commands.map { ($0.name, $0) }))
        peer.handle = { [weak peer] frame in
            guard let peer, frame.kind == 4 else { return }
            var decoder = LinkRecords()
            let record = try XCTUnwrap(decoder.read(frame.body).first)
            if record["method"] as? String == "link.register" {
                stream = frame.stream
                let id = try XCTUnwrap(record["id"] as? String)
                let ack = try LinkRecords.encode(["id": id, "ok": true])
                let hold = try LinkRecords.encode(["id": "first", "method": "link.invoke", "command": "unit.hold"])
                try peer.send(stream, status: 200, body: ack + hold)
            } else {
                if record["id"] as? String == "phone" { responses.append(record) }
                if !responses.isEmpty { try peer.send(stream, body: LinkRecords.encode(["event": "node.unpaired"])) }
            }
        }
        let watchdog = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            XCTFail("Timed out waiting for result")
            control.stop()
        }
        defer { watchdog.cancel(); peer.mux.close() }
        do { try await control.run(peer.mux, node: "unit"); XCTFail() }
        catch LinkFailure.closed where change == .closed {}
        catch LinkFailure.revoked where change != .closed {}
        let end = ContinuousClock.now.advanced(by: .seconds(1))
        while retired == 0 && ContinuousClock.now < end { await Task.yield() }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(retired, 1)
        let expectedRefresh = [Change.unchanged, .sourceDeleted, .withdrawnDuringLookup].contains(change)
        XCTAssertEqual(refreshes, expectedRefresh ? 1 : 0)
        XCTAssertEqual(responses.count, change == .closed ? 0 : 1)
        if change != .unchanged {
            XCTAssertFalse(peer.seen.contains { $0.body.range(of: Data(token.utf8)) != nil })
        }
        if change == .closed { return }
        let result = try XCTUnwrap(responses.first)
        XCTAssertEqual(result["method"] as? String, "link.result")
        XCTAssertEqual(LinkWire.bool(result["ok"]), change == .unchanged)
        if change == .unchanged {
            XCTAssertEqual((result["payload"] as? LinkObject)?["sample"] as? String, token)
        } else {
            XCTAssertNil(result["payload"])
            XCTAssertEqual(result["error"] as? String, "Result unavailable")
        }
    }

    @MainActor func testCongestedControlStreamRechecksEveryRead() async throws {
        for change in Change.allCases { try await verify(change) }
    }

    @MainActor func testRevokingBetweenFragmentsClosesMuxWithoutRetry() async throws {
        var allowed = true
        var pieces = 0
        var shutdowns = 0
        let mux = LinkMultiplexer(authorizedSink: { envelope, authorized in
            guard authorized != nil else { return }
            try await LinkAssemblies.sendPieces(envelope, authorized: authorized) { _ in
                pieces += 1
                await Task.yield()
                allowed = false
            }
        })
        mux.shutdown = { shutdowns += 1 }
        let stream = try await mux.open(LinkRequest("/unit"), duplex: true)
        do {
            try await stream.write(Data(count: LinkAssemblies.piece * 2), authorized: { allowed })
            XCTFail("Sent a revoked fragment")
        } catch LinkFailure.refused {}
        XCTAssertEqual(pieces, 1)
        XCTAssertTrue(mux.closed)
        XCTAssertEqual(shutdowns, 1)
        do { _ = try await mux.open(LinkRequest("/next")); XCTFail() } catch LinkFailure.closed {}
    }
}
