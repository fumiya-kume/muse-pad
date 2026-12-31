#if os(iOS)
import Foundation
import SwiftUI
import XCTest
@testable import MusePad

@MainActor private final class RegistrationSession: LinkVoiceSession {
    weak var bus: RoomBus?
    var closed = 0
    var discarded = 0
    init(_ bus: RoomBus) { self.bus = bus }
    func send(_ frame: Data) { XCTFail("Unexpected microphone packet") }
    func interrupt() { XCTFail("Unexpected interruption") }
    func discardInput() { discarded += 1 }
    func close() {
        closed += 1
        // The transport releases its chat synchronously on close.
        bus?.link.activeChat = nil
    }
}

/// Return a positive measurement even when the original caller cancelled.
@MainActor private final class DelayedAnnouncementCheck {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var count = 0
    var pending: Bool { continuation != nil }

    func measure() async -> RoomBus.AnnouncementCheck {
        count += 1
        guard !released, !pending else { return { false } }
        await withCheckedContinuation { continuation = $0 }
        return { true }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

final class MediaRegistrationTests: XCTestCase {
    /// Use real Media registrations. Keep the test free of permission
    /// prompts, live services, hardware capture, and audible output.
    @MainActor private func lifetimeRoom(_ bus: RoomBus, at path: URL) -> MuseMedia {
        let owner = UUID().uuidString
        bus.link.owner = owner
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, authorized: true, linked: true, ready: true, owner: owner))
        let media = MuseMedia(bus: bus, storage: MediaStorage(container: path))
        media.owner = owner
        media.volume = 70
        media.bind()
        media.registerCommands()
        return media
    }

    private func completedPractice() throws -> LocalPractice {
        var practice = LocalPractice(label: try XCTUnwrap(WakeLabel("星空", reading: "ほしぞら")))
        let positive = SoundShape(frames: Array(repeating: [1] + Array(repeating: 0, count: 11), count: 14))
        let negative = SoundShape(frames: Array(repeating: [-1] + Array(repeating: 0, count: 11), count: 14))
        for _ in 0..<10 { practice.submit(positive) }
        for _ in 0..<5 { practice.submit(negative) }
        for _ in 0..<3 { practice.submit(positive) }
        for _ in 0..<4 { practice.submit(negative) }
        XCTAssertNotNil(practice.usable)
        return practice
    }

    @MainActor func testSpeechRetryDeadlineStaysWithSpeechAcrossNewAndSavedPractice() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let bus = RoomBus()
        let media = lifetimeRoom(bus, at: path)
        defer { bus.update(RoomConditions()) }
        let deadline = media.now + 60
        media.speechRetryAfter = deadline
        media.choices.enabled = true
        @MainActor func eligible() -> Bool { media.eligibleForStandby(microphoneGranted: true) }
        XCTAssertFalse(eligible())
        bus.conditions.modal = true
        media.recognitionFailures = 5
        media.practice = try completedPractice()
        media.usePractice()
        XCTAssertEqual(media.choices.method, .practice)
        XCTAssertEqual(media.recognitionFailures, 0)
        bus.conditions.modal = false
        XCTAssertTrue(eligible())

