import Foundation
import XCTest
@testable import MusePad

final class LocalMusicTests: XCTestCase {
    func testOnlyLocalUnprotectedMusicWithARealSelectionIsEligible() throws {
        let item = try XCTUnwrap(URL(string: "ipod-library://item/item.m4a?id=7"))
        for id: UInt64 in [0, 7] {
            for music in [false, true] {
                for cloud in [false, true] {
                    for protected in [false, true] {
                        XCTAssertEqual(LocalMusicSelection.permits(id: id, music: music, cloud: cloud,
                            protected: protected, url: item), id == 7 && music && !cloud && !protected)
                    }
                }
            }
        }
        XCTAssertFalse(LocalMusicSelection.permits(id: 7, music: true, cloud: false, protected: false, url: nil))
        XCTAssertTrue(LocalMusicSelection.localURL(URL(fileURLWithPath: "/test.wav")))
        for value in ["catalog:7", "https:stream", "data:audio", "relative.m4a", "file://server/audio"] {
            XCTAssertFalse(LocalMusicSelection.localURL(try XCTUnwrap(URL(string: value))), value)
        }
    }

    func testAllAudibleLevelsAreTwentyDecibelsDownWithoutAccumulation() {
        var mix = AudioMix()
        for percent in 1...100 {
            mix.gain = Float(percent) / 100
            let voice = mix.gain
            for purpose: AudioMix.Purpose in [.conversation, .announcement, .invitation, .reply, .cue] {
                mix.activate(purpose)
                let decibels = 20 * log10(Double(mix.musicGain / voice))
                XCTAssertEqual(decibels, -20, accuracy: 0.001)
                XCTAssertEqual(mix.gain, voice)
            }
            for purpose: AudioMix.Purpose in [.music, .standby, .effect] {
                mix.activate(purpose)
                XCTAssertEqual(mix.musicGain, voice)
                XCTAssertFalse(mix.ducking)
            }
        }
    }

    func testLatestOwnerGainSurvivesRecordingPhoneAndFailedSessionRelease() throws {
        enum Hold: Error { case busy }
        var mix = AudioMix()
        mix.gain = 0.85
        mix.activate(.announcement)
        XCTAssertEqual(mix.musicGain, 0.085, accuracy: 0.0001)
        mix.gain = 0.01
        mix.activate(.conversation)
        XCTAssertEqual(mix.musicGain, 0.001, accuracy: 0.0001)
        let previous = try XCTUnwrap(mix.deactivate { throw Hold.busy })
        mix.gain = 0.58
        mix.activate(.music)
        XCTAssertNil(mix.deactivate(retrying: previous) { XCTFail("Cannot release a replacement session") })
        XCTAssertEqual(mix.musicGain, 0.58)
        mix.activate(.recording)
        XCTAssertEqual(mix.musicGain, 0)
        mix.gain = 0
        mix.release()
        mix.activate(.music)
        XCTAssertEqual(mix.musicGain, 0)
        mix.activate(.conversation)
        XCTAssertEqual(mix.musicGain, 0)
        mix.release()
        XCTAssertEqual(mix.gain, 0)
    }

    func testPrivateWakeSamplesAndTestsSilenceTheSongButOrdinaryStandbyDoesNot() {
        var mix = AudioMix()
        for capture in [WakeCapture.example, .privateTest] {
            for updated: Float in [0, 0.01, 0.7, 1] {
                mix.gain = 0.5
                mix.activate(WakeCapture.standby.purpose)
                XCTAssertFalse(mix.ducking)
                XCTAssertEqual(mix.musicGain, 0.5)
                mix.activate(capture.purpose)
                XCTAssertTrue(mix.ducking)
                XCTAssertEqual(mix.musicGain, 0)
                mix.gain = updated
                XCTAssertEqual(mix.musicGain, 0)
                mix.activate(.music)
                XCTAssertEqual(mix.musicGain, updated)
                XCTAssertFalse(mix.ducking)
                mix.activate(WakeCapture.standby.purpose)
                XCTAssertEqual(mix.musicGain, updated)
            }
        }
    }

