#if os(iOS)
import Foundation
import CryptoKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

enum LinkOwnerStore {
    static func scope(_ account: LinkAccount) throws -> String {
        guard let vm = account.boundVM else { throw LinkFailure.unavailable }
        let bytes = Data((account.owner.uuidString + "/" + vm).utf8)
        return LinkWire.url64(Data(SHA256.hash(data: bytes)))
    }

    @MainActor static func folder(_ scope: String) throws -> URL {
        guard (try? LinkWire.binary(scope, length: 32)) != nil else { throw LinkFailure.invalid }
        return try LinkVault.folder("LinkOwner/" + scope)
    }

    @MainActor static func clear() throws {
        let directory = try LinkVault.folder("LinkOwner")
        try FileManager.default.removeItem(at: directory)
    }

    static func space(_ bytes: Int, at url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let free = values.volumeAvailableCapacityForImportantUsage else { return false }
        return free >= Int64(bytes) + 32 * 1024 * 1024
    }
}

/// Each committed index points at unique immutable files. A failed or interrupted
/// transfer cannot replace a working still or movie with partial data.
@MainActor final class LinkAvatar {
    private struct Entry: Codable {
        let path: String
        let filename: String
        let revision: Int?
        let etag: String?
    }
    private let folder: URL
    private let index: URL
    private var entries = [String: Entry]()
    private weak var bus: RoomBus?
    private let scope: String
    private var mux: LinkMultiplexer?
    private var running: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var failures = 0
    private var lastCheck = Date.distantPast
    private var after = Date.distantPast
    private var night = false
    private var phase = RoomPhase.idle

