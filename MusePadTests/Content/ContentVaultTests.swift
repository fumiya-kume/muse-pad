#if os(iOS)
import XCTest
@testable import MusePad

final class ContentVaultTests: XCTestCase {
    @MainActor private func settle(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "The registration change did not settle")
    }

    @MainActor
    func testUnreadableRegistrationCannotMountLocalOverExistingRoom() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let scope = "first"
        let store = RoomArchive(root: root, scope: scope)
        var library = try store.load()
        library.memo = "昼の伝言"
        let item = RoomAsset(.image, bytes: 3)
        let path = try store.stage(Data([1, 5, 8]), as: item.id)
        library.day = item
        try store.publish(library)
        let suite = "VaultTests." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let bus = RoomBus()
        let model = MuseContent(root: root, defaults: preferences)
        defer {
            bus.discardOwner()
            XCTAssertNoThrow(try bus.eraseOwnerData())
            bus.update(RoomConditions())
            preferences.removePersistentDomain(forName: suite)
        }
        model.install(in: bus)
        RoomFixture.isolateContent(in: bus)
        bus.update(RoomConditions(foreground: true))
        for state in [LinkVaultAccess.checking, .corrupt, .locked] {
            bus.link.vaultAccess = state
            model.retry()
            model.tick()
            XCTAssertNil(model.archive)
            XCTAssertTrue(bus.memo.isEmpty)
            XCTAssertFalse(bus.customScene)
            XCTAssertEqual(bus.offlineContents(), .unknown)
            XCTAssertThrowsError(try model.pin("unverified"))
            XCTAssertEqual(try Data(contentsOf: path), Data([1, 5, 8]))
        }
        // A restore publishes its fields in sequence. In particular the first
        // change can still look like a local registration until attach finishes.
        bus.link.vaultAccess = .ready
        bus.link.owner = scope
        bus.link.status = .unavailable
        await Task.yield()
        XCTAssertFalse(model.available)
        XCTAssertNil(model.archive)
        XCTAssertThrowsError(try model.pin("Unverified"))
        bus.link.status = .serviceUnavailable
        try await settle { model.available }
        XCTAssertEqual(model.library, library)
        XCTAssertEqual(bus.memo, library.memo)
        XCTAssertTrue(bus.customScene)
        XCTAssertEqual(try Data(contentsOf: path), Data([1, 5, 8]))
        XCTAssertThrowsError(try model.requireActive(remote: true))
        let epoch = model.epoch
        try model.pin("Offline update")
        for status in [LinkStatus.reconnecting, .offline, .serviceUnavailable, .ready] {
            bus.link.status = status
            XCTAssertEqual(model.epoch, epoch)
            XCTAssertTrue(model.available)
            XCTAssertEqual(bus.memo, "Offline update")
            XCTAssertEqual(try store.load().memo, "Offline update")
            XCTAssertEqual(try Data(contentsOf: path), Data([1, 5, 8]))
        }
    }

    @MainActor
    func testVaultOnlyTransitionHidesPrivateStateAndInvalidatesStaleOperations() async throws {
        let calendar = Calendar.autoupdatingCurrent
        let noon = try XCTUnwrap(calendar.date(bySettingHour: 12, minute: 0, second: 0, of: .now))
        let room = RoomFixture(now: { noon })
        defer { room.close() }
        let bus = room.bus
        let model = room.model
        room.source["panel.html"] = Data("<p>本日</p>".utf8)
        _ = try await room.command(.save, [
            "name": "today", "path": "panel.html", "words": ["今日"],
            "hosts": ["a.example.org", "b.example.org"], "from": "11:00", "to": "14:00"
        ])
        let first = try XCTUnwrap(model.library.panel("today"))
        try await model.setAccess(.remember, panel: first, host: "a.example.org")
        let image = RoomAsset(.image, bytes: 3)
        let original = Data([4, 1, 7])
        let file = try XCTUnwrap(model.archive).stage(original, as: image.id)
        try model.commit {
            $0.memo = "明日の準備"
            $0.day = image
        }
        let saved = model.library
        let panel = try XCTUnwrap(saved.panel("today"))
        let list = try XCTUnwrap(bus.commands[SpaceOperation.panels.rawValue])

        for access in [LinkVaultAccess.checking, .locked, .corrupt] {
            XCTAssertEqual(bus.scheduledWidget, "today")
            XCTAssertTrue(model.network.permits(panel))
            let choice = try XCTUnwrap(model.prompt)
            model.promptAppeared(choice)
            let saveMemo = try XCTUnwrap(bus.saveMemo)
            let result = try await list.prepare([:])
            XCTAssertTrue(result.isProtected && result.authorized)
            let transfer = try model.begin(slot: "night", remote: true)
            let epoch = model.epoch
            bus.selectedWidget = "today"

            // Do not update RoomConditions or link.status. A stale owner and
            // cached ready transport must not authorize even one more operation.
            bus.link.vaultAccess = access
            XCTAssertEqual(bus.link.owner, "one")
            XCTAssertEqual(bus.link.status, .ready)
            XCTAssertNotEqual(epoch, model.epoch)
            XCTAssertFalse(model.available)
            XCTAssertNil(model.archive)
            XCTAssertNil(model.owner)
            XCTAssertNil(model.prompt)
            XCTAssertNil(model.transfer)
            XCTAssertNil(bus.spokenPromptID)
            XCTAssertNil(bus.selectedWidget)
            XCTAssertNil(bus.scheduledWidget)
            XCTAssertFalse(bus.customScene)
            XCTAssertTrue(bus.memo.isEmpty && bus.widgets.isEmpty)
            XCTAssertEqual(model.library, RoomLibrary())
            XCTAssertNil(bus.resolveWidget?("今日"))
            XCTAssertFalse(model.network.permits(panel))
            XCTAssertFalse(result.authorized)
            XCTAssertThrowsError(try model.verify(transfer))
            XCTAssertThrowsError(try model.pin("wrong"))
            XCTAssertThrowsError(try model.begin(slot: "day", remote: false))
            model.retry()
            model.updatePrompt()
            XCTAssertNil(model.archive)
            XCTAssertNil(model.prompt)
            do {
                _ = try await room.command(.panels)
                XCTFail("A locked room returned a list")
            } catch is RoomFailure {}
            do {
                try await model.setAccess(.remember, panel: panel, host: "b.example.org")
                XCTFail("A locked room granted access")
            } catch is RoomFailure {}
            XCTAssertEqual(try Data(contentsOf: file), original)

            bus.link.vaultAccess = .ready
            try await settle { model.available }
            XCTAssertEqual(model.library, saved)
            XCTAssertTrue(bus.customScene)
            XCTAssertEqual(bus.memo, saved.memo)
            XCTAssertEqual(bus.resolveWidget?("今日"), "today")
            XCTAssertFalse(result.authorized)
            result.finish()
            XCTAssertThrowsError(try model.verify(transfer))
            let fresh = try XCTUnwrap(model.prompt)
            XCTAssertNotEqual(choice.id, fresh.id)
            model.promptAppeared(fresh)
            model.choose(.remember, for: choice)
            XCTAssertFalse(bus.consumeSpokenAnswer?("yes", choice.id) ?? true)
            XCTAssertEqual(model.library.panel("today")?.access, panel.access)
            do {
                try await saveMemo("stale")
                XCTFail("An old editor saved across a verification boundary")
            } catch is RoomFailure {}
            XCTAssertEqual(bus.memo, saved.memo)
        }
    }

    @MainActor
    func testOfflineMemoRemainsPrivateUntilLocalRegistrationIsVerifiedAgain() async throws {
        let room = RoomFixture(local: true)
        defer { room.close() }
        let bus = room.bus
        try room.model.pin("on this iPad")
        XCTAssertEqual(bus.offlineContents(), .memo)
        let save = try XCTUnwrap(bus.saveMemo)
        bus.link.vaultAccess = .locked
        XCTAssertTrue(bus.memo.isEmpty)
        XCTAssertEqual(bus.offlineContents(), .unknown)
        XCTAssertThrowsError(try room.model.pin("must not overwrite"))
        room.model.retry()
        XCTAssertNil(room.model.archive)
        XCTAssertEqual(try RoomArchive(root: room.root, scope: nil).load().memo, "on this iPad")
        bus.link.vaultAccess = .ready
        try await settle { room.model.available }
        XCTAssertEqual(bus.memo, "on this iPad")
        XCTAssertEqual(bus.offlineContents(), .memo)
        do {
            try await save("old edit")
            XCTFail("An offline editor survived a loss of registration access")
        } catch is RoomFailure {}
        let current = try XCTUnwrap(bus.saveMemo)
        try await current("updated locally")
        XCTAssertEqual(bus.memo, "updated locally")
    }

    @MainActor
    func testUnknownOwnerSwitchDefersDeletionUntilVerified() async throws {
        let room = RoomFixture()
        defer { room.close() }
        try room.model.pin("first owner")
        let first = try XCTUnwrap(room.model.archive)
        room.bus.link.vaultAccess = .locked
        room.change(owner: "two")
        room.model.retry()
        XCTAssertNil(room.model.archive)
        XCTAssertTrue(room.bus.memo.isEmpty)
        XCTAssertEqual(try first.load().memo, "first owner")
        room.bus.link.vaultAccess = .ready
        try await settle { room.model.available }
        XCTAssertEqual(room.model.owner, "two")
        XCTAssertEqual(room.model.library, RoomLibrary())
        XCTAssertTrue(room.bus.memo.isEmpty)
        try room.model.pin("second owner")
        XCTAssertEqual(try RoomArchive(root: room.root, scope: "two").load().memo, "second owner")
    }

    @MainActor
    func testVerificationAndTransferCannotCrossBriefLock() async throws {
        let room = RoomFixture()
        defer { room.close() }
        let bus = room.bus
        room.source["first.html"] = Data("<b>花</b>".utf8)
        let args: RoomCommand.Object = ["name": "panel", "path": "first.html", "hosts": ["a.example.org"]]
        _ = try await room.command(.save, args)
        let original = room.model.library
        let first = try XCTUnwrap(room.model.prompt)
        bus.passcodeSet = true
        var state = bus.conditions
        state.authorized = false
        bus.update(state)
        var verified = false
        bus.authorizeOwner = { [weak bus] in
            bus?.link.vaultAccess = .locked
            bus?.link.vaultAccess = .ready
            verified = true
            return true
        }
        room.model.promptAppeared(first)
        room.model.choose(.remember, for: first)
        try await settle { verified && room.model.available }
        XCTAssertEqual(room.model.library, original)
        XCTAssertNotEqual(room.model.prompt?.id, first.id)
        bus.download = { [weak bus] _, _ in
            bus?.link.vaultAccess = .corrupt
            bus?.link.vaultAccess = .ready
            return Data("<p>late</p>".utf8)
        }
        do {
            _ = try await room.command(.save, args)
            XCTFail("An in-flight revision was accepted after losing its registration")
        } catch is RoomFailure {}
        try await settle { room.model.available }
        XCTAssertEqual(room.model.library, original)
    }

    @MainActor
    func testLockedNoticeCannotSendOrRecordANewAttempt() async throws {
        let hour = try XCTUnwrap(Calendar.autoupdatingCurrent.date(bySettingHour: 11, minute: 0, second: 0, of: .now))
        var time = hour.addingTimeInterval(-700)
        let room = RoomFixture(now: { time })
        defer { room.close() }
        var posts: [String] = []
        room.bus.postDevice = { text, _, allowed, submit in
            XCTAssertTrue(allowed())
            try submit()
            posts.append(text)
        }
        _ = try await room.command(.schedule, ["name": "one", "time": "11:00", "request": "first request"])
        _ = try await room.command(.schedule, ["name": "two", "time": "11:30", "request": "second request"])
        time = hour.addingTimeInterval(-600)
        room.model.tick()
        let claimed = room.model.library
        XCTAssertNotNil(claimed.attempted["one"])
        room.bus.link.vaultAccess = .locked
        time = hour.addingTimeInterval(1200)
        room.model.tick()
        await Task.yield()
        XCTAssertTrue(posts.isEmpty)
        XCTAssertEqual(try RoomArchive(root: room.root, scope: "one").load(), claimed)
        room.bus.link.vaultAccess = .ready
        try await settle { !posts.isEmpty }
        XCTAssertEqual(posts.count, 1)
        XCTAssertTrue(posts.first?.contains("second request") == true)
        XCTAssertNotNil(room.model.library.attempted["two"])
    }
}
#endif