    func testCancellingAPrivateWakeCaptureCannotReleaseANewerSession() throws {
        enum Interruption: Error { case busy }
        var mix = AudioMix()
        for capture in [WakeCapture.example, .privateTest] {
            mix.gain = 1
            mix.activate(capture.purpose)
            let retry = try XCTUnwrap(mix.deactivate { throw Interruption.busy })
            XCTAssertEqual(mix.musicGain, 0)
            mix.gain = 0
            mix.activate(WakeCapture.standby.purpose)
            XCTAssertNil(mix.deactivate(retrying: retry) { XCTFail("Stale capture teardown") })
            XCTAssertFalse(mix.ducking)
            XCTAssertEqual(mix.musicGain, 0)
            mix.gain = 0.4
            XCTAssertEqual(mix.musicGain, 0.4)
        }
    }

    func testQueueHonorsFirstAndLastItemsAndOneBasedSelection() {
        func destination(_ action: MusicRequest, from current: Int) -> Int? {
            LocalMusicSelection.destination(action, current: current, count: 75)
        }
        XCTAssertNil(destination(.previous, from: 0))
        XCTAssertNil(destination(.next, from: 74))
        XCTAssertNil(destination(.play, from: 75))
        XCTAssertNil(destination(.restart, from: -1))
        XCTAssertEqual(destination(.next, from: 39), 40)
        XCTAssertEqual(destination(.previous, from: 39), 38)
        XCTAssertEqual(destination(.restart, from: 39), 39)
        XCTAssertEqual(destination(.item(40), from: 0), 39)
        XCTAssertEqual(destination(.item(75), from: 0), 74)
        for invalid in [Int.min, 0, 76, Int.max] {
            XCTAssertNil(destination(.item(invalid), from: 0))
        }
    }

    func testRouteChangeOrBackgroundRequiresFreshTouchEvenAfterSecondPause() {
        let original = [AudioRoute.Port(kind: "headphones", id: "one", source: nil)]
        let speaker = [AudioRoute.Port(kind: "speaker", id: "two", source: nil)]
        var intent = LocalMusicIntent()
        intent.start(on: original)
        XCTAssertTrue(intent.requested)
        XCTAssertTrue(intent.outputMatches(original))
        XCTAssertFalse(intent.outputMatches([]))
        XCTAssertFalse(intent.outputMatches(speaker))
        let originalTap = intent.actionSession
        intent.pause(requireTouch: true)
        XCTAssertNotEqual(intent.actionSession, originalTap)
        let afterRemoval = intent.actionSession
        intent.pause(requireTouch: false)
        XCTAssertEqual(intent.actionSession, afterRemoval)
        XCTAssertFalse(intent.requested)
        XCTAssertFalse(intent.permitsStart(touch: false))
        XCTAssertTrue(intent.permitsStart(touch: true))
        intent.start(on: speaker)
        XCTAssertTrue(intent.outputMatches(speaker))
        XCTAssertTrue(intent.permitsStart(touch: false))
        intent.pause(requireTouch: false)
        XCTAssertFalse(intent.requested)
        XCTAssertTrue(intent.permitsStart(touch: false))
    }

    func testARejectedLocalStartDoesNotReportASentActionOrTryASystemFallback() {
        let track = MusicTrack(id: 7, title: nil, artist: nil)
        var submissions = 0
        XCTAssertThrowsError(try MusicDispatch(request: .play, state: "paused", position: 1, before: track) { _ in
            submissions += 1
            throw RoomFailure("Unavailable")
        })
        let paused = MusicDispatch(request: .pause, state: "paused", position: 1, before: track) { _ in
            submissions += 1
        }
        XCTAssertEqual(paused.outcome, .unchanged)
        XCTAssertEqual(submissions, 1)
    }
}

#if os(iOS)
import AVFoundation

