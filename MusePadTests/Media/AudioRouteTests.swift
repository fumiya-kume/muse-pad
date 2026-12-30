import Foundation
import XCTest
@testable import MusePad

final class AudioRouteTests: XCTestCase {
    private func route(input: String = "wired", output: String = "wired", outputID: String = "one",
                       rate: Double = 48_000, duration: Double = 0.01, channels: Int = 2,
                       inputDelay: Double = 0.03, outputDelay: Double = 0.01) -> AudioRoute {
        AudioRoute(category: "duplex", mode: "normal",
                   inputs: input.isEmpty ? [] : [.init(kind: input, id: "microphone", source: 7)],
                   outputs: output.isEmpty ? [] : [.init(kind: output, id: outputID, source: nil)],
                   inputChannels: input.isEmpty ? 0 : 1, outputChannels: channels,
                   rate: rate, bufferDuration: duration, inputLatency: inputDelay, outputLatency: outputDelay)
    }

    func testActualPortFormatOrLatencyChangeInvalidatesOnlyItsOwnRoute() {
        let initial = route()
        XCTAssertTrue(initial.usable(input: true))
        XCTAssertFalse(route(input: "").usable(input: true))
        XCTAssertTrue(route(input: "").usable(input: false))
        XCTAssertFalse(route(output: "").usable(input: false))
        let otherRoutes = [route(input: "Bluetooth"), route(output: "speaker"), route(outputID: "two"),
                           route(rate: 44_100), route(duration: 0.02), route(channels: 1),
                           route(inputDelay: 0.12), route(outputDelay: 0.32), route(input: ""), route(output: "")]
        for other in otherRoutes {
            var watch = AudioRouteWatch()
            watch.set(initial)
            XCTAssertFalse(watch.changed(now: 1, notified: true) { initial })
            XCTAssertTrue(watch.changed(now: 1.01, notified: true) { other })
            XCTAssertNil(watch.active)
            XCTAssertFalse(watch.changed(now: 1.02, notified: true) { other })
            watch.set(other)
            XCTAssertFalse(watch.changed(now: 1.03, notified: true) { other })
        }
    }

    func testDelayedCategoryNotificationsAndQuietLatencyDrift() {
        var watch = AudioRouteWatch()
        let wired = route()
        let slower = route(inputDelay: 0.24, outputDelay: 0.32)
        watch.set(wired)
        watch.set(slower)
        XCTAssertFalse(watch.changed(now: 2, notified: true) { slower })
        XCTAssertFalse(watch.changed(now: 2.20, notified: false) { wired })
        XCTAssertTrue(watch.changed(now: 2.25, notified: false) { wired })
        XCTAssertFalse(watch.changed(now: 3, notified: true) { wired })
        var gate = PlaybackGate()
        gate.inputLatency = slower.inputLatency
        gate.outputLatency = slower.outputLatency
        XCTAssertEqual(gate.tail, 0.76, accuracy: 0.0001)
        gate.video = true
        XCTAssertEqual(gate.tail, 0.54, accuracy: 0.0001)
        let invalid = route(inputDelay: .nan, outputDelay: 5)
        XCTAssertEqual(invalid.inputLatency, 0)
        XCTAssertEqual(invalid.outputLatency, 2)
    }

    #if os(iOS)
    @MainActor func testRouteLossStopsVoiceAndVideoAndCannotRestartOldInput() {
        for video in [false, true] {
            let bus = RoomBus()
            defer { withExtendedLifetime(bus) {} }
            bus.link.vaultAccess = .ready
            bus.link.status = .ready
            bus.link.owner = "test"
            bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: "test"))
            let media = MuseMedia(bus: bus)
            media.owner = "test"
            var messages = [String]()
            bus.notify = { messages.append($0) }
            let run = LiveAudioCall(origin: .tap, video: video, now: media.now,
                                    chat: "Main", previous: [], wait: .standard)
            let transport = RouteVoiceSession()
            run.session = transport
            run.ready = true
            media.call = run
            media.permissionWaiting = true
            let previous = media.permissionID
            media.microphone([Int16](repeating: 200, count: 480), in: run)
            XCTAssertEqual(run.pacer.count, 1)
            bus.media.capturing = true
            media.audioRouteChanged()
            XCTAssertNil(media.call)
            XCTAssertFalse(media.permissionWaiting)
            XCTAssertNotEqual(previous, media.permissionID)
            XCTAssertFalse(bus.media.capturing)
            XCTAssertFalse(media.device.capturing)
            XCTAssertEqual(transport.discards, 1)
            XCTAssertEqual(transport.closes, 1)
            XCTAssertEqual(run.pacer.count, 0)
            XCTAssertEqual(messages.count, 1)
            media.event(.ready, for: run)
            media.advance(run, now: media.now + 2)
            XCTAssertNil(media.call)
            XCTAssertEqual(transport.sends, 0)
            XCTAssertFalse(media.device.capturing)
        }
    }
    #endif
}

#if os(iOS)
@MainActor private final class RouteVoiceSession: LinkVoiceSession {
    var sends = 0
    var discards = 0
    var closes = 0
    func send(_ frame: Data) { sends += 1 }
    func discardInput() { discards += 1 }
    func interrupt() {}
    func close() { closes += 1 }
}
#endif

