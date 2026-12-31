#if os(iOS)
import Foundation

enum RoomSlot: Equatable {
    case day, night, action(String)
    var key: String {
        switch self {
        case .day: return "day"
        case .night: return "night"
        case .action(let name): return "action/" + name
        }
    }
    var reaction: String? {
        if case let .action(name) = self { return name }
        return nil
    }
}

extension MuseContent {
    func run(_ operation: SpaceOperation, _ fields: RoomCommand.Object) async throws -> RoomCommand.Object {
        let bus = try requireActive(remote: true)
        guard let descriptor = bus.commands[operation.rawValue], LinkCommands.accepts(descriptor, args: fields) else {
            throw RoomFailure("Invalid content arguments")
        }
        switch operation {
        case .brief:
            return ["brief": RoomDesign.brief]
        case .background, .add:
            let path = try SpaceInput.string(fields["path"])
            let slot: RoomSlot
            if operation == .background {
                slot = try SpaceInput.option(fields["time"], ["day", "night"]) == "day" ? .day : .night
            } else { slot = .action(try SpaceInput.action(fields["name"])) }
            let asset = try await receive(slot, source: .link(path))
            guard let shape = asset.pixels else { throw SpaceInput.unsupported }
            var values: RoomCommand.Object = ["saved": slot.reaction ?? slot.key, "bytes": asset.bytes,
                                              "width": shape.width, "height": shape.height]
            if operation == .background {
                values["kind"] = asset.kind.rawValue
                values["shown_now"] = displayedScene == asset && !bus.media.video && !bus.browserVisible
                values["screen"] = RoomDesign.screen
            }
            return values
        case .clear:
            let target = try SpaceInput.option(fields["time"], ["all", "day", "night"])
            try clear(target)
            return ["removed": target, "scene": library.day == nil && library.night == nil ? "avatar" : "kept"]
        case .play:
            let requested = try SpaceInput.name(fields["name"])
            let key = try SpaceInput.action(requested)
            guard let asset = library.action(named: key, dark: bus.conditions.night) else {
                throw RoomFailure("Unknown action. Check scene.list")
            }
            try play(asset)
            var payload: RoomCommand.Object = ["playing": requested, "plays": "once"]
            if let seconds = asset.duration { payload["seconds"] = (seconds * 10).rounded() / 10 }
            return payload
        case .inventory:
            let night = CabinLight.automatic.night(at: now())
            return ["scene": library.background(dark: night)?.kind.rawValue ?? "avatar",
                    "day": library.day != nil, "night": library.night != nil, "now": night ? "night" : "day",
                    "actions": library.actions.keys.sorted()]
        case .forget:
            return ["removed": try forgetAction(SpaceInput.action(fields["name"]))]
        case .pin:
            try pin(SpaceInput.string(fields["text"]))
            return ["pinned": library.memo]
        case .save:
            return try await savePanel(fields)
        case .refresh:
            return try await updateData(fields)
        case .show:
            let name = try SpaceInput.name(fields["name"])
            let seconds = try SpaceInput.duration(fields, call: bus.media.inCall)
            if library.panel(name) == nil {
                guard name == "music_player" else { throw RoomFailure("Widget not found") }
                guard bus.player != nil else { throw RoomFailure("Enable an available music player on this iPad") }
            }
            guard bus.showWidget(name, seconds) else { throw RoomFailure("Widget display busy") }
            return ["showing": name, "seconds": seconds]
        case .hide:
            return ["hidden": bus.hideWidget()]
        case .panels:
            var result: RoomCommand.Object = ["widgets": library.panels.map(\.entry),
                "size": try CardLayout([:]).canvas, "built_in": bus.player == nil ? [] : ["music_player"]]
            let showing: String?
            if bus.selectedWidget == NativeCard.player { showing = "music_player" }
            else { showing = bus.selectedWidget.flatMap { library.panel($0)?.name } }
            result["showing"] = showing as Any? ?? NSNull()
            return result
        case .aliases:
            let name = try SpaceInput.name(fields["name"])
            let words = try SpaceInput.words(fields["words"])
            try commit { try $0.edit(name) { $0.words = words } }
            return ["name": name, "words": words]
        case .delete:
            return ["removed": try deleteWidget(SpaceInput.name(fields["name"]))]
        case .schedule:
            let item = try PanelNotice(fields, at: now())
            try commit { try $0.put(item) }
            tick()
            return item.receipt
        case .notices:
            return ["notices": library.notices.sorted { $0.name < $1.name }.map(\.summary)]
        case .cancel:
            let name = try SpaceInput.name(fields["name"])
            try cancelNotice(name)
            return ["removed": name]
        }
    }