extension LocalMusicTests {
    /// The only fixture is newly generated PCM silence. No library access,
    /// playback, microphone, system gain change or external media is needed.
    @MainActor func testAssetPreflightAcceptsSilenceAndRejectsInvalidAudio() async throws {
        let folder = FileManager.default.temporaryDirectory
        let valid = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        let invalid = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        defer {
            try? FileManager.default.removeItem(at: valid)
            try? FileManager.default.removeItem(at: invalid)
        }
        let silence = try XCTUnwrap(VoicePCM.note([Int16](repeating: 0, count: 24_000)))
        try silence.write(to: valid)
        let asset = try await LocalMusicAsset.checkedAudio(at: valid)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 1, accuracy: 0.01)
        try Data([1, 0, 1, 0]).write(to: invalid)
        do {
            _ = try await LocalMusicAsset.checkedAudio(at: invalid)
            XCTFail("Invalid data must not replace an existing selection")
        } catch {}
    }
}
#endif

extension LocalMusicTests {
    func testAnUnchangedSongPositionAndOutputCannotReviveALostPhonePermission() throws {
        let owner = UUID(), queue = UUID()
        let output = [AudioRoute.Port(kind: "headphones", id: "unit", source: nil)]
        var route = MusicResumeSafety()
        route.observePlayback(through: output)
        let card = MusicPresentation()
        func receipt(allowed: Bool) throws -> MusicPauseReceipt {
            try XCTUnwrap(MusicPauseReceipt(owner: owner, queue: queue, song: 12, index: 1, position: 20,
                owned: true, permitted: true, playing: true, now: 1,
                permission: card.resumePermission(allowed: allowed, revision: 3)))
        }
        let paused = try receipt(allowed: true)
        XCTAssertTrue(paused.matches(owner: owner, queue: queue, song: 12, index: 1, position: 20))
        XCTAssertTrue(route.permits(.automatic(output), phoneBusy: false, interrupted: false))
        XCTAssertTrue(paused.permitsResume(with: card.resumePermission(allowed: true, revision: 3)))
        XCTAssertFalse(paused.permitsResume(with: card.resumePermission(allowed: false, revision: 3)))
        XCTAssertFalse(paused.permitsResume(with: card.resumePermission(allowed: true, revision: 5)))
        let unknown = try receipt(allowed: false)
        XCTAssertFalse(unknown.permitsResume(with: nil))
        XCTAssertFalse(unknown.permitsResume(with: card.resumePermission(allowed: true, revision: 3)))
        XCTAssertTrue(route.permits(.explicit, phoneBusy: false, interrupted: false))
    }

    func testOwnerPauseRemainsAuthoritativeWhileMusicStillReportsPlayingAcrossAPhoneCall() throws {
        for delay in [0.0, 0.4, 2.1, 10] {
            var card = MusicPresentation()
            _ = card.update(song: 12, playing: true, at: 0)
            XCTAssertNotNil(card.resumePermission(allowed: true, revision: 1))
            card.pause(at: 1)
            _ = card.update(song: 12, playing: true, at: 1 + delay)
            // Buffering and unknown states are not a pause acknowledgement.
            _ = card.update(song: 12, playing: false, at: 1.1 + delay)
            _ = card.update(song: 12, playing: true, at: 1.2 + delay)
            card.phone(active: true, at: 1.3 + delay)
            let receipt = try XCTUnwrap(MusicPauseReceipt(owner: UUID(), queue: UUID(), song: 12,
                index: 0, position: 20, owned: true, permitted: true, playing: true, now: 1.3 + delay,
                permission: card.resumePermission(allowed: true, revision: 1)))
            _ = card.update(song: 12, playing: false, at: 2 + delay, paused: true)
            card.phone(active: false, at: 3 + delay)
            _ = card.update(song: 12, playing: true, at: 3.2 + delay)
            let afterGap = card.resumePermission(allowed: true, revision: 1)
            XCTAssertNil(afterGap)
            XCTAssertFalse(receipt.permitsResume(with: afterGap))
            card.phone(active: true, at: 3.5 + delay)
            card.phone(active: false, at: 4 + delay)
            _ = card.update(song: 12, playing: false, at: 6 + delay, paused: true)
            XCTAssertNil(card.resumePermission(allowed: true, revision: 1))
            card.play()
            XCTAssertNotNil(card.resumePermission(allowed: true, revision: 1))
            XCTAssertFalse(receipt.permitsResume(with: card.resumePermission(allowed: true, revision: 1)))
        }
    }

