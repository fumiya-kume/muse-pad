#if os(iOS)
import Foundation
import Network
import UIKit

/// Process-wide link owner. A foreground epoch is narrower than an installation
/// or owner scope. Old epoch tasks cannot reopen the radio or publish UI state.
@MainActor final class MuseLink {
    private(set) weak var bus: RoomBus?
    private let vault = LinkVault()
    private let registration = LinkRegistrationGate()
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
        bus.reviewRegistration = { [weak self, weak bus] request in
            guard let self, let bus else { throw LinkFailure.closed }
            return try await self.registration.review(request, current: self.binding) {
                await bus.authorizeOwner?() == true
            }
        }
        bus.cancelRegistration = { [weak self] in self?.registration.cancel($0) }
        bus.saveToken = { [weak self] raw, review, approved in
            guard let self else { throw LinkFailure.closed }
            let effect = try self.registration.consume(review, for: .token(raw), approved: approved,
                                                       current: self.binding)
            try self.save(raw, effect: effect)
        }
        bus.startPairing = { [weak self] in
            guard let self else { throw LinkFailure.closed }
            try self.startPairing()
        }
        bus.stopPairing = { [weak self] in
            self?.registration.invalidate()
            self?.permissionDeadline = nil
            self?.pairing?.stop()
        }
        bus.unpair = { [weak self] review, approved in
            guard let self else { throw LinkFailure.closed }
            let request: LinkRegistrationRequest = review.effect == .recover ? .recover : .remove
            let effect = try self.registration.consume(review, for: request, approved: approved, current: self.binding)
            try self.remove(effect == .recover ? .recover : .remove)
        }
        bus.reconnect = { [weak self] in self?.retry() }
        bus.trainingDestination = { [weak self] in
            guard let self else { return nil }
            return try? self.chats.destination()
        }
        bus.refreshTrainingRegistration = { [weak self] in self?.refreshTrainingRegistration() == true }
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
        let idle = bus.map { Self.registrationIdle($0, callsIdle: calls.idleForRegistration) } ?? false
        if !state.modal || state.phoneBusy || !idle { registration.invalidate() }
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
                registration.dismiss()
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

