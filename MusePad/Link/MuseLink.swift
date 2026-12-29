#if os(iOS)
import Foundation
import Network
import UIKit

/// Process-wide link owner. A foreground epoch is narrower than an installation
/// or owner scope. Old epoch tasks cannot reopen the radio or publish UI state.
@MainActor final class MuseLink {
    private(set) weak var bus: RoomBus?
    private let vault = LinkVault()
    let chats = LinkChats()
    private let calls = LinkCalls()
    private var identity: LinkIdentity?
    private var sdk: String?
    private(set) var authority: LinkAuthority?
    private var pairing: LinkPairing?
    private var permissionDeadline: Date?
    private var monitor: NWPathMonitor?
    private var online: Bool?
    private var active = false
    private var epoch = UUID()
    private var connection: Task<Void, Never>?
    private var rotation: Task<Void, Never>?
    private var identityFetch: Task<Void, Never>?
    private var socket: LinkSocket?
    private var control: LinkControl?
    private var avatar: LinkAvatar?
    private var downloading = false
    private var retryDate = Date.distantPast
    private var backoff = LinkBackoff()
    private var wakeRequested = false

    var scope: String? { bus?.link.owner }
    var registered: LinkMultiplexer? {
        guard active, control?.registered == true, bus?.link.status == .ready,
              let mux = socket?.mux, !mux.closed else { return nil }
        return mux
    }

    func install(in bus: RoomBus) {
        self.bus = bus
        bus.retain(self)
        chats.install(self, bus: bus)
        calls.install(self, bus: bus)
        installTransfer(bus)
        bus.saveToken = { [weak self] raw in
            guard let self else { throw LinkFailure.closed }
            try self.save(raw)
        }
        bus.tokenDiffers = { [weak self] raw in
            guard let current = self?.sdk else { return false }
            return current != LinkRules.acceptSDK(raw)
        }
        bus.startPairing = { [weak self] in
            guard let self else { throw LinkFailure.closed }
            try self.startPairing()
        }
        bus.stopPairing = { [weak self] in
            self?.permissionDeadline = nil
            self?.pairing?.stop()
        }
        bus.unpair = { [weak self] in
            guard let self else { throw LinkFailure.closed }
            try self.remove(repair: false)
        }
        bus.reconnect = { [weak self] in self?.retry() }
        bus.refreshAvatar = { [weak self] in self?.avatar?.refresh(force: true) }
        bus.download = { [weak self] path, limit in
            guard let self else { throw LinkFailure.closed }
            return try await self.download(path, cap: limit)
        }
        bus.register(RoomCommand("device.guide", "Read the MusePad room guide and safe recovery steps.",
                                 timeoutMS: 10_000) { [weak bus] _ in
            ["format": "markdown", "guide": LinkCommands.guide(bus?.guides ?? [:])]
        })
        bus.onChange { [weak self] value in self?.changed(value) }
    }

    private func changed(_ state: RoomConditions) {
        if active != state.foreground {
            active = state.foreground
            if active {
                watchNetwork()
                restore()
                // An OS permission sheet may transiently deactivate the app.
                // Actual background entry calls stopPairing and clears this intent.
                if let deadline = permissionDeadline, deadline > Date(), bus?.link.status == .unpaired {
                    try? startPairing()
                }
                permissionDeadline = nil
            } else {
                monitor?.cancel()
                monitor = nil
                online = nil
                permissionDeadline = pairing?.permissionDeadline
                pairing?.stop(cabinText("Pairing stopped when MusePad left the foreground.",
                                       "MusePadが非アクティブになったためペアリングを停止しました。"))
                disconnect()
                authority?.invalidate()
                authority = nil
                sdk = nil
                if scope != nil { bus?.link.status = .reconnecting }
            }
        }
        if active { avatar?.update(state) }
    }