    func testObservedPauseThenNewExternalPlaybackCanQualifyForAFutureCall() {
        var card = MusicPresentation()
        card.pause(at: 1)
        _ = card.update(song: 9, playing: false, at: 2, paused: true)
        XCTAssertNil(card.resumePermission(allowed: true, revision: 1))
        _ = card.update(song: 9, playing: true, at: 10)
        XCTAssertEqual(card.resumePermission(allowed: true, revision: 1), 1)
    }

    func testReturningToTheSameSystemSongCannotRestoreOtherItemsOrTheirDisclosure() throws {
        var queue = MusicOwnerQueue<UInt64>()
        let permission = MusicPermissions()
        queue.replace(with: [41, 42])
        queue.listed = true
        let old = queue.revision
        let reply = MusicDisclosure(command: "media.queue", result: ["available": true],
                                    permissions: permission, queue: old)
        XCTAssertTrue(queue.matches(41, index: 0, id: { $0 }))
        XCTAssertTrue(reply.permits(permission, queue: old, connected: true, library: true,
                                    sharing: true, playback: true))
        queue.replace(with: [71, 72])
        XCTAssertNotEqual(old, queue.revision)
        XCTAssertFalse(queue.listed)
        XCTAssertFalse(queue.items.contains(42))
        let local = queue.revision
        queue.listed = true
        // Only Music knows that the second item changed. On return it still
        // reports the same paused first item at the same index.
        queue.replace()
        XCTAssertNotEqual(local, queue.revision)
        XCTAssertNotEqual(old, queue.revision)
        XCTAssertFalse(queue.listed)
        XCTAssertTrue(queue.items.isEmpty)
        let known = queue.matches(41, index: 0, id: { $0 })
        XCTAssertFalse(known)
        XCTAssertFalse(reply.permits(permission, queue: queue.revision, connected: true, library: true,
                                     sharing: true, playback: true))
        XCTAssertThrowsError(try MusicRequest.checked("media.play_item", input: ["index": 2], permitted: true,
                                                     count: queue.items.count, currentList: known) { _ in
            XCTFail("A stale item must never be resolved")
            return true
        })
        for request in ["media.next", "media.previous", "media.play", "media.pause", "media.restart"] {
            XCTAssertNoThrow(try MusicRequest.checked(request, input: [:], permitted: true,
                                                     count: queue.items.count, currentList: known) { _ in false })
        }
        queue.replace(with: [41, 43])
        XCTAssertTrue(queue.matches(41, index: 0, id: { $0 }))
        XCTAssertFalse(queue.listed)
        XCTAssertFalse(reply.permits(permission, queue: queue.revision, connected: true, library: true,
                                     sharing: true, playback: true))
        XCTAssertEqual(try MusicRequest.checked("media.play_item", input: ["index": 2], permitted: true,
                                              count: queue.items.count, currentList: true) { queue.items[$0] == 43 },
                       .item(2))
    }
}

#if os(iOS)
extension LocalMusicTests {
    @MainActor func testLocalPlaybackAndSettingsCheckBothPhoneGatesWithoutRequiringAnOptionalPhone() {
        let bus = RoomBus()
        bus.conditions = RoomConditions(foreground: true, modal: true, authorized: true)
        @MainActor func block(settings: Bool = true) -> LocalMusicRestriction? {
            LocalMusicRestriction.current(on: bus, phoneActive: false, interrupted: false, settings: settings)
        }
        XCTAssertFalse(bus.trustedDevicePresent)
        XCTAssertNil(block())
        XCTAssertNil(block(settings: false))
        bus.presenceAllowed = false
        XCTAssertEqual(block(), .phone)
        XCTAssertEqual(block(settings: false), .phone)
        bus.conditions.presenceAllowed = false
        bus.presenceAllowed = true
        XCTAssertEqual(block(), .phone)
        bus.conditions.presenceAllowed = true
        XCTAssertNil(block())
        bus.conditions.phoneBusy = true
        XCTAssertEqual(block(), .call)
        bus.conditions.phoneBusy = false
        XCTAssertEqual(LocalMusicRestriction.current(on: bus, phoneActive: true, interrupted: false, settings: true), .call)
        XCTAssertEqual(LocalMusicRestriction.current(on: bus, phoneActive: false, interrupted: true, settings: true), .audio)
        bus.conditions.manualRest = true
        XCTAssertEqual(block(), .rest)
        bus.conditions.manualRest = false
        bus.conditions.autoRest = true
        XCTAssertEqual(block(), .rest)
        XCTAssertNil(block(settings: false))
        bus.conditions.autoRest = false
        bus.conditions.pendingDecision = true
        XCTAssertEqual(block(), .settings)
        bus.conditions.pendingDecision = false
        bus.conditions.authorized = false
        XCTAssertEqual(block(), .settings)
        XCTAssertNil(block(settings: false))
    }

