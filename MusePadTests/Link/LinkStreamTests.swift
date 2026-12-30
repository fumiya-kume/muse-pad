import Foundation
import XCTest
@testable import MusePad

/// In-memory service peer used by all application-protocol tests.
@MainActor final class LinkTestService {
    struct Request {
        let stream: UInt64
        let service: UInt64
        let kind: Int
        let path: String
        let headers: [String: String]
        let body: Data
        let closed: Bool
    }
    private(set) var seen = [Request]()
    var handle: ((Request) throws -> Void)?
    lazy var mux = LinkMultiplexer { [weak self] envelope in
        guard let self else { throw LinkFailure.closed }
        let outer = try LinkProto(envelope)
        let frame = try LinkProto(outer.bytes(2))
        let kind = try XCTUnwrap(frame.fields.first(where: { (2...5).contains($0.0) })?.0)
        let payload = try LinkProto(frame.bytes(kind))
        var headers = [String: String]()
        if kind == 2 {
            for (number, item) in payload.fields where number == 3 {
                guard case .data(let raw) = item else { throw LinkFailure.invalid }
                let header = try LinkProto(raw)
                headers[try header.text(1).lowercased()] = try header.text(2)
            }
        }
        let request = Request(stream: try frame.number(1), service: try outer.number(1), kind: kind,
                              path: kind == 2 ? try payload.text(2) : "", headers: headers,
                              body: kind == 5 ? Data() : try payload.bytes(kind == 2 ? 4 : 1),
                              closed: kind == 5 ? true : try payload.number(kind == 2 ? 5 : 2) != 0)
        self.seen.append(request)
        try self.handle?(request)
    }

    /// Interrupt just the response being tested, leaving the authenticated
    /// channel available for a later, independent owner decision.
    func reset(_ stream: UInt64) throws {
        let reset = LinkProto.bytes(5, LinkProto.number(1, 1))
        try mux.receive(LinkProto.bytes(1, LinkProto.number(1, stream) + reset))
    }

    func send(_ stream: UInt64, status: Int? = nil, body: Data = Data(),
              headers: [(String, String)] = [], end: Bool = false) throws {
        var data = Data()
        if let status {
            data += LinkProto.number(1, UInt64(status))
            for header in headers {
                data += LinkProto.bytes(2, LinkProto.text(1, header.0) + LinkProto.text(2, header.1))
            }
        }
        data += LinkProto.bytes(status == nil ? 1 : 3, body)
        if end { data += LinkProto.number(status == nil ? 2 : 4, 1) }
        let frame = LinkProto.number(1, stream) + LinkProto.bytes(status == nil ? 4 : 3, data)
        try mux.receive(LinkProto.bytes(1, frame))
    }
}

final class LinkStreamTests: XCTestCase {
    @MainActor func testMultiplexAndHalfClose() async throws {
        let peer = LinkTestService()
        let one = try await peer.mux.open(LinkRequest("/a"), duplex: true)
        let two = try await peer.mux.open(LinkRequest("/b", service: .gadget))
        try await one.write(Data([8]), end: true)
        XCTAssertEqual(peer.seen.map(\.closed), [false, true, true])
        try peer.send(two.id, status: 206, body: Data([9]), end: true)
        try peer.send(one.id, status: 200, body: Data([10]))
        try peer.send(one.id, body: Data([11]), end: true)
        try peer.send(two.id, body: Data([42]), end: true)
        let headerA = try await one.headers()
        let headerB = try await two.headers()
        let chunk = try await one.data()
        let last = try await two.data()
        XCTAssertEqual(headerA.body, Data([10]))
        XCTAssertEqual(headerB.status, 206)
        XCTAssertEqual(chunk, Data([11]))
        XCTAssertNil(last)
        peer.mux.close()
    }

