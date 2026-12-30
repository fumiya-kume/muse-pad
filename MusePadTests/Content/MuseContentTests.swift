#if os(iOS)
import XCTest
@testable import MusePad

@MainActor final class RoomFixture {
    let root: URL
    let suite: String
    let preferences: UserDefaults
    let bus = RoomBus()
    let model: MuseContent
    var source = [String: Data]()
    var displayed: [(String, Int)] = []

    init(local: Bool = false, erasure: RoomArchive.Erasure = .init(), now: @escaping () -> Date = { Date() }) {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        suite = "ContentTests." + UUID().uuidString
        preferences = UserDefaults(suiteName: suite)!
        model = MuseContent(root: root, defaults: preferences, erasure: erasure, now: now)
        bus.download = { [weak self] path, _ in
            guard let value = self?.source[path] else { throw RoomFailure("Missing test asset") }
            return value
        }
        bus.showWidget = { [weak self] name, seconds in
            self?.displayed.append((name, seconds))
            self?.bus.selectedWidget = name
            return true
        }
        bus.hideWidget = { [weak self] in
            let shown = self?.bus.selectedWidget != nil
            self?.bus.selectedWidget = nil
            return shown
        }
        bus.link.vaultAccess = .ready
        model.install(in: bus)
        Self.isolateContent(in: bus)
        change(owner: local ? nil : "one")
    }

    static func isolateContent(in bus: RoomBus) {
        XCTAssertEqual(bus.ownerEraseAreas, Set([RoomBus.OwnerDataArea.content]))
        for area in RoomBus.OwnerDataArea.allCases where area != .content {
            bus.onOwnerErase(area) {}
        }
    }

    func change(owner: String?) {
        bus.link.owner = owner
        bus.link.status = owner == nil ? .unpaired : .ready
        bus.update(RoomConditions(foreground: true, authorized: true, linked: owner != nil,
                                  ready: owner != nil, owner: owner))
    }

    func command(_ op: SpaceOperation, _ values: RoomCommand.Object = [:]) async throws -> RoomCommand.Object {
        let command = try XCTUnwrap(bus.commands[op.rawValue])
        let result = try await command.run(values)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(result))
        return result
    }

    func close() {
        bus.discardOwner()
        XCTAssertNoThrow(try bus.eraseOwnerData())
        bus.update(RoomConditions())
        preferences.removePersistentDomain(forName: suite)
        // Verify the registered eraser without a second, test-only deletion.
        let parent = root.deletingLastPathComponent()
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: parent.path)
            .contains(root.lastPathComponent), "Owner removal left the test archive in place")
    }
}