    @MainActor func testInterruptedLocalReviewNeedsANewChoiceEvenAfterPhoneAndOwnerReturn() throws {
        let bus = RoomBus()
        bus.link.owner = "sample"
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.conditions = RoomConditions(foreground: true, modal: true, authorized: true, owner: "sample")
        let media = MuseMedia(bus: bus)
        media.owner = "sample"
        var review = LocalMusicReviewState()
        for publishedFirst in [true, false] {
            let first = try XCTUnwrap(review.begin(generation: media.generation, presence: bus.chatPermissionRevision))
            XCTAssertTrue(first.matches(media))
            XCTAssertNil(review.begin(generation: media.generation, presence: bus.chatPermissionRevision))
            if publishedFirst { bus.presenceAllowed = false } else { bus.conditions.presenceAllowed = false }
            XCTAssertFalse(first.matches(media))
            bus.presenceAllowed = true
            bus.conditions.presenceAllowed = true
            XCTAssertFalse(first.matches(media))
            review.finish(first, interrupted: true)
            XCTAssertTrue(review.interrupted)
            XCTAssertNil(review.current)
            let fresh = try XCTUnwrap(review.begin(generation: media.generation, presence: bus.chatPermissionRevision))
            XCTAssertTrue(fresh.matches(media))
            XCTAssertFalse(review.interrupted)
            review.finish(first, interrupted: true)
            XCTAssertEqual(review.current, fresh)
            XCTAssertFalse(review.interrupted)
            review.finish(fresh, interrupted: false)
            XCTAssertFalse(review.interrupted, "Explicit cancellation does not report an interruption")
            XCTAssertNil(review.current)
        }
        let last = try XCTUnwrap(review.begin(generation: media.generation, presence: bus.chatPermissionRevision))
        media.owner = nil
        XCTAssertFalse(last.matches(media))
        media.owner = "sample"
        media.generation = UUID()
        XCTAssertFalse(last.matches(media))
        XCTAssertFalse(media.device.installed || media.music.usesLocal || media.music.preparingLocal)
    }

    func testLocalMusicRecoveryGuidanceCoversEveryRoomLanguage() {
        for language in CabinLanguage.allCases {
            let route = language.select("Phone", "スマートフォン", "手机", "手機")
            XCTAssertTrue(LocalMusicRestriction.phone.message(in: language).contains(route))
            let messages = LocalMusicRestriction.allCases.map { $0.message(in: language) } +
                [LocalMusicRestriction.interruptedSelection(in: language), LocalMusicRestriction.manualResume(in: language)]
            XCTAssertTrue(messages.allSatisfy { !$0.isEmpty })
            XCTAssertEqual(Set(messages).count, messages.count)
        }
    }

