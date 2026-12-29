#if os(iOS)
import XCTest
@testable import MusePad

@MainActor private final class VideoAdmissionFixture: VideoAdmission {
    let threadID: String? = UUID().uuidString.lowercased()
    var onStop: (() -> Void)?
    var onEnd: (() -> Void)?
    var onJoin: (() -> Void)?
    var endpointResult: LinkObject = [
        "host": "media.example", "port": 80, "vip_type": "HATCH", "enable_media_to_cosmos": true
    ]
    var answer = Data([0, 0x2c, 0x18, 2, 65, 66, 0, 0])
    var events = [LinkVoiceEvent]()
    var joins = 0
    var ends = 0
    var reason: String?
    var hold = false
    private var continuation: CheckedContinuation<Void, Never>?

    func endpoint() async throws -> LinkObject { endpointResult }

    func join(offer: Data, cosmos: Bool) async throws -> Data {
        joins += 1
        XCTAssertTrue(!offer.isEmpty && cosmos)
        if hold {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                self.onJoin?()
            }
        }
        return answer
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }

    func emit(_ event: LinkVoiceEvent) { events.append(event) }

    func end(_ reason: String?) {
        ends += 1
        self.reason = reason
        onStop?()
        onStop = nil
        onEnd?()
    }
}

private final class VideoStreamFixture: VideoStream {
    var receive: VideoDelivery?
    var onStart: (() -> Void)?
    var sends = 0
    var discards = 0
    func discardInput() { discards += 1 }
    var epoch: UInt64 = 0
    var stops = 0

    func start() { onStart?() }
    func send(_ frame: Data) { sends += 1 }
    func interrupt(_ epoch: UInt64) { self.epoch = epoch }
    func stop() { stops += 1 }
}

final class VideoConversationTests: XCTestCase {
    func testCaptureRevocationSeparatesPrivateBlocksFromResumedAudio() {
        let gate = VideoCaptureBarrier()
        var sent: [Int] = []
        let old = gate.current
        gate.ifCurrent(old) { sent.append(1) }
        gate.revoke()
        let privateBlock = gate.current
        gate.ifCurrent(old) { sent.append(2) }
        gate.revoke()
        gate.ifCurrent(privateBlock) { sent.append(3) }
        gate.ifCurrent(gate.current) { sent.append(4) }
        XCTAssertEqual(sent, [1, 4])
    }

    @MainActor func testBadEndpointAndMalformedJoinAlwaysEnd() async {
        for invalidEndpoint in [true, false] {
            let ticket = VideoAdmissionFixture()
            let ended = expectation(description: "Reservation released")
            if invalidEndpoint { ticket.endpointResult["port"] = false }
            ticket.answer = Data([0, 0x2c])
            ticket.onEnd = { ended.fulfill() }
            let call = VideoConversation(ticket: ticket, display: VideoStage()) { _, _, _, _ in
                XCTFail("Unvalidated media must not create a path")
                return VideoStreamFixture()
            }
            call.start()
            call.start()
            await fulfillment(of: [ended], timeout: 4)
            call.close()
            XCTAssertEqual(ticket.joins, invalidEndpoint ? 0 : 1)
            XCTAssertEqual(ticket.ends, 1)
            XCTAssertEqual(ticket.reason, "video_failed")
            XCTAssertTrue(ticket.events.isEmpty)
        }
    }

    @MainActor func testCancellationWhileJoiningCannotOpenLateStream() async {
        let ticket = VideoAdmissionFixture()
        let waiting = expectation(description: "Outstanding join")
        ticket.hold = true
        ticket.onJoin = { waiting.fulfill() }
        let call = VideoConversation(ticket: ticket, display: VideoStage()) { _, _, _, _ in
            XCTFail("Cancelled join cannot open a stream")
            return VideoStreamFixture()
        }
        call.start()
        await fulfillment(of: [waiting], timeout: 4)
        call.close()
        ticket.release()
        await Task.yield()
        XCTAssertEqual(ticket.joins, 1)
        XCTAssertEqual(ticket.ends, 1)
        XCTAssertTrue(ticket.events.isEmpty)
    }

    @MainActor func testReadinessInterruptAndExternalEndRespectCurrentEpoch() async {
        let ticket = VideoAdmissionFixture(), stream = VideoStreamFixture(), display = VideoStage()
        let started = expectation(description: "Start nominated transport")
        stream.onStart = { started.fulfill() }
        let call = VideoConversation(ticket: ticket, display: display) { endpoint, answer, _, receive in
            XCTAssertEqual(endpoint.identity, 8)
            XCTAssertTrue(answer.username == "AB")
            stream.receive = receive
            return stream
        }
        call.start()
        await fulfillment(of: [started], timeout: 4)
        let voice = Data(count: 960)
        call.send(voice)
        stream.receive?(.audio(voice, epoch: 0))
        XCTAssertEqual(stream.sends, 0)
        XCTAssertTrue(ticket.events.isEmpty)
        stream.receive?(.ready)
        stream.receive?(.ready)
        XCTAssertTrue(display.connected)
        call.send(voice)
        XCTAssertEqual(stream.sends, 1)
        call.discardInput()
        XCTAssertEqual(stream.discards, 1)
        XCTAssertEqual(stream.epoch, 0)
        call.interrupt()
        XCTAssertEqual(stream.epoch, 1)
        stream.receive?(.audio(voice, epoch: 0))
        stream.receive?(.picture(nil)) // stalled picture does not close audio
        stream.receive?(.audio(voice, epoch: 1))
        XCTAssertEqual(ticket.events, [.ready, .audio(voice)])
        ticket.end("stopped")
        stream.receive?(.failed("media_lost"))
        stream.receive?(.ready)
        call.send(voice)
        call.close()
        XCTAssertFalse(display.connected)
        XCTAssertEqual(ticket.ends, 1)
        XCTAssertEqual(stream.stops, 1)
        XCTAssertEqual(stream.sends, 1)
        XCTAssertEqual(ticket.events.count, 2)
    }

    @MainActor func testTransportLossTerminatesAdmissionOnce() async {
        let ticket = VideoAdmissionFixture(), stream = VideoStreamFixture()
        let started = expectation(description: "Transport available")
        stream.onStart = { started.fulfill() }
        let call = VideoConversation(ticket: ticket, display: VideoStage()) { _, _, _, receive in
            stream.receive = receive
            return stream
        }
        call.start()
        await fulfillment(of: [started], timeout: 4)
        stream.receive?(.ready)
        stream.receive?(.failed("media_lost"))
        stream.receive?(.failed("consent_lost"))
        XCTAssertEqual(ticket.reason, "media_lost")
        XCTAssertEqual(ticket.ends, 1)
        XCTAssertEqual(stream.stops, 1)
    }
}
#endif