extension AudioRouteTests {
    func testInputRecoveryBacksOffAndCanBePromptedByAnAvailabilityChange() {
        var recovery = AudioInputRecovery()
        XCTAssertTrue(recovery.permits(0))
        recovery.failed(2)
        XCTAssertFalse(recovery.permits(2.99))
        XCTAssertTrue(recovery.permits(3))
        recovery.failed(3)
        XCTAssertEqual(recovery.retryAt, 5)
        recovery.available(3.1)
        XCTAssertTrue(recovery.permits(3.61))
        recovery.reset()
        XCTAssertFalse(recovery.waiting)
    }

    #if os(iOS)
    @MainActor func testSystemInputMuteDoesNotAlterUserLockOrRedial() {
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.link.owner = "test"
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: "test"))
        let media = MuseMedia(bus: bus)
        media.owner = "test"
        let run = LiveAudioCall(origin: .tap, video: false, now: media.now, chat: "Main",
                                previous: [], wait: .standard)
        let transport = RouteVoiceSession()
        run.ready = true
        run.session = transport
        media.call = run
        media.observeInputMute(true, at: media.now)
        XCTAssertEqual(transport.closes, 1)
        XCTAssertEqual(transport.discards, 1)
        XCTAssertFalse(media.canCall)
        XCTAssertFalse(bus.conditions.muted)
        bus.conditions.muted = true
        media.observeInputMute(false, at: media.now + 1)
        XCTAssertTrue(bus.conditions.muted)
        XCTAssertFalse(media.canCall)
        bus.conditions.muted = false
        XCTAssertTrue(media.canCall)
        XCTAssertNil(media.call)
        XCTAssertFalse(media.device.capturing)
    }
    #endif
}

extension AudioRouteTests {
    func testSystemDuckingIsLimitedToSpeechCuesAndIntentionalCapture() {
        var mix = AudioMix()
        XCTAssertFalse(mix.ducking)
        for purpose: AudioMix.Purpose in [.standby, .effect] {
            mix.activate(purpose)
            XCTAssertFalse(mix.ducking)
        }
        for purpose: AudioMix.Purpose in [.conversation, .invitation, .announcement, .recording, .reply, .cue] {
            mix.activate(purpose)
            XCTAssertTrue(mix.ducking)
            mix.gain = 0.12
            mix.release()
            XCTAssertFalse(mix.ducking)
            XCTAssertEqual(mix.gain, 0.12)
        }
    }

    func testInterruptingAReplyTwiceKeepsTheMostRecentOwnerLevelIncludingMute() {
        var mix = AudioMix()
        mix.activate(.conversation)
        mix.gain = 0.24
        mix.activate(.reply)
        mix.gain = 0
        mix.release()
        mix.release()
        XCTAssertFalse(mix.ducking)
        XCTAssertEqual(mix.gain, 0)
        mix.gain = 0.33
        mix.activate(.standby)
        XCTAssertFalse(mix.ducking)
        XCTAssertEqual(mix.gain, 0.33)
    }
}

extension AudioRouteTests {
    func testFailedSessionReleaseRetriesOnceAndRestoresWithoutChangingTheNewOwnerLevel() throws {
        enum Temporary: Error { case busy }
        var mix = AudioMix()
        mix.activate(.reply)
        mix.gain = 0.60
        let retry = try XCTUnwrap(mix.deactivate { throw Temporary.busy })
        XCTAssertTrue(mix.ducking)
        XCTAssertEqual(retry.delay, 1)
        XCTAssertNil(mix.deactivate { XCTFail("Repeated stop must share a single retry") })
        mix.gain = 0
        var releases = 0
        XCTAssertNil(mix.deactivate(retrying: retry) { releases += 1 })
        XCTAssertNil(mix.deactivate(retrying: retry) { releases += 1 })
        XCTAssertEqual(releases, 1)
        XCTAssertNil(mix.purpose)
        XCTAssertFalse(mix.ducking)
        XCTAssertEqual(mix.gain, 0)
    }

    func testRepeatedReleaseFailuresBackOffAndCannotDeactivateAnyReplacementSession() throws {
        enum Temporary: Error { case busy }
        var mix = AudioMix()
        mix.activate(.conversation)
        var ticket = try XCTUnwrap(mix.deactivate { throw Temporary.busy })
        for delay in [2.0, 4, 8, 16, 32, 60, 60] {
            let retired = ticket
            ticket = try XCTUnwrap(mix.deactivate(retrying: retired) { throw Temporary.busy })
            XCTAssertEqual(ticket.delay, delay)
            XCTAssertNil(mix.deactivate(retrying: retired) { XCTFail("Old retry still active") })
        }
        mix.activate(.conversation)
        XCTAssertNil(mix.deactivate(retrying: ticket) { XCTFail("New conversation was interrupted") })
        XCTAssertTrue(mix.ducking)
        let failed = try XCTUnwrap(mix.deactivate { throw Temporary.busy })
        XCTAssertEqual(failed.delay, 1)
        mix.activate(.standby)
        XCTAssertNil(mix.deactivate(retrying: failed) { XCTFail("New listener was interrupted") })
        XCTAssertEqual(mix.purpose, .standby)
        XCTAssertFalse(mix.ducking)
    }
}