    @MainActor func testFailedPhoneNoteSaveCannotLookLikeAnOrdinaryHangup() throws {
        let fixture = RegistrationFixture()
        let (bus, phone) = fixture.make()
        let call = PhoneObservation(id: UUID(), outgoing: false, connected: true, held: false, ended: false)
        fixture.current = [call]
        fixture.changed?(call)
        XCTAssertTrue(bus.phoneBusy && bus.chatAllowed)
        let card = MusicPresentation()
        let original = try XCTUnwrap(card.resumePermission(on: bus))
        let receipt = try XCTUnwrap(MusicPauseReceipt(owner: UUID(), queue: UUID(), song: 14,
            index: 0, position: 12, owned: true, permitted: true, playing: true, now: 0, permission: original))
        fixture.failSave = true
        let now = Date()
        let note = PhoneNotice(id: UUID(), time: now, title: "Sample", message: "Draft", bundleID: "unit")
        XCTAssertFalse(phone.commit { $0.history.record(note, now: now) })
        XCTAssertTrue(phone.damaged)
        XCTAssertFalse(bus.phoneBusy)
        XCTAssertFalse(bus.chatAllowed)
        XCTAssertFalse(receipt.permitsResume(with: card.resumePermission(on: bus)))
        fixture.current = []
        fixture.failSave = false
        phone.enterSettings()
        defer { phone.leaveSettings() }
        phone.recover(erase: false)
        XCTAssertTrue(phone.usable && bus.chatAllowed)
        XCTAssertNotEqual(bus.chatPermissionRevision, original)
        XCTAssertFalse(receipt.permitsResume(with: card.resumePermission(on: bus)))
    }

    @MainActor func testPresenceLossEvenBetweenSnapshotsRetiresOnlyTheOldPhonePause() throws {
        let bus = RoomBus()
        bus.link.owner = "fixture"
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: "fixture"))
        var phone = PhoneArchive(owner: "fixture")
        phone.preferences.requiresPhone = true
        phone.trust = PhoneTrust(identity: .init(key: Data(count: 32)), routingHint: UUID(), lastProof: .now)
        let card = MusicPresentation()
        @MainActor func pause() throws -> MusicPauseReceipt {
            try XCTUnwrap(MusicPauseReceipt(owner: UUID(), queue: UUID(), song: 14, index: 0, position: 12,
                owned: true, permitted: true, playing: true, now: 0, permission: card.resumePermission(on: bus)))
        }
        PhonePriority.apply(phone, liveProof: true, busy: true, to: bus)
        let old = try pause()
        PhonePriority.apply(phone, liveProof: false, busy: true, to: bus)
        XCTAssertNil(card.resumePermission(on: bus))
        PhonePriority.apply(phone, liveProof: true, busy: false, to: bus)
        XCTAssertTrue(bus.chatAllowed && !bus.phoneBusy)
        XCTAssertFalse(old.permitsResume(with: card.resumePermission(on: bus)))
        PhonePriority.apply(phone, liveProof: true, busy: true, to: bus)
        let fresh = try pause()
        PhonePriority.apply(phone, liveProof: true, busy: false, to: bus)
        XCTAssertTrue(fresh.permitsResume(with: card.resumePermission(on: bus)))
        bus.conditions.presenceAllowed = false
        bus.conditions.presenceAllowed = true
        XCTAssertFalse(fresh.permitsResume(with: card.resumePermission(on: bus)))
        bus.conditions.manualRest = true
        XCTAssertNil(card.resumePermission(on: bus))
        bus.conditions.manualRest = false
        bus.conditions.foreground = false
        XCTAssertNil(card.resumePermission(on: bus))
    }

    func testQueueRowFromBeforeSwitchIsNotReusableAfterReselectingASystemList() {
        var queue = MusicOwnerQueue<UInt64>()
        queue.replace(with: [41, 42])
        let old = MusicQueueChoice(number: 2, revision: queue.revision)
        queue.replace(with: [71, 72])
        XCTAssertFalse(old.available(in: queue.revision, count: queue.items.count, showing: true))
        queue.replace()
        queue.replace(with: [41, 43])
        XCTAssertFalse(old.available(in: queue.revision, count: queue.items.count, showing: true))
        let fresh = MusicQueueChoice(number: 2, revision: queue.revision)
        XCTAssertTrue(fresh.available(in: queue.revision, count: queue.items.count, showing: true))
        XCTAssertEqual(queue.items[fresh.number - 1], 43)
    }
}
#endif