        for issue in SpeechWarning.allCases {
            media.edit { $0.method = .standard }
            XCTAssertFalse(eligible(), "Switching back still respects the speech retry deadline")
            bus.conditions.modal = true
            media.recognitionFailures = 5
            media.warning = issue.message
            media.edit { $0.method = .practice }
            XCTAssertNil(media.warning)
            XCTAssertEqual(media.recognitionFailures, 0)
            XCTAssertFalse(eligible())
            bus.conditions.modal = false
            XCTAssertTrue(eligible())
            media.closingCueUntil = deadline
            XCTAssertFalse(eligible())
            media.closingCueUntil = 0
            media.interrupted = true
            XCTAssertFalse(eligible())
            media.interrupted = false
        }
        media.edit { $0.method = .text; $0.personalText = "Snowy garden" }
        XCTAssertFalse(eligible())
        media.speechRetryAfter = 0
        XCTAssertTrue(eligible())
        XCTAssertFalse(media.permissionWaiting || media.device.installed || bus.media.wakeListening)
    }

    @MainActor func testPrivateTestExplainsCurrentRestrictionWithoutOpeningTheMicrophone() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let bus = RoomBus()
        let media = lifetimeRoom(bus, at: path)
        defer { bus.update(RoomConditions()) }
        bus.conditions.modal = true
        media.choices.profile = try completedPractice().usable
        bus.link.status = .offline
        @MainActor func restriction() -> PrivateTestRestriction? {
            media.privateTestRestriction(microphoneDenied: false)
        }
        XCTAssertNil(restriction())
        XCTAssertEqual(media.privateTestRestriction(microphoneDenied: true), .permission)
        bus.conditions.muted = true
        XCTAssertEqual(restriction(), .microphoneLocked)
        media.testing = true
        XCTAssertNil(restriction(), "The owner can still stop a test")
        media.endTest(matched: true)
        XCTAssertEqual(restriction(), .microphoneLocked)
        bus.conditions.muted = false
        bus.presenceAllowed = false
        XCTAssertEqual(restriction(), .phone)
        bus.presenceAllowed = true
        bus.conditions.presenceAllowed = false
        XCTAssertEqual(restriction(), .phone)
        bus.conditions.presenceAllowed = true
        bus.conditions.phoneBusy = true
        XCTAssertEqual(restriction(), .call)
        bus.conditions.phoneBusy = false
        media.interrupted = true
        XCTAssertEqual(restriction(), .inputUnavailable)
        media.interrupted = false
        media.permissionWaiting = true
        XCTAssertEqual(restriction(), .waiting)
        media.permissionWaiting = false
        bus.conditions.pendingDecision = true
        XCTAssertEqual(restriction(), .unavailable)
        bus.conditions.pendingDecision = false
        XCTAssertNil(restriction())
        XCTAssertFalse(media.device.installed || media.testing || media.permissionWaiting)
        for issue in PrivateTestRestriction.allCases {
            let messages = CabinLanguage.allCases.map { issue.message(in: $0) }
            XCTAssertTrue(messages.allSatisfy { !$0.isEmpty })
            XCTAssertEqual(Set(messages).count, CabinLanguage.allCases.count)
        }
    }

    @MainActor func testRetainedViewsAndCommandsCannotKeepOrReopenADestroyedRoom() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        var bus: RoomBus? = RoomBus()
        let observedRoom = { [weak bus] in bus }
        var media: MuseMedia? = lifetimeRoom(try XCTUnwrap(bus), at: path)
        let observedService = { [weak media] in media }
        media = nil
        XCTAssertNotNil(observedService(), "The live room owns its media services")
        let makeSettings = try XCTUnwrap(bus?.mediaSettings)
        let makeNote = try XCTUnwrap(bus?.voiceNote)
        let command = try XCTUnwrap(bus?.commands["quick.list"])
        let prepared = try await command.prepare([:])
        defer { prepared.finish() }
        XCTAssertTrue(prepared.authorized)
        var shown: AnyView? = makeSettings()
        XCTAssertNotNil(observedRoom())
        XCTAssertTrue(observedService()?.bus === bus)
        XCTAssertEqual(observedService()?.owner, observedRoom()?.link.verifiedMediaOwner)
        bus = nil
        XCTAssertNil(observedRoom())
        XCTAssertNil(observedService()?.bus)
        XCTAssertFalse(prepared.authorized)
        XCTAssertNotNil(shown)
        for _ in 0..<100 where observedService()?.owner != nil { try await Task.sleep(for: .milliseconds(5)) }
        withExtendedLifetime(shown) {
            XCTAssertNotNil(observedService(), "The settings view retains Media without retaining its room")
            XCTAssertNil(observedService()?.owner)
            XCTAssertFalse(observedService()?.canCall == true)
            observedService()?.applyGain(99, feedback: false)
            XCTAssertEqual(observedService()?.volume, 70)
        }
        do {
            _ = try await command.run([:])
            XCTFail("A copied command must lose its authority")
        } catch is RoomFailure {}
        shown = nil
        for _ in 0..<100 where observedService() != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(observedService())
        _ = makeSettings()
        _ = makeNote()
    }

    @MainActor func testRoomDestructionClosesSessionAndRetiresPermissionAndPrecomputedAnswers() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        var bus: RoomBus? = RoomBus()
        let observedRoom = { [weak bus] in bus }
        let media = lifetimeRoom(try XCTUnwrap(bus), at: path)
        let generation = media.generation
        let session = RegistrationSession(try XCTUnwrap(bus))
        var started = 0
        media.requestAccess(microphone: false, transcription: false) { started += 1 }
        let permission = try XCTUnwrap(media.permissionTask)
        let invitation = SoundOperation("muserooms.call", started: media.now, chat: "Main", pairing: generation)
        media.stageSound(invitation, invitationTopic: "Sample")
        let answer = try XCTUnwrap(bus?.answer)
        let run = LiveAudioCall(origin: .answer, video: false, now: media.now, chat: "Main",
                                previous: [], wait: .standard)
        run.session = session
        media.call = run
        media.startClock()
        let clock = try XCTUnwrap(media.activeTask)
        XCTAssertNotNil(observedRoom())
        XCTAssertTrue(media.bus === bus)
        XCTAssertTrue(session.bus === observedRoom())
        XCTAssertTrue(media.permissionWaiting)
        XCTAssertEqual(session.closed, 0)
        bus = nil
        XCTAssertNil(observedRoom())
        XCTAssertNil(session.bus)
        XCTAssertNil(media.bus)
        answer(true)
        for _ in 0..<100 where media.owner != nil { try await Task.sleep(for: .milliseconds(5)) }
        await permission.value
        XCTAssertEqual(started, 0)
        XCTAssertFalse(media.permissionWaiting)
        XCTAssertNil(media.permissionTask)
        await clock.value
        XCTAssertNil(media.activeTask)
        XCTAssertNil(media.owner)
        XCTAssertNotEqual(media.generation, generation)
        XCTAssertNil(media.call)
        XCTAssertNil(media.sound)
        XCTAssertNil(run.session)
        XCTAssertGreaterThanOrEqual(session.discarded, 1)
        XCTAssertEqual(session.closed, 1)
        XCTAssertFalse(media.device.capturing)
        XCTAssertFalse(media.device.effectPlaying)
        answer(true)
        XCTAssertNil(media.call)
        XCTAssertEqual(session.closed, 1)
    }

    @MainActor func testRoomReleaseDuringAnnouncementDownloadAndOwnerDecisionCancelsBoth() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        for sound in [true, false] {
            var bus: RoomBus? = RoomBus()
            let observedRoom = { [weak bus] in bus }
            let media = lifetimeRoom(try XCTUnwrap(bus), at: path)
            var began = false
            var decision: Task<Void, Never>?
            var request: Task<Void, Never>?
            if sound {
                bus?.download = { _, _ in
                    began = true
                    try await Task.sleep(for: .seconds(5))
                    return Data()
                }
                request = Task { @MainActor in
                    do {
                        _ = try await media.receiveSound("sound.speak", ["path": "reply.mp3"])
                        XCTFail("The destroyed room cannot finish playback")
                    } catch {}
                }
            } else {
                bus?.conditions.modal = true
                bus?.authorizeOwner = {
                    began = true
                    try? await Task.sleep(for: .seconds(5))
                    return true // Simulate late approval even after cancellation.
                }
                media.allowGain(true)
                decision = try XCTUnwrap(media.gainRequest)
            }
            for _ in 0..<100 where !began { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(began)
            let pending = try XCTUnwrap(decision ?? media.sound?.task)
            XCTAssertNotNil(observedRoom())
            XCTAssertTrue(media.bus === bus)
            XCTAssertFalse(pending.isCancelled)
            bus = nil
            XCTAssertNil(observedRoom())
            XCTAssertNil(media.bus)
            for _ in 0..<100 where media.owner != nil { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(pending.isCancelled)
            if !pending.isCancelled { pending.cancel() }
            if media.sound != nil { request?.cancel() }
            await pending.value
            await request?.value
            XCTAssertNil(media.sound)
            XCTAssertNil(media.gainRequest)
            XCTAssertFalse(media.choices.allowVolume)
            XCTAssertFalse(media.device.effectPlaying)
        }
    }

    @MainActor func testPendingAnnouncementIsExclusiveAndLatePermissionCannotReviveIt() async throws {
        enum Stop: CaseIterable { case mute, phone, route, tap, revoked, destination, timeout, cancelled }
        let defaults = UserDefaults.standard
        let gain = defaults.object(forKey: "voice.gain")
        defer { defaults.set(gain, forKey: "voice.gain") }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        for stop in Stop.allCases {
            let bus = RoomBus()
            let media = lifetimeRoom(bus, at: path)
            let check = DelayedAnnouncementCheck()
            bus.prepareAnnouncement = { await check.measure() }
            var downloads = [String]()
            bus.download = { path, _ in
                downloads.append(path)
                throw RoomFailure("Stopped before playback.")
            }
            let request = Task { @MainActor () -> String in
                do {
                    _ = try await media.receiveSound("sound.speak", ["path": "first.mp3"])
                    return "unexpected"
                } catch let failure as RoomFailure { return failure.reason }
                catch { return "unexpected" }
            }
            defer { request.cancel(); check.release() }
            for _ in 0..<100 where !check.pending { try await Task.sleep(for: .milliseconds(5)) }
            let op = try XCTUnwrap(media.sound)
            let worker = try XCTUnwrap(op.task)
            XCTAssertTrue(check.pending)
            XCTAssertEqual(op.phase, .checking)
            XCTAssertNil(bus.media.invitation)
            XCTAssertFalse(bus.media.announcement || bus.media.capturing)
            if stop == .mute {
                for command in ["sound.play", "sound.speak", "muserooms.call"] {
                    do {
                        _ = try await media.receiveSound(command, ["path": "other.mp3", "topic": "Other"])
                        XCTFail("A second sound must not queue")
                    } catch let failure as RoomFailure { XCTAssertEqual(failure.reason, "Audio busy.") }
                }
                XCTAssertTrue(media.sound === op)
                XCTAssertEqual(check.count, 1)
            }
            switch stop {
            case .mute:
                media.applyGain(0, feedback: false)
                media.applyGain(80, feedback: false)
                XCTAssertEqual(media.volume, 80)
            case .phone:
                bus.phoneBusy = true
                bus.enforcePhonePriority()
                bus.phoneBusy = false
            case .route:
                media.audioRouteChanged()
            case .tap:
                bus.startCall?()
                // Cancel synchronously, before a system permission prompt.
                let access = try XCTUnwrap(media.permissionTask)
                media.cancelPendingAccess()
                await access.value
            case .revoked:
                bus.presenceAllowed = false
                bus.presenceAllowed = true
                media.advance(op, now: media.now)
            case .destination:
                let chat = bus.link.selection
                bus.link.selection = "Other"
                bus.link.selection = chat
                media.advance(op, now: media.now)
            case .timeout:
                media.advance(op, now: op.started + 44)
                XCTAssertTrue(media.sound === op)
                media.advance(op, now: op.started + 45)
            case .cancelled:
                request.cancel()
                for _ in 0..<100 where media.sound != nil { try await Task.sleep(for: .milliseconds(5)) }
            }
            XCTAssertNil(media.sound, "\(stop)")
            XCTAssertTrue(worker.isCancelled, "\(stop)")
            guard media.sound == nil, op.result != nil else { return XCTFail("Suspended request was not retired") }
            // Late success must not affect even a new, unrelated request.
            let next = SoundOperation("sound.play", started: media.now, chat: "Main", pairing: media.generation)
            media.sound = next
            check.release()
            await worker.value
            let outcome = await request.value
            XCTAssertNotEqual(outcome, "unexpected", "\(stop)")
            if stop == .timeout { XCTAssertTrue(outcome.contains("timed out")) }
            if stop == .mute { XCTAssertTrue(outcome.contains("muted")) }
            XCTAssertTrue(media.sound === next)
            XCTAssertNil(next.result)
            XCTAssertTrue(downloads.isEmpty, "\(stop)")
            XCTAssertNil(media.call)
            XCTAssertFalse(bus.media.announcement || bus.media.capturing || media.device.effectPlaying)
            media.cancelSound()
        }
    }

    @MainActor func testDeniedMeasurementCannotDownloadAndFreshPermissionOnlyStartsFreshRequest() async throws {
        let bus = RoomBus()
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let media = lifetimeRoom(bus, at: path)
        var downloads = [String]()
        bus.download = { path, limit in
            XCTAssertEqual(limit, 524_288)
            downloads.append(path)
            throw RoomFailure("Stopped before playback.")
        }
        for allowed in [false, true] {
            bus.prepareAnnouncement = { { allowed } }
            do {
                _ = try await media.receiveSound("sound.speak", ["path": allowed ? "fresh.mp3" : "denied.mp3"])
                XCTFail("The fixture has no audio")
            } catch let failure as RoomFailure {
                XCTAssertEqual(failure.reason, allowed ? "Stopped before playback." : "Announcement unavailable. Do not repeat.")
            }
            XCTAssertEqual(downloads, allowed ? ["fresh.mp3"] : [])
            XCTAssertNil(media.sound)
            XCTAssertFalse(bus.media.announcement || media.device.effectPlaying)
        }
    }

    @MainActor func testCanceledOwnerApprovalCannotRestoreVolumeAccessAndANewRequestWorks() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let bus = RoomBus()
        let media = lifetimeRoom(bus, at: path)
        bus.conditions.modal = true
        for leave in [false, true] {
            var requested = false
            bus.authorizeOwner = {
                requested = true
                try? await Task.sleep(for: .seconds(5))
                return true
            }
            media.allowGain(true)
            let pending = try XCTUnwrap(media.gainRequest)
            for _ in 0..<100 where !requested { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(requested)
            if leave {
                var state = bus.conditions
                state.modal = false
                bus.update(state)
                state.modal = true
                bus.update(state)
            } else {
                media.allowGain(false)
            }
            XCTAssertTrue(pending.isCancelled)
            await pending.value
            XCTAssertFalse(media.choices.allowVolume)
            XCTAssertNil(media.gainRequest)
        }
        bus.authorizeOwner = { true }
        media.allowGain(true)
        let fresh = try XCTUnwrap(media.gainRequest)
        await fresh.value
        XCTAssertTrue(media.choices.allowVolume)
        media.allowGain(false)
        XCTAssertFalse(media.choices.allowVolume)
        bus.update(RoomConditions())
    }

    @MainActor func testClosedVoiceSettingsCannotStartAnOldRequestAfterReopening() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let bus = RoomBus()
        let media = lifetimeRoom(bus, at: path)
        var settings = bus.conditions
        settings.modal = true
        bus.update(settings)
        var started = 0
        for mode in 0..<4 {
            media.requestAccess(microphone: false, transcription: false) { started += 1 }
            let old = try XCTUnwrap(media.permissionTask)
            XCTAssertTrue(media.permissionWaiting)
            var next = settings
            switch mode {
            case 0: next.modal = false
            case 1: next.authorized = false
            case 2: next.pendingDecision = true
            default: media.leaveVoiceSettings() // A different page within Settings.
            }
            bus.update(next)
            bus.update(settings)
            XCTAssertTrue(old.isCancelled)
            XCTAssertNil(media.permissionTask)
            XCTAssertFalse(media.permissionWaiting)
            await old.value
            XCTAssertEqual(started, 0)
            XCTAssertFalse(media.device.capturing)
        }
        media.requestAccess(microphone: false, transcription: false) { started += 1 }
        let fresh = try XCTUnwrap(media.permissionTask)
        var sheet = settings
        sheet.foreground = false
        sheet.authorized = false
        bus.update(sheet)
        XCTAssertTrue(media.permissionWaiting)
        bus.update(settings)
        await fresh.value
        XCTAssertEqual(started, 1)
        XCTAssertFalse(media.permissionWaiting)
        bus.update(RoomConditions())
    }

    @MainActor func testTemporaryInactivityPreservesRoomAndAllowsFreshAccess() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let bus = RoomBus()
        let media = lifetimeRoom(bus, at: path)
        let active = bus.conditions
        let generation = media.generation
        var inactive = active
        inactive.foreground = false
        var started = 0
        media.requestAccess(microphone: false, transcription: false) { started += 1 }
        let pending = try XCTUnwrap(media.permissionTask)
        bus.update(inactive)
        XCTAssertFalse(media.canCall)
        XCTAssertTrue(media.permissionWaiting)
        bus.update(active)
        await pending.value
        XCTAssertTrue(media.bus === bus)
        XCTAssertTrue(media.canCall)
        XCTAssertEqual(generation, media.generation)
        XCTAssertEqual(started, 1)
        media.requestAccess(microphone: false, transcription: false) { started += 1 }
        let next = try XCTUnwrap(media.permissionTask)
        await next.value
        XCTAssertEqual(started, 2)
        bus.update(inactive)
    }

    @MainActor private func room(_ path: URL) throws -> (RoomBus, MuseMedia, MediaChoices) {
        let bus = RoomBus()
        let owner = UUID().uuidString
        let media = MuseMedia(bus: bus, storage: MediaStorage(container: path))
        var saved = MediaChoices()
        saved.method = .text
        saved.personalText = "Sample phrase"
        saved.allowVolume = true
        try media.storage.save(saved, owner: owner)
        bus.retain(media)
        media.bind()
        media.registerCommands()
        bus.link.owner = owner
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, authorized: true, linked: true, ready: true, owner: owner))
        return (bus, media, saved)
    }

    @MainActor func testUnverifiedOwnerCannotMountOrOverwritePreferences() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, saved) = try room(path)
        defer { withExtendedLifetime(bus) {} }
        let owner = try XCTUnwrap(bus.link.owner)
        bus.conditions.modal = true
        bus.registeredTraining = ["wakeword.status"]
        for access in [LinkVaultAccess.checking, .corrupt, .locked] {
            bus.link.vaultAccess = access
            media.reconcile(bus.conditions)
            XCTAssertNil(media.owner)
            XCTAssertFalse(media.canPractice)
            XCTAssertFalse(media.canCall)
            XCTAssertFalse(media.music.hasCurrentOwner)
            XCTAssertFalse(media.save(MediaChoices(), recover: true))
            XCTAssertThrowsError(try media.authorizedCommand())
            XCTAssertTrue(bus.availableTraining().isEmpty)
            XCTAssertFalse(bus.canRefreshTraining)
            XCTAssertEqual(try media.storage.read(owner: owner), saved)
        }
        // A verified offline owner may practice. A stale ready bit in the
        // last frame cannot open a remote call before connectivity returns.
        bus.link.status = .offline
        bus.link.vaultAccess = .ready
        XCTAssertEqual(media.choices, saved)
        XCTAssertTrue(media.canPractice)
        XCTAssertFalse(media.canCall)
        XCTAssertThrowsError(try media.authorizedCommand())
        bus.conditions.modal = false
        XCTAssertFalse(media.canCall)
        bus.link.status = .ready
        XCTAssertTrue(media.canCall)
        XCTAssertNoThrow(try media.authorizedCommand())
    }

    @MainActor func testServiceOutageKeepsLocalPracticeButCannotStartAConversationOrRecord() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, saved) = try room(path)
        let owner = try XCTUnwrap(bus.link.owner)
        bus.conditions.modal = true
        bus.link.vaultAccess = .ready
        let epoch = media.generation
        var requests = 0
        bus.reconnect = { requests += 1 }
        for status in [LinkStatus.serviceUnavailable, .reconnecting, .offline, .serviceUnavailable] {
            bus.link.status = status
            var state = bus.conditions
            state.ready = false
            bus.update(state)
            XCTAssertEqual(media.owner, owner)
            XCTAssertEqual(media.generation, epoch)
            XCTAssertTrue(media.canPractice)
            XCTAssertFalse(media.canCall)
            XCTAssertFalse(media.canListen)
            XCTAssertEqual(media.choices, saved)
            XCTAssertEqual(try media.storage.read(owner: owner), saved)
            XCTAssertThrowsError(try media.authorizedCommand())
        }
        bus.conditions.modal = false
        media.tap()
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(media.permissionWaiting)
        XCTAssertNil(media.call)
        XCTAssertFalse(media.device.capturing)
        bus.link.status = .ready
        bus.conditions.ready = true
        XCTAssertTrue(media.canCall)
        XCTAssertNil(media.call)
        XCTAssertFalse(media.device.capturing)
        bus.link.status = .unavailable
        XCTAssertNil(media.owner)
        XCTAssertFalse(media.canPractice)
        XCTAssertEqual(try media.storage.read(owner: owner), saved)
        bus.update(RoomConditions())
    }

    @MainActor func testImmediateRetirementDropsPrivateResultsAndClosesOnceBeforeReconciliation() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, saved) = try room(path)
        bus.link.vaultAccess = .ready
        let status = try XCTUnwrap(bus.commands["wakeword.status"])
        for access in [LinkVaultAccess.checking, .locked, .corrupt] {
            let response = try await status.prepare([:])
            defer { response.finish() }
            XCTAssertTrue(response.authorized)
            let original = media.generation
            let call = LiveAudioCall(origin: .wake, video: false, now: media.now, chat: "Main",
                                     previous: [], wait: .standard)
            let wire = RegistrationSession(bus)
            call.session = wire
            call.ready = true
            media.call = call
            bus.link.activeChat = call.chat
            bus.media.phase = .listen
            bus.media.capturing = true
            call.pacer.add([Int16](repeating: 321, count: 480))
            media.event(.response(id: "one", text: "Sample", final: true), for: call)
            XCTAssertFalse(bus.lines.isEmpty)
            media.music.title = "Sample track"
            media.music.artist = "Sample artist"
            bus.media.playerTitle = "Sample track"
            let queue = media.music.queueRevision

            // Neither loss nor restoration needs a new SwiftUI frame.
            bus.link.vaultAccess = access
            XCTAssertNotNil(bus.link.owner)
            XCTAssertNil(media.owner)
            XCTAssertFalse(response.authorized)
            XCTAssertNotEqual(original, media.generation)
            XCTAssertNil(media.call)
            XCTAssertTrue(bus.lines.isEmpty)
            XCTAssertNil(bus.link.activeChat)
            XCTAssertFalse(bus.media.capturing)
            XCTAssertFalse(bus.media.wakeListening)
            XCTAssertEqual(call.pacer.count, 0)
            XCTAssertNil(media.music.title)
            XCTAssertNil(media.music.artist)
            XCTAssertNil(bus.media.playerTitle)
            XCTAssertNotEqual(media.music.queueRevision, queue)
            media.receive([Int16](repeating: 321, count: 480))
            bus.enforcePhonePriority()
            bus.link.vaultAccess = .ready
            media.event(.ready, for: call)
            media.event(.response(id: "two", text: "Stale", final: true), for: call)
            XCTAssertFalse(response.authorized)
            XCTAssertEqual(wire.closed, 1)
            XCTAssertEqual(wire.discarded, 1)
            XCTAssertEqual(media.choices, saved)
            XCTAssertNil(media.call)
            XCTAssertFalse(bus.media.capturing)
            XCTAssertTrue(bus.lines.isEmpty)
        }
    }

    @MainActor func testSystemLockCancelsPracticeAndPendingPermissionBeforeVaultStatusChanges() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, saved) = try room(path)
        bus.conditions.modal = true
        bus.link.vaultAccess = .ready
        XCTAssertTrue(media.canPractice)
        let phrase = try XCTUnwrap(WakeLabel("練習", reading: "れんしゅう"))
        media.practice = LocalPractice(label: phrase)
        media.practicing = true
        media.practiceDeadline = media.now + 90
        for _ in 0..<3 { _ = media.practiceSample.append([Int16](repeating: 600, count: 480)) }
        XCTAssertTrue(media.practiceSample.detecting)
        let generation = media.generation
        media.protectionChanged(locked: true)
        XCTAssertFalse(media.canPractice)
        XCTAssertNil(media.practice)
        XCTAssertFalse(media.practicing)
        XCTAssertFalse(media.practiceSample.detecting)
        XCTAssertNotEqual(media.generation, generation)
        bus.link.vaultAccess = .locked
        media.protectionChanged(locked: false)
        XCTAssertNil(media.owner)
        bus.link.vaultAccess = .ready
        XCTAssertEqual(media.choices, saved)
        XCTAssertNil(media.practice)
        XCTAssertFalse(media.device.capturing)

        var callbacks = 0
        // Exercise the deferred continuation without asking for OS access.
        media.requestAccess(microphone: false, transcription: false) { callbacks += 1 }
        let pending = media.permissionID
        XCTAssertTrue(media.permissionWaiting)
        bus.link.vaultAccess = .checking
        bus.link.vaultAccess = .ready
        await Task.yield()
        XCTAssertNotEqual(media.permissionID, pending)
        XCTAssertFalse(media.permissionWaiting)
        XCTAssertEqual(callbacks, 0)
        XCTAssertFalse(bus.media.capturing)
    }

    @MainActor func testNeitherActiveNorQueuedVoiceNoteSurvivesLossOfRegistration() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, _) = try room(path)
        bus.link.vaultAccess = .ready
        bus.panel = .chat
        let owner = try XCTUnwrap(bus.link.owner)
        var sent = 0
        bus.linkAudio.sendNote = { _, _, _ in sent += 1 }
        for queued in [false, true] {
            let target = VoiceNoteDestination(owner: owner, bus: bus, generation: media.generation)
            XCTAssertTrue(target.matches(bus, generation: media.generation))
            media.noteTarget = target
            media.recordingNote = true
            bus.media.noteRecording = true
            for _ in 0..<5 { _ = media.note.append([Int16](repeating: 600, count: 480)) }
            XCTAssertTrue(media.note.spoke)
            if queued { media.stopNote(send: true) }
            let preparation = media.noteTask
            XCTAssertEqual(preparation != nil, queued)
            bus.link.vaultAccess = .corrupt
            XCTAssertNil(media.noteTask)
            XCTAssertFalse(media.recordingNote)
            XCTAssertFalse(bus.media.noteRecording)
            XCTAssertTrue(media.note.samples.isEmpty)
            XCTAssertNil(media.noteTarget)
            XCTAssertFalse(target.matches(bus, generation: target.generation))
            bus.link.vaultAccess = .ready
            await preparation?.value
            XCTAssertFalse(target.matches(bus, generation: media.generation))
            XCTAssertEqual(sent, 0)
        }
    }
}
#endif