final class MuseContentTests: XCTestCase {
    @MainActor
    func testLocalMemoThenAccountReplacement() async throws {
        let f = RoomFixture(local: true)
        defer { f.close() }
        let save = try XCTUnwrap(f.bus.saveMemo)
        try await save(" 修理\n<ドア> ")
        XCTAssertEqual(f.bus.memo, "修理\n<ドア>")
        XCTAssertEqual(try RoomArchive(root: f.root, scope: nil).load().memo, f.bus.memo)
        f.change(owner: "paired")
        XCTAssertEqual(f.bus.memo, "")
        let response = try await f.command(.pin, ["text": "新しい\n予定"])
        XCTAssertEqual(response["pinned"] as? String, "新しい\n予定")
        _ = try await f.command(.pin, ["text": "   "])
        XCTAssertTrue(f.bus.memo.isEmpty)
        f.preferences.set(true, forKey: "content.half")
        let guide = try await f.command(.brief)
        XCTAssertEqual(guide["brief"] as? String, RoomDesign.brief)
        XCTAssertFalse(RoomDesign.brief.contains("1024x512"))
        XCTAssertEqual(f.bus.guides["scene"], guide["brief"] as? String)
        f.bus.discardOwner()
        XCTAssertNil(f.model.archive)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.root.path))
        try f.bus.eraseOwnerData()
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.path))
    }

    @MainActor
    func testFullSaveAndDataRefreshAndManualDeletion() async throws {
        let f = RoomFixture()
        defer { f.close() }
        let host = "panel.example.org"
        f.source["a.zip"] = WidgetFixtureFile.zip([WidgetFixtureFile("index.html", "<p>予報</p>")])
        f.source["a.json"] = Data("[1, 2]".utf8)
        f.source["a.htm"] = Data("<p>夕方</p>".utf8)
        let fields: RoomCommand.Object = ["name": "Music_Player", "path": "a.zip",
            "side": "right", "size": "full", "from": "7:30", "to": "8:30", "hosts": [host], "words": ["雲"]]
        let result = try await f.command(.save, fields)
        XCTAssertEqual(result["kind"] as? String, "zip")
        XCTAssertEqual(result["size"] as? String, "448x360")
        XCTAssertEqual(f.bus.resolveWidget?("雲"), "music_player")
        let prompt = try XCTUnwrap(f.model.prompt)
        f.model.promptAppeared(prompt)
        XCTAssertTrue(f.bus.consumeSpokenAnswer?("はい", prompt.id) == true)
        let original = try XCTUnwrap(f.model.library.panel("music_player"))
        XCTAssertEqual(original.access.allowed, [host])
        let show = try await f.command(.show, ["name": "music_player", "seconds": 2])
        XCTAssertEqual(show["seconds"] as? Int, 5)
        let refresh = try await f.command(.refresh, ["name": original.name, "path": "a.json"])
        XCTAssertEqual(refresh["saved"] as? String, "music_player/data.json")
        let latest = try XCTUnwrap(f.model.library.panel(original.name))
        XCTAssertNotEqual(original.asset.id, latest.asset.id)
        XCTAssertEqual(original.access, latest.access)
        XCTAssertEqual(original.layout, latest.layout)
        XCTAssertEqual(original.window, latest.window)
        XCTAssertEqual(original.words, latest.words)
        XCTAssertEqual(f.displayed.count, 1)
        let archive = try XCTUnwrap(f.model.archive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.file(original.asset).path))
        XCTAssertEqual(try WidgetSite.open(at: archive.file(latest.asset)).files["data.json"], f.source["a.json"])
        let inventory = try await f.command(.panels)
        XCTAssertEqual(inventory["showing"] as? String, original.name)
        _ = try await f.command(.aliases, ["name": original.name, "words": ["空", "雲"]])
        var replacement = fields
        replacement["path"] = "a.htm"
        replacement["words"] = nil
        _ = try await f.command(.save, replacement)
        let updated = try XCTUnwrap(f.model.library.panel(original.name))
        XCTAssertEqual(updated.access.pending, [host])
        XCTAssertEqual(updated.words, ["空", "雲"])
        do {
            _ = try await f.command(.refresh, ["name": original.name, "path": "a.json"])
            XCTFail("Standalone HTML cannot take a data-only revision")
        } catch is RoomFailure { }
        let removed = try await f.command(.delete, ["name": original.name])
        XCTAssertEqual(removed["removed"] as? Bool, true)
        XCTAssertNil(f.model.prompt)
        XCTAssertNil(f.bus.resolveWidget?("空"))
        XCTAssertNil(f.bus.selectedWidget)
    }

    @MainActor
    func testStalePromptAndProtectedVoice() async throws {
        let f = RoomFixture()
        defer { f.close() }
        f.source["cloud.html"] = Data("<p>cloud</p>".utf8)
        let args: RoomCommand.Object = ["name": "one", "path": "cloud.html", "hosts": ["sky.example.org"]]
        _ = try await f.command(.save, args)
        let first = try XCTUnwrap(f.model.prompt)
        f.model.promptAppeared(first)
        _ = try await f.command(.save, args)
        let current = try XCTUnwrap(f.model.prompt)
        XCTAssertNotEqual(current.id, first.id)
        f.model.promptAppeared(current)
        XCTAssertFalse(f.bus.consumeSpokenAnswer?("yes", first.id) ?? true)
        f.model.choose(.remember, for: first)
        XCTAssertTrue(f.model.library.panel("one")?.access.allowed.isEmpty == true)
        f.bus.passcodeSet = true
        var state = f.bus.conditions
        state.authorized = false
        f.bus.update(state)
        XCTAssertTrue(f.bus.consumeSpokenAnswer?("yes", current.id) ?? false)
        XCTAssertTrue(f.model.library.panel("one")?.access.allowed.isEmpty == true)
        f.bus.phonePromptVisible = true
        f.model.updatePrompt()
        XCTAssertNil(f.model.prompt)
        f.bus.phonePromptVisible = false
        f.model.updatePrompt()
        let new = try XCTUnwrap(f.model.prompt)
        f.model.promptAppeared(new)
        XCTAssertTrue(f.bus.consumeSpokenAnswer?("はい、許可しない", new.id) ?? false)
        XCTAssertEqual(f.model.library.panel("one")?.access.denied, ["sky.example.org"])
        f.bus.discardOwner()
        try f.bus.eraseOwnerData()
        f.model.choose(.remember, for: new)
        XCTAssertNil(f.bus.spokenPromptID)
        XCTAssertTrue(f.model.library.panels.isEmpty)
    }

    @MainActor
    func testOwnerCannotCommitLateDownloadAndRejectedArchiveKeepsPriorRevision() async throws {
        let f = RoomFixture()
        defer { f.close() }
        let html: RoomCommand.Object = ["name": "small", "path": "a.htm"]
        f.source["a.htm"] = Data("<strong>A</strong>".utf8)
        _ = try await f.command(.save, html)
        let prior = f.model.library
        f.source["bad.zip"] = Data([0, 1, 3])
        do {
            _ = try await f.command(.save, ["name": "small", "path": "bad.zip"])
            XCTFail("Malformed archive should fail")
        } catch is RoomFailure { }
        XCTAssertEqual(f.model.library, prior)
        f.bus.download = { [weak f] _, _ in
            f?.bus.discardOwner()
            try f?.bus.eraseOwnerData()
            f?.change(owner: "two")
            return Data("<strong>late</strong>".utf8)
        }
        do { _ = try await f.command(.save, html); XCTFail("Transfer from the first owner committed") }
        catch is RoomFailure { }
        XCTAssertTrue(f.model.library.panels.isEmpty)
        XCTAssertTrue(f.bus.widgets.isEmpty)
        XCTAssertNil(f.model.transfer)
    }

    @MainActor
    func testNoticeSendsToSeparateThreadOnlyOnce() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let display = try XCTUnwrap(calendar.date(from: DateComponents(year: 2028, month: 5, day: 12, hour: 11)))
        var clock = display.addingTimeInterval(-660)
        let f = RoomFixture(now: { clock })
        defer { f.close() }
        var posts = [(String, UUID)]()
        f.bus.postDevice = { message, thread, allowed, submit in
            XCTAssertTrue(allowed())
            try submit()
            XCTAssertTrue(allowed())
            posts.append((message, thread))
        }
        let schedule: RoomCommand.Object = ["name": "lunch", "time": "11:00", "request": "menu",
                                            "side": "right", "size": "full"]
        _ = try await f.command(.schedule, schedule)
        XCTAssertTrue(posts.isEmpty)
        clock = display.addingTimeInterval(-600)
        f.model.tick()
        f.model.tick()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(posts.count, 1)
        let first = try XCTUnwrap(posts.first)
        XCTAssertTrue(first.0.contains("widget.save_data"))
        XCTAssertTrue(first.0.contains("right"))
        XCTAssertEqual(f.model.library.deviceChat, first.1)
        XCTAssertEqual(f.bus.link.selection, "Main")
        let reply = try await f.command(.notices)
        let items = try XCTUnwrap(reply["notices"] as? [RoomCommand.Object])
        XCTAssertEqual(Set(try XCTUnwrap(items.first).keys), ["name", "request", "time", "until", "days", "side", "size"])
        clock = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: clock))
        f.bus.postDevice = { message, thread, allowed, submit in
            XCTAssertTrue(allowed())
            try submit()
            posts.append((message, thread))
            throw LinkFailure.http(410, nil)
        }
        f.model.tick()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(posts.last?.1, first.1)
        XCTAssertNil(f.model.library.deviceChat)
        _ = try await f.command(.cancel, ["name": "lunch"])
        XCTAssertTrue(f.model.library.notices.isEmpty)
    }
}
#endif