    @MainActor func testUploadPacingAndLimits() async throws {
        let peer = LinkTestService()
        peer.handle = { [weak peer] request in
            if request.closed { try peer?.send(request.stream, status: 204, end: true) }
        }
        let bytes = Data(repeating: 1, count: 65_537)
        let request = LinkRequest("/upload", method: "POST", body: bytes)
        _ = try await peer.mux.request(request)
        XCTAssertEqual(peer.seen.map { $0.body.count }, [0, 16_384, 16_384, 16_384, 16_384, 1])
        XCTAssertEqual(peer.seen.filter(\.closed).count, 1)
        peer.handle = nil
        let small = try await peer.mux.open(LinkRequest("/limit"), capacity: 8)
        try peer.send(small.id, status: 200, body: Data(count: 9), end: true)
        do { _ = try await small.headers(); XCTFail() } catch LinkFailure.tooLarge {}
        let deadline = try await peer.mux.open(LinkRequest("/missing"), timeout: 0.02)
        do { _ = try await deadline.headers(); XCTFail() } catch LinkFailure.timeout {}
        let waiting = try await peer.mux.open(LinkRequest("/bye"))
        let worker = Task { try await waiting.headers() }
        await Task.yield()
        peer.mux.close()
        do { _ = try await worker.value; XCTFail() } catch LinkFailure.closed {}
    }

    func testInvocationHistoryBudgetsReserveSpaceForFreshWorkAndNeverEvictKnownIDs() {
        var history = LinkInvocationHistory()
        for index in 0..<LinkInvocationHistory.maxCount {
            if index == LinkInvocationHistory.maxCount / 2 { XCTAssertTrue(history.needsRenewal) }
            guard history.insert("n" + String(index)) == .fresh else { return XCTFail("Distinct number rejected") }
        }
        XCTAssertEqual(history.insert("n0"), .repeated)
        XCTAssertEqual(history.insert("n101"), .repeated)
        XCTAssertEqual(history.insert("snew"), .full)
        XCTAssertEqual(history.insert("n0"), .repeated)

        history = LinkInvocationHistory()
        let width = 512
        for index in 0..<(LinkInvocationHistory.maxBytes / width) {
            let key = String(index).padding(toLength: width, withPad: "x", startingAt: 0)
            guard history.insert(key) == .fresh else { return XCTFail("Distinct string rejected") }
        }
        XCTAssertTrue(history.needsRenewal)
        XCTAssertEqual(history.insert("n0"), .full)
        XCTAssertEqual(history.insert("0" + String(repeating: "x", count: width - 1)), .repeated)
    }

    @MainActor private func settled(_ condition: @MainActor () -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() {
            guard ContinuousClock.now < limit else { throw LinkFailure.timeout }
            await Task.yield()
        }
    }

    @MainActor func testOldIDStillSuppressedAfter520CompletedInvocationsAndNewIDsProceed() async throws {
        let peer = LinkTestService()
        var calls = 0
        var replies = 0
        var stream: UInt64 = 0
        let command = RoomCommand("unit.once", "Count invocations") { _ in
            calls += 1
            return [:]
        }
        let control = LinkControl(commands: [command.name: command])
        peer.handle = { [weak peer] frame in
            guard let peer, frame.kind == 4 else { return }
            var decoder = LinkRecords()
            let record = try XCTUnwrap(decoder.read(frame.body).first)
            if record["method"] as? String == "link.register" {
                stream = frame.stream
                let id = try XCTUnwrap(record["id"] as? String)
                try peer.send(stream, status: 200, body: LinkRecords.encode(["id": id, "ok": true]))
            } else {
                XCTAssertEqual(LinkWire.bool(record["ok"]), true)
                replies += 1
            }
        }
        let worker = Task { @MainActor in try await control.run(peer.mux, node: "unit") }
        defer { peer.mux.close(); worker.cancel() }
        try await settled { control.idleForRegistration }
        func invocation(_ id: Any) throws -> Data {
            try LinkRecords.encode(["method": "link.invoke", "command": "unit.once", "id": id])
        }
        for start in stride(from: 0, to: 520, by: 4) {
            var batch = Data()
            for id in start..<(start + 4) { batch.append(try invocation(id)) }
            try peer.send(stream, body: batch)
            try await settled { replies == start + 4 && control.idleForRegistration }
        }
        XCTAssertEqual(calls, 520)
        let mixed = try invocation(0) + invocation(1) + invocation("0") + invocation("another")
        try peer.send(stream, body: mixed)
        try await settled { replies >= 522 && control.idleForRegistration }
        XCTAssertEqual(calls, 522)
        XCTAssertEqual(replies, 522)
    }

