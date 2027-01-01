#if os(iOS)
import CryptoKit
import Foundation
import SwiftUI
import XCTest
@testable import MusePad

final class MediaRevocationTests: XCTestCase {
    private let owner = "sample"

    private func sample() throws -> MediaChoices {
        var value = MediaChoices()
        value.enabled = true
        value.handsFree = true
        value.allowVolume = true
        value.method = .text
        value.personalText = "Sample phrase"
        for phrase in ["Snowy garden", "Green forest", "Autumn hill"] {
            _ = try value.shortcuts.register(phrase, rules: [["command": "media.pause"]], widgets: [])
        }
        return value
    }

    /// No permission prompt, microphone, Music player or service connection.
    @MainActor private func mount(_ storage: MediaStorage) -> (RoomBus, MuseMedia) {
        let bus = RoomBus()
        let media = MuseMedia(bus: bus, storage: storage)
        bus.retain(media)
        media.bind()
        bus.link.owner = owner
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, muted: true, modal: true, authorized: true,
                                  linked: true, ready: true, owner: owner))
        return (bus, media)
    }

    private func savedPractice() throws -> MediaChoices {
        var saved = try sample()
        let positive = SoundShape(frames: Array(repeating: [1] + Array(repeating: 0, count: 11), count: 14))
        let negative = SoundShape(frames: Array(repeating: [-1] + Array(repeating: 0, count: 11), count: 14))
        saved.profile = LocalWakeProfile(label: try XCTUnwrap(WakeLabel("星空", reading: "ほしぞら")),
                                         examples: Array(repeating: positive, count: 10),
                                         contrasts: Array(repeating: negative, count: 5))
        return saved
    }

    @MainActor func testReselectingSavedPracticeRetiresOnlySpeechFailuresAfterSaving() throws {
        for method in [WakeMethod.standard, .text] {
            let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: path) }
            let store = MediaStorage(container: path)
            var saved = try savedPractice()
            saved.method = method
            try store.save(saved, owner: owner)
            let (bus, media) = mount(store)
            defer { bus.update(RoomConditions()) }
            media.recognitionFailures = 5
            media.warning = media.inputUnavailableMessage
            let hold = media.now + 60
            media.blockedUntil = hold
            media.edit { $0.method = .practice }
            saved.method = .practice
            XCTAssertEqual(try store.read(owner: owner), saved)
            XCTAssertEqual(media.choices, saved)
            XCTAssertEqual(media.recognitionFailures, 0)
            XCTAssertEqual(media.warning, media.inputUnavailableMessage)
            XCTAssertEqual(media.blockedUntil, hold)
            XCTAssertFalse(media.permissionWaiting || media.device.installed || bus.media.wakeListening)

            // Query eligibility only. No event is sent to the audio device.
            bus.conditions.modal = false
            media.blockedUntil = 0
            XCTAssertFalse(media.eligibleForStandby(microphoneGranted: true))
            bus.conditions.muted = false
            XCTAssertFalse(media.eligibleForStandby(microphoneGranted: false))
            bus.conditions.phoneBusy = true
            XCTAssertFalse(media.eligibleForStandby(microphoneGranted: true))
            bus.conditions.phoneBusy = false
            XCTAssertTrue(media.eligibleForStandby(microphoneGranted: true))
            XCTAssertFalse(media.device.installed)
        }
    }

    @MainActor func testSavedPracticeSwitchKeepsFailedWriteAndExplicitWakeStopClosed() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let store = MediaStorage(container: path)
        let saved = try savedPractice()
        try store.save(saved, owner: owner)
        let failing = MediaStorage(container: path, commit: { _, _ in throw LinkFailure.storage })
        let (first, rejected) = mount(failing)
        defer { first.update(RoomConditions()) }
        rejected.recognitionFailures = 5
        rejected.edit { $0.method = .practice }
        XCTAssertEqual(rejected.choices, saved)
        XCTAssertEqual(rejected.recognitionFailures, 5)
        XCTAssertEqual(rejected.saveIssue, .notSaved)
        XCTAssertEqual(try store.read(owner: owner), saved)

        let (bus, media) = mount(store)
        defer { bus.update(RoomConditions()) }
        media.recognitionFailures = 5
        media.edit { $0.allowVolume = false }
        XCTAssertEqual(media.recognitionFailures, 5)
        media.setWake(false)
        media.edit { $0.method = .practice }
        XCTAssertEqual(media.choices.method, .practice)
        XCTAssertFalse(media.choices.enabled || bus.media.wakeEnabled)
        XCTAssertFalse(try store.read(owner: owner).enabled)
        XCTAssertFalse(media.permissionWaiting || media.device.installed)
    }

    @MainActor func testBlockedPrivateTestCannotRepeatAnEarlierSuccess() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let store = MediaStorage(container: path)
        try store.save(savedPractice(), owner: owner)
        let (bus, media) = mount(store)
        defer { bus.update(RoomConditions()) }
        media.testing = true
        media.endTest(matched: true)
        let previous = media.practiceHint
        XCTAssertFalse(previous.isEmpty)
        XCTAssertTrue(bus.conditions.muted)
        media.tryOffline()
        XCTAssertNotEqual(media.practiceHint, previous)
        XCTAssertFalse(media.testing || media.permissionWaiting || media.device.installed)
        XCTAssertNil(media.scanner)
    }

    @MainActor func testExplicitStopWhileUnreadableSurvivesRecoveryAndRestart() throws {
        for revoke in [false, true] {
            let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: path) }
            let store = MediaStorage(container: path)
            let saved = try sample()
            try store.save(saved, owner: owner)
            let file = path.appendingPathComponent("Voice/choices")
            let original = try Data(contentsOf: file)
            let damaged = Data([0, 1])
            try damaged.write(to: file, options: .atomic)
            let (bus, media) = mount(store)
            defer { bus.update(RoomConditions()) }
            XCTAssertTrue(media.damaged)
            XCTAssertFalse(media.choices.enabled)
            XCTAssertTrue(bus.media.wakeUnavailable)
            let first = try XCTUnwrap(media.wakeReload.next)
            if revoke {
                media.setWake(false)
                media.revoke([.handsFree])
                XCTAssertTrue(media.damaged)
                XCTAssertEqual(media.saveIssue, .restrictionsSaved)
            }
            XCTAssertEqual(try Data(contentsOf: file), damaged)
            media.retryWakeData(at: first)
            XCTAssertTrue(media.damaged)
            try original.write(to: file, options: .atomic)
            media.retryWakeData(at: first + 60)
            XCTAssertFalse(media.damaged)
            XCTAssertFalse(bus.media.wakeUnavailable)
            XCTAssertEqual(bus.media.wakeEnabled, !revoke)
            XCTAssertEqual(media.choices.handsFree, !revoke)
            XCTAssertEqual(media.choices.personalText, saved.personalText)
            XCTAssertEqual(media.choices.shortcuts, saved.shortcuts)
            XCTAssertFalse(media.device.capturing)
            XCTAssertNil(media.call)
            let (reopened, again) = mount(MediaStorage(container: path))
            defer { reopened.update(RoomConditions()) }
            XCTAssertEqual(again.choices, media.choices)
            XCTAssertEqual(reopened.media.wakeEnabled, !revoke)
            if revoke {
                again.retryMediaSave()
                XCTAssertNil(again.saveIssue)
                XCTAssertEqual(try MediaStorage(container: path).read(owner: owner), again.choices)
            }
        }
    }

    @MainActor func testStoppingAlreadyMountedWakeDoesNotUndoIndependentChoices() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let store = MediaStorage(container: path)
        var expected = try sample()
        try store.save(expected, owner: owner)
        let (bus, media) = mount(store)
        defer { bus.update(RoomConditions()) }
        media.damaged = true
        let first = try XCTUnwrap(media.wakeReload.next)
        media.setWake(false)
        expected.enabled = false
        XCTAssertEqual(media.choices, expected)
        media.retryWakeData(at: first)
        XCTAssertFalse(media.damaged)
        XCTAssertEqual(media.choices, expected)
        XCTAssertEqual(try MediaStorage(container: path).read(owner: owner), expected)
        XCTAssertFalse(media.eligibleForStandby(microphoneGranted: true))
    }

    @MainActor func testFailedSaveRestrictsOnlyRequestedShortcutsAndPermissionsOnRestart() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let original = try sample()
        try MediaStorage(container: path).save(original, owner: owner)
        let failing = MediaStorage(container: path, commit: { _, _ in throw LinkFailure.storage })
        let (bus, media) = mount(failing)
        defer { bus.update(RoomConditions()) }
        let before = media.revisions.shortcuts
        media.edit { $0.handsFree = false }
        media.edit { $0.shortcuts.setEnabled(false, phrase: "Snowy garden") }
        media.edit { _ = try? $0.shortcuts.remove("Green forest") }
        media.edit { $0.shortcuts.disabled.insert(.next) }
        media.edit { $0.shortcuts.disabledWidgets.insert("Clouds") }
        media.allowGain(false)
        XCTAssertEqual(media.saveIssue, .restrictionsSaved)
        XCTAssertNotEqual(media.revisions.shortcuts, before)
        XCTAssertNil(media.choices.shortcuts.match("Snowy garden", widget: { _ in nil }))
        XCTAssertNil(media.choices.shortcuts.match("Green forest", widget: { _ in nil }))
        XCTAssertNil(media.choices.shortcuts.match("Next song", widget: { _ in nil }))
        XCTAssertEqual(media.choices.shortcuts.match("Autumn hill", widget: { _ in nil })?.first?.action, .pause)
        XCTAssertTrue(media.choices.shortcuts.disabledWidgets.contains("Clouds"))
        XCTAssertFalse(media.choices.handsFree)
        XCTAssertFalse(media.choices.allowVolume)
        XCTAssertTrue(media.choices.enabled)
        // A failed attempt to widen a choice does not cancel its earlier stop.
        media.edit { $0.handsFree = true }
        XCTAssertFalse(media.choices.handsFree)
        let (reopened, again) = mount(MediaStorage(container: path))
        defer { reopened.update(RoomConditions()) }
        XCTAssertEqual(again.choices, media.choices)
        XCTAssertFalse(again.save(original)) // stale write from an older task
        XCTAssertEqual(again.choices, media.choices)
        again.edit { $0.handsFree = true }
        XCTAssertTrue(again.choices.handsFree)
        XCTAssertNil(again.saveIssue)
        XCTAssertEqual(again.choices.shortcuts, media.choices.shortcuts)
        XCTAssertEqual(try MediaStorage(container: path).read(owner: owner), again.choices)
    }

    @MainActor func testNoWritableStorageHoldsRevocationAcrossLockAndOffersRetry() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let original = try sample()
        try MediaStorage(container: path).save(original, owner: owner)
        var blocked = true
        let write: (Data, URL) throws -> Void = { bytes, file in
            if blocked { throw CocoaError(.fileWriteOutOfSpace) }
            try bytes.write(to: file, options: .atomic)
        }
        let (bus, media) = mount(MediaStorage(container: path, commit: write, commitRestrictions: write))
        defer { bus.update(RoomConditions()) }
        media.setWake(false)
        media.edit { $0.handsFree = false }
        media.edit { $0.shortcuts.enabled = false }
        XCTAssertEqual(media.saveIssue, .untilQuit)
        XCTAssertEqual(try MediaStorage(container: path).read(owner: owner), original)
        media.protectionChanged(locked: true)
        XCTAssertNil(media.owner)
        media.protectionChanged(locked: false)
        XCTAssertEqual(media.saveIssue, .untilQuit)
        XCTAssertFalse(media.choices.enabled || media.choices.handsFree || media.choices.shortcuts.enabled)
        media.retryMediaSave()
        XCTAssertEqual(media.saveIssue, .untilQuit)
        blocked = false
        media.retryMediaSave()
        XCTAssertNil(media.saveIssue)
        let reopened = MediaStorage(container: path)
        XCTAssertEqual(try reopened.read(owner: owner), media.choices)
        XCTAssertNil(reopened.saveIssue(owner: owner))
    }

    @MainActor func testFailedQuickReplacementKeepsPriorOrderAndDurableStopsTogether() async throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let original = try sample()
        let store = MediaStorage(container: path)
        try store.save(original, owner: owner)
        var stops = MediaRevocations([.handsFree, .volume])
        stops.disabled.insert(QuickBook.revocationKey("Snowy garden"))
        try store.restrict(stops, owner: owner)
        let before = stops.applying(to: original)
        let phrase = "Green forest"
        let steps: [RoomCommand.Object] = [["command": "media.next"], ["command": "media.play"]]
        var after = before
        _ = try after.shortcuts.register(phrase, rules: steps, widgets: [])
        let request: RoomCommand.Object = ["phrase": phrase, "steps": steps]
        var attempts = 0
        let interrupted = MediaStorage(container: path, commit: { data, url in
            attempts += 1
            let bytes = attempts == 2 ? Data(data.dropLast()) : data
            try bytes.write(to: url, options: [.atomic, .completeFileProtection])
            if attempts == 1 { throw LinkFailure.storage }
        })
        let (bus, media) = mount(interrupted)
        defer { bus.update(RoomConditions()) }
        media.registerCommands()
        let add = try XCTUnwrap(bus.commands["quick.add"])
        for expected in 1...2 {
            do {
                _ = try await add.run(request)
                XCTFail("An interrupted save must not replace the middle phrase.")
            } catch let failure as RoomFailure {
                XCTAssertEqual(failure.reason, "Cannot save the shortcut.")
            }
            XCTAssertEqual(attempts, expected)
            XCTAssertEqual(media.choices, before)
            let relaunched = MediaStorage(container: path)
            XCTAssertEqual(try relaunched.read(owner: owner), before)
            XCTAssertEqual(relaunched.saveIssue(owner: owner), .restrictionsSaved)
            XCTAssertThrowsError(try relaunched.saveCurrent(original, owner: owner, localDecision: false))
        }
        let result = try await add.run(request)
        XCTAssertEqual(result["saved"] as? String, phrase)
        XCTAssertEqual(attempts, 3)
        let reopened = MediaStorage(container: path)
        XCTAssertEqual(try reopened.read(owner: owner), after)
        XCTAssertNil(reopened.saveIssue(owner: owner))
        XCTAssertFalse(after.handsFree || after.allowVolume)
        XCTAssertNil(after.shortcuts.match("Snowy garden", widget: { _ in nil }))
        XCTAssertEqual(after.shortcuts.saved.map(\.phrase), ["Snowy garden", phrase, "Autumn hill"])
    }

    func testNewStopDuringReplacementLeavesThePreviousBookAndBothRestrictions() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let store = MediaStorage(container: path)
        let original = try sample()
        try store.save(original, owner: owner)
        let first = MediaRevocations([.handsFree])
        try store.restrict(first, owner: owner)
        let before = first.applying(to: original)
        var update = before
        _ = try update.shortcuts.register("Green forest", rules: [["command": "media.next"]], widgets: [])
        let second = MediaRevocations([.volume])
        let principal = owner
        let interrupted = MediaStorage(container: path, commit: { data, url in
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            try store.restrict(second, owner: principal)
        })
        XCTAssertThrowsError(try interrupted.saveCurrent(update, owner: owner, localDecision: false))
        let reopened = MediaStorage(container: path)
        XCTAssertEqual(try reopened.read(owner: owner), second.applying(to: before))
        XCTAssertEqual(reopened.saveIssue(owner: owner), .restrictionsSaved)
    }

    func testRestartAfterCommitBeforeStopCleanupStillHonorsTheNextIdenticalStop() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let store = MediaStorage(container: path)
        let original = try sample()
        try store.save(original, owner: owner)
        let stop = MediaRevocations([.handsFree])
        try store.restrict(stop, owner: owner)
        let file = path.appendingPathComponent("Voice/revocations")
        let previous = try Data(contentsOf: file)
        XCTAssertFalse(try store.read(owner: owner).handsFree)
        var confirmed = original
        _ = try confirmed.shortcuts.register("Green forest", rules: [["command": "media.play"]], widgets: [])
        try store.saveCurrent(confirmed, owner: owner, localDecision: true)
        // Recreate the two files as they stood just after publication.
        try previous.write(to: file, options: [.atomic, .completeFileProtection])
        let reopened = MediaStorage(container: path)
        XCTAssertEqual(try reopened.read(owner: owner), confirmed)
        XCTAssertNil(reopened.saveIssue(owner: owner))
        try reopened.restrict(stop, owner: owner)
        let latest = MediaStorage(container: path)
        XCTAssertEqual(try latest.read(owner: owner), stop.applying(to: confirmed))
        XCTAssertEqual(latest.saveIssue(owner: owner), .restrictionsSaved)
        XCTAssertThrowsError(try latest.saveCurrent(confirmed, owner: owner, localDecision: false))
    }

    func testIncompleteRevocationWriteCannotDestroyAnEarlierDurableStop() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let original = try sample()
        let store = MediaStorage(container: path)
        try store.save(original, owner: owner)
        let stop = MediaRevocations([.handsFree])
        try store.restrict(stop, owner: owner)
        let interrupted = MediaStorage(container: path, commitRestrictions: { data, url in
            try Data(data.prefix(16)).write(to: url, options: [.atomic, .completeFileProtection])
        })
        let extra = MediaRevocations([.volume])
        XCTAssertThrowsError(try interrupted.restrict(extra, owner: owner))
        XCTAssertEqual(interrupted.saveIssue(owner: owner), .untilQuit)
        XCTAssertEqual(try interrupted.read(owner: owner), extra.applying(to: stop.applying(to: original)))
        let reopened = MediaStorage(container: path)
        XCTAssertEqual(try reopened.read(owner: owner), stop.applying(to: original))
        XCTAssertEqual(reopened.saveIssue(owner: owner), .restrictionsSaved)
    }

    func testVersionOneRevocationsStillApplyUntilIncludedInAConfirmedSave() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let store = MediaStorage(container: path)
        let original = try sample()
        try store.save(original, owner: owner)
        let stops = MediaRevocations([.handsFree, .volume])
        let scope = Data(SHA256.hash(data: Data(owner.utf8)))
        let payload = try JSONEncoder().encode(stops)
        let legacy: [String: Any] = [
            "version": 1, "scope": scope.base64EncodedString(), "payload": payload.base64EncodedString(),
            "checksum": Data(SHA256.hash(data: scope + payload)).base64EncodedString()
        ]
        let file = path.appendingPathComponent("Voice/revocations")
        try JSONSerialization.data(withJSONObject: legacy).write(to: file, options: [.atomic, .completeFileProtection])
        let before = stops.applying(to: original)
        XCTAssertEqual(try store.read(owner: owner), before)
        XCTAssertThrowsError(try store.saveCurrent(original, owner: owner, localDecision: false))
        var after = before
        _ = try after.shortcuts.register("Green forest", rules: [["command": "media.next"]], widgets: [])
        try store.saveCurrent(after, owner: owner, localDecision: false)
        let reopened = MediaStorage(container: path)
        XCTAssertEqual(try reopened.read(owner: owner), after)
        XCTAssertNil(reopened.saveIssue(owner: owner))
    }

    @MainActor func testAutomaticRetryPersistsStopsBeforeAnotherTapWhenEitherStoreRecovers() throws {
        for primary in [true, false] {
            let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: path) }
            let original = try sample()
            try MediaStorage(container: path).save(original, owner: owner)
            var blocked = true
            let failing = MediaStorage(container: path, commit: { bytes, url in
                guard primary && !blocked else { throw LinkFailure.storage }
                try bytes.write(to: url, options: .atomic)
            }, commitRestrictions: { bytes, url in
                guard !primary && !blocked else { throw LinkFailure.storage }
                try bytes.write(to: url, options: .atomic)
            })
            let (bus, media) = mount(failing)
            defer { bus.update(RoomConditions()) }
            media.setWake(false)
            media.edit { $0.handsFree = false }
            let first = try XCTUnwrap(media.saveRetry.next)
            media.retryRevocations(at: first)
            XCTAssertEqual(media.saveRetry.next, first + 60)
            blocked = false
            media.retryRevocations(at: first + 59)
            XCTAssertEqual(media.saveIssue, .untilQuit)
            media.retryRevocations(at: first + 60)
            XCTAssertNil(media.saveRetry.next)
            XCTAssertEqual(media.saveIssue, primary ? nil : .restrictionsSaved)
            var expected = original
            expected.enabled = false
            expected.handsFree = false
            XCTAssertEqual(try MediaStorage(container: path).read(owner: owner), expected)
        }
    }

    @MainActor func testStorageRecoversBeforeUnreadablePhraseAndPreservesTheOriginalMethod() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let original = try sample()
        try MediaStorage(container: path).save(original, owner: owner)
        let file = path.appendingPathComponent("Voice/choices")
        let backup = try Data(contentsOf: file)
        let invalid = Data([1, 2])
        try invalid.write(to: file, options: .atomic)
        var blocked = true
        let (bus, media) = mount(MediaStorage(container: path, commitRestrictions: { bytes, url in
            if blocked { throw LinkFailure.storage }
            try bytes.write(to: url, options: .atomic)
        }))
        defer { bus.update(RoomConditions()) }
        media.setWake(false)
        XCTAssertEqual(media.saveIssue, .untilQuit)
        blocked = false
        media.retryRevocations(at: try XCTUnwrap(media.saveRetry.next))
        XCTAssertTrue(media.damaged)
        XCTAssertEqual(media.saveIssue, .restrictionsSaved)
        XCTAssertEqual(try Data(contentsOf: file), invalid)
        try backup.write(to: file, options: .atomic)
        media.retryWakeData(at: try XCTUnwrap(media.wakeReload.next))
        var expected = original
        expected.enabled = false
        XCTAssertEqual(media.choices, expected)
        XCTAssertFalse(media.damaged)
        XCTAssertEqual(try MediaStorage(container: path).read(owner: owner), expected)
    }

    @MainActor func testVoiceAnswerStopInterruptsAnOpenWindowAndRetiresDelayedTranscripts() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        try MediaStorage(container: path).save(sample(), owner: owner)
        let (bus, media) = mount(MediaStorage(container: path, commit: { _, _ in throw LinkFailure.storage }))
        defer { bus.update(RoomConditions()) }
        let prompt = SoundOperation("muserooms.call", started: media.now, chat: "Main", pairing: media.generation)
        prompt.phase = .answering
        prompt.window.ready(at: media.now)
        let call = LiveAudioCall(origin: .answer, video: false, now: media.now, chat: "Main",
                                 previous: [], wait: .standard)
        media.call = call
        media.sound = prompt
        bus.media.invitation = "Summary"
        media.edit { $0.handsFree = false }
        media.event(.transcript(id: "late", text: "yes"), for: call)
        let decision = try XCTUnwrap(prompt.result).get()
        XCTAssertEqual(decision["answer"] as? String, "no_answer")
        XCTAssertNil(media.call)
        XCTAssertNil(bus.media.invitation)
        XCTAssertTrue(bus.lines.isEmpty)
        XCTAssertTrue(media.choices.enabled)
        XCTAssertFalse(try MediaStorage(container: path).read(owner: owner).handsFree)
    }

    @MainActor func testNoOpWriterCannotRestoreSharingAndPlaybackOrLoseTrackOfMusicConnection() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media) = mount(MediaStorage(container: path, commit: { _, _ in }))
        defer { bus.update(RoomConditions()) }
        var selected = try sample()
        selected.musicConnected = true
        selected.shareMusic = true
        selected.controlMusic = true
        let store = MediaStorage(container: path)
        try store.save(selected, owner: owner)
        media.choices = selected
        media.edit { $0.shareMusic = false }
        XCTAssertTrue(media.choices.controlMusic)
        XCTAssertFalse(media.choices.shareMusic)
        media.edit { $0.controlMusic = false }
        media.retryMediaSave()
        XCTAssertEqual(media.saveIssue, .restrictionsSaved)
        XCTAssertTrue(media.choices.musicConnected)
        XCTAssertFalse(media.choices.controlMusic || media.choices.shareMusic)
        XCTAssertEqual(try store.read(owner: owner), media.choices)
        try store.erase()
        XCTAssertNil(store.saveIssue(owner: owner))
        XCTAssertEqual(try store.read(owner: owner), MediaChoices())
    }

    @MainActor func testDisconnectOrSystemRevocationRetiresPlayerAndControlEvenWhenWriteFails() throws {
        for system in [true, false] {
            let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: path) }
            let failing = MediaStorage(container: path, commit: { _, _ in throw LinkFailure.storage })
            let (bus, media) = mount(failing)
            defer { bus.update(RoomConditions()) }
            // Simulate existing authority without opening the device library.
            var selected = try sample()
            selected.musicConnected = true
            selected.shareMusic = true
            selected.controlMusic = true
            try MediaStorage(container: path).save(selected, owner: owner)
            media.choices = selected
            media.music.title = "Morning"
            bus.media.playerTitle = "Morning"
            bus.media.playing = true
            bus.player = { AnyView(EmptyView()) }
            let oldQueue = media.music.queueRevision
            let before = media.revisions.music
            let read = MusicDisclosure(command: "media.now_playing", result: [:], permissions: before, queue: oldQueue)
            let change = MusicDisclosure(command: "media.next", result: [:], permissions: before, queue: oldQueue)
            if system { media.music.libraryAccessRevoked() }
            else { media.music.disconnect() }
            XCTAssertEqual(media.saveIssue, .restrictionsSaved)
            XCTAssertNil(bus.player)
            XCTAssertNil(bus.media.playerTitle)
            XCTAssertNil(media.music.title)
            XCTAssertFalse(bus.media.playing)
            XCTAssertNotEqual(media.music.queueRevision, oldQueue)
            let stopped = media.choices
            XCTAssertFalse(stopped.musicConnected || stopped.shareMusic || stopped.controlMusic)
            XCTAssertEqual(try MediaStorage(container: path).read(owner: owner), stopped)
            for prior in [read, change] {
                XCTAssertFalse(prior.permits(media.revisions.music, queue: oldQueue, connected: true,
                                             library: true, sharing: true, playback: true))
            }
            let id = try XCTUnwrap(media.music.beginConnection(stillOpen: { true }))
            XCTAssertFalse(media.music.finishConnection(id, permitted: true))
            XCTAssertEqual(media.choices, stopped)
            let (reopened, again) = mount(MediaStorage(container: path))
            defer { reopened.update(RoomConditions()) }
            XCTAssertEqual(again.choices, stopped)
            let fresh = try XCTUnwrap(again.music.beginConnection(stillOpen: { true }))
            XCTAssertTrue(again.music.finishConnection(fresh, permitted: true))
            XCTAssertTrue(again.choices.musicConnected)
            XCTAssertFalse(again.choices.shareMusic || again.choices.controlMusic)
        }
    }

    @MainActor func testMusicReplyCannotOutliveTheSettingsVisitOrDismissANewerReview() throws {
        let path = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let (bus, media) = mount(MediaStorage(container: path))
        defer { bus.update(RoomConditions()) }
        let deck = media.music
        var session = UUID()
        let first = session
        let old = try XCTUnwrap(deck.beginConnection(stillOpen: { session == first }))
        session = UUID()
        XCTAssertFalse(deck.finishConnection(old, permitted: true))
        XCTAssertFalse(media.choices.musicConnected)
        let closed = try XCTUnwrap(deck.beginConnection(stillOpen: { true }))
        var state = bus.conditions
        state.modal = false
        bus.update(state)
        XCTAssertFalse(deck.ownerBusy)
        XCTAssertNil(deck.beginConnection(stillOpen: { true }))
        state.modal = true
        bus.update(state)
        let fresh = try XCTUnwrap(deck.beginConnection(stillOpen: { true }))
        XCTAssertFalse(deck.finishConnection(closed, permitted: true))
        XCTAssertTrue(deck.ownerBusy)
        XCTAssertFalse(deck.finishConnection(fresh, permitted: false))
        XCTAssertFalse(media.choices.musicConnected)
        let interrupted = try XCTUnwrap(deck.beginConnection(stillOpen: { true }))
        media.invalidate()
        XCTAssertFalse(deck.finishConnection(interrupted, permitted: true))
        let accepted = try XCTUnwrap(deck.beginConnection(stillOpen: { true }))
        XCTAssertTrue(deck.finishConnection(accepted, permitted: true))
        XCTAssertFalse(deck.finishConnection(accepted, permitted: true))
        XCTAssertTrue(media.choices.musicConnected)
        XCTAssertFalse(media.choices.controlMusic || media.choices.shareMusic)
    }
}
#endif