    private func watchNetwork() {
        let watcher = NWPathMonitor()
        monitor = watcher
        watcher.pathUpdateHandler = { [weak self, weak watcher] path in
            let available = path.status == .satisfied
            Task { @MainActor in
                guard let self, let watcher, self.monitor === watcher, self.active else { return }
                let old = self.online
                self.online = available
                guard self.authority != nil else { return }
                if !available {
                    self.disconnect()
                    self.bus?.link.status = .offline
                } else if old == false || self.connection == nil {
                    self.launch()
                }
            }
        }
        watcher.start(queue: DispatchQueue(label: "MusePad.link.path"))
    }

    private var pendingErase: URL {
        get throws { try LinkVault.folder("LinkInstall").appendingPathComponent("reset") }
    }

    private func restore() {
        guard active, let bus else { return }
        do {
            let marker = try pendingErase
            if FileManager.default.fileExists(atPath: marker.path) {
                let repair = try Data(contentsOf: marker).first == 1
                try completeErase(marker, repair: repair)
            }
            let (device, entry) = try vault.load()
            identity = device
            sdk = entry.sdk
            bus.link.deviceName = device.name
            bus.link.tokenSuffix = entry.sdk.map { String($0.suffix(4)) }
            if entry.account != nil {
                try attach(entry, vm: nil)
            } else {
                if scope != nil { bus.discardOwner(); bus.link.owner = nil }
                bus.link.status = entry.repair == true ? .damaged : .unpaired
            }
        } catch {
            // Protected data temporarily unavailable must never mean "unpaired".
            bus.link.status = .unavailable
            bus.link.pairingDetail = cabinText("Unlock the iPad and retry to access saved settings.",
                                               "iPadのロックを解除してから再度お試しください。")
        }
    }

    enum TokenChange: Equatable { case tokenOnly, resetAccount, unavailable }

    static func tokenChange(for state: RoomLinkState, authenticated: Bool) -> TokenChange {
        if state.status == .enrolling || (state.status == .unavailable && state.owner == nil) {
            return .unavailable
        }
        // Only a positively identified, unpaired registration can update
        // its token without a reset. An unreadable registration is ambiguous.
        if state.status == .unpaired, state.owner == nil, !authenticated { return .tokenOnly }
        return .resetAccount
    }

    private func save(_ input: String) throws {
        guard active, let device = identity, pairing == nil, let bus else { throw LinkFailure.locked }
        guard let token = LinkRules.acceptSDK(input) else {
            throw RoomFailure(cabinText("Check the entire SDK token.", "SDKトークン全体を確認してください。"))
        }
        guard sdk != token else { return }
        switch Self.tokenChange(for: bus.link, authenticated: authority != nil) {
        case .unavailable: throw LinkFailure.locked
        case .resetAccount: try remove(repair: false)
        case .tokenOnly: break
        }
        try vault.save(.init(installation: device.installation, sdk: token))
        sdk = token
        bus.link.tokenSuffix = String(token.suffix(4))
        bus.link.status = .unpaired
        bus.link.pairingDetail = nil
    }

    private func startPairing() throws {
        guard active, let identity, let sdk, let bus, scope == nil, pairing == nil,
              bus.link.status == .unpaired else { throw LinkFailure.unavailable }
        bus.link.status = .enrolling
        let setup = LinkPairing(identity: identity, sdk: sdk, connected: { [weak self] in
            self?.online == true
        }, update: { [weak bus] end, message in
            bus?.link.pairingEnds = end
            bus?.link.pairingDetail = message
        }, commit: { [weak self] account, vm in
            guard let self, self.active, self.scope == nil, self.sdk == sdk,
                  self.pairing != nil else { throw LinkFailure.closed }
            let entry = LinkVault.Entry(installation: identity.installation, sdk: sdk, account: account)
            try self.vault.save(entry)
            try self.attach(entry, vm: vm)
        }, ended: { [weak self] message in
            guard let self, let bus = self.bus else { return }
            self.pairing = nil
            bus.link.pairingEnds = nil
            bus.link.pairingDetail = message
            if bus.link.status == .enrolling { bus.link.status = .unpaired }
        })
        pairing = setup
        setup.start()
    }