    @MainActor func testDisconnectRetiresPendingInvocationBeforeReusingAnIDForAnotherOwner() async throws {
        var pending: CheckedContinuation<Void, Never>?
        defer { pending?.resume() }
        var retired = false
        for old in [true, false] {
            let peer = LinkTestService()
            var calls = 0
            var results: [String] = []
            let command = RoomCommand(protected: "unit.protected", "Hold the first reply") { _ in
                calls += 1
                if old { await withCheckedContinuation { pending = $0 } }
                return RoomReply(["scope": old ? "old" : "new"], authorized: { true },
                                 retire: { if old { retired = true } })
            }
            let control = LinkControl(commands: [command.name: command])
            peer.handle = { [weak peer] frame in
                guard let peer, frame.kind == 4 else { return }
                var decoder = LinkRecords()
                let record = try XCTUnwrap(decoder.read(frame.body).first)
                if record["method"] as? String == "link.register" {
                    let id = try XCTUnwrap(record["id"] as? String)
                    let ack = try LinkRecords.encode(["id": id, "ok": true])
                    let command = try LinkRecords.encode(["id": "same", "method": "link.invoke",
                                                          "command": "unit.protected"])
                    try peer.send(frame.stream, status: 200, body: ack + command + command)
                } else {
                    let payload = try XCTUnwrap(record["payload"] as? LinkObject)
                    results.append(try XCTUnwrap(payload["scope"] as? String))
                }
            }
            let worker = Task { @MainActor in try await control.run(peer.mux, node: old ? "first" : "second") }
            defer { peer.mux.close(); worker.cancel() }
            if old {
                try await settled { pending != nil }
                XCTAssertFalse(control.idleForRegistration)
                XCTAssertTrue(results.isEmpty)
            } else {
                try await settled { !results.isEmpty && control.idleForRegistration }
                pending?.resume()
                pending = nil
                try await settled { retired }
                XCTAssertEqual(results, ["new"])
            }
            XCTAssertEqual(calls, 1)
            peer.mux.close()
            do { try await worker.value; XCTFail("Unexpected normal close") } catch LinkFailure.closed {}
            XCTAssertFalse(control.registered)
        }
    }

    @MainActor func testRegistrationAndDeduplicatedInvoke() async throws {
        let peer = LinkTestService()
        var calls = 0
        var removed = false
        let command = RoomCommand("chat.switch", "Select the next conversation",
                                  required: ["name": .init(.string, "An existing chat")]) { _ in
            calls += 1
            return ["next": "Main"]
        }
        XCTAssertFalse(LinkCommands.accepts(command, args: ["name": 1]))
        let control = LinkControl(commands: [command.name: command])
        control.onRemoval = { removed = true }
        peer.handle = { [weak peer] req in
            guard let peer, req.kind == 4 else { return }
            var decoder = LinkRecords()
            let record = try XCTUnwrap(decoder.read(req.body).first)
            if record["method"] as? String == "link.register" {
                XCTAssertEqual(req.service, 6)
                XCTAssertEqual(peer.seen.first?.path, "/api/gadget/control")
                let id = try XCTUnwrap(record["id"] as? String)
                let ack = try LinkRecords.encode(["id": id, "ok": true])
                let request = try LinkRecords.encode(["method": "link.invoke", "id": "1",
                                                      "command": command.name, "params": ["name": "Main"]])
                try peer.send(req.stream, status: 200, body: ack + request + request)
            } else {
                XCTAssertEqual(record["method"] as? String, "link.result")
                XCTAssertEqual(LinkWire.bool(record["ok"]), true)
                try peer.send(req.stream, body: LinkRecords.encode(["event": "node.unpaired"]))
            }
        }
        do { try await control.run(peer.mux, node: "unit"); XCTFail() } catch LinkFailure.revoked {}
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(removed)
        XCTAssertFalse(control.registered)
        peer.mux.close()
    }

