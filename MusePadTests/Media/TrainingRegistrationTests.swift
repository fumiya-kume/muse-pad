import Foundation
import XCTest
@testable import MusePad

@MainActor private final class TrainingRegistration {
    let peer = LinkTestService()
    var possible: Set<String>
    var seen = [String]()
    var registrations = [Set<String>]()
    var responses = [String: Bool]()
    var stream: UInt64?
    private var decoder = LinkRecords()
    lazy var control: LinkControl = {
        var commands = [String: RoomCommand]()
        for name in ["device.guide", "wakeword.status", "wakeword.record", "wakeword.send",
                     "wakeword.add", "wakeword.delete_recordings"] {
            commands[name] = RoomCommand(name, "Registration fixture.") { [weak self] _ in
                self?.seen.append(name)
                return [:]
            }
        }
        return LinkControl(commands: commands, availableTraining: { [weak self] in self?.possible ?? [] })
    }()

    init(_ initial: Set<String>) {
        possible = initial
        peer.handle = { [weak self] request in
            guard let self, request.kind == 4 else { return }
            for record in try self.decoder.read(request.body) {
                let id = try XCTUnwrap(record["id"] as? String)
                if record["method"] as? String == "link.register" {
                    self.stream = request.stream
                    let parameters = try XCTUnwrap(record["params"] as? LinkObject)
                    let menu = try XCTUnwrap(parameters["commands_v2"] as? LinkObject)
                    self.registrations.append(Set(menu.keys))
                    try self.peer.send(request.stream, status: 200, body: LinkRecords.encode(["id": id, "ok": true]))
                } else {
                    XCTAssertEqual(record["method"] as? String, "link.result")
                    XCTAssertFalse(self.control.idleForRegistration)
                    self.responses[id] = try XCTUnwrap(LinkWire.bool(record["ok"]))
                }
            }
        }
    }

    func start() -> Task<Void, Never> {
        Task { @MainActor in
            do { try await self.control.run(self.peer.mux, node: "room") }
            catch LinkFailure.closed {}
            catch { XCTFail("Unexpected control failure: \(error)") }
        }
    }

    func waitForIdle() async throws {
        for _ in 0..<500 {
            if control.idleForRegistration { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("Expected an idle, registered control stream")
    }
}

final class TrainingRegistrationTests: XCTestCase {
    @MainActor func testWireKeepsOnlyRegisteredAndStillAvailableCommandsUntilReconnect() async throws {
        let room = TrainingRegistration(["wakeword.status", "wakeword.record"])
        let job = room.start()
        defer { room.peer.mux.close() }
        try await room.waitForIdle()
        let stream = try XCTUnwrap(room.stream)
        XCTAssertEqual(room.registrations, [["device.guide", "wakeword.status", "wakeword.record"]])
        room.possible = ["wakeword.status", "wakeword.send"]
        var data = Data()
        for name in ["wakeword.record", "wakeword.send", "wakeword.status", "device.guide"] {
            data += try LinkRecords.encode(["id": name, "method": "link.invoke", "command": name])
        }
        try room.peer.send(stream, body: data)
        XCTAssertFalse(room.control.idleForRegistration)
        try await room.waitForIdle()
        XCTAssertEqual(room.seen.sorted(), ["device.guide", "wakeword.status"])
        XCTAssertEqual(room.responses, ["wakeword.record": false, "wakeword.send": false,
                                        "wakeword.status": true, "device.guide": true])
        XCTAssertEqual(room.registrations.count, 1)
        room.peer.mux.close()
        await job.value

        let next = TrainingRegistration(room.possible)
        let reconnected = next.start()
        defer { next.peer.mux.close() }
        try await next.waitForIdle()
        XCTAssertEqual(next.registrations, [["device.guide", "wakeword.status", "wakeword.send"]])
        next.peer.mux.close()
        await reconnected.value
    }

    @MainActor func testRefreshPreservesOtherStreamsAndPartialInvocations() async throws {
        let room = TrainingRegistration(["wakeword.status"])
        let job = room.start()
        defer { room.peer.mux.close() }
        try await room.waitForIdle()
        XCTAssertEqual(room.registrations, [["device.guide", "wakeword.status"]])
        let transfer = try await room.peer.mux.open(LinkRequest("/transfer"))
        XCTAssertFalse(room.control.idleForRegistration)
        transfer.cancel()
        try await room.waitForIdle()
        let stream = try XCTUnwrap(room.stream)
        let data = try LinkRecords.encode(["id": "item", "method": "link.invoke", "command": "wakeword.status"])
        try room.peer.send(stream, body: Data(data.prefix(5)))
        for _ in 0..<8 { await Task.yield() }
        XCTAssertFalse(room.control.idleForRegistration)
        XCTAssertTrue(room.seen.isEmpty)
        try room.peer.send(stream, body: Data(data.dropFirst(5)))
        try await room.waitForIdle()
        XCTAssertEqual(room.responses["item"], true)
        room.peer.mux.close()
        await job.value
    }
}