    private func interruptedReset(_ marker: URL) throws -> LinkReset? {
        do { return try LinkReset.decode(Data(contentsOf: marker)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func readRegistration() throws -> (LinkIdentity, LinkVault.Entry) {
        guard UIApplication.shared.isProtectedDataAvailable else { throw LinkFailure.locked }
        let (device, entry) = try vault.load()
        if let scope {
            guard let account = entry.account, try LinkOwnerStore.scope(account) == scope else {
                throw LinkVaultIssue.corrupt
            }
        }
        return (device, entry)
    }

    private func blockRegistration(_ access: LinkVaultAccess) {
        registration.dismiss()
        disconnect()
        authority?.invalidate()
        authority = nil
        sdk = nil
        identity = nil
        permissionDeadline = nil
        // Preserve the previous owner and its files. In particular, do not
        // mount an empty offline room on an unreadable cold launch.
        guard let bus else { return }
        bus.link.vaultAccess = access
        bus.link.status = .unavailable
        bus.link.tokenSuffix = nil
        bus.link.pairingDetail = access == .corrupt
            ? cabinText("The saved registration is damaged. Review recovery in Settings.",
                        "保存された登録情報が破損しています。設定で復旧方法を確認してください。")
            : cabinText("Unlock the iPad and retry to access saved settings.",
                        "iPadのロックを解除してから再度お試しください。")
    }

    private func restore() {
        guard active, let bus else { return }
        registration.dismiss()
        do {
            guard UIApplication.shared.isProtectedDataAvailable else { throw LinkFailure.locked }
            let marker = try pendingErase
            if let action = try interruptedReset(marker) {
                try completeErase(marker, action: action)
            }
            let (device, entry) = try readRegistration()
            identity = device
            sdk = entry.sdk
            bus.link.deviceName = device.name
            bus.link.tokenSuffix = entry.sdk.map { String($0.suffix(4)) }
            bus.link.vaultAccess = .ready
            bus.link.pairingDetail = nil
            if entry.account != nil {
                try attach(entry, vm: nil)
            } else {
                bus.link.status = entry.repair == true ? .damaged : .unpaired
            }
        } catch LinkVaultIssue.corrupt {
            blockRegistration(.corrupt)
        } catch {
            blockRegistration(.locked)
        }
    }

    enum TokenChange: Equatable { case tokenOnly, resetAccount, unavailable }

    static func tokenChange(for state: RoomLinkState, authenticated: Bool) -> TokenChange {
        guard state.vaultAccess == .ready else { return .unavailable }
        switch state.status {
        case .unpaired, .damaged:
            return state.owner == nil && !authenticated ? .tokenOnly : .unavailable
        case .ready, .offline, .reconnecting, .unavailable:
            return state.owner != nil && authenticated ? .resetAccount : .unavailable
        case .enrolling: return .unavailable
        }
    }

    // A call can finish locally before its mandatory end POST has left
    // the iPad. This is a condition for local edits only. Remote revocation
    // and resuming an already committed erase must remain unconditional.
    static func registrationIdle(_ bus: RoomBus, callsIdle: Bool) -> Bool {
        callsIdle && bus.link.activeChat == nil && !bus.conditions.inCall && !bus.conditions.preserveCall &&
            !bus.media.inCall && bus.media.invitation == nil && !bus.media.deferringCard &&
            !bus.media.noteRecording && !bus.media.capturing && !bus.trainingVisible
    }

    /// Re-read before review and again on the actual press. The displayed
    /// suffix and a retained owner name are never proof of registration.
    private func binding() throws -> LinkRegistrationGate.Binding {
        guard let bus, active, pairing == nil, bus.conditions.foreground, bus.conditions.modal,
              bus.conditions.authorized, !bus.conditions.phoneBusy, !bus.phoneBusy,
              UIApplication.shared.isProtectedDataAvailable else { throw LinkFailure.locked }
        guard Self.registrationIdle(bus, callsIdle: calls.idleForRegistration) else { throw LinkFailure.busy }
        let access = bus.link.vaultAccess
        guard access == .ready || access == .corrupt else { throw LinkFailure.locked }
        do {
            guard try interruptedReset(pendingErase) == nil else { throw LinkFailure.locked }
            let (device, entry) = try readRegistration()
            guard access == .ready, identity == device, sdk == entry.sdk else { throw LinkFailure.locked }
            switch Self.tokenChange(for: bus.link, authenticated: authority != nil) {
            case .tokenOnly:
                guard entry.account == nil, (entry.repair == true) == (bus.link.status == .damaged)
                else { throw LinkFailure.locked }
                return .local(device.installation, sdk: entry.sdk, renew: entry.repair == true)
            case .resetAccount:
                guard let account = entry.account, let owner = scope, let sdk = entry.sdk,
                      authority?.entry.account?.owner == account.owner else { throw LinkFailure.locked }
                return .linked(device.installation, owner: owner, sdk: sdk)
            case .unavailable: throw LinkFailure.locked
            }
        } catch LinkVaultIssue.corrupt {
            if access == .corrupt { return .corrupt(owner: scope) }
            blockRegistration(.corrupt)
            throw LinkFailure.locked
        } catch {
            blockRegistration(.locked)
            throw LinkFailure.locked
        }
    }

    private func save(_ token: String, effect: LinkRegistrationReview.Effect) throws {
        guard let device = identity, let bus, bus.link.vaultAccess == .ready,
              LinkRules.acceptSDK(token) == token else { throw LinkFailure.locked }
        if effect == .unchanged { return }
        if effect == .replaceAccount { try remove(.remove) }
        guard scope == nil, authority == nil else { throw LinkFailure.refused }
        do { try vault.save(.init(installation: device.installation, sdk: token)) }
        catch { blockRegistration(.locked); throw error }
        sdk = token
        bus.link.tokenSuffix = String(token.suffix(4))
        bus.link.status = .unpaired
        bus.link.pairingDetail = nil
    }

    private func startPairing() throws {
        guard active, let identity, let sdk, let bus, scope == nil, pairing == nil,
              bus.link.vaultAccess == .ready, bus.link.status == .unpaired else { throw LinkFailure.unavailable }
        guard case let .local(installation, saved, false) = try binding(),
              identity.installation == installation, sdk == saved else { throw LinkFailure.locked }
        registration.invalidate()
        bus.link.status = .enrolling
        let setup = LinkPairing(identity: identity, sdk: sdk, connected: { [weak self] in
            self?.online == true
        }, update: { [weak bus] end, message in
            bus?.link.pairingEnds = end
            bus?.link.pairingDetail = message
        }, commit: { [weak self] account, vm in
            guard let self, self.active, self.scope == nil, self.sdk == sdk,
                  self.pairing != nil else { throw LinkFailure.closed }
            do {
                let (current, stored) = try self.readRegistration()
                guard current == identity, stored.sdk == sdk, stored.account == nil, stored.repair != true,
                      try self.interruptedReset(self.pendingErase) == nil else { throw LinkFailure.locked }
            } catch {
                self.blockRegistration(error is LinkVaultIssue ? .corrupt : .locked)
                throw error
            }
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
        guard scope == nil || scope == owner else { throw LinkVaultIssue.corrupt }
        let authority = LinkAuthority(entry: entry) { [weak self] next in
            guard let self, self.active, self.scope == owner else { throw LinkFailure.closed }
            try self.vault.save(next)
        }
        self.authority = authority
        authority.revoked = { [weak self] in self?.revoke(repair: true) }
        bus.link.owner = owner
        chats.load(scope: owner, newPairing: vm != nil)
        calls.load(scope: owner)
        bus.link.status = online == false ? .offline : .reconnecting
        avatar = try? LinkAvatar(bus: bus, scope: owner)
        launch(first: vm)
    }

    private func completeErase(_ marker: URL, action: LinkReset) throws {
        guard let bus else { throw LinkFailure.closed }
        registration.invalidate()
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
        bus.link.status = .unavailable
        try vault.erase()
        try LinkOwnerStore.clear()
        let device = try vault.identity(recovering: action == .recover)
        if action == .revoked {
            try vault.save(.init(installation: device.installation, repair: true))
        }
        try FileManager.default.removeItem(at: marker)
        identity = device
        bus.link.deviceName = device.name
        bus.link.vaultAccess = .ready
        bus.link.status = action == .revoked ? .damaged : .unpaired
    }

    private func remove(_ action: LinkReset) throws {
        let marker = try pendingErase
        try Data([action.rawValue]).write(to: marker, options: [.atomic, .completeFileProtection])
        do { try completeErase(marker, action: action) }
        catch { blockRegistration(.locked); throw error }
    }

    private func revoke(repair: Bool) {
        do { try remove(repair ? .revoked : .remove) }
        catch {
            disconnect()
            authority?.invalidate()
            authority = nil
            sdk = nil
            bus?.discardOwner()
            bus?.link = RoomLinkState()
            bus?.link.status = .unavailable
            bus?.link.vaultAccess = .locked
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
        bus?.registeredTraining = []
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

    /// Only a local button may opt into a new registration. Check all known
    /// activity in one main-actor turn, without cancelling an ongoing action.
    private func refreshTrainingRegistration() -> Bool {
        guard let bus, bus.canRefreshTraining, registered != nil, online != false,
              authority?.entry.account != nil, !downloading, calls.idleForRegistration,
              chats.idleForRegistration, control?.idleForRegistration == true,
              socket?.hasPartialEnvelope == false else { return false }
        bus.link.status = .reconnecting
        disconnect()
        launch()
        return true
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
                let channel = LinkControl(commands: bus.commands, availableTraining: bus.availableTraining)
                control = channel
                channel.onReady = { [weak self, weak channel] in
                    guard let self, self.epoch == id, let channel, self.control === channel else { return }
                    bus.registeredTraining = channel.offeredTraining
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