    @MainActor func testRemovalWinsOverRegistrationRepliesRegardlessOfOrder() async throws {
        for field in ["method", "event"] {
            for name in ["link.unpaired", "node.unpaired"] {
                for order in 0..<4 {
                    let peer = LinkTestService()
                    let control = LinkControl(commands: [:])
                    var removed = 0
                    control.onRemoval = { removed += 1 }
                    control.onReady = { XCTFail("A revoked registration cannot publish ready") }
                    peer.handle = { [weak peer] request in
                        guard let peer, request.kind == 4 else { return }
                        var decoder = LinkRecords()
                        let id = try XCTUnwrap(decoder.read(request.body).first?["id"] as? String)
                        let refusal = try LinkRecords.encode(["id": id, "ok": false])
                        let removal = try LinkRecords.encode([field: name])
                        switch order {
                        case 0:
                            try peer.send(request.stream, status: 200, body: refusal + removal, end: true)
                        case 1:
                            try peer.send(request.stream, status: 200, body: removal + refusal + removal, end: true)
                        case 2:
                            let rejection = try LinkRecords.encode(["id": id, "error": "rejected"])
                            try peer.send(request.stream, status: 200, body: rejection + removal.prefix(2))
                            try peer.send(request.stream, body: Data(removal.dropFirst(2)), end: true)
                        default:
                            let approval = try LinkRecords.encode(["id": id, "ok": true])
                            try peer.send(request.stream, status: 200, body: approval + removal, end: true)
                        }
                    }
                    do { try await control.run(peer.mux, node: "unit"); XCTFail() }
                    catch { XCTAssertEqual(error as? LinkFailure, .revoked) }
                    XCTAssertEqual(removed, 1)
                    XCTAssertFalse(control.registered)
                    peer.mux.close()
                }
            }
        }
    }