    func clear(_ selection: String) throws {
        try commit { $0.clearBackground(selection) }
        if selection != "night" { cancelTransfer(matching: RoomSlot.day.key) }
        if selection != "day" { cancelTransfer(matching: RoomSlot.night.key) }
    }

    @discardableResult
    func forgetAction(_ name: String) throws -> Bool {
        let removed = library.actions[name] != nil
        try commit { $0.actions[name] = nil }
        cancelTransfer(matching: RoomSlot.action(name).key)
        return removed
    }

    @discardableResult
    func deleteWidget(_ name: String) throws -> Bool {
        let removed = library.panel(name) != nil
        try commit { $0.panels.removeAll { $0.name == name } }
        cancelTransfer(matching: "widget/" + name)
        if removed && bus?.selectedWidget == name { _ = bus?.hideWidget() }
        return removed
    }

    func cancelNotice(_ name: String) throws {
        try commit { try $0.removeNotice(name) }
        tick()
    }

    enum Source {
        case link(String), picker(URL)
        var remote: Bool { if case .link = self { return true }; return false }
        func ext() throws -> String {
            switch self {
            case .link(let path): return try SpaceInput.suffix(path)
            case .picker(let url):
                guard url.isFileURL else { throw SpaceInput.unsupported }
                return url.pathExtension.lowercased()
            }
        }
    }

    private func read(_ source: Source, token: Transfer, limit: Int) async throws -> Data {
        try verify(token)
        let data: Data
        switch source {
        case .picker(let url): data = try await RoomPictures.imported(url, limit: limit)
        case .link(let path):
            guard let download = bus?.download else { throw RoomFailure("File service unavailable") }
            do { data = try await download(path, limit) }
            catch let failure as RoomFailure { throw failure }
            catch { throw RoomFailure("Incomplete file transfer") }
        }
        try verify(token)
        try SpaceInput.checkSize(data, max: limit)
        try token.archive.checkRoom(for: data.count)
        return data
    }

    @discardableResult
    func receive(_ slot: RoomSlot, source: Source) async throws -> RoomAsset {
        _ = try requireActive(remote: source.remote)
        let ext = try source.ext()
        if let name = slot.reaction {
            guard try SpaceInput.action(name) == name else { throw RoomFailure("Invalid action name") }
            try library.checkAction(name)
        }
        // Decline unsupported formats before reserving the slot, accessing
        // the selected file or requesting any bytes from the workspace.
        let limit = try SpaceInput.limit(for: ext, widget: false, action: slot.reaction != nil)
        let token = try begin(slot: slot.key, remote: source.remote)
        defer { finish(token) }
        let data = try await read(source, token: token, limit: limit)
        let asset: RoomAsset
        let id: UUID
        if SpaceInput.imageFormats.contains(ext) {
            asset = try await RoomPictures.inspectImage(data, ext: ext, panorama: true)
            try verify(token)
            id = asset.id
            _ = try token.archive.stage(data, as: id)
        } else {
            id = UUID()
            let url = try token.archive.stage(data, as: id, movie: true)
            do { asset = try await RoomPictures.inspectVideo(url, bytes: data, id: id) }
            catch {
                token.archive.discard(id)
                throw error
            }
        }
        defer { token.archive.discard(id) }
        try verify(token)
        try commit { library in
            if let name = slot.reaction { try library.putAction(asset, as: name) }
            else { library.setBackground(asset, nightOnly: slot == .night) }
        }
        return asset
    }