#if os(iOS)
extension MediaRegistrationTests {
    @MainActor func testEndingPendingAccessRetiresBothTheRequestAndConcurrentStart() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, _) = try room(path)
        defer { bus.update(RoomConditions()) }
        bus.link.vaultAccess = .ready
        var started = [String]()
        media.requestAccess(microphone: false, transcription: false) { started.append("first") }
        let ticket = media.permissionID
        media.requestAccess(microphone: false, transcription: false) { started.append("second") }
        XCTAssertEqual(media.permissionID, ticket)
        XCTAssertTrue(media.permissionWaiting)
        media.endTapped()
        XCTAssertFalse(media.permissionWaiting)
        XCTAssertNotEqual(media.permissionID, ticket)
        await Task.yield()
        XCTAssertTrue(started.isEmpty)
        XCTAssertFalse(media.device.capturing)
        XCTAssertNil(media.call)
    }

    @MainActor func testPrivatePracticeRejectsExternalSoundsAsBusyBeforeDownloading() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, _) = try room(path)
        defer { bus.update(RoomConditions()) }
        bus.conditions.modal = true
        bus.link.vaultAccess = .ready
        media.practice = LocalPractice(label: try XCTUnwrap(WakeLabel("練習", reading: "れんしゅう")))
        media.practiceDeadline = media.now + 90
        var downloads = 0
        bus.download = { _, _ in downloads += 1; return Data() }
        for key in ["sound.play", "sound.speak", "muserooms.call"] {
            let command = try XCTUnwrap(bus.commands[key])
            do {
                let response = try await command.prepare(["path": "test.mp3", "topic": "Practice"])
                response.finish()
                XCTFail("An external sound was accepted during private practice.")
            } catch let failure as RoomFailure {
                XCTAssertTrue(failure.reason.lowercased().contains("busy"), failure.reason)
            }
        }
        XCTAssertEqual(downloads, 0)
        XCTAssertNotNil(media.practice)
        XCTAssertNil(media.sound)
    }
}
#endif

