#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

/// Deliver actual scheduling callbacks by hand. No microphone, playback
/// device, application audio session or network service is opened.
@MainActor private final class ReplyPlayback {
    let bus: RoomBus
    let media: MuseMedia
    let call: LiveAudioCall
    var portions = [[Int16]]()
    var done = [@MainActor () -> Void]()
    var failAt: Int?

    init() {
        let room = RoomBus()
        bus = room
        let output = MuseMedia(bus: room)
        media = output
        call = LiveAudioCall(origin: .tap, video: false, now: output.now, chat: "Main",
                             previous: [], wait: .standard)
        call.ready = true
        call.gate.inputLatency = 0.15
        call.gate.outputLatency = 0.35
        media.call = call
        media.volume = 80
        media.device.gain = 0.8
    }

    func receive(_ count: Int, level: Int16 = 300) {
        receive(VoicePCM.bytes([Int16](repeating: level, count: count)))
    }

    func receive(_ data: Data) {
        media.play(data, in: call) { samples, completion in
            if self.failAt == self.portions.count { throw LinkFailure.unavailable }
            self.portions.append(samples)
            self.done.append(completion)
        }
    }
}

final class ReplyPlaybackTests: XCTestCase {
    @MainActor func testTwoThreeSecondDeltasWithTwoPointNineSecondsAlreadyPlayed() {
        let p = ReplyPlayback()
        p.receive(72_000)
        XCTAssertEqual(p.portions.count, 150)
        XCTAssertEqual(p.call.gate.queuedSamples, 72_000)
        // 145 actual completion callbacks at 20 ms each.
        for finish in p.done.prefix(145) { finish() }
        XCTAssertEqual(p.call.gate.queuedSamples, 2_400)
        p.done.first?()
        XCTAssertEqual(p.call.gate.queuedSamples, 2_400)
        p.receive(72_000, level: -305)
        XCTAssertTrue(p.media.call === p.call)
        XCTAssertEqual(p.portions.count, 300)
        XCTAssertEqual(p.call.gate.queuedSamples, 74_400)
        XCTAssertEqual(p.call.gate.audibleSamples, 74_400)
        for finish in p.done.dropFirst(145).dropLast() { finish() }
        XCTAssertEqual(p.call.gate.queuedSamples, 480)
        XCTAssertFalse(p.call.gate.permits(.greatestFiniteMagnitude))
        let before = p.media.now
        p.done.last?()
        let release = p.call.gate.releaseTime
        XCTAssertEqual(p.call.gate.queuedSamples, 0)
        XCTAssertGreaterThanOrEqual(release, before + 0.699)
        XCTAssertFalse(p.call.gate.permits(release - 0.001))
        XCTAssertTrue(p.call.gate.permits(release))
        XCTAssertEqual(p.call.clock.check(now: release, available: true, busy: false), .waiting(nil))
        XCTAssertEqual(p.call.clock.check(now: release + 14.5, available: true, busy: false), .waiting(1))
        XCTAssertEqual(p.call.clock.check(now: release + 15.5, available: true, busy: false), .finish)
    }

    @MainActor func testStalledPlaybackAndAdmissionCheckTheWholeDeltaBeforeScheduling() {
        let p = ReplyPlayback()
        p.receive(96_000)
        p.receive(24_000, level: 0)
        XCTAssertEqual(p.call.gate.queuedSamples, 120_000)
        XCTAssertEqual(p.call.gate.audibleSamples, 96_000)
        XCTAssertTrue(p.media.call === p.call)
        p.done.first?()
        let before = p.portions.count
        p.receive(481)
        XCTAssertNil(p.media.call)
        XCTAssertEqual(p.portions.count, before)
        for bytes in [Data(), Data(repeating: 1, count: 3), Data(count: 192_002)] {
            let invalid = ReplyPlayback()
            invalid.receive(bytes)
            XCTAssertNil(invalid.media.call)
            XCTAssertTrue(invalid.done.isEmpty)
        }
    }