    init(bus: RoomBus, scope: String) throws {
        self.scope = scope
        self.bus = bus
        folder = try LinkVault.folder("LinkOwner/" + scope + "/Identity")
        index = folder.appendingPathComponent("assets.json")
        if let data = try? Data(contentsOf: index),
           let cached = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = cached.filter { _, file in
                !file.filename.contains("/") && !file.filename.contains("..") && LinkPaths.avatar(file.path)
            }
        }
        let keep = Set(entries.values.map(\.filename) + [index.lastPathComponent])
        if let previous = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            for file in previous where !keep.contains(file.lastPathComponent) {
                try? FileManager.default.removeItem(at: file)
            }
        }
        night = bus.conditions.night
        phase = bus.conditions.phase
        show()
    }

    func stop() {
        running?.cancel()
        running = nil
        timer?.cancel()
        timer = nil
        mux = nil
    }

    func connect(_ connection: LinkMultiplexer) {
        stop()
        mux = connection
        refresh(force: false)
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self else { return }
                let frequency: TimeInterval = self.bus?.conditions.inCall == true ? 30 : 300
                if Date().timeIntervalSince(self.lastCheck) >= frequency { self.refresh(force: false) }
            }
        }
    }

    func update(_ conditions: RoomConditions) {
        let changed = night != conditions.night
        let finished = phase != .idle && conditions.phase == .idle
        night = conditions.night
        phase = conditions.phase
        show()
        if changed || (finished && Date().timeIntervalSince(lastCheck) > 30) { refresh(force: false) }
    }

    private func available(_ name: String) -> URL? {
        for key in [night ? "d" : "l", night ? "l" : "d"] {
            if let entry = entries[key + name] {
                let file = folder.appendingPathComponent(entry.filename)
                if FileManager.default.fileExists(atPath: file.path) { return file }
            }
        }
        return nil
    }

    private func show() {
        guard let bus, bus.link.owner == scope else { return }
        let state: String
        switch phase {
        case .connect, .incoming: state = "waking"
        case .think: state = "working"
        case .wait: state = "waiting_for_subagents"
        default: state = "idle"
        }
        let still = available("still")
        let movie = available(state) ?? available("idle")
        if bus.link.avatar != still { bus.link.avatar = still }
        if bus.link.avatarVideo != movie { bus.link.avatarVideo = movie }
    }

    private func stillCurrent(_ link: LinkMultiplexer) -> Bool {
        !Task.isCancelled && mux === link && !link.closed && bus?.link.owner == scope && bus?.conditions.foreground == true
    }

    func refresh(force: Bool) {
        guard let link = mux, running == nil, stillCurrent(link), force || Date() >= after else { return }
        let selected = night
        lastCheck = Date()
        running = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.mux === link {
                    self.running = nil
                    if self.night != selected { self.refresh(force: false) }
                }
            }
            do {
                let response = try await link.request(LinkRequest("/api/gadget/identity", service: .gadget))
                let plan = try LinkAvatarPlan(response.checked(), night: selected, target: 1024)
                var failed = false
                for asset in plan.assets {
                    guard self.stillCurrent(link) else { return }
                    do { try await self.load(asset, revision: plan.revision, dark: selected, link: link) }
                    catch { failed = true }
                }
                if failed { throw LinkFailure.invalid }
                self.failures = 0
                self.after = .distantPast
            } catch {
                guard self.stillCurrent(link) else { return }
                self.failures = min(6, self.failures + 1)
                self.after = Date().addingTimeInterval(min(900, 15 * pow(2, Double(self.failures))))
            }
        }
    }

    private func load(_ asset: LinkAvatarPlan.Asset, revision: Int?, dark: Bool, link: LinkMultiplexer) async throws {
        let key = (dark ? "d" : "l") + asset.name
        let previous = entries[key]
        let existing = previous.flatMap { item -> Entry? in
            item.path == asset.path && FileManager.default.fileExists(atPath: folder.appendingPathComponent(item.filename).path)
                ? item : nil
        }
        if revision != nil, existing?.revision == revision { return }
        let transfer = LinkFileTransfer(mux: link, available: { [folder] in LinkOwnerStore.space($0, at: folder) },
                                        current: { [weak self] in self?.stillCurrent(link) == true })
        let result = try await transfer.fetch(asset.path, service: .gadget, cap: asset.cap, cached: existing?.etag)
        guard stillCurrent(link) else { throw LinkFailure.closed }
        let filename: String
        if result.unchanged, let existing {
            filename = existing.filename
        } else {
            filename = UUID().uuidString + (asset.video ? ".mp4" : ".image")
            let new = folder.appendingPathComponent(filename)
            do {
                try result.data.write(to: new, options: [.atomic, .completeFileProtection])
                if asset.video { try await Self.validateMovie(new, data: result.data) }
                else { try await Self.validateImage(result.data) }
                guard stillCurrent(link) else { throw LinkFailure.closed }
            } catch {
                try? FileManager.default.removeItem(at: new)
                throw error
            }
        }
        var next = entries
        next[key] = Entry(path: asset.path, filename: filename, revision: revision, etag: result.tag)
        try JSONEncoder().encode(next).write(to: index, options: [.atomic, .completeFileProtection])
        entries = next
        show()
        if let old = previous?.filename, old != filename {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(old))
        }
    }

    private nonisolated static func validateImage(_ data: Data) async throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let type = CGImageSourceGetType(source),
              [UTType.png.identifier, UTType.jpeg.identifier, UTType.webP.identifier, UTType.heic.identifier]
                .contains(type as String),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...4096).contains(width), (1...4096).contains(height),
              CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil
        else { throw LinkFailure.invalid }
    }

    private nonisolated static func validateMovie(_ url: URL, data: Data) async throws {
        guard data.count >= 16, Data(data[4..<8]) == Data("ftyp".utf8) else { throw LinkFailure.invalid }
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        guard try await asset.load(.isPlayable) else { throw LinkFailure.invalid }
        let duration = try await asset.load(.duration).seconds
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard duration.isFinite, duration > 0, duration <= 300, tracks.count == 1,
              let track = tracks.first else { throw LinkFailure.invalid }
        let size = try await track.load(.naturalSize)
        guard size.width > 0, size.height > 0, size.width <= 4096, size.height <= 4096 else {
            throw LinkFailure.invalid
        }
    }
}
#endif