#if os(iOS)
extension MediaRegistrationTests {
    @MainActor func testWakeDataRetriesWithoutChangingMethodOrBlockingManualCalls() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media, saved) = try room(path)
        defer { bus.update(RoomConditions()) }
        let owner = try XCTUnwrap(bus.link.owner)
        bus.link.vaultAccess = .ready
        let failed = media.now
        media.damaged = true
        let first = try XCTUnwrap(media.wakeReload.next)
        XCTAssertEqual(first, failed + 5, accuracy: 0.1)
        XCTAssertTrue(bus.media.wakeUnavailable)
        XCTAssertTrue(media.canCall)
        XCTAssertFalse(media.canListen)
        try media.storage.erase()
        media.retryWakeData(at: first)
        XCTAssertEqual(media.wakeReload.next, first + 60)
        XCTAssertTrue(media.damaged)
        XCTAssertEqual(media.choices.method, .text)
        try media.storage.save(saved, owner: owner)
        media.retryWakeData(at: first + 59.9)
        XCTAssertTrue(media.damaged)
        media.retryWakeData(at: first + 60)
        XCTAssertFalse(media.damaged)
        XCTAssertNil(media.wakeReload.next)
        XCTAssertFalse(bus.media.wakeUnavailable)
        XCTAssertEqual(media.choices, saved)
        XCTAssertFalse(media.device.capturing)
        XCTAssertNil(media.call)
    }
}
#endif

