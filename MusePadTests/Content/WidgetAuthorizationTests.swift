#if os(iOS) && DEBUG
import SwiftUI
import XCTest
@testable import MusePad

/// Exercise the real owner gate and speech events with an isolated local panel.
/// No radio, microphone, speech recognizer, audio connection or web view.
@MainActor private final class WidgetReviewRoom {
    let room: RoomController
    let model: MuseContent
    let media: MuseMedia
    let root: URL
    let preferences: UserDefaults
    let suite: String
    let host = "calendar.example.org"
    let owner = "widget-test-owner"
    var bus: RoomBus { room.bus }

    init(protected: Bool = true, present: Bool = true) throws {
        let suite = "WidgetAuthorizationTests." + UUID().uuidString
        self.suite = suite
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        preferences = defaults
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = MuseContent(root: root, defaults: defaults)
        self.model = model
        let room = RoomController(display: RoomPreviewScreen(), defaults: defaults, installFeatures: { bus, _ in
            model.install(in: bus)
            for area in RoomBus.OwnerDataArea.allCases where area != .content {
                bus.onOwnerErase(area) {}
            }
        })
        self.room = room
        media = MuseMedia(bus: room.bus)
        room.foreground = true
        bus.link.owner = owner
        bus.link.status = .ready
        bus.link.vaultAccess = .ready
        bus.passcodeSet = protected
        bus.download = { _, _ in Data("<p>Sunday</p>".utf8) }
        media.owner = owner
        phone(present)
        room.sync()
    }

    /// Intentionally omit a window refresh. Conversation stays available
    /// after losing the phone, but settings must lock synchronously.
    func phone(_ present: Bool, allowsOwner: Bool = true) {
        var archive = PhoneArchive(owner: owner)
        archive.preferences.requiresPhone = false
        archive.preferences.allowOwnerAccess = allowsOwner
        archive.trust = PhoneTrust(identity: .init(key: Data(repeating: 3, count: 32)),
                                   routingHint: UUID(), lastProof: .now)
        PhonePriority.apply(archive, liveProof: present, busy: false, to: bus)
        XCTAssertTrue(bus.presenceAllowed)
    }

    @discardableResult
    func show() async throws -> MuseContent.Prompt {
        let save = try XCTUnwrap(bus.commands[SpaceOperation.save.rawValue])
        _ = try await save.run(["name": "calendar", "path": "calendar.html", "hosts": [host]])
        let prompt = try XCTUnwrap(model.prompt)
        model.promptAppeared(prompt)
        room.sync()
        XCTAssertEqual(bus.spokenPromptID, prompt.id)
        return prompt
    }

    var choice: WidgetAccess.Choice? { model.library.panel("calendar")?.access.choices[host] }

    func start(_ id: String) {
        let run = media.call ?? LiveAudioCall(origin: .tap, video: false, now: media.now, chat: "Main",
                                              previous: [], wait: .standard)
        media.call = run
        run.ready = true
        bus.link.activeChat = run.chat
        bus.media.phase = .listen
        room.sync()
        run.incomingSpeechID = id
        media.event(.speechStarted, for: run)
    }

    func finish(_ id: String, words: String = "常に許可") throws {
        let run = try XCTUnwrap(media.call)
        media.event(.transcript(id: id, text: words), for: run)
        XCTAssertTrue(bus.lines.isEmpty)
    }

    func close() {
        media.call = nil
        bus.media = RoomMediaState()
        room.phaseChanged(.background, protectedData: true)
        bus.discardOwner()
        XCTAssertNoThrow(try bus.eraseOwnerData())
        preferences.removePersistentDomain(forName: suite)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
}

final class WidgetAuthorizationTests: XCTestCase {
    @MainActor private func settle(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
    }

    @MainActor func testTouchAfterPhoneLossDoesNotUseOldSnapshotOrSubsequentReconnect() async throws {
        let f = try WidgetReviewRoom()
        defer { f.close() }
        let question = try await f.show()
        f.phone(false)
        XCTAssertTrue(f.bus.conditions.authorized)
        XCTAssertFalse(f.room.settingsAllowed)
        f.model.choose(.remember, for: question)
        XCTAssertNil(f.choice)
        f.phone(true)
        try await settle { f.model.prompt?.id != question.id }
        XCTAssertNil(f.choice)
        XCTAssertNil(f.room.approval)
        let fresh = try XCTUnwrap(f.model.prompt)
        f.model.promptAppeared(fresh)
        f.model.choose(.revision, for: fresh)
        XCTAssertEqual(f.choice, .revision)
    }

