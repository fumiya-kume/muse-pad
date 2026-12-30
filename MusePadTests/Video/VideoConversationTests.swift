#if os(iOS)
import XCTest
@testable import MusePad

@MainActor private final class VideoAdmissionFixture: VideoAdmission {
    let threadID: String? = UUID().uuidString.lowercased()
    var onStop: (() -> Void)?
    var onEnd: (() -> Void)?
    var onJoin: (() -> Void)?
    var onAudio: ((Data) -> Void)?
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

    func emit(_ event: LinkVoiceEvent) {
        events.append(event)
        if case .audio(let bytes) = event { onAudio?(bytes) }
    }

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
    private let sender = VideoVoiceSender()
    func discardInput() {
        discards += 1
        let update = sender.revoke()
        XCTAssertTrue(sender.applyRevocation(update))
    }
    func sentBlock(at time: Double) -> Data? {
        var result: Data?
        sender.sendNext(now: time, prepare: { $0 }, deliver: { result = $0 })
        return result
    }
    var epoch: UInt64 = 0
    var stops = 0

    func start() { onStart?() }
    func send(_ frame: Data) {
        sends += 1
        XCTAssertTrue(sender.enqueue(frame, captured: sender.current))
    }
    func interrupt(_ epoch: UInt64) { self.epoch = epoch }
    func stop() {
        stops += 1
        sender.revoke()
        sender.discard()
    }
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

    /// Exercise both production half-duplex gates, without opening a microphone,
    /// an audio output device or a network connection.
    @MainActor func testPlaybackDecisionControlsOnlyAudibleVideoCapture() async throws {
        let routes: [(level: Int, gain: Float, reply: Int16)] = [
            (0, 1, 900), (80, 0, 900), (80, 1, 299), (80, 1, 300)
        ]
        for route in routes {
            let ticket = VideoAdmissionFixture(), stream = VideoStreamFixture()
            let started = expectation(description: "Ready for local pacing")
            stream.onStart = { started.fulfill() }
            let call = VideoConversation(ticket: ticket, display: VideoStage()) { _, _, _, receive in
                stream.receive = receive
                return stream
            }
            call.start()
            await fulfillment(of: [started], timeout: 4)
            stream.receive?(.ready)
            let bus = RoomBus(), media = MuseMedia(bus: bus)
            let run = LiveAudioCall(origin: .tap, video: true, now: media.now, chat: "Main",
                                    previous: [], wait: .standard)
            run.ready = true
            run.session = call
            run.gate.inputLatency = 0.12
            media.call = run
            let first = [Int16](repeating: 711, count: 480)
            let second = [Int16](repeating: 712, count: 480)
            let third = [Int16](repeating: 713, count: 480)
            media.microphone(first, in: run)
            media.microphone(second, in: run)
            call.send(try XCTUnwrap(run.pacer.packet(now: 0)))
            XCTAssertEqual(stream.sentBlock(at: 0), VoicePCM.bytes(first))

            // The owner may change output policy while a decoded packet
            // awaits the main actor. Evaluate gain only at scheduling time.
            var played = [@MainActor () -> Void]()
            ticket.onAudio = { bytes in
                media.play(bytes, in: run) { samples, done in
                    XCTAssertEqual(samples.count, 480)
                    if route.reply >= 300 { XCTAssertEqual(stream.discards, 1) }
                    played.append(done)
                }
            }
            let remote = VoicePCM.bytes([Int16](repeating: route.reply, count: 480))
            media.volume = route.level
            media.device.gain = route.gain
            stream.receive?(.audio(remote, epoch: 0))
            stream.receive?(.audio(remote, epoch: 0))
            let scheduled = route.level > 0 && route.gain > 0
            let audible = scheduled && route.reply >= 300
            XCTAssertEqual(played.count, scheduled ? 2 : 0)
            XCTAssertEqual(stream.discards, audible ? 1 : 0)
            XCTAssertEqual(stream.sentBlock(at: 0.021), audible ? Data(count: 960) : VoicePCM.bytes(second))
            media.microphone(third, in: run)
            XCTAssertEqual(run.pacer.count, audible ? 0 : 1)
            call.send(try XCTUnwrap(run.pacer.packet(now: 0.042, silence: !run.gate.permits(media.now))))
            XCTAssertEqual(stream.sentBlock(at: 0.042), audible ? Data(count: 960) : VoicePCM.bytes(third))
            let beforeCompletion = media.now
            for complete in played { complete() }
            XCTAssertEqual(run.gate.queuedSamples, 0)
            if audible {
                XCTAssertGreaterThanOrEqual(run.gate.releaseTime, beforeCompletion + 0.419)
                XCTAssertFalse(run.gate.permits(run.gate.releaseTime - 0.001))
                XCTAssertTrue(run.gate.permits(run.gate.releaseTime))
            } else {
                XCTAssertTrue(run.gate.permits(beforeCompletion))
                XCTAssertEqual(run.gate.releaseTime, 0)
            }
            // A new send after release must not recover anything discarded
            // during the old gate. The last silent half-block can still drain.
            if audible { XCTAssertEqual(stream.sentBlock(at: 0.063), Data(count: 960)) }
            call.send(VoicePCM.bytes(first + third))
            XCTAssertEqual(stream.sentBlock(at: 1), VoicePCM.bytes(first))
            ticket.onAudio = nil
            call.close()
            XCTAssertNil(stream.sentBlock(at: 1.022))
            stream.receive?(.audio(remote, epoch: 0))
            XCTAssertEqual(ticket.events.count, 3)
            XCTAssertEqual(stream.stops, 1)
        }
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
