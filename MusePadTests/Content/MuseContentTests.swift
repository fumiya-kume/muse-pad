#if os(iOS)
import SwiftUI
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

    /// Check both the displayed revision and the published index. Do not
    /// remount or repair the room between the bad request and this check.
    func assertRejected(_ op: SpaceOperation, _ values: RoomCommand.Object,
                        file: StaticString = #filePath, line: UInt = #line) async throws {
        let before = model.library
        let archive = try XCTUnwrap(model.archive, file: file, line: line)
        do {
            _ = try await command(op, values)
            XCTFail("Unexpected success for \(op.rawValue)", file: file, line: line)
        } catch is RoomFailure {}
        XCTAssertEqual(model.library, before, file: file, line: line)
        XCTAssertTrue(try archive.matchesPublished(before), file: file, line: line)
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
    /// Keep the index readable but make an atomic publication impossible
    /// until a missing fixture payload is restored.
    @MainActor private func interruptSave(_ f: RoomFixture, panel: SavedPanel) throws -> () throws -> Void {
        let source = try XCTUnwrap(f.model.archive).file(panel.asset)
        let hold = f.root.appendingPathComponent("withheld.fixture")
        try FileManager.default.moveItem(at: source, to: hold)
        return { try FileManager.default.moveItem(at: hold, to: source) }
    }

    @MainActor func testFailedDenialCannotRepeatItsPromptOrResolveTheNextHost() async throws {
        let f = RoomFixture()
        defer { f.close() }
        let hosts = ["a.example.org", "b.example.org"]
        f.source["weather.htm"] = Data("<p>clouds</p>".utf8)
        _ = try await f.command(.save, ["name": "weather", "path": "weather.htm", "hosts": hosts])
        let first = try XCTUnwrap(f.model.prompt)
        f.model.promptAppeared(first)
        let stale = f.bus.beginWidgetAnswer(first.id)
        let original = try XCTUnwrap(f.model.library.panel(first.name))
        let restore = try interruptSave(f, panel: original)
        var warnings = [String]()
        f.bus.notify = { warnings.append($0) }
        f.model.choose(.decline, for: first)
        let pending = try XCTUnwrap(f.model.library.panel(first.name))
        XCTAssertTrue(f.model.stopPending(pending, host: hosts[0]))
        XCTAssertFalse(f.model.stopPending(pending, host: hosts[1]))
        XCTAssertEqual(warnings, [f.model.widgetStopExplanation])
        XCTAssertEqual(pending.access.denied, [hosts[0]])
        XCTAssertEqual(pending.access.pending, [hosts[1]])
        let second = try XCTUnwrap(f.model.prompt)
        XCTAssertEqual(second.host, hosts[1])
        f.model.promptAppeared(second)
        XCTAssertFalse(stale("always allow"))
        f.model.choose(.remember, for: first)
        XCTAssertEqual(f.model.prompt, second)
        XCTAssertThrowsError(try f.model.retryWidgetStops())
        f.model.choose(.remember, for: second)
        f.model.updatePrompt()
        XCTAssertNil(f.model.prompt)
        XCTAssertNil(f.bus.spokenPromptID)
        XCTAssertEqual(f.model.library.panel(first.name), pending)
        try restore()
        try f.model.retryWidgetStops()
        XCTAssertFalse(f.model.widgetStopsPending)
        XCTAssertNil(f.model.prompt)
        let saved = try RoomArchive(root: f.root, scope: "one").load()
        XCTAssertEqual(saved.panel(first.name), pending)
        XCTAssertTrue(try XCTUnwrap(f.model.archive).loadWidgetStops().isEmpty)
    }

    #if DEBUG
    @MainActor func testFailedSettingsRevocationStopsInFlightAccessAndSurvivesRemount() async throws {
        for approval in [WidgetAccess.Choice.revision, .remember] {
            let f = RoomFixture()
            defer { f.close() }
            let hosts = ["a.example.org", "b.example.org"]
            f.source["panel.htm"] = Data("<p>Weather</p>".utf8)
            for name in ["one", "two"] {
                _ = try await f.command(.save, ["name": name, "path": "panel.htm", "hosts": hosts])
                let panel = try XCTUnwrap(f.model.library.panel(name))
                for host in hosts {
                    try await f.model.setAccess(approval, panel: panel, host: host)
                }
            }
            let net = f.model.network
            net.holdBeforeLookup = true
            let first = try XCTUnwrap(f.model.library.panel("one"))
            let second = try XCTUnwrap(f.model.library.panel("two"))
            let page = UUID()
            let otherPage = UUID()
            var stopped = [UUID]()
            let address = "https://" + hosts[0] + "/sample"
            net.request(address, panel: first, page: page) { response in
                XCTAssertNil(response)
                stopped.append(page)
            }
            net.request(address, panel: second, page: otherPage) { response in
                XCTAssertNil(response)
                stopped.append(otherPage)
            }
            XCTAssertTrue(stopped.isEmpty)
            let restore = try interruptSave(f, panel: second)
            let authority = try XCTUnwrap(f.model.settingsAuthority)
            XCTAssertThrowsError(try f.model.setAccess(.decline, panel: first, host: hosts[0], displayed: authority))
            XCTAssertEqual(stopped, [page])
            XCTAssertFalse(net.permits(first))
            XCTAssertTrue(net.permits(second))
            let denied = try XCTUnwrap(f.model.library.panel("one"))
            XCTAssertTrue(f.model.stopPending(denied, host: hosts[0]))
            XCTAssertEqual(denied.access.allowed, [hosts[1]])
            XCTAssertTrue(net.permits(denied))
            var refused = 0
            for panel in [first, denied] {
                net.request(address, panel: panel, page: page) { response in
                    XCTAssertNil(response)
                    refused += 1
                }
            }
            XCTAssertEqual(refused, 2)
            XCTAssertThrowsError(try f.model.setAccess(.remember, panel: denied, host: hosts[0], displayed: authority))
            net.revoke(page: otherPage)
            XCTAssertEqual(stopped, [page, otherPage])
            try restore()
            let archive = try XCTUnwrap(f.model.archive)
            XCTAssertEqual(try archive.loadWidgetStops().count, 1)
            f.model.retry()
            XCTAssertEqual(f.model.library.panel(first.name), denied)
            XCTAssertEqual(f.model.library.panel(second.name), second)
            XCTAssertFalse(net.permits(first))
            XCTAssertNil(f.model.prompt)
            XCTAssertTrue(f.model.widgetStopsPending)
            try f.model.retryWidgetStops()
            XCTAssertFalse(f.model.widgetStopsPending)
            XCTAssertTrue(try archive.loadWidgetStops().isEmpty)
            XCTAssertEqual(try archive.load().panel(first.name), denied)
            XCTAssertThrowsError(try f.model.setAccess(.remember, panel: first, host: hosts[0],
                                                        displayed: f.model.settingsAuthority))
            try await f.model.setAccess(.remember, panel: denied, host: hosts[0])
            f.model.retry()
            XCTAssertEqual(f.model.library.panel(first.name)?.access.allowed, hosts)
        }
    }
    #endif

    @MainActor func testDeniedHostRemainsStoppedIfBothPrivateWritesFailAndEraseClearsFallback() async throws {
        let f = RoomFixture()
        defer { f.close() }
        let host = "clouds.example.org"
        f.source["card.htm"] = Data("<p>Rain</p>".utf8)
        _ = try await f.command(.save, ["name": "clouds", "path": "card.htm", "hosts": [host]])
        let initial = try XCTUnwrap(f.model.library.panel("clouds"))
        try await f.model.setAccess(.remember, panel: initial, host: host)
        let approved = try XCTUnwrap(f.model.library.panel("clouds"))
        let restore = try interruptSave(f, panel: approved)
        let record = f.root.appendingPathComponent("WidgetStops.plist")
        try FileManager.default.createDirectory(at: record, withIntermediateDirectories: false)
        try Data([0]).write(to: record.appendingPathComponent("block.fixture"))
        XCTAssertThrowsError(try f.model.setAccess(.decline, panel: approved, host: host,
                                                    displayed: f.model.settingsAuthority))
        let marker = "content.pendingWidgetStops"
        let keys = try XCTUnwrap(f.preferences.stringArray(forKey: marker))
        XCTAssertEqual(keys.count, 1)
        XCTAssertEqual(keys.first.flatMap { Data(base64Encoded: $0) }?.count, 32)
        XCTAssertFalse(keys.contains { $0.contains(host) || $0.contains(approved.access.revision.uuidString) })
        try FileManager.default.removeItem(at: record)
        try restore()
        f.model.retry()
        XCTAssertEqual(f.model.library.panel("clouds")?.access.denied, [host])
        XCTAssertFalse(f.model.network.permits(approved))
        XCTAssertNil(f.model.prompt)
        f.bus.discardOwner()
        try f.bus.eraseOwnerData()
        XCTAssertNil(f.preferences.object(forKey: marker))
        XCTAssertFalse(f.model.widgetStopsPending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.path))
    }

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

    @MainActor func testRegisteredMemoProtectsPlainTextAndDisconnectRetiresTheRoomBrief() async throws {
        let f = RoomFixture()
        defer { f.close() }
        let heading = "朝\n<花>"
        let accepted = heading + String(repeating: "森", count: 200 - heading.count)
        let input = "  朝\u{7}\r\n<花>\u{202e}" + String(repeating: "森", count: 201)
        let receipt = try await f.command(.pin, ["text": input])
        XCTAssertEqual(receipt["pinned"] as? String, accepted)
        XCTAssertEqual(f.bus.memo, accepted)
        try await f.assertRejected(.pin, [:])
        try await f.assertRejected(.pin, ["text": 42])
        f.model.retry()
        XCTAssertEqual(f.bus.memo, accepted)

        let brief = try XCTUnwrap(f.bus.commands[SpaceOperation.brief.rawValue])
        let pending = try await brief.prepare([:])
        defer { pending.finish() }
        XCTAssertTrue(pending.authorized)
        XCTAssertEqual(pending.payload["brief"] as? String, RoomDesign.brief)
        f.bus.link.status = .offline
        XCTAssertFalse(pending.authorized)
        try await f.assertRejected(.brief, [:])
        try await f.assertRejected(.pin, ["text": ""])
        f.bus.link.status = .ready
        XCTAssertFalse(pending.authorized)
        let current = try await f.command(.brief)
        XCTAssertEqual(current["brief"] as? String, RoomDesign.brief)
        XCTAssertEqual(f.bus.memo, accepted)
        let cleared = try await f.command(.pin, ["text": " \r\n\t "])
        XCTAssertEqual(cleared["pinned"] as? String, "")
        f.model.retry()
        XCTAssertTrue(f.bus.memo.isEmpty)
    }

    @MainActor func testRegisteredWordsApplyImmediatelyAndClearOnlyOneWidget() async throws {
        let f = RoomFixture()
        defer { f.close() }
        f.source["card.html"] = Data("<p>Local</p>".utf8)
        _ = try await f.command(.save, ["name": "sky", "path": "card.html", "words": ["former"]])
        _ = try await f.command(.save, ["name": "sea", "path": "card.html", "words": ["tide"]])
        XCTAssertEqual(f.bus.resolveWidget?("former"), "sky")
        let limit = String(repeating: "雲", count: 16)
        let tooLong = limit + "山"
        let input = ["  空 ", "", tooLong, "空", limit, "\t青\n", "red", "緑", "overflow"]
        let expected = ["空", limit, "青", "red", "緑"]
        let changed = try await f.command(.aliases, ["name": " SKY ", "words": input])
        XCTAssertEqual(changed["name"] as? String, "sky")
        XCTAssertEqual(changed["words"] as? [String], expected)
        XCTAssertEqual(f.bus.widgets.first { $0.name == "sky" }?.words, expected)
        for word in expected { XCTAssertEqual(f.bus.resolveWidget?(word), "sky") }
        for word in [tooLong, "former", "overflow"] { XCTAssertNil(f.bus.resolveWidget?(word)) }
        XCTAssertEqual(f.bus.resolveWidget?("tide"), "sea")

        try await f.assertRejected(.aliases, ["name": "sky"])
        try await f.assertRejected(.aliases, ["name": "sky", "words": "cloud"])
        try await f.assertRejected(.aliases, ["name": "sky", "words": ["cloud", 3] as [Any]])
        try await f.assertRejected(.aliases, ["name": "missing", "words": ["cloud"]])
        XCTAssertEqual(f.bus.resolveWidget?("青"), "sky")
        let cleared = try await f.command(.aliases, ["name": "sky", "words": [String]()])
        XCTAssertEqual(cleared["name"] as? String, "sky")
        XCTAssertEqual(cleared["words"] as? [String], [])
        for word in expected { XCTAssertNil(f.bus.resolveWidget?(word)) }
        XCTAssertEqual(f.bus.resolveWidget?("sky"), "sky")
        XCTAssertEqual(f.bus.resolveWidget?("tide"), "sea")
        f.model.retry()
        XCTAssertEqual(f.model.library.panel("sky")?.words, [])
        XCTAssertEqual(f.bus.resolveWidget?("tide"), "sea")
    }

    /// Use the registered content commands with RoomController's real
    /// display callbacks, including a hide while data is still arriving.
    @MainActor func testRegisteredHideTwiceRestoresScheduleAndKeepsDismissedCallCardClosed() async throws {
        let suite = "WidgetHide." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let noon = try XCTUnwrap(Calendar.autoupdatingCurrent.date(bySettingHour: 12, minute: 0, second: 0, of: .now))
        let model = MuseContent(root: root, defaults: defaults, now: { noon })
        let room = RoomController(defaults: defaults, installFeatures: { bus, _ in
            model.install(in: bus)
            RoomFixture.isolateContent(in: bus)
        })
        let bus = room.bus
        defer {
            bus.download = nil
            room.phaseChanged(.background, protectedData: true)
            bus.discardOwner()
            XCTAssertNoThrow(try bus.eraseOwnerData())
            defaults.removePersistentDomain(forName: suite)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        }
        room.foreground = true
        bus.link.owner = "widget-owner"
        bus.link.status = .ready
        bus.link.vaultAccess = .ready
        room.sync()
        let save = try XCTUnwrap(bus.commands["widget.save"])
        let show = try XCTUnwrap(bus.commands["widget.show"])
        let hide = try XCTUnwrap(bus.commands["widget.hide"])
        let refresh = try XCTUnwrap(bus.commands["widget.save_data"])
        let list = try XCTUnwrap(bus.commands["widget.list"])
        bus.download = { path, _ in
            if path == "agenda.html" { return Data("<p>Noon</p>".utf8) }
            return WidgetFixtureFile.zip([WidgetFixtureFile("index.html", "<p>Weather</p>")])
        }
        _ = try await save.run(["name": "agenda", "path": "agenda.html", "side": "right",
                                "from": "11:00", "to": "13:00"])
        _ = try await save.run(["name": "weather", "path": "weather.zip"])
        let original = model.library
        room.scheduleChanged()
        XCTAssertTrue(room.rightWidget)
        XCTAssertEqual(bus.selectedWidget, "agenda")
        @MainActor func hideTwice(inCall: Bool) async throws {
            for expected in [true, false] {
                let reply = try await hide.run([:])
                XCTAssertEqual(reply["hidden"] as? Bool, expected)
                XCTAssertNil(room.temporary)
                XCTAssertNil(room.temporaryDeadline)
                XCTAssertNil(room.secondary)
                XCTAssertEqual(bus.media.inCall, inCall)
                XCTAssertEqual(bus.panel, .chat)
                XCTAssertEqual(room.rightWidget, !inCall)
                XCTAssertEqual(bus.scheduledWidgetsBySide[.chat], "agenda")
                XCTAssertEqual(bus.selectedWidget, inCall ? nil : "agenda")
                let inventory = try await list.run([:])
                if inCall { XCTAssertTrue(inventory["showing"] is NSNull) }
                else { XCTAssertEqual(inventory["showing"] as? String, "agenda") }
            }
        }
        _ = try await show.run(["name": "weather", "seconds": 60])
        XCTAssertEqual(bus.panel, .widgets)
        XCTAssertEqual(bus.selectedWidget, "weather")
        let size = CGSize(width: 320, height: 640)
        let drag = RoomPageDrag(room: room, size: size, scrolling: false)
        try await hideTwice(inCall: false)
        drag.finish(room: room, size: size, movement: .next)
        XCTAssertEqual(bus.selectedWidget, "agenda")
        XCTAssertEqual(CardIndicator.entries(room).filter(\.selected).map(\.id), ["agenda"])
        bus.player = { AnyView(EmptyView()) }
        bus.spotlightMusic?(15)
        XCTAssertEqual(bus.selectedWidget, NativeCard.player)
        try await hideTwice(inCall: false)
        XCTAssertEqual(model.library, original)

        let captions = [RoomLine(id: "line", speaker: .muse, text: "Forecast")]
        bus.link.activeChat = "Main"
        bus.lines = captions
        bus.media.phase = .listen
        room.sync()
        let during = try await show.run(["name": "weather"])
        XCTAssertEqual(during["seconds"] as? Int, 30)
        XCTAssertEqual(room.secondary, "weather")
        let staleClose = room.closeAction(for: "weather")
        let updated = Data("[1]".utf8)
        bus.download = { _, _ in
            try await hideTwice(inCall: true)
            return updated
        }
        let receipt = try await refresh.run(["name": "weather", "path": "update.json"])
        XCTAssertEqual(receipt["shown_in_call"] as? Bool, false)
        room.reconcileDeck()
        room.sync()
        XCTAssertNil(bus.selectedWidget)
        XCTAssertNil(room.secondary)
        XCTAssertEqual(bus.lines, captions)
        XCTAssertEqual(bus.link.activeChat, "Main")
        XCTAssertTrue(bus.media.inCall)
        _ = try await show.run(["name": "agenda"])
        XCTAssertEqual(room.secondary, "agenda")
        _ = try await show.run(["name": "weather"])
        let deadline = try XCTUnwrap(room.temporaryDeadline)
        staleClose()
        XCTAssertEqual(room.secondary, "weather")
        XCTAssertEqual(room.temporaryDeadline, deadline)
        try await hideTwice(inCall: true)
        bus.media.phase = .idle
        room.sync()
        room.finishedActivity(deferred: false)
        XCTAssertEqual(bus.selectedWidget, "agenda")
        XCTAssertTrue(room.rightWidget)
        XCTAssertEqual(model.library.panel("agenda"), original.panel("agenda"))
        let weather = try XCTUnwrap(model.library.panel("weather"))
        let archive = try XCTUnwrap(model.archive)
        XCTAssertEqual(try WidgetSite.open(at: archive.file(weather.asset)).files["data.json"], updated)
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
    func testLegacyHostListPromptsForEachExactDestinationAndStaleAnswersCannotTransfer() async throws {
        let f = RoomFixture()
        defer { f.close() }
        let hosts = ["a.example.org", "b.example.org", "c.example.org"]
        f.source["card.htm"] = Data("<p>morning</p>".utf8)
        var request: RoomCommand.Object = ["name": "view", "path": "card.htm",
            "hosts": " https://c.example.org/data, A.Example.ORG., b.example.org, a.example.org "]
        let receipt = try await f.command(.save, request)
        let result = try XCTUnwrap(receipt["hosts"] as? RoomCommand.Object)
        XCTAssertEqual(result["pending"] as? [String], hosts)
        let first = try XCTUnwrap(f.model.prompt)
        XCTAssertEqual(first.host, hosts[0])
        f.model.promptAppeared(first)
        let answer = f.bus.beginWidgetAnswer(first.id)
        f.model.choose(.remember, for: first)
        let second = try XCTUnwrap(f.model.prompt)
        XCTAssertEqual(second.host, hosts[1])
        XCTAssertNotEqual(first.id, second.id)
        f.model.promptAppeared(second)
        XCTAssertFalse(answer("yes"))
        f.model.choose(.remember, for: first)
        XCTAssertEqual(f.model.library.panel("view")?.access.allowed, [hosts[0]])
        f.model.later(second)
        let third = try XCTUnwrap(f.model.prompt)
        XCTAssertEqual(third.host, hosts[2])
        f.model.promptAppeared(third)
        f.model.choose(.decline, for: third)
        XCTAssertNil(f.model.prompt)
        let panel = try XCTUnwrap(f.model.library.panel("view"))
        XCTAssertEqual(panel.access.pending, [hosts[1]])
        XCTAssertEqual(panel.access.denied, [hosts[2]])
        XCTAssertThrowsError(try f.model.setAccess(.remember, panel: panel, host: "extra.example.org",
                                                   displayed: f.model.settingsAuthority))
        request["hosts"] = hosts
        _ = try await f.command(.save, request)
        let fresh = try XCTUnwrap(f.model.prompt)
        XCTAssertEqual(fresh.host, hosts[1])
        XCTAssertNotEqual(fresh.revision, second.revision)
        f.model.promptAppeared(fresh)
        f.model.choose(.remember, for: second)
        XCTAssertEqual(f.model.library.panel("view")?.access.pending, [hosts[1]])
        f.model.choose(.revision, for: fresh)
        XCTAssertEqual(f.model.library.panel("view")?.access.allowed, [hosts[0], hosts[1]])
        XCTAssertEqual(f.model.library.panel("view")?.access.denied, [hosts[2]])
        for value in ["a.example.org,box.local", (1...9).map { "a\($0).example.org" }.joined(separator: ",")] {
            let saved = f.model.library
            request["hosts"] = value
            do { _ = try await f.command(.save, request); XCTFail("Invalid hosts accepted") }
            catch is RoomFailure { }
            XCTAssertEqual(f.model.library, saved)
        }
    }

    @MainActor
    func testDecisionsAndAliasesDuringDataRefreshSurviveInterruptedNextSave() async throws {
        let f = RoomFixture()
        defer { f.close() }
        let hosts = ["a.example.org", "b.example.org", "c.example.org"]
        f.source["panel.zip"] = WidgetFixtureFile.zip([WidgetFixtureFile("index.html", "<p>weather</p>")])
        _ = try await f.command(.save, ["name": "daily", "path": "panel.zip", "hosts": hosts,
                                        "from": "6:00", "to": "7:00", "side": "right", "words": ["朝"]])
        let first = try XCTUnwrap(f.model.library.panel("daily"))
        let authority = try XCTUnwrap(f.model.settingsAuthority)
        let model = f.model
        f.bus.download = { _, _ in
            // All three menus refer to the same displayed snapshot.
            try model.setAccess(.remember, panel: first, host: hosts[0], displayed: authority)
            try model.setAccess(.decline, panel: first, host: hosts[1], displayed: authority)
            try model.setAccess(.revision, panel: first, host: hosts[2], displayed: authority)
            try model.commit { try $0.edit("daily") { $0.words = ["天気", "朝"] } }
            return Data(#"["rain"]"#.utf8)
        }
        _ = try await f.command(.refresh, ["name": "daily", "path": "latest.json"])
        let fresh = try XCTUnwrap(f.model.library.panel("daily"))
        XCTAssertNotEqual(fresh.asset.id, first.asset.id)
        XCTAssertEqual(fresh.access.revision, first.access.revision)
        XCTAssertEqual(fresh.access.allowed, [hosts[0], hosts[2]])
        XCTAssertEqual(fresh.access.denied, [hosts[1]])
        XCTAssertEqual(fresh.window, first.window)
        XCTAssertEqual(fresh.layout, first.layout)
        XCTAssertEqual(fresh.words, ["天気", "朝"])
        let store = try XCTUnwrap(f.model.archive)
        let partial = try store.stage(Data([1, 2, 3]), as: UUID())
        f.model.retry()
        XCTAssertEqual(f.model.library.panel("daily"), fresh)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertEqual(f.bus.resolveWidget?("天気"), "daily")
        XCTAssertFalse(f.model.network.permits(first))
        XCTAssertTrue(f.model.network.permits(fresh))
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

    @MainActor func testRegisteredNoticeListReportsBothWindowsAndRemovalKeepsTheWidget() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let morning = try XCTUnwrap(calendar.date(from: DateComponents(year: 2028, month: 5, day: 12, hour: 7)))
        let f = RoomFixture(now: { morning })
        defer { f.close() }
        f.source["plan.html"] = Data("<p>Plan</p>".utf8)
        _ = try await f.command(.save, ["name": "daily", "path": "plan.html", "from": "09:15", "to": "12:15"])
        let widget = try XCTUnwrap(f.model.library.panel("daily"))
        _ = try await f.command(.schedule, ["name": "Weekly", "time": "23:45", "until": "1:05",
            "days": "TUE, monday Tuesday", "request": "  Next day  ", "side": "right", "size": "full"])
        _ = try await f.command(.schedule, ["name": "daily", "time": "9:15", "request": "朝の予定"])
        try await f.assertRejected(.schedule, ["name": "daily", "time": "09:15", "until": "09:15", "request": "x"])
        try await f.assertRejected(.cancel, ["name": "absent"])
        f.model.retry()
        let daily = ["name": "daily", "time": "09:15", "until": "12:15", "days": "",
                     "side": "left", "size": "card", "request": "朝の予定"]
        let weekly = ["name": "weekly", "time": "23:45", "until": "01:05", "days": "mon,tue",
                      "side": "right", "size": "full", "request": "Next day"]
        let result = try await f.command(.notices)
        let rows = try XCTUnwrap(result["notices"] as? [[String: String]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.contains(daily))
        XCTAssertTrue(rows.contains(weekly))
        let removed = try await f.command(.cancel, ["name": " DAILY "])
        XCTAssertEqual(removed["removed"] as? String, "daily")
        let remaining = try await f.command(.notices)
        XCTAssertEqual(remaining["notices"] as? [[String: String]], [weekly])
        try await f.assertRejected(.cancel, ["name": "daily"])
        _ = try await f.command(.cancel, ["name": "weekly"])
        f.model.retry()
        let empty = try await f.command(.notices)
        XCTAssertEqual(empty["notices"] as? [[String: String]], [])
        XCTAssertEqual(f.model.library.panel("daily"), widget)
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