    @MainActor func testSilentTailRetiresIndependentlyAndPreservesEverySample() {
        let p = ReplyPlayback()
        let data = (0..<1_001).map { Int16(($0 % 500) + 300) }
        p.receive(VoicePCM.bytes(data))
        XCTAssertEqual(p.portions.map(\.count), [480, 480, 41])
        XCTAssertEqual(p.portions.flatMap { $0 }, data)
        let voiced = p.done
        p.receive(72_000, level: 299)
        for finish in voiced { finish() }
        let release = p.call.gate.releaseTime
        XCTAssertEqual(p.call.gate.queuedSamples, 72_000)
        XCTAssertEqual(p.call.gate.audibleSamples, 0)
        XCTAssertTrue(p.call.gate.permits(release))
        for finish in p.done.dropFirst(voiced.count) { finish() }
        XCTAssertEqual(p.call.gate.releaseTime, release)
        XCTAssertEqual(p.call.gate.queuedSamples, 0)
        let silent = ReplyPlayback()
        silent.receive(72_000, level: 0)
        XCTAssertTrue(silent.call.gate.permits(silent.media.now))
        XCTAssertTrue(silent.call.clock.first)
        XCTAssertFalse(silent.call.voiced)
    }

    @MainActor func testInterruptedPartialPlaybackCannotDebitFreshAudioOrMoveItsTail() {
        let p = ReplyPlayback()
        p.receive(72_000)
        p.done.first?()
        let stale = p.done
        let before = p.media.now
        p.media.interruptReply()
        let cutoff = p.call.gate.releaseTime
        XCTAssertGreaterThanOrEqual(cutoff, before + 0.699)
        XCTAssertEqual(p.call.gate.queuedSamples, 0)
        p.receive(960)
        for finish in stale { finish() }
        XCTAssertEqual(p.call.gate.queuedSamples, 960)
        XCTAssertEqual(p.call.gate.audibleSamples, 960)
        XCTAssertEqual(p.call.gate.releaseTime, cutoff)
        XCTAssertFalse(p.call.gate.permits(cutoff + 1))
        p.media.finishCall(cue: false)
        let replacement = LiveAudioCall(origin: .tap, video: false, now: 0, chat: "Main",
                                        previous: [], wait: .standard)
        p.media.call = replacement
        for finish in p.done.suffix(2) { finish() }
        p.receive(1)
        XCTAssertTrue(p.media.call === replacement)
        XCTAssertEqual(replacement.gate.queuedSamples, 0)
        XCTAssertEqual(replacement.gate.releaseTime, 0)
        XCTAssertEqual(p.call.gate.queuedSamples, 960)
    }

    @MainActor func testOutputFailureDuringOneDeltaRetiresCallAndStopsSubmission() {
        let p = ReplyPlayback()
        p.failAt = 2
        p.receive(72_000)
        XCTAssertNil(p.media.call)
        XCTAssertEqual(p.done.count, 2)
        for finish in p.done { finish() }
        XCTAssertEqual(p.call.gate.releaseTime, 0)
        XCTAssertFalse(p.bus.media.capturing)
    }
}
#endif

#if os(iOS)
extension ReplyPlaybackTests {
    @MainActor func testShortReplyGapRejectsRoomNoiseButTapEndsItImmediately() throws {
        let p = ReplyPlayback()
        p.call.gate.inputLatency = 0
        p.call.gate.outputLatency = 0
        p.receive(480)
        p.media.event(.speechStarted, for: p.call)
        XCTAssertEqual(p.call.gate.queuedSamples, 480)
        try XCTUnwrap(p.done.first)()
        let gap = p.call.replyGapUntil
        XCTAssertFalse(p.call.acceptsInput(at: gap - 0.1))
        p.media.event(.speechStarted, for: p.call)
        XCTAssertEqual(p.call.speechStarts, 0)
        p.receive(480)
        p.media.interruptReply()
        XCTAssertEqual(p.call.replyGapUntil, 0)
        XCTAssertEqual(p.call.gate.queuedSamples, 0)
        p.done.last?()
        XCTAssertEqual(p.call.replyGapUntil, 0)
    }
}
#endif