    private func attach(_ entry: LinkVault.Entry, vm: LinkVM?) throws {
        guard let bus, let account = entry.account else { throw LinkFailure.closed }
        let owner = try LinkOwnerStore.scope(account)
        if let old = scope, old != owner { bus.discardOwner() }
        let authority = LinkAuthority(entry: entry) { [weak self] next in
            guard let self, self.active, self.scope == owner else { throw LinkFailure.closed }
            try self.vault.save(next)
        }
        self.authority = authority
        authority.revoked = { [weak self] in self?.revoke(repair: true) }
        bus.link.owner = owner
        chats.load(scope: owner)
        calls.load(scope: owner)
        bus.link.status = online == false ? .offline : .reconnecting
        avatar = try? LinkAvatar(bus: bus, scope: owner)
        launch(first: vm)
    }

    private func completeErase(_ marker: URL, repair: Bool) throws {
        guard let bus else { throw LinkFailure.closed }
        permissionDeadline = nil
        pairing?.stop()
        disconnect()
        authority?.invalidate()
        authority = nil
        avatar = nil
        sdk = nil
        retryDate = .distantPast
        backoff = LinkBackoff()
        wakeRequested = false
        bus.discardOwner()
        bus.link = RoomLinkState()
        bus.link.deviceName = identity?.name
        bus.link.status = repair ? .damaged : .unpaired
        try vault.erase()
        try LinkOwnerStore.clear()
        if repair {
            let device = try vault.load().0
            try vault.save(.init(installation: device.installation, repair: true))
        }
        try FileManager.default.removeItem(at: marker)
    }

    private func remove(repair: Bool) throws {
        let marker = try pendingErase
        try Data([repair ? 1 : 0]).write(to: marker, options: [.atomic, .completeFileProtection])
        try completeErase(marker, repair: repair)
    }

    private func revoke(repair: Bool) {
        do { try remove(repair: repair) }
        catch {
            disconnect()
            authority?.invalidate()
            authority = nil
            sdk = nil
            bus?.discardOwner()
            bus?.link = RoomLinkState()
            bus?.link.status = .damaged
            try? vault.erase()
        }
        bus?.notify(repair ?
            cabinText("Muse needs a new pairing. Open Settings to reconnect.", "再ペアリングが必要です。設定から接続してください。") :
            cabinText("This iPad was removed from Muse.", "このiPadのペアリングが解除されました。"))
    }

    private func disconnect() {
        epoch = UUID()
        connection?.cancel()
        connection = nil
        stopServices()
    }

    private func stopServices() {
        calls.disconnected()
        rotation?.cancel()
        rotation = nil
        identityFetch?.cancel()
        identityFetch = nil
        avatar?.stop()
        control?.stop()
        control = nil
        socket?.close()
        socket = nil
        chats.disconnected()
    }

    private func retry() {
        guard active else { return }
        if authority == nil { restore(); return }
        guard registered == nil, online != false else { return }
        wakeRequested = true
        disconnect()
        launch()
    }

    private func launch(first: LinkVM? = nil) {
        guard active, let authority, online != false, connection == nil else { return }
        let id = UUID()
        epoch = id
        connection = Task { [weak self] in
            guard let self else { return }
            await self.run(id: id, authority: authority, first: first)
            if self.epoch == id { self.connection = nil }
        }
    }

