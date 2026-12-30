import Foundation
import XCTest
@testable import MusePad

final class AudioTimingTests: XCTestCase {
    private let speech = [Int16](repeating: 360, count: 480)
    private let quiet = [Int16](repeating: 0, count: 480)

    func testShortImmediateUtteranceFinishesBeforeContinuousThresholdWithoutCue() {
        var bridge = WakeBridge()
        for _ in 0..<12 { bridge.add(speech) }
        XCTAssertEqual(bridge.decision, .waiting)
        for _ in 0..<5 { bridge.add(quiet) }
        XCTAssertEqual(bridge.decision, .waiting)
        bridge.add(quiet)
        XCTAssertEqual(bridge.decision, .speech)
        for _ in 0..<29 { bridge.add(quiet) }
        let carried = bridge.take()
        XCTAssertEqual(carried.filter { $0 == speech }.count, 12)
        XCTAssertTrue(bridge.take().isEmpty)
        var impulse = WakeBridge()
        for _ in 0..<3 { impulse.add(speech) }
        for _ in 0..<35 { impulse.add(quiet) }
        XCTAssertEqual(impulse.decision, .cue)
        XCTAssertTrue(impulse.take().isEmpty)
    }

    func testDelayedRecognizerReviewsAllPostPhraseFramesAndLimitsHistoricalSilence() {
        let prior = [Int16](repeating: 2_000, count: 480)
        let history = [prior] + Array(repeating: quiet, count: 36) + Array(repeating: speech, count: 14)
        var heard = WakeBridge(history: history, afterPhrase: 50)
        XCTAssertEqual(heard.decision, .speech)
        let frames = heard.take()
        XCTAssertFalse(frames.contains(prior))
        XCTAssertEqual(frames.filter { $0 == speech }.count, 14)
        XCTAssertLessThanOrEqual(frames.count, 50)
        var silent = WakeBridge(history: Array(repeating: quiet, count: 64), afterPhrase: 64)
        for _ in 0..<20 { silent.add(quiet) }
        XCTAssertEqual(silent.decision, .waiting)
        silent.add(quiet)
        XCTAssertEqual(silent.decision, .cue)
        var untrusted = WakeBridge(history: Array(repeating: speech, count: 65), afterPhrase: 65)
        for _ in 0..<35 { untrusted.add(quiet) }
        XCTAssertEqual(untrusted.decision, .cue)
        XCTAssertTrue(untrusted.take().isEmpty)
    }

    func testCueExcludesStaleInputDespiteLateHardwareDelivery() {
        let release = PlaybackGate.cueRelease(now: 10, duration: 0.38, outputLatency: 0.2)
        XCTAssertEqual(release, 10.65, accuracy: 0.0001)
        var limit = CaptureBoundary()
        limit.discard(before: release)
        let delayed = CaptureBoundary.firstBlock(delivered: 11.5, duration: 0.04, inputLatency: 1.2, hardware: nil)
        XCTAssertFalse(limit.permits(start: delayed))
        let older = CaptureBoundary.firstBlock(delivered: 11.8, duration: 0.04, inputLatency: 0.1, hardware: 10.61)
        XCTAssertFalse(limit.permits(start: older))
        let current = CaptureBoundary.firstBlock(delivered: 12.1, duration: 0.04, inputLatency: 1.2, hardware: nil)
        XCTAssertTrue(limit.permits(start: current))
        XCTAssertEqual(PlaybackGate.cueRelease(now: 12, duration: 0, outputLatency: .nan), 12.5)
    }

    func testLateOwnerCaptionDoesNotReplaceLastAnswerOrRestartQuestionTimer() {
        var log = ConversationLog()
        var clock = CallClock(now: 0, preset: .standard)
        log.started()
        log.response(id: "question", text: "続けますか？", final: true)
        clock.activity(reply: "続けますか？")
        _ = clock.check(now: 1, available: true, busy: false)
        clock.ownerTranscript(beforeFinalAnswer: log.owner(id: "earlier", text: "今の話"))
        XCTAssertTrue(clock.question)
        XCTAssertEqual(clock.check(now: 16, available: true, busy: false), .waiting(nil))
        XCTAssertEqual(clock.check(now: 31, available: true, busy: false), .finish)
        XCTAssertEqual(log.lines.map(\.role), [.owner, .muse])
        log.started()
        clock.ownerTranscript(beforeFinalAnswer: log.owner(id: "next", text: "次の話？"))
        XCTAssertFalse(clock.question)
        _ = clock.check(now: 50, available: true, busy: false)
        XCTAssertEqual(clock.check(now: 65, available: true, busy: false), .finish)
    }