    private nonisolated static func preparePanel(_ data: Data, ext: String) async throws -> (RoomAsset, Data) {
        if SpaceInput.imageFormats.contains(ext) {
            let image = try await RoomPictures.inspectImage(data, ext: ext, panorama: false)
            return (image, data)
        }
        let site = try ext == "zip" ? WidgetSite(zip: data) : WidgetSite(html: data)
        let asset = RoomAsset(ext == "zip" ? .zip : .html, bytes: data.count, files: site.files.count)
        return (asset, try site.payload())
    }

    private func savePanel(_ fields: RoomCommand.Object) async throws -> RoomCommand.Object {
        let name = try SpaceInput.name(fields["name"])
        let path = try SpaceInput.string(fields["path"])
        let ext = try SpaceInput.suffix(path)
        let limit = try SpaceInput.limit(for: ext, widget: true)
        let window = try RoomSpan.window(fields)
        let layout = try CardLayout(fields)
        let hosts = try WidgetHost.parse(fields["hosts"])
        let words = try fields["words"].map { try SpaceInput.words($0) }
        guard hosts.isEmpty || !SpaceInput.imageFormats.contains(ext) else {
            throw RoomFailure("Pictures cannot request network access")
        }
        try library.checkPanel(name)
        let token = try begin(slot: "widget/" + name, remote: true)
        defer { finish(token) }
        let data = try await read(.link(path), token: token, limit: limit)
        let (asset, file) = try await Self.preparePanel(data, ext: ext)
        try verify(token)
        let previous = library.panel(name)
        let panel = SavedPanel(name: name, asset: asset, layout: layout, window: window,
                               words: words ?? previous?.words ?? [],
                               access: WidgetAccess(requesting: hosts, replacing: previous?.access))
        _ = try token.archive.stage(file, as: asset.id)
        defer { token.archive.discard(asset.id) }
        try commit { try $0.put(panel) }
        return panel.receipt(inCall: showOnUpdate(panel))
    }

    private nonisolated static func refreshSite(_ url: URL, with data: Data) async throws -> (Data, Int) {
        let updated = try WidgetSite.open(at: url).replacingData(data)
        return (try updated.payload(), updated.files.count)
    }

    private func updateData(_ fields: RoomCommand.Object) async throws -> RoomCommand.Object {
        let name = try SpaceInput.name(fields["name"])
        let path = try SpaceInput.string(fields["path"])
        guard try SpaceInput.suffix(path) == "json" else { throw RoomFailure("Use a .json file") }
        guard let original = library.panel(name), original.asset.kind == .zip else {
            throw RoomFailure("A saved ZIP widget is required")
        }
        let token = try begin(slot: "widget/" + name, remote: true)
        defer { finish(token) }
        let data = try await read(.link(path), token: token, limit: 256 * 1024)
        let url = token.archive.file(original.asset)
        let (payload, count) = try await Self.refreshSite(url, with: data)
        try verify(token)
        let asset = RoomAsset(.zip, bytes: original.asset.bytes, files: count)
        _ = try token.archive.stage(payload, as: asset.id)
        defer { token.archive.discard(asset.id) }
        try commit { library in
            try library.edit(name, revision: original.access.revision) { panel in panel.asset = asset }
        }
        return ["saved": name + "/data.json", "bytes": data.count, "shown_in_call": showOnUpdate(original)]
    }

    private func showOnUpdate(_ panel: SavedPanel) -> Bool {
        guard let bus, bus.media.inCall else { return false }
        let time = RoomMinute(at: now())
        if let window = panel.window, !window.contains(time) { return false }
        if let notice = library.notices.first(where: { $0.name == panel.name }), !notice.span.contains(time) {
            return false
        }
        // Refreshing an already displayed panel updates its contents in place.
        // Preserve that panel's original deadline even when a different save finishes.
        if let showing = bus.selectedWidget { return showing == panel.name }
        return (bus.showWidgetOnUpdate ?? bus.showWidget)(panel.name, 30)
    }
}
#endif