#if os(iOS)
extension MediaRegistrationTests {
    @MainActor func testQuickAddCannotPublishAnUnverifiedReplacementEvenAcrossRelaunch() async throws {
        enum Failure: CaseIterable { case afterWrite, truncated, mismatched, missing }
        let phrase = "Spring garden"
        let ordered: [RoomCommand.Object] = [
            ["command": "media.pause"],
            ["command": "audio.set_volume", "params": ["percent": 32]],
            ["command": "display.brightness_up", "params": ["small": true]],
            ["command": "media.next"],
            ["command": "media.play"]
        ]
        let replacement: [RoomCommand.Object] = [["command": "media.previous"], ["command": "media.restart"]]
        for failure in Failure.allCases {
            let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: path) }
            let owner = UUID().uuidString
            var before = MediaChoices()
            for name in ["Morning", phrase, "Evening"] {
                _ = try before.shortcuts.register(name, rules: ordered, widgets: [])
            }
            before.shortcuts.enabled = false
            try MediaStorage(container: path).save(before, owner: owner)
            var fail = true
            var writes = 0
            let store = MediaStorage(container: path, commit: { bytes, url in
                writes += 1
                if fail && failure == .missing { return }
                var data = fail && failure == .truncated ? Data(bytes.prefix(20)) : bytes
                if fail && failure == .mismatched { data[data.count / 2] ^= 1 }
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                // Even another reader opened before the writer returns only
                // sees the previous, complete book.
                XCTAssertEqual(try MediaStorage(container: path).read(owner: owner), before)
                if fail && failure == .afterWrite { throw LinkFailure.storage }
            })
            let bus = RoomBus()
            let media = MuseMedia(bus: bus, storage: store)
            media.bind()
            media.registerCommands()
            bus.link.vaultAccess = .ready
            bus.link.owner = owner
            bus.link.status = .ready
            bus.update(RoomConditions(foreground: true, muted: true, linked: true, ready: true, owner: owner))
            defer { bus.update(RoomConditions()) }
            XCTAssertEqual(media.choices, before)
            let revision = media.revisions.shortcuts
            let add = try XCTUnwrap(bus.commands["quick.add"])
            let list = try XCTUnwrap(bus.commands["quick.list"])
            let request: RoomCommand.Object = ["phrase": phrase, "steps": replacement]
            do {
                _ = try await add.run(request)
                XCTFail("An unverified replacement must fail.")
            } catch let failure as RoomFailure {
                XCTAssertEqual(failure.reason, "Cannot save the shortcut.")
            }
            XCTAssertEqual(writes, 1)
            XCTAssertEqual(media.revisions.shortcuts, revision)
            XCTAssertEqual(media.choices, before)
            let listed = try await list.run([:])
            XCTAssertEqual(listed["enabled"] as? Bool, false)
            let actions = try XCTUnwrap(listed["actions"] as? [RoomCommand.Object])
            XCTAssertEqual(actions.compactMap { $0["phrase"] as? String }, ["Morning", phrase, "Evening"])
            let middle = try XCTUnwrap(actions.first { $0["phrase"] as? String == phrase })
            let steps = try XCTUnwrap(middle["steps"] as? [RoomCommand.Object])
            XCTAssertEqual(try steps.map { try QuickStep.parse($0, widgets: []) }, before.shortcuts.saved[1].steps)
            XCTAssertEqual(try MediaStorage(container: path).read(owner: owner), before)