    func testEighteenBlockPracticeTrialUsesSameFinalQuietDecisionAsStandby() throws {
        let label = try XCTUnwrap(WakeLabel("青空", reading: "あおぞら"))
        let pulse: [Int16] = (0..<480).map { $0 % 9 == 0 ? 1_500 : 0 }
        let template = Array(repeating: pulse, count: 24) + [quiet, quiet]
        let shape = SoundShape(pcm: template.flatMap { $0 })
        let contrast = SoundShape(frames: shape.frames.map { $0.map { -$0 } })
        var trial = LocalPractice(label: label)
        for _ in 0..<10 { trial.submit(shape) }
        for _ in 0..<5 { trial.submit(contrast) }
        let profile = LocalWakeProfile(label: label, examples: Array(repeating: shape, count: 10),
                                       contrasts: Array(repeating: contrast, count: 5))
        var live = OfflineListener(profile: profile, sensitivity: .normal)
        for _ in 0..<18 { XCTAssertFalse(live.feed(pulse)) }
        XCTAssertFalse(live.feed(quiet))
        XCTAssertTrue(live.feed(quiet))
        trial.submitRecording(Array(repeating: pulse, count: 18).flatMap { $0 }, sensitivity: .normal)
        XCTAssertEqual(trial.lastCorrect, true)
    }

    #if os(iOS)
    @MainActor func testMutedVoiceIsNotQueuedAndMuteFlushesPreviouslyAudibleVoice() throws {
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        let media = MuseMedia(bus: bus)
        let old = UserDefaults.standard.object(forKey: "voice.gain")
        defer { UserDefaults.standard.set(old, forKey: "voice.gain") }
        let call = LiveAudioCall(origin: .tap, video: false, now: media.now, chat: "Main", previous: [], wait: .standard)
        media.call = call
        _ = try XCTUnwrap(call.gate.enqueue(samples: 480, audible: true))
        media.applyGain(0, feedback: false)
        XCTAssertEqual(call.gate.queuedSamples, 0)
        media.play(VoicePCM.bytes(speech), in: call)
        media.applyGain(60, feedback: false)
        XCTAssertEqual(call.gate.queuedSamples, 0)
        XCTAssertFalse(call.voiced)
        XCTAssertTrue(media.call === call)
        media.finishCall(cue: false)
    }
    #endif
}

extension AudioTimingTests {
    func testDelayedSentenceGapInputIsHeldUntilReleaseOrAnExplicitTap() {
        var limit = CaptureBoundary()
        limit.heardReply(release: 1.2, gap: 1.55)
        let late = CaptureBoundary.firstBlock(delivered: 1.60, duration: 0.02, inputLatency: 0, hardware: 1.42)
        XCTAssertFalse(limit.permits(start: late))
        XCTAssertFalse(limit.permits(start: 1.549))
        XCTAssertTrue(limit.permits(start: 1.55))
        limit.interruptReply(at: 1.45, release: 1.2)
        XCTAssertFalse(limit.permits(start: late))
        XCTAssertTrue(limit.permits(start: 1.45))
        limit.heardReply(release: 2.7, gap: 2.55)
        limit.interruptReply(at: 2.05, release: 2.7)
        XCTAssertFalse(limit.permits(start: 2.699))
        XCTAssertTrue(limit.permits(start: 2.7))
        limit.discard(before: 5)
        limit.interruptReply(at: 3, release: 3.2)
        XCTAssertFalse(limit.permits(start: 4.99))
    }

    func testOneAudibleBlockKeepsInputClosedEvenWhenMostOfADeltaIsSilent() throws {
        var gate = PlaybackGate()
        XCTAssertNil(gate.enqueue(samples: 480, audibleCount: 481))
        XCTAssertNil(gate.enqueue(samples: 480, audibleCount: -1))
        let epoch = try XCTUnwrap(gate.enqueue(samples: 96_000, audibleCount: 480))
        XCTAssertEqual(gate.audibleSamples, 480)
        gate.played(samples: 480, audible: false, epoch: epoch, now: 1)
        XCTAssertFalse(gate.permits(2))
        gate.played(samples: 480, audible: true, epoch: epoch, now: 2)
        XCTAssertEqual(gate.queuedSamples, 95_040)
        XCTAssertFalse(gate.permits(2.19))
        XCTAssertTrue(gate.permits(2.20))
        gate.played(samples: 95_040, audible: false, epoch: epoch, now: 6)
        XCTAssertEqual(gate.releaseTime, 2.20, accuracy: 0.00001)
    }
}