#if os(iOS)
extension ReplyPlaybackTests {
    @MainActor func testContinuedSilentVideoPacketsAllowTheNormalIdleCountdown() throws {
        let p = ReplyPlayback()
        p.call.gate.video = true
        p.receive(480, level: 440)
        try XCTUnwrap(p.done.first)()
        let start = max(p.call.replyGapUntil, p.call.gate.releaseTime)
        for n in 0...15 {
            p.receive(480, level: 0)
            try XCTUnwrap(p.done.last)()
            let t = start + Double(n)
            let result = p.call.clock.check(now: t, available: p.call.acceptsInput(at: t),
                                            busy: p.call.speaking(at: t))
            if n == 10 { XCTAssertEqual(result, .waiting(5)) }
            if n == 15 { XCTAssertEqual(result, .finish) }
        }
    }
}
#endif

#if os(iOS)
extension ReplyPlaybackTests {
    @MainActor func testNoPrivateDecisionDuringCuesSentenceGapsOrSilentQueuedTail() throws {
        let p = ReplyPlayback()
        p.call.gate.inputLatency = 0
        p.call.gate.outputLatency = 0
        p.call.cueEnds = 5
        XCTAssertFalse(p.call.permitsDecision(at: 4.99))
        XCTAssertTrue(p.call.permitsDecision(at: 5))
        p.call.cueEnds = 0
        p.receive(480)
        XCTAssertFalse(p.call.permitsDecision(at: .greatestFiniteMagnitude))
        try XCTUnwrap(p.done.first)()
        let gap = p.call.replyGapUntil
        XCTAssertTrue(p.call.gate.permits(gap - 0.1))
        XCTAssertFalse(p.call.permitsDecision(at: gap - 0.1))
        XCTAssertTrue(p.call.permitsDecision(at: gap))
        p.receive(480, level: 0)
        XCTAssertFalse(p.call.permitsDecision(at: gap))
        try XCTUnwrap(p.done.last)()
        XCTAssertTrue(p.call.permitsDecision(at: gap))
    }
}
#endif

#if os(iOS)
@MainActor private final class SpeechPlaybackSession: LinkVoiceSession {
    var discarded = 0
    func discardInput() { discarded += 1 }
    func send(_ frame: Data) {}
    func interrupt() {}
    func close() {}
}

extension ReplyPlaybackTests {
    @MainActor func testBriefAmplifiedWordInAQuietReplyRevokesMicrophoneAndRetiresOnlyItsOwnBlocks() {
        let p = ReplyPlayback()
        let session = SpeechPlaybackSession()
        p.call.session = session
        p.call.pacer.add([Int16](repeating: 500, count: 480))
        let word = [Int16](repeating: 300, count: 480)
        let pcm = [Int16](repeating: 0, count: 480) + word + [Int16](repeating: 5, count: 5_003)
        XCTAssertLessThan(VoicePCM.rms(pcm), 300)
        var output = SpokenPlayback()
        XCTAssertGreaterThan(VoicePCM.rms(output.level(word)), 300)
        p.receive(VoicePCM.bytes(pcm))
        XCTAssertEqual(p.portions.flatMap { $0 }, pcm)
        XCTAssertEqual(session.discarded, 1)
        XCTAssertEqual(p.call.pacer.count, 0)
        XCTAssertTrue(p.call.voiced)
        XCTAssertEqual(p.call.gate.audibleSamples, 480)
        XCTAssertFalse(p.call.acceptsInput(at: .greatestFiniteMagnitude))
        p.done.first?()
        XCTAssertEqual(p.call.gate.audibleSamples, 480)
        p.done.dropFirst().first?()
        let release = max(p.call.gate.releaseTime, p.call.replyGapUntil)
        XCTAssertEqual(p.call.gate.audibleSamples, 0)
        XCTAssertEqual(p.call.gate.queuedSamples, 5_003)
        XCTAssertFalse(p.call.acceptsInput(at: release - 0.01))
        XCTAssertTrue(p.call.acceptsInput(at: release))
        for finish in p.done.dropFirst(2) { finish() }
        XCTAssertEqual(p.call.gate.queuedSamples, 0)
        XCTAssertEqual(max(p.call.gate.releaseTime, p.call.replyGapUntil), release)
    }
}
#endif