    @MainActor func testRefusalAndUnauthenticatedResponseBodiesDoNotRevoke() async throws {
        for status in [200, 403, 503] {
            let peer = LinkTestService()
            let control = LinkControl(commands: [:])
            control.onReady = { XCTFail("Registration was refused") }
            control.onRemoval = { XCTFail("No valid removal event") }
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 4 else { return }
                var decoder = LinkRecords()
                let id = try XCTUnwrap(decoder.read(request.body).first?["id"] as? String)
                let body: LinkObject = status == 200
                    ? ["id": id, "error": ["event": "link.unpaired"]]
                    : ["method": "node.unpaired"]
                try peer.send(request.stream, status: status, body: LinkRecords.encode(body), end: true)
            }
            do { try await control.run(peer.mux, node: "unit"); XCTFail() }
            catch { XCTAssertEqual(error as? LinkFailure, status == 200 ? .refused : .http(status, nil)) }
            peer.mux.close()
        }
    }

    @MainActor func testServiceCooldownSurvivesEarlyReplyAndResetAndBlocksManualWake() async throws {
        let now: TimeInterval = 0
        for status in [429, 503] {
            for step in [2, 4] {
                for interrupted in [false, true] {
                    let peer = LinkTestService()
                    let control = LinkControl(commands: [:])
                    var delays: [TimeInterval] = []
                    control.onCooldown = { delays.append($0) }
                    peer.handle = { [weak peer] request in
                        guard let peer, request.kind == step else { return }
                        try peer.send(request.stream, status: status, headers: [("rEtRy-AfTeR", "120")],
                                      end: !interrupted)
                        XCTAssertEqual(delays, [120])
                        if interrupted { peer.mux.close() }
                    }
                    do { try await control.run(peer.mux, node: "unit"); XCTFail() }
                    catch LinkFailure.http(let received, let retry) {
                        XCTAssertEqual(received, status)
                        XCTAssertEqual(retry, 120)
                        var schedule = LinkBackoff()
                        let seconds = schedule.delay(for: received, vm: "sample", retry: retry, uptime: 31)
                        XCTAssertEqual(seconds, 120)
                        let deadline = now + seconds
                        var plan = LinkReconnect()
                        plan.wait()
                        XCTAssertFalse(plan.request(running: true, deadline: deadline,
                                                    now: now + 119))
                        XCTAssertNil(plan.takeWake(status: received, vm: "sample", retry: retry))
                        XCTAssertTrue(plan.request(running: true, deadline: deadline, now: deadline))
                    }
                    if step == 2 { XCTAssertFalse(peer.seen.contains { $0.kind == 4 }) }
                    XCTAssertFalse(control.registered)
                    peer.mux.close()
                }
            }
        }
    }

    @MainActor func testRetryDateUsesTheResponseClockEvenWhenTheDeviceClockIsWrong() async throws {
        let sent = "Thu, 01 Jan 1970 00:02:00 GMT"
        let retry = "Thu, 01 Jan 1970 00:05:00 GMT"
        for adjustment: TimeInterval in [3_600, -3_600] {
            let local = Date(timeIntervalSince1970: 120 + adjustment)
            XCTAssertEqual(LinkRetryAfter.parse(retry, responseDate: sent, now: local), 180)
            XCTAssertEqual(LinkRetryAfter.parse("240", responseDate: sent, now: local), 240)
        }
        let peer = LinkTestService()
        defer { peer.mux.close() }
        peer.handle = { [weak peer] frame in
            guard frame.kind == 2 else { return }
            try peer?.send(frame.stream, status: 503, headers: [("Retry-After", retry), ("Date", sent)], end: true)
        }
        let rejection = LinkRejection()
        _ = try await peer.mux.request(LinkRequest("/check"), rejection: rejection)
        XCTAssertEqual(rejection.cooldown, .http(503, 180))
    }

    func testResponseDelayParsesDeltaSecondsAndDatesAndRejectsInvalidValues() {
        let now = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(LinkRetryAfter.parse(" 0120 "), 120)
        XCTAssertEqual(LinkRetryAfter.parse("Thu, 01 Jan 1970 00:02:00 GMT", now: now), 120)
        XCTAssertEqual(LinkRetryAfter.parse(String(repeating: "9", count: 512)), 3600)
        for bad in ["", "-5", "+5", "0.5", "NaN", "120 seconds", "120, 60"] {
            XCTAssertNil(LinkRetryAfter.parse(bad, now: now))
        }
        var backoff = LinkBackoff()
        XCTAssertEqual(backoff.delay(for: 429, vm: nil, retry: LinkRetryAfter.parse("0"), uptime: 0), 30)
    }

    @MainActor func testRegistrationRefusedAndBrokenSend() async throws {
        let peer = LinkTestService()
        let control = LinkControl(commands: [:])
        peer.handle = { [weak peer] request in
            if request.kind == 4 { try peer?.send(request.stream, status: 401, end: true) }
        }
        do { try await control.run(peer.mux, node: "unit"); XCTFail() } catch LinkFailure.http(401, _) {}
        XCTAssertFalse(control.registered)
        peer.handle = { _ in throw LinkFailure.closed }
        do { _ = try await peer.mux.request(LinkRequest("/loss")); XCTFail() } catch {}
        XCTAssertTrue(peer.mux.closed)
    }
}