    private func run(id: UUID, authority: LinkAuthority, first: LinkVM?) async {
        guard let bus, let node = authority.entry.account?.node else { return }
        var prepared = first
        while active && epoch == id && !Task.isCancelled {
            var started: Date?
            var selected: String?
            do {
                let cooloff = retryDate.timeIntervalSinceNow
                if cooloff > 0 { try await Task.sleep(for: .seconds(cooloff)) }
                bus.link.status = .reconnecting
                let vm: LinkVM
                if let initial = prepared { vm = initial; prepared = nil }
                else { vm = try await authority.discover() }
                selected = vm.id
                try Task.checkCancellation()
                let connected = try await LinkSocket.connect(vm: vm, media: false)
                guard epoch == id, active, !Task.isCancelled else { connected.close(); return }
                socket = connected
                let channel = LinkControl(commands: bus.commands)
                control = channel
                channel.onReady = { [weak self] in
                    guard let self, self.epoch == id else { return }
                    started = Date()
                    self.wakeRequested = false
                    bus.link.status = .ready
                    self.ready(connected.mux, authority: authority)
                }
                channel.onAction = { [weak self, weak bus] name, arguments in
                    guard let self, self.epoch == id, let bus,
                          let completed = bus.remoteAction(name, arguments) else { return nil }
                    return { [weak self] response in
                        guard self?.epoch == id else { return }
                        completed(response)
                    }
                }
                channel.onRemoval = { [weak self] in
                    if self?.epoch == id { self?.revoke(repair: false) }
                }
                try await channel.run(connected.mux, node: node)
            } catch {
                guard active, epoch == id, !Task.isCancelled else { return }
                stopServices()
                var status: Int?
                var delay: TimeInterval?
                if case LinkFailure.http(let code, let wait) = error {
                    status = code
                    delay = wait
                }
                var wait = backoff.delay(for: status, vm: selected, retry: delay,
                                         uptime: started.map { Date().timeIntervalSince($0) } ?? 0)
                if case LinkFailure.retryAfter(let remaining) = error { wait = max(wait, min(3600, remaining)) }
                if (status == 429 || status == 503) && delay != nil || wait >= 30 {
                    retryDate = Date().addingTimeInterval(wait)
                }
                bus.link.status = selected == nil ? .reconnecting : .unavailable
                if wakeRequested, let vm = selected, let status, [502, 503, 504].contains(status) {
                    await authority.wakeIfNeeded(vm)
                }
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            }
        }
    }

    private func ready(_ mux: LinkMultiplexer, authority: LinkAuthority) {
        calls.authorized(mux)
        avatar?.connect(mux)
        identityFetch = Task { [weak self] in
            guard let reply = try? await mux.request(LinkRequest("/api/gadget/me", service: .gadget)),
                  let object = try? reply.checked(), let result = object["result"] as? LinkObject,
                  let name = result["muse_name"] as? String, !name.isEmpty, name.count <= 80,
                  name.rangeOfCharacter(from: .controlCharacters) == nil, self?.registered === mux else { return }
            self?.bus?.link.name = name
        }
        rotation = Task { [weak self] in
            while !Task.isCancelled, self?.registered === mux, let state = authority.entry.account {
                let seconds = max(1, state.saved.addingTimeInterval(10_800).timeIntervalSinceNow)
                do {
                    try await Task.sleep(for: .seconds(seconds))
                    try await authority.rotate()
                } catch {
                    guard !Task.isCancelled, self?.registered === mux else { return }
                    do { try await Task.sleep(for: .seconds(300)) } catch { return }
                }
            }
        }
    }

    private func download(_ path: String, cap: Int) async throws -> Data {
        guard !downloading else { throw RoomFailure("Transfer busy") }
        guard let mux = registered, let scope else { throw RoomFailure("Connection unavailable") }
        let folder = try LinkOwnerStore.folder(scope)
        let source = try LinkPaths.raw(path)
        downloading = true
        defer { downloading = false }
        let transfer = LinkFileTransfer(mux: mux, available: { LinkOwnerStore.space($0, at: folder) },
                                        current: { [weak self] in self?.registered === mux && self?.scope == scope })
        do {
            let data = try await transfer.fetch(source, cap: cap)
            guard self.scope == scope, registered === mux else { throw LinkFailure.closed }
            return data.data
        } catch LinkFailure.missing { throw RoomFailure("File missing") }
        catch LinkFailure.tooLarge { throw RoomFailure("File too large") }
        catch LinkFailure.noSpace { throw RoomFailure("Insufficient storage") }
        catch LinkFailure.closed { throw RoomFailure("Session changed") }
        catch is CancellationError { throw CancellationError() }
        catch { throw RoomFailure("Incomplete file transfer") }
    }
}
#endif