    @MainActor func testExplicitLocalConfirmationWorksButReconnectionCannotSubstituteForIt() async throws {
        for local in [true, false] {
            let f = try WidgetReviewRoom(present: false)
            defer { f.close() }
            let question = try await f.show()
            f.model.choose(.remember, for: question)
            try await settle { f.room.approval != nil }
            let approval = try XCTUnwrap(f.room.approval)
            if local { f.room.unlocked = true }
            else { f.phone(true) }
            f.room.resolveApproval(true, id: approval.id)
            f.room.sync()
            try await settle { f.model.prompt?.id != question.id }
            XCTAssertEqual(f.choice, local ? .remember : nil)
        }
    }

    @MainActor func testSpokenApprovalNeedsTheSamePhoneProofAndPolicyAtBothEdges() async throws {
        enum Change: CaseIterable { case absentAtStart, lost, reconnect, setting, passcode }
        for change in Change.allCases {
            let f = try WidgetReviewRoom(present: change != .absentAtStart)
            defer { f.close() }
            try await f.show()
            f.start("old")
            switch change {
            case .absentAtStart: f.phone(true)
            case .lost: f.phone(false)
            case .reconnect: f.phone(false); f.phone(true)
            case .setting: f.phone(true, allowsOwner: false); f.phone(true)
            case .passcode: f.bus.passcodeSet = false; f.bus.passcodeSet = true
            }
            try f.finish("old")
            XCTAssertNil(f.choice, String(describing: change))
            XCTAssertNil(f.room.approval)
            f.phone(true)
            f.start("current")
            try f.finish("current")
            XCTAssertEqual(f.choice, .remember)
        }
    }

    @MainActor func testRedisplayAndReplacementInvalidateSpeechAndOldTouches() async throws {
        let f = try WidgetReviewRoom()
        defer { f.close() }
        let old = try await f.show()
        f.start("hidden")
        f.model.promptDisappeared(old)
        f.model.promptAppeared(old)
        try f.finish("hidden")
        XCTAssertNil(f.choice)
        f.start("interrupted")
        f.bus.phonePromptVisible = true
        f.bus.phonePromptVisible = false
        try f.finish("interrupted")
        XCTAssertNil(f.choice)
        f.start("replaced")
        let new = try await f.show()
        XCTAssertNotEqual(old.revision, new.revision)
        try f.finish("replaced")
        f.model.choose(.remember, for: old)
        XCTAssertNil(f.choice)
        f.start("new")
        try f.finish("new", words: "この版だけ許可")
        XCTAssertEqual(f.choice, .revision)
    }

    @MainActor func testDecliningTheSameQuestionCancelsQueuedLocalApproval() async throws {
        let f = try WidgetReviewRoom(present: false)
        defer { f.close() }
        let question = try await f.show()
        f.model.choose(.remember, for: question)
        f.model.choose(.decline, for: question)
        await Task.yield()
        XCTAssertEqual(f.choice, .decline)
        XCTAssertNil(f.room.approval)
        XCTAssertNil(f.model.prompt)
    }

    @MainActor func testDenialWinsEvenAfterLosingThePhone() async throws {
        let f = try WidgetReviewRoom()
        defer { f.close() }
        try await f.show()
        f.start("mixed")
        f.phone(false)
        try f.finish("mixed", words: "はい、でも許可しない")
        XCTAssertEqual(f.choice, .decline)
        XCTAssertNil(f.room.approval)
        XCTAssertNil(f.model.prompt)
    }

    @MainActor func testLocalAndUnprotectedApprovalsDoNotDependOnThePhone() async throws {
        for local in [true, false] {
            let f = try WidgetReviewRoom(protected: local, present: false)
            defer { f.close() }
            f.room.unlocked = local
            try await f.show()
            f.start("affirmative")
            f.phone(true)
            f.phone(false)
            try f.finish("affirmative", words: "yes")
            XCTAssertEqual(f.choice, .revision)
        }
    }

    @MainActor func testLocalUnlockAndOwnerCannotBeReusedAfterReplacement() async throws {
        let f = try WidgetReviewRoom(present: false)
        defer { f.close() }
        f.room.unlocked = true
        let prompt = try await f.show()
        f.start("retired")
        f.room.unlocked = false
        f.room.unlocked = true
        try f.finish("retired")
        XCTAssertNil(f.choice)
        f.start("different")
        f.bus.link.owner = "replacement"
        f.room.sync()
        try f.finish("different")
        f.model.choose(.remember, for: prompt)
        XCTAssertNil(f.choice)
        XCTAssertNil(f.bus.spokenPromptID)
    }

