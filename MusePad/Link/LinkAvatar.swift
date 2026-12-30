#if os(iOS)
import Foundation
import CryptoKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// A pending image is different from a failed download. This is an ephemeral
/// indication for one mounted owner, never evidence that a file can be used.
struct LinkAvatarSync: Equatable {
    enum Phase: CaseIterable, Equatable { case loading, notSet, failed }
    let owner: String
    let phase: Phase

    /// A missing image can mean the owner has not finished creating it.
    /// A malformed destination or a refused transfer is a load failure.
    static func noImage(in response: LinkObject) -> Bool {
        guard let result = response["result"] as? LinkObject else { return false }
        guard let raw = result["avatar"], !(raw is NSNull) else { return true }
        guard let avatar = raw as? LinkObject else { return false }
        guard let image = avatar["image"], !(image is NSNull) else { return true }
        guard let slots = image as? LinkObject else { return false }
        return ["light", "dark"].allSatisfy { slots[$0] == nil || slots[$0] is NSNull }
    }
}

extension RoomLinkState {
    var pendingAvatar: LinkAvatarSync.Phase? {
        guard let avatarSync, verifiedMediaOwner == avatarSync.owner,
              avatar == nil, avatarVideo == nil else { return nil }
        return avatarSync.phase
    }
}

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

    @MainActor static func clear(in container: URL = .applicationSupportDirectory) throws {
        try LinkVault.removeIfPresent(container.appendingPathComponent("LinkOwner", isDirectory: true))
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
    private let directory: @MainActor (String) throws -> URL
    private let readIndex: @MainActor (URL) throws -> Data
    private let instant: @MainActor () -> ContinuousClock.Instant
    private var folder: URL?
    private var catalog: LinkAvatarCatalog
    private var cadence: LinkAvatarCadence
    private weak var bus: RoomBus?
    private let scope: String
    private var mux: LinkMultiplexer?
    private var running: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var night = false
    private var phase = RoomPhase.idle

    init?(bus: RoomBus, scope: String,
          directory: @escaping @MainActor (String) throws -> URL = { try LinkVault.folder($0) },
          readIndex: @escaping @MainActor (URL) throws -> Data = { try Data(contentsOf: $0) },
          instant: @escaping @MainActor () -> ContinuousClock.Instant = { .now }) {
        guard bus.link.verifiedMediaOwner == scope, (try? LinkWire.binary(scope, length: 32)) != nil else {
            return nil
        }
        self.scope = scope
        self.bus = bus
        self.directory = directory
        self.readIndex = readIndex
        self.instant = instant
        cadence = LinkAvatarCadence(owner: scope)
        catalog = LinkAvatarCatalog(owner: scope)
        night = bus.conditions.night
        phase = bus.conditions.phase
        do { try restore() }
        catch {
            indicate(.failed)
            startTimer()
        }
    }

    private func indicate(_ phase: LinkAvatarSync.Phase?) {
        guard let bus, bus.link.verifiedMediaOwner == scope else { return }
        let next = phase.map { LinkAvatarSync(owner: scope, phase: $0) }
        if bus.link.avatarSync != next { bus.link.avatarSync = next }
    }

    /// A protected file that exists but cannot be read must never be treated
    /// as a fresh installation. Commit this mount only after the full read.
    private func restore() throws {
        guard bus?.link.verifiedMediaOwner == scope else { throw LinkFailure.closed }
        let root = try directory("LinkOwner/" + scope + "/Identity")
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
        let index = root.appendingPathComponent("assets.json")
        let data = names.contains(index.lastPathComponent) ? try readIndex(index) : nil
        let restored = LinkAvatarCatalog(owner: scope, data: data, exists: names.contains)
        guard bus?.link.verifiedMediaOwner == scope else { throw LinkFailure.closed }
        folder = root
        catalog = restored
        show()
    }

    var checking: Bool { running != nil }

    func stop() {
        if running != nil { indicate(nil) }
        cadence.stop()
        running?.cancel()
        running = nil
        timer?.cancel()
        timer = nil
        mux = nil
    }

    func connect(_ connection: LinkMultiplexer) {
        stop()
        guard bus?.link.verifiedMediaOwner == scope else { return }
        mux = connection
        check(.connection)
        startTimer()
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.check(.periodic)
            }
        }
    }

    func update(_ conditions: RoomConditions) {
        let changed = night != conditions.night
        let finished = phase != .idle && conditions.phase == .idle
        night = conditions.night
        phase = conditions.phase
        if folder == nil, conditions.foreground, bus?.link.verifiedMediaOwner == scope { startTimer() }
        show()
        if changed { check(.theme) }
        else if finished { check(.activity) }
    }

    private func exists(_ filename: String) -> Bool {
        guard let folder else { return false }
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent(filename).path)
    }

    private func show() {
        guard let bus, bus.link.verifiedMediaOwner == scope, let folder else { return }
        let state: String
        switch phase {
        case .connect, .incoming: state = "waking"
        case .think: state = "working"
        case .wait: state = "waiting_for_subagents"
        default: state = "idle"
        }
        let visible = catalog.display(night: night, variant: state, exists: exists)
        var updated = bus.link
        updated.avatar = visible.still.map { folder.appendingPathComponent($0) }
        updated.avatarVideo = visible.movie.map { folder.appendingPathComponent($0) }
        if updated.avatar != nil { updated.avatarSync = nil }
        if bus.link != updated { bus.link = updated }
    }

    func refresh(force: Bool) { check(force ? .manual : .periodic) }

    private func check(_ reason: LinkAvatarCadence.Reason) {
        guard running == nil, let bus, bus.conditions.foreground,
              folder == nil || mux?.closed == false,
              let request = cadence.begin(reason, owner: bus.link.verifiedMediaOwner,
                                          inCall: bus.conditions.inCall, now: instant()) else { return }
        if folder == nil {
            do { try restore() }
            catch {
                indicate(.failed)
                cadence.finish(request, success: false, now: instant())
                return
            }
        }
        // Offline recovery is local only. A timer must not wake a sleeping VM.
        guard let link = mux, !link.closed, bus.link.status == .ready, !bus.link.suspended else {
            cadence.finish(request, success: true, now: instant())
            if mux == nil { timer?.cancel(); timer = nil }
            return
        }
        let selected = night
        if bus.link.avatar == nil { indicate(.loading) }
        let current = { [weak self, weak link] in
            guard let self, let link else { return false }
            return !Task.isCancelled && self.cadence.active == request && self.mux === link &&
                !link.closed && self.bus?.link.verifiedMediaOwner == self.scope &&
                self.bus?.link.status == .ready && self.bus?.link.suspended == false && self.night == selected &&
                self.bus?.conditions.foreground == true
        }
        running = Task { @MainActor [weak self] in
            guard let self else { return }
            var success = false
            var outcome: LinkAvatarSync.Phase? = .failed
            defer {
                if self.cadence.active == request {
                    if current(), self.bus?.link.avatar == nil { self.indicate(outcome) }
                    else { self.indicate(nil) }
                    self.running = nil
                    if self.night != selected {
                        self.cadence.stop()
                        self.check(.theme)
                    } else {
                        self.cadence.finish(request, success: success, now: self.instant())
                    }
                }
            }
            do {
                let identity = LinkRequest("/api/gadget/identity", service: .gadget)
                let response = try await link.request(identity, authorized: current)
                guard current() else { return }
                let result = try response.checked()
                let plan = try LinkAvatarPlan(result, night: selected, target: 1024)
                let other = try LinkAvatarPlan(result, night: !selected, target: 1024)
                if LinkAvatarSync.noImage(in: result) {
                    outcome = .notSet
                    // Keep the last complete local revision. Use the same
                    // backoff as any incomplete identity until a still arrives.
                    return
                }
                try await self.install(plan, opposite: other, night: selected, link: link, current: current)
                success = true
                outcome = nil
            } catch {
                // Preserve the last complete display and retry on the local
                // avatar schedule. The registered link remains usable.
            }
        }
    }

    private func install(_ plan: LinkAvatarPlan, opposite: LinkAvatarPlan, night: Bool,
                         link: LinkMultiplexer, current: @escaping () -> Bool) async throws {
        guard let folder, current() else { throw LinkFailure.closed }
        var staged = Set<String>()
        defer {
            for name in staged { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        }
        let transfer = LinkFileTransfer(mux: link, available: { [folder] in LinkOwnerStore.space($0, at: folder) },
                                        current: current)
        let next = try await catalog.staged(plan, opposite: opposite, night: night,
                                            exists: exists, current: current) { asset, existing in
            let result = try await transfer.fetch(asset.path, service: .gadget, cap: asset.cap, cached: existing?.etag)
            guard current() else { throw LinkFailure.closed }
            let filename: String
            if result.unchanged, let existing {
                filename = existing.filename
            } else {
                filename = UUID().uuidString + (asset.video ? ".mp4" : ".image")
                let file = folder.appendingPathComponent(filename)
                staged.insert(filename)
                try result.data.write(to: file, options: [.atomic, .completeFileProtection])
                if asset.video { try await Self.validateMovie(file, data: result.data) }
                else { try await Self.validateImage(result.data) }
            }
            return LinkAvatarCatalog.Entry(path: asset.path, filename: filename,
                                           revision: plan.revision, etag: result.tag)
        }
        guard current(), next.owner == scope, next.filenames.allSatisfy(exists) else { throw LinkFailure.closed }
        if catalog != next {
            let index = folder.appendingPathComponent("assets.json")
            try next.encoded().write(to: index, options: [.atomic, .completeFileProtection])
            catalog = next
            staged.removeAll()
        }
        show()
        // Reclaim abandoned transfers only after confirming a complete index
        // against this owner’s live service. Never prune on a failed restore.
        guard current(), let files = try? FileManager.default.contentsOfDirectory(at: folder,
                                  includingPropertiesForKeys: nil) else { return }
        let keep = next.filenames
        for file in files where !keep.contains(file.lastPathComponent) {
            guard ["image", "mp4"].contains(file.pathExtension),
                  UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil else { continue }
            try? FileManager.default.removeItem(at: file)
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
