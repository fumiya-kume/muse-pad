#if os(iOS)
import Foundation
import Network
import UIKit
import CoreBluetooth

/// Process-wide link owner. A foreground epoch is narrower than an installation
/// or owner scope. Old epoch tasks cannot reopen the radio or publish UI state.
@MainActor final class MuseLink {
    private(set) weak var bus: RoomBus?
    private let vault = LinkVault()
    private lazy var erasure = LinkEraseJournal(vault.eraseStorage { [weak self] in
        guard let bus = self?.bus else { throw LinkFailure.closed }
        try bus.eraseOwnerData()
    })
    private let registration = LinkRegistrationGate()
    let chats = LinkChats()
    private let calls = LinkCalls()
    private var identity: LinkIdentity?
    private var sdk: String?
    private(set) var authority: LinkAuthority?
    private var pairing: LinkPairing?
    private var pairingID: UUID?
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
    private var retryAt = TimeInterval.zero
    private var backoff = LinkBackoff()
    private var reconnect = LinkReconnect()
    private var recovery = LinkNetworkRecovery()
    private var suspendedPoll = LinkSuspendedPoll()
    private var probe: Task<Void, Never>?
    private var probeID = UUID()
    private var delayTask: Task<Void, Never>?

    var scope: String? { bus?.link.owner }
    var registered: LinkMultiplexer? {
        guard active, erasure.pending == nil, control?.registered == true,
              bus?.link.status == .ready, bus?.link.registrationVerified == true,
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
        bus.startPairing = { [weak self] approval in
            guard let self else { throw LinkFailure.closed }
            try self.startPairing(approval)
        }
        bus.pairingAccess.onStop = { [weak self, weak bus] id, message in
            guard let self, let bus else { return }
            self.registration.invalidate()
            if self.pairingID == id { self.pairing?.stop(message) }
            else if self.pairingID == nil && bus.link.owner == nil {
                bus.pairingAccess.display(.message(message), in: bus)
            }
            if let message { bus.notify(message) }
        }
        bus.unpair = { [weak self] review, approved in
            guard let self else { throw LinkFailure.closed }
            let request: LinkRegistrationRequest
            let action: LinkReset
            switch review.effect {
            case .pairAgain: request = .pairAgain; action = .pairAgain
            case .recover: request = .recover; action = .recover
            case .removeAccount: request = .remove; action = .remove
            default: throw LinkFailure.refused
            }
            _ = try self.registration.consume(review, for: request, approved: approved, current: self.binding)
            try self.remove(action)
        }
        bus.reconnect = { [weak self] in self?.retry() }
        bus.prepareConversation = { [weak self] in
            guard let self else { throw LinkFailure.closed }
            try await self.prepareConversation()
        }
        bus.prepareNotice = { [weak self] scope, eligible in
            await self?.prepareNotice(scope, eligible: eligible)
        }
        bus.finishRemoval = { [weak self, weak bus] ticket in
            guard let self, let bus, self.active, bus.canRetryRemoval(ticket), self.erasure.pending != nil,
                  UIApplication.shared.isProtectedDataAvailable, UIApplication.shared.applicationState == .active
            else { return }
            do { try self.completeErase() }
            catch { self.blockRegistration(.locked) }
        }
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
        if state.foreground, bus?.link.status == .enrolling,
           !state.modal || !state.authorized || state.pendingDecision || state.phoneBusy || !idle {
            bus?.pairingAccess.cancel()
        }
        if active != state.foreground {
            active = state.foreground
            if active {
                watchNetwork()
                restore()
                if let bus, bus.pairingAccess.waitingPermission {
                    let revision = bus.pairingAccess.revision
                    do { try startPairing(nil) }
                    catch {
                        Self.permissionResumeFailed(in: bus, revision: revision, authorization: CBManager.authorization)
                    }
                }
            } else {
                monitor?.cancel()
                monitor = nil
                online = nil
                reconnect = LinkReconnect()
                bus?.pairingAccess.interrupt(permissionUntil: pairing?.permissionDeadline)
                // Already committed or failed radios can still be draining
                // their last response, but never advertise in the background.
                pairing?.stop()
                disconnect()
                authority?.invalidate()
                authority = nil
                sdk = nil
                registration.dismiss()
                if bus?.link.verifiedMediaOwner != nil { bus?.link.status = .reconnecting }
            }
        }
        if active { avatar?.update(state) }
    }