            fail = false
            let saved = try await add.run(request)
            XCTAssertEqual(saved["steps"] as? Int, 2)
            var after = before
            _ = try after.shortcuts.register(phrase, rules: replacement, widgets: [])
            XCTAssertEqual(media.choices, after)
            XCTAssertEqual(try MediaStorage(container: path).read(owner: owner), after)
            XCTAssertEqual(writes, 2)
        }
    }

    @MainActor func testInterruptedShortcutReplacementRetainsTheLastCommittedBookOnRelaunch() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let original = MediaStorage(container: path)
        var before = MediaChoices()
        for name in ["one", "two", "three"] {
            _ = try before.shortcuts.register(name, rules: [["command": "media.next"]], widgets: [])
        }
        try original.save(before, owner: "sample")
        var updated = before
        _ = try updated.shortcuts.register("two", rules: [["command": "media.pause"]], widgets: [])
        let interrupted = MediaStorage(container: path, commit: { bytes, url in
            // Simulate an interrupted staging write, before atomic replacement.
            try bytes.prefix(20).write(to: url.appendingPathExtension("partial"))
            throw LinkFailure.storage
        })
        XCTAssertThrowsError(try interrupted.save(updated, owner: "sample"))
        let reopened = MediaStorage(container: path)
        XCTAssertEqual(try reopened.read(owner: "sample"), before)
        try reopened.save(updated, owner: "sample")
        XCTAssertEqual(try reopened.read(owner: "sample"), updated)
        XCTAssertEqual(updated.shortcuts.saved.map(\.phrase), ["one", "two", "three"])
    }
}
#endif