    @MainActor func testSettingsRejectStaleMenusAndPreserveAnExplicitDenial() async throws {
        let f = try WidgetReviewRoom()
        defer { f.close() }
        try await f.show()
        f.room.overlay = .settings
        f.room.sync()
        let first = try XCTUnwrap(f.model.library.panel("calendar"))
        let old = try XCTUnwrap(f.model.settingsAuthority)
        XCTAssertTrue(old.canGrant)
        f.phone(false)
        XCTAssertTrue(f.bus.conditions.authorized)
        XCTAssertThrowsError(try f.model.setAccess(.remember, panel: first, host: f.host, displayed: old))
        f.phone(true)
        XCTAssertThrowsError(try f.model.setAccess(.remember, panel: first, host: f.host, displayed: old))
        let current = try XCTUnwrap(f.model.settingsAuthority)
        try f.model.setAccess(.revision, panel: first, host: f.host, displayed: current)
        XCTAssertEqual(f.choice, .revision)
        let approved = try XCTUnwrap(f.model.library.panel("calendar"))
        f.phone(false)
        try f.model.setAccess(.decline, panel: approved, host: f.host, displayed: current)
        XCTAssertEqual(f.choice, .decline)
        f.phone(true)
        let new = try XCTUnwrap(f.model.settingsAuthority)
        XCTAssertThrowsError(try f.model.setAccess(.remember, panel: approved, host: f.host, displayed: new))
        let denied = try XCTUnwrap(f.model.library.panel("calendar"))
        f.room.overlay = nil
        f.room.overlay = .settings
        XCTAssertThrowsError(try f.model.setAccess(.remember, panel: denied, host: f.host, displayed: new))
        XCTAssertEqual(f.choice, .decline)
    }

    @MainActor func testDismissSettingsAfterFailedRevocationDoesNotReopenOldAccess() async throws {
        let f = try WidgetReviewRoom()
        defer { f.close() }
        let prompt = try await f.show()
        f.model.choose(.remember, for: prompt)
        f.room.sync()
        let panel = try XCTUnwrap(f.model.library.panel("calendar"))
        XCTAssertEqual(panel.access.allowed, [f.host])
        XCTAssertTrue(f.model.network.permits(panel))
        f.room.overlay = .settings
        f.room.sync()
        XCTAssertFalse(f.model.network.permits(panel))
        let menu = try XCTUnwrap(f.model.settingsAuthority)
        let archive = try XCTUnwrap(f.model.archive)
        let file = archive.file(panel.asset)
        let missing = f.root.appendingPathComponent("paused.fixture")
        try FileManager.default.moveItem(at: file, to: missing)
        XCTAssertThrowsError(try f.model.setAccess(.decline, panel: panel, host: f.host, displayed: menu))
        XCTAssertTrue(f.model.widgetStopsPending)
        try FileManager.default.moveItem(at: missing, to: file)
        f.room.closeOverlay()
        f.room.sync()
        XCTAssertFalse(f.model.network.permits(panel))
        XCTAssertEqual(f.choice, .decline)
        XCTAssertNil(f.model.prompt)
        f.room.overlay = .settings
        f.room.sync()
        try f.model.retryWidgetStops()
        XCTAssertFalse(f.model.widgetStopsPending)
        XCTAssertEqual(try archive.load().panel(panel.name)?.access.denied, [f.host])
        f.room.closeOverlay()
        f.room.sync()
        XCTAssertFalse(f.model.network.permits(panel))
        XCTAssertNil(f.model.prompt)
    }

    @MainActor func testSettingsGrantWithCurrentLocalUnlockOrNoPasscode() async throws {
        for local in [true, false] {
            let f = try WidgetReviewRoom(protected: local, present: false)
            defer { f.close() }
            try await f.show()
            f.room.overlay = local ? .unlock : .settings
            f.room.expectedOverlay = .settings
            f.room.unlocked = local
            f.room.sync()
            let panel = try XCTUnwrap(f.model.library.panel("calendar"))
            let access = try XCTUnwrap(f.model.settingsAuthority)
            XCTAssertTrue(access.canGrant)
            f.phone(true)
            f.phone(false)
            try f.model.setAccess(.remember, panel: panel, host: f.host, displayed: access)
            XCTAssertEqual(f.choice, .remember)
        }
    }
}
#endif