    /// A failure before admission can leave the permission hold intact.
    /// Resume can also have consumed it. Never stop a newer attempt or
    /// replace a registration recovery message with a Bluetooth explanation.
    static func permissionResumeFailed(in bus: RoomBus, revision: UUID, authorization: CBManagerAuthorization) {
        let gate = bus.pairingAccess
        guard gate.revision == revision else { return }
        guard bus.link.registrationVerified, bus.link.status == .unpaired else {
            if gate.waitingPermission {
                gate.cancel(bus.link.pairingDetail ?? cabinText(
                    "Pairing stopped because the registration changed.",
                    "登録の状態が変わったため、ペアリングを中止しました。",
                    "注册状态已更改，配对已停止。", "註冊狀態已變更，配對已停止。"))
            }
            return
        }
        if let message = LinkBluetoothHelp.refusal(authorization) {
            gate.cancel(message)
            gate.display(.bluetooth(authorization), in: bus)
        } else {
            gate.cancel(LinkPairingAccess.stopped)
            gate.display(.message(LinkPairingAccess.stopped), in: bus)
        }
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
                    self.recovery.lost()
                    self.cancelProbe()
                    // Do not tear down an established media session solely
                    // because the route changed. The live socket owns its end.
                    guard self.registered == nil else { return }
                    if self.reconnect.isWaiting { self.disconnect() }
                    self.report(.offline)
                } else if old == false {
                    self.checkRoute()
                } else if self.connection == nil && self.probe == nil {
                    self.launch()
                }
            }
        }
        watcher.start(queue: DispatchQueue(label: "MusePad.link.path"))
    }

    /// An outage alone cannot establish suspension. Keep an authenticated
    /// finding across transport retries until registration succeeds.
    static func serviceState(_ current: RoomLinkState, account: LinkAccount?, reporting status: LinkStatus,
                             suspension: LinkSuspension? = nil, at time: Date = .now) -> RoomLinkState? {
        guard [.ready, .reconnecting, .offline, .serviceUnavailable].contains(status),
              failureStatus(current, account: account, selected: suspension?.vm) != .unavailable,
              suspension == nil || status == .serviceUnavailable || status == .offline else { return nil }
        var state = current
        state.status = status
        if status == .ready {
            state.unavailableSince = nil
            state.suspended = false
        } else {
            state.unavailableSince = state.unavailableSince ?? time
            if suspension != nil { state.suspended = true }
        }
        return state
    }

    private func report(_ status: LinkStatus, suspension: LinkSuspension? = nil) {
        guard let bus, let state = Self.serviceState(bus.link, account: authority?.entry.account,
                                                      reporting: status, suspension: suspension) else { return }
        if status == .ready {
            suspendedPoll = LinkSuspendedPoll()
            recovery.lost()
            cancelProbe()
        }
        if state != bus.link { bus.link = state }
    }

    private func cancelProbe() {
        probeID = UUID()
        probe?.cancel()
        probe = nil
    }

    /// Cancel only an ordinary wait, never an ongoing socket or admission.
    private func advanceControl(first: LinkVM? = nil) {
        guard active, online != false, registered == nil else { return }
        if connection == nil { launch(first: first) }
        else if LinkInstant.uptime >= retryAt { delayTask?.cancel() }
    }

    func mediaConnected(scope owner: String) {
        guard active, bus?.link.verifiedMediaOwner == owner else { return }
        if registered != nil {
            socket?.checkNow()
            if bus?.link.suspended == true { report(.ready) }
        } else { advanceControl() }
    }

    func observedSuspension(scope owner: String, vm: String) {
        guard active, scope == owner, authority?.entry.account?.boundVM == vm,
              bus?.link.verifiedMediaOwner == owner else { return }
        bus?.link.suspended = true
    }

    func checkSuspendedControl(scope owner: String) {
        guard active, scope == owner, bus?.link.suspended == true, registered != nil else { return }
        report(.serviceUnavailable)
        disconnect()
        launch()
    }

    private func prepareNotice(_ owner: String, eligible: @escaping @MainActor () -> Bool) async {
        guard active, !Task.isCancelled, eligible(), scope == owner,
              let bus, bus.link.verifiedMediaOwner == owner, (bus.link.waitingForService || bus.link.suspended),
              let authority, let vm = authority.entry.account?.boundVM else { return }
        guard online != false, bus.link.status != .offline else { return }
        await authority.wakeIfNeeded(vm)
        guard active, !Task.isCancelled, eligible(), bus.link.verifiedMediaOwner == owner,
              self.authority === authority, authority.entry.account?.boundVM == vm else { return }
        advanceControl()
    }

    /// Only a deliberate Talk request waits for a connection. The room
    /// rechecks its own access and intent before starting the single call.
    private func prepareConversation() async throws {
        guard let bus, let owner = bus.link.verifiedMediaOwner, let authority,
              let vm = authority.entry.account?.boundVM else { throw LinkFailure.unavailable }
        let initial = bus.link
        let revision = bus.chatPermissionRevision
        let valid: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.active && self.authority === authority && authority.entry.account?.boundVM == vm &&
                bus.link.verifiedMediaOwner == owner && bus.link.chatGeneration == initial.chatGeneration &&
                bus.link.selectionID == initial.selectionID && bus.link.selection == initial.selection &&
                bus.chatPermissionRevision == revision && bus.link.status != .offline &&
                bus.presenceAllowed && bus.conditions.foreground && !bus.conditions.muted &&
                !bus.conditions.manualRest && !bus.phoneBusy && !bus.link.sending && bus.link.activeChat == nil
        }
        let clock = ContinuousClock()
        let until = clock.now.advanced(by: .seconds(90))
        var check = clock.now
        while clock.now < until {
            try Task.checkCancellation()
            guard valid() else { throw LinkFailure.closed }
            if registered != nil, !bus.link.suspended { return }
            if clock.now >= check {
                check = clock.now.advanced(by: .seconds(15))
                await prepareNotice(owner, eligible: valid)
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw LinkFailure.timeout
    }

    /// NWPath describes a possible route. Verify it using the paired API,
    /// without opening a call, waking a VM or resetting unrelated notices.
    private func checkRoute(manual: Bool = false) {
        guard active, probe == nil, registered == nil, let authority,
              let owner = scope, let vm = authority.entry.account?.boundVM,
              bus?.link.verifiedMediaOwner == owner else { return }
        let id = UUID()
        probeID = id
        probe = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.probeID == id { self.probe = nil } }
            while self.active, self.probeID == id, !Task.isCancelled, self.authority === authority,
                  self.scope == owner, self.registered == nil, self.online != false || manual {
                let tick = LinkInstant.uptime
                let delay = max(self.recovery.delay(at: tick), self.retryAt - tick)
                if delay > 0 {
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    continue
                }
                guard self.recovery.beginCheck(at: LinkInstant.uptime) else { continue }
                var selected: LinkVM?
                do { selected = try await authority.discover() }
                catch {
                    guard self.active, self.probeID == id, !Task.isCancelled, self.authority === authority,
                          self.scope == owner, self.registered == nil else { return }
                    switch error {
                    case let sleeping as LinkSuspension where sleeping.vm == vm:
                        self.report(.serviceUnavailable, suspension: sleeping)
                    case LinkFailure.http(let code, let wait):
                        if let wait, [429, 503].contains(code) {
                            self.retryAt = max(self.retryAt, LinkInstant.uptime + min(3600, max(30, wait)))
                        }
                        self.report(.reconnecting)
                    case LinkFailure.retryAfter(let seconds):
                        self.retryAt = max(self.retryAt, LinkInstant.uptime + seconds)
                        continue
                    case is URLError:
                        if self.online == false || self.bus?.link.status == .offline {
                            self.report(.offline)
                            if self.online == false { return }
                            continue
                        }
                        return
                    case LinkFailure.refused, LinkFailure.unavailable:
                        self.report(.reconnecting)
                    default:
                        // A local error cannot prove recovery. Leave the
                        // automatic probe eligible on the next interval.
                        if self.online == false { return }
                        continue
                    }
                }
                guard self.active, self.probeID == id, !Task.isCancelled, self.authority === authority,
                      self.scope == owner, self.registered == nil,
                      authority.entry.account?.boundVM == vm, selected == nil || selected?.id == vm else { return }
                self.online = true
                self.recovery.confirmed(at: LinkInstant.uptime)
                if self.recovery.expedite(waiting: self.connection == nil || self.reconnect.isWaiting,
                                          deadline: self.retryAt, at: LinkInstant.uptime) {
                    self.advanceControl(first: selected)
                } else if self.connection == nil {
                    self.launch()
                }
                return
            }
        }
    }

    private func readRegistration() throws -> (LinkIdentity, LinkVault.Entry)? {
        guard UIApplication.shared.isProtectedDataAvailable else { throw LinkFailure.locked }
        guard let (device, entry) = try erasure.registration({ try vault.load() }) else { return nil }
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
        reconnect = LinkReconnect()
        bus?.pairingAccess.dismiss()
        // Preserve the previous owner and its files. In particular, do not
        // mount an empty offline room on an unreadable cold launch.
        guard let bus else { return }
        var blocked = bus.link
        blocked.removalTicket = erasure.pending.map { _ in UUID() }
        blocked.vaultAccess = blocked.removalTicket == nil ? access : .locked
        blocked.status = .unavailable
        blocked.unavailableSince = nil
        blocked.suspended = false
        blocked.tokenSuffix = nil
        blocked.pairingDetail = access == .corrupt
            ? cabinText("The saved registration is damaged. Review recovery in Settings.",
                        "保存された登録情報が破損しています。設定で復旧方法を確認してください。",
                      "已保存的注册信息损坏。请在“设置”中查看恢复方法。", "已儲存的註冊資訊損毀。請在「設定」中查看復原方法。")
            : cabinText("Unlock the iPad and retry to access saved settings.",
                        "iPadのロックを解除してから再度お試しください。",
                      "请解锁 iPad 后重试，以访问保存的设置。", "請解鎖 iPad 後再試一次，以取用已儲存的設定。")
        bus.link = blocked
    }

    private func restore() {
        guard active, let bus else { return }
        registration.dismiss()
        do {
            guard let (device, entry) = try readRegistration() else {
                try completeErase()
                return
            }
            identity = device
            sdk = entry.sdk
            bus.link.deviceName = device.name
            bus.link.tokenSuffix = entry.sdk.map { _ in "••••" }
            if entry.account != nil {
                bus.pairingAccess.display(.message(nil), in: bus)
                try attach(entry, vm: nil)
            } else {
                bus.link.status = entry.repair == true ? .damaged : .unpaired
                bus.link.vaultAccess = .ready
                bus.pairingAccess.refreshBluetoothDetail(in: bus, authorization: CBManager.authorization)
            }
        } catch LinkVaultIssue.corrupt {
            blockRegistration(.corrupt)
        } catch {
            blockRegistration(.locked)
        }
    }

    enum TokenChange: Equatable { case tokenOnly, resetAccount, unavailable }

    static func tokenChange(for state: RoomLinkState, authenticated: Bool) -> TokenChange {
        guard state.registrationVerified else { return .unavailable }
        switch state.status {
        case .unpaired, .damaged:
            return state.owner == nil && !authenticated ? .tokenOnly : .unavailable
        case .ready, .offline, .reconnecting, .serviceUnavailable:
            return state.owner != nil && authenticated ? .resetAccount : .unavailable
        case .enrolling, .unavailable: return .unavailable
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
            guard let (device, entry) = try readRegistration(), access == .ready,
                  identity == device, sdk == entry.sdk else { throw LinkFailure.locked }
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
        do {
            guard let (current, prior) = try readRegistration(), current == device, prior.account == nil else {
                throw LinkFailure.closed
            }
            let keep = prior.destinations?.held(for: token, installation: device.installation) == true
            try vault.save(.init(installation: device.installation, sdk: token,
                                 continuation: keep ? prior.continuation : nil))
        } catch { blockRegistration(.locked); throw error }
        sdk = token
        bus.link.tokenSuffix = "••••"
        bus.link.status = .unpaired
        bus.pairingAccess.display(.message(nil), in: bus)
    }

    private func startPairing(_ approval: LinkPairingAccess.Approval?) throws {
        guard active, let identity, let sdk, let bus, scope == nil, pairing == nil,
              UIApplication.shared.applicationState == .active,
              bus.link.vaultAccess == .ready, bus.link.status == .unpaired else { throw LinkFailure.unavailable }
        guard case let .local(installation, saved, false) = try binding(),
              identity.installation == installation, sdk == saved else { throw LinkFailure.locked }
        let credentials = LinkPairingAccess.Binding(identity: identity, sdk: sdk)
        let id: UUID
        let previousDeadline = approval == nil ? bus.pairingAccess.permissionDeadline : nil
        if let approval {
            id = try bus.pairingAccess.start(approval, binding: credentials, bus: bus)
        } else {
            id = try bus.pairingAccess.resume(binding: credentials, bus: bus,
                                              permitted: CBManager.authorization == .allowedAlways)
        }
        registration.invalidate()
        pairingID = id
        bus.link.status = .enrolling
        let setup = LinkPairing(identity: identity, sdk: sdk, connected: { [weak self] in
            self?.online == true
        }, update: { [weak self, weak bus] end, message in
            guard self?.pairingID == id else { return }
            bus?.link.pairingEnds = end
            bus?.link.pairingDetail = message
        }, commit: { [weak self] account, vm in
            guard let self, let bus = self.bus, self.pairingID == id, self.pairing != nil else {
                throw LinkFailure.closed
            }
            guard self.active, self.scope == nil, self.sdk == sdk,
                  Self.registrationIdle(bus, callsIdle: self.calls.idleForRegistration),
                  UIApplication.shared.isProtectedDataAvailable, UIApplication.shared.applicationState == .active else {
                bus.pairingAccess.cancel()
                throw CancellationError()
            }
            let destinations: Data?
            do {
                guard let (current, stored) = try self.readRegistration(), current == identity,
                      stored.sdk == sdk, stored.account == nil, stored.repair != true else { throw LinkFailure.locked }
                destinations = stored.destinations?.verified(installation: current.installation, sdk: sdk,
                                                            account: account, authenticated: vm)
            } catch {
                self.blockRegistration(error is LinkVaultIssue ? .corrupt : .locked)
                throw error
            }
            try bus.pairingAccess.commit(id, binding: credentials, bus: bus) {
                let entry = LinkVault.Entry(installation: identity.installation, sdk: sdk, account: account)
                var staged: URL?
                if let destinations {
                    let owner = try LinkOwnerStore.scope(account)
                    let file = try LinkOwnerStore.folder(owner).appendingPathComponent("destinations.json")
                    try destinations.write(to: file, options: [.atomic, .completeFileProtection])
                    staged = file
                }
                do { try self.vault.save(entry) }
                catch {
                    if let staged { try? LinkVault.removeIfPresent(staged) }
                    throw error
                }
                try self.attach(entry, vm: vm)
            }
        }, ended: { [weak self] detail in
            guard let self, let bus = self.bus, self.pairingID == id else { return }
            bus.pairingAccess.ended(id)
            self.pairingID = nil
            self.pairing = nil
            bus.link.pairingEnds = nil
            bus.pairingAccess.display(detail, in: bus)
            if bus.link.status == .enrolling { bus.link.status = .unpaired }
        })
        pairing = setup
        setup.start(previousDeadline: previousDeadline)
    }

    private func attach(_ entry: LinkVault.Entry, vm: LinkVM?) throws {
        guard let bus, let account = entry.account else { throw LinkFailure.closed }
        let owner = try LinkOwnerStore.scope(account)
        guard scope == nil || scope == owner else { throw LinkVaultIssue.corrupt }
        let authority = LinkAuthority(entry: entry) { [weak self] next in
            guard let self, self.active, self.scope == owner, self.erasure.pending == nil
            else { throw LinkFailure.closed }
            try self.vault.save(next)
        }
        self.authority = authority
        authority.revoked = { [weak self, weak authority] in
            guard let self, let authority, self.authority === authority, self.scope == owner else { return }
            self.revoke(repair: true)
        }
        var linked = bus.link
        if linked.owner != owner {
            linked.avatar = nil
            linked.avatarVideo = nil
            linked.avatarSync = nil
            linked.unavailableSince = nil
            linked.suspended = false
            recovery = LinkNetworkRecovery()
            retryAt = 0
            suspendedPoll = LinkSuspendedPoll()
        }
        linked.owner = owner
        linked.unavailableSince = linked.unavailableSince ?? Date()
        linked.status = online == false ? .offline : .reconnecting
        linked.vaultAccess = .ready
        bus.link = linked
        chats.load(scope: owner, newPairing: vm != nil)
        calls.load(scope: owner)
        avatar?.stop()
        avatar = LinkAvatar(bus: bus, scope: owner)
        launch(first: vm)
    }

    private func completeErase() throws {
        guard let bus, let action = erasure.pending else { throw LinkFailure.closed }
        let device = try erasure.complete {
            vault.pendingDestinations = nil
            if action.preservesDestinations, let sdk, let account = authority?.entry.account,
               let owner = try? LinkOwnerStore.scope(account), let device = identity,
               let book = chats.validatedBook(for: owner) {
                vault.pendingDestinations = LinkChatContinuity(installation: device.installation, sdk: sdk,
                                                               account: account, book: book)
            }
            registration.invalidate()
            bus.pairingAccess.dismiss()
            pairing?.stop()
            authority?.invalidate()
            authority = nil
            sdk = nil
            identity = nil
            disconnect()
            avatar = nil
            retryAt = 0
            backoff = LinkBackoff()
            reconnect = LinkReconnect()
            bus.discardOwner()
            var blocked = RoomLinkState()
            blocked.status = .unavailable
        blocked.unavailableSince = nil
        blocked.suspended = false
            blocked.vaultAccess = .locked
            bus.link = blocked
        }
        // Publish a fresh registration only after both stores, the room
        // files and the durable removal records have all been handled.
        vault.pendingDestinations = nil
        identity = device
        var fresh = RoomLinkState()
        fresh.deviceName = device.name
        fresh.vaultAccess = .ready
        fresh.status = action.preservesDestinations ? .damaged : .unpaired
        bus.link = fresh
    }

    private func remove(_ action: LinkReset) throws {
        try erasure.commitLocal(action)
        do { try completeErase() }
        catch { blockRegistration(.locked); throw error }
    }

    private func revoke(repair: Bool) {
        guard erasure.pending == nil, let authority else { return }
        erasure.confirmRemote(repair: repair, installation: authority.entry.installation)
        do { try completeErase() }
        catch {
            blockRegistration(.locked)
            bus?.notify(cabinText("Removal pending. Unlock this iPad, free up storage, then retry in Settings.",
                                  "登録解除の処理中です。iPadのロックを解除し、空き容量を確保して設定で再試行してください。",
                      "解除配对尚未完成。请解锁这台 iPad 并腾出存储空间，然后在“设置”中重试。", "解除配對尚未完成。請解鎖這部 iPad 並騰出儲存空間，然後在「設定」中再試一次。"))
            return
        }
        bus?.notify(repair ?
            cabinText("Muse needs a new pairing. Open Settings to reconnect.", "再ペアリングが必要です。設定から接続してください。",
                      "Muse 需要重新配对，请打开“设置”重新连接。", "Muse 需要重新配對，請開啟「設定」重新連線。") :
            cabinText("This iPad was removed from Muse.", "このiPadのペアリングが解除されました。",
                      "此 iPad 已从 Muse 移除。", "此 iPad 已從 Muse 移除。"))
    }

    private func disconnect() {
        cancelProbe()
        delayTask?.cancel()
        delayTask = nil
        recovery.lost()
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

    /// Only a local button may opt into changed training capabilities.
    private func refreshTrainingRegistration() -> Bool {
        guard let bus, bus.canRefreshTraining else { return false }
        return reconnectWhenIdle(bus)
    }

    /// A long-lived control session can retire only between actions. In
    /// particular an automatic reconnect cannot opt into a changed menu.
    static func canRenewControl(_ bus: RoomBus, callsIdle: Bool) -> Bool {
        let room = bus.conditions
        return room.foreground && room.ready && room.linked && room.owner != nil &&
            room.owner == bus.link.verifiedMediaOwner && bus.link.status == .ready &&
            !room.pendingDecision && !room.holdInput && !room.preparingConversation &&
            !room.modal && !room.phoneBusy && !bus.phoneBusy && !bus.phoneCardVisible &&
            !bus.phonePromptVisible && bus.spokenPromptID == nil && !bus.browserVisible &&
            !bus.media.announcement && !bus.link.sending && registrationIdle(bus, callsIdle: callsIdle) &&
            bus.registeredTraining == bus.availableTraining()
    }

    private func reconnectWhenIdle(_ bus: RoomBus) -> Bool {
        guard registered != nil, online != false, authority?.entry.account != nil,
              !downloading, calls.idleForRegistration, chats.idleForRegistration,
              control?.idleForRegistration == true, socket?.hasPartialEnvelope == false else { return false }
        bus.link.status = .reconnecting
        disconnect()
        launch()
        return true
    }

    private func retry() {
        guard active, erasure.pending == nil else { return }
        if authority == nil { restore(); return }
        guard registered == nil, let bus else { return }
        guard bus.link.registrationVerified else { blockRegistration(.locked); return }
        if online == false || bus.link.status == .offline {
            checkRoute(manual: true)
            return
        }
        guard reconnect.request(running: connection != nil, deadline: retryAt) else { return }
        advanceControl()
    }

    /// Discovery and service loss are different display states. Both require
    /// an intact local registration matching the current account and bound VM.
    static func failureStatus(_ link: RoomLinkState, account: LinkAccount?, selected: String?) -> LinkStatus {
        guard link.registrationVerified, let owner = link.owner, let account, let vm = account.boundVM,
              (try? LinkOwnerStore.scope(account)) == owner else { return .unavailable }
        guard let selected else { return .reconnecting }
        return vm == selected ? .serviceUnavailable : .unavailable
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
            var started: TimeInterval?
            var selected: String?
            do {
                // A route probe can extend a server cooldown during this sleep.
                while true {
                    let cooloff = retryAt - LinkInstant.uptime
                    guard cooloff > 0 else { break }
                    prepared = nil
                    try await Task.sleep(for: .seconds(cooloff))
                }
                guard active, epoch == id, !Task.isCancelled, self.authority === authority else { return }
                guard Self.failureStatus(bus.link, account: authority.entry.account, selected: nil) == .reconnecting
                else { blockRegistration(.locked); return }
                guard online != false else { report(.offline); return }
                reconnect.attempt()
                report(.reconnecting)
                let vm: LinkVM
                if let initial = prepared { vm = initial; prepared = nil }
                else { vm = try await authority.discover() }
                let vmID = vm.id
                selected = vmID
                try Task.checkCancellation()
                guard active, epoch == id, self.authority === authority else { return }
                guard authority.entry.account?.boundVM == vmID else { blockRegistration(.locked); return }
                guard !vm.suspended else { throw LinkSuspension(vm: vmID) }
                let connected = try await LinkSocket.connect(vm: vm, media: false)
                guard epoch == id, active, !Task.isCancelled else { connected.close(); return }
                socket = connected
                let channel = LinkControl(commands: bus.commands, availableTraining: bus.availableTraining)
                control = channel
                channel.onReady = { [weak self, weak channel] in
                    guard let self, self.epoch == id, self.authority === authority,
                          let channel, self.control === channel else { return }
                    guard Self.failureStatus(bus.link, account: authority.entry.account, selected: vmID) != .unavailable
                    else { self.blockRegistration(.locked); return }
                    bus.registeredTraining = channel.offeredTraining
                    started = LinkInstant.uptime
                    self.reconnect = LinkReconnect()
                    self.report(.ready)
                    self.ready(connected.mux, authority: authority)
                }
                channel.onRenewal = { [weak self, weak channel, weak bus] in
                    guard let self, let bus, self.epoch == id, self.authority === authority,
                          let channel, self.control === channel,
                          Self.canRenewControl(bus, callsIdle: self.calls.idleForRegistration) else { return }
                    _ = self.reconnectWhenIdle(bus)
                }
                channel.onAction = { [weak self, weak bus] name, arguments in
                    guard let self, self.epoch == id, let bus,
                          let completed = bus.remoteAction(name, arguments) else { return nil }
                    return { [weak self] response in
                        guard self?.epoch == id else { return }
                        completed(response)
                    }
                }
                channel.onCooldown = { [weak self, weak channel] interval in
                    // An immediate background transition can cancel the run
                    // task before the catch below. Record the deadline now.
                    guard let self, self.epoch == id, self.authority === authority,
                          let channel, self.control === channel else { return }
                    let deadline = LinkInstant.uptime + min(3600, max(30, interval))
                    self.retryAt = max(self.retryAt, deadline)
                }
                channel.onRemoval = { [weak self, weak channel] in
                    guard let self, self.epoch == id, self.authority === authority,
                          let channel, self.control === channel else { return }
                    self.revoke(repair: false)
                }
                try await channel.run(connected.mux, node: node)
            } catch {
                guard active, epoch == id, !Task.isCancelled, self.authority === authority else { return }
                let sleeping = error as? LinkSuspension
                if let sleeping { selected = sleeping.vm }
                let next = Self.failureStatus(bus.link, account: authority.entry.account, selected: selected)
                guard next != .unavailable else { blockRegistration(.locked); return }
                stopServices()
                var status: Int?
                var delay: TimeInterval?
                if case LinkFailure.http(let code, let wait) = error {
                    status = code
                    delay = wait
                }
                var wait = sleeping == nil ? backoff.delay(for: status, vm: selected, retry: delay,
                    uptime: started.map { LinkInstant.uptime - $0 } ?? 0) : suspendedPoll.delay()
                var required = (status == 429 || status == 503) && delay != nil
                if case LinkFailure.retryAfter(let remaining) = error {
                    wait = max(wait, min(3600, remaining))
                    required = true
                }
                if required || ([401, 403, 404].contains(status ?? 0) && wait >= 30) {
                    retryAt = max(retryAt, LinkInstant.uptime + wait)
                }
                guard online != false else { report(.offline, suspension: sleeping); return }
                let noRoute = (error as? URLError)?.code == .notConnectedToInternet
                report(noRoute ? .offline : next, suspension: sleeping)
                if bus.link.suspended { wait = max(15, wait) }
                if let vm = reconnect.takeWake(status: status, vm: selected, retry: delay) {
                    await authority.wakeIfNeeded(vm)
                    guard active, epoch == id, !Task.isCancelled, self.authority === authority else { return }
                }
                reconnect.wait()
                if recovery.expedite(waiting: true, deadline: retryAt, at: LinkInstant.uptime) { continue }
                let pause = wait
                let sleeper = Task<Void, Never> { try? await Task.sleep(for: .seconds(pause)) }
                delayTask = sleeper
                await sleeper.value
                if epoch == id { delayTask = nil }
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
            while !Task.isCancelled, self?.registered === mux, authority.entry.account != nil {
                let seconds = max(1, authority.nextRotation)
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
