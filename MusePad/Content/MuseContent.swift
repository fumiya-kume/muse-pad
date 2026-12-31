#if os(iOS)
import SwiftUI
import Combine
import UIKit
import CryptoKit

@MainActor final class MuseContent: ObservableObject {
    struct Shot: Equatable {
        let id = UUID()
        let asset: RoomAsset
    }

    struct Prompt: Equatable, Identifiable {
        let id = UUID()
        let epoch: UUID
        let name: String
        let revision: UUID
        let host: String
    }

    struct Transfer {
        let id = UUID()
        let epoch: UUID
        let slot: String
        let archive: RoomArchive
        let remote: Bool
    }

    /// The paired VM can be asleep while its verified room remains usable.
    /// A retained owner identifier alone is never proof of access.
    private struct Registration: Equatable {
        let owner: String?
        let readable: Bool
        let connected: Bool

        init(_ link: RoomLinkState) {
            owner = link.owner
            readable = link.registrationVerified
            connected = readable && link.status == .ready
        }
    }

    private let root: URL
    private let erasure: RoomArchive.Erasure
    private var awaitingErasure = false
    private let defaults: UserDefaults
    private let resetKey = "content.pendingErase"
    private let stopFallbackKey = "content.pendingWidgetStops"
    @Published private var unsavedStops = Set<String>()
    private var previous = RoomConditions()
    private var pulse: Task<Void, Never>?
    let delivery = NoticeDelivery()
    private var sceneWarnings = Set<UUID>()
    private var signals: NSObjectProtocol?
    private var registrationObserver: AnyCancellable?
    private var dataObserver: AnyCancellable?
    private var operationCycle = UUID()
    private var verification: Task<Void, Never>?
    private var waitingForVerification: UUID?
    private var postponed = [UUID: Set<String>]()

    weak var bus: RoomBus?
    private(set) var archive: RoomArchive?
    private(set) var owner: String?
    private(set) var epoch = UUID()
    let network = WidgetNetwork()
    private(set) var widgetRecovery = WidgetRecovery()
    let now: () -> Date
    @Published private(set) var library = RoomLibrary()
    @Published private(set) var problem = false
    @Published private(set) var prompt: Prompt?
    @Published private(set) var transfer: Transfer?
    private(set) var shot: Shot?

    init(root: URL = URL.applicationSupportDirectory.appending(path: "RoomContents", directoryHint: .isDirectory),
         defaults: UserDefaults = .standard, erasure: RoomArchive.Erasure = .init(),
         now: @escaping () -> Date = { Date() }) {
        self.root = root
        self.erasure = erasure
        self.defaults = defaults
        self.now = now
    }

    func install(in bus: RoomBus) {
        self.bus = bus
        bus.retain(self)
        bus.guides["scene"] = RoomDesign.brief
        bus.guides["widgets"] = RoomDesign.widgets
        bus.guides["notices"] = RoomDesign.notices
        bus.preparationTimes = { [weak self] date in
            guard let self, self.available, self.owner != nil else { return [] }
            return self.library.preparationTimes(after: date, zone: self.delivery.zone())
        }
        bus.revokeScheduledRetries = { [weak self] in self?.revokeScheduledRetries() }
        bus.offlineContents = { [weak self] in
            guard let self, self.available, let bus = self.bus,
                  bus.link.owner == nil, [.unpaired, .enrolling].contains(bus.link.status), self.owner == nil,
                  self.archive != nil, !self.problem, self.transfer == nil,
                  !self.defaults.bool(forKey: self.resetKey) else { return .unknown }
            let room = self.library
            if room == RoomLibrary() { return .empty }
            guard room.panels.isEmpty, room.notices.isEmpty, room.deviceChat == nil,
                  room.attempted.isEmpty else { return .unknown }
            if !room.assets.isEmpty { return room.memo.isEmpty ? .media : .memoAndMedia }
            return room.memo.isEmpty ? .unknown : .memo
        }
        bindMemo()
        network.permits = { [weak self] panel in self?.mayServe(panel) == true }
        bus.resolveWidget = { [weak self] word in self?.resolve(word) }
        bus.deferWidgetQuestion = { [weak self] token in
            guard let self, let question = self.prompt, question.id == token else { return }
            self.later(question)
        }
        bus.scene = { [weak self] size, panel, phase, dark in
            self?.render(size: size, panel: panel, phase: phase, dark: dark) ?? AnyView(EmptyView())
        }
        bus.widget = { [weak self] name in self?.widget(name) ?? AnyView(EmptyView()) }
        bus.contentSettings = { [weak self] in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(ContentSettings(model: self, session: self.epoch).id(self.epoch))
        }
        bus.contentOverlay = { [weak self] in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(WidgetApproval(model: self))
        }
        bus.prepareWidgetAnswer = { [weak self] token in
            let start = self?.authority(forSpeech: token)
            return { [weak self] text in self?.spoken(text, token: token, started: start) ?? false }
        }
        bus.consumeSpokenAnswer = { [weak self] text, token in
            // A direct answer has no evidence from the start of speech.
            // It must never approve a protected room.
            guard let self else { return false }
            let access = self.bus?.passcodeSet == false ? self.authority(forSpeech: token) : nil
            return self.spoken(text, token: token, started: access)
        }
        for operation in SpaceOperation.allCases {
            bus.register(operation.protectedCommand { [weak self] fields in
                guard let self else { throw RoomFailure("Content unavailable") }
                let captured = self.operationCycle
                let result = try await self.run(operation, fields)
                return RoomReply(result, authorized: { [weak self] in
                    guard let self, self.operationCycle == captured, self.available,
                          self.owner != nil, self.bus?.link.status == .ready else { return false }
                    return true
                })
            })
        }
        // Conditions may stay identical across a failed re-read. Observe the
        // new registration directly, including a brief lock between UI frames.
        registrationObserver = bus.$link.map(Registration.init).removeDuplicates().dropFirst()
            .sink { [weak self] value in self?.registrationChanging(to: value) }
        dataObserver = NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)
            .sink { [weak self] _ in self?.seal() }
        bus.onReset { [weak self] in self?.suspendForErasure() }
        bus.onOwnerErase(.content) { [weak self] in
            guard let self else { throw RoomFailure("Content unavailable") }
            try self.eraseOwnerData()
        }
        bus.onChange { [weak self] state in self?.changed(state) }
        signals = NotificationCenter.default.addObserver(forName: UIApplication.significantTimeChangeNotification,
                                                         object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.reschedule() }
        }
        if bus.conditions.foreground { changed(bus.conditions) }
    }

    deinit {
        if let signals { NotificationCenter.default.removeObserver(signals) }
        pulse?.cancel()
        verification?.cancel()
    }

    private var verified: Bool {
        guard !awaitingErasure, let bus, bus.conditions.foreground,
              UIApplication.shared.isProtectedDataAvailable else { return false }
        return Registration(bus.link).readable
    }

    var available: Bool {
        archive != nil && !problem && verified && owner == bus?.link.owner
    }

    private func bindMemo() {
        let captured = epoch
        bus?.saveMemo = { [weak self] input in
            guard let self, captured == self.epoch else { throw RoomFailure("Memo unavailable") }
            try self.pin(input)
        }
    }

    private func registrationChanging(to incoming: Registration) {
        // @Published sends in willSet. Invalidate immediately using the new
        // value. Never open or erase an archive while Link is mid-restore.
        if !incoming.connected {
            operationCycle = UUID()
            if transfer?.remote == true { transfer = nil }
        }
        if !incoming.readable || incoming.owner != owner { seal() }
        guard incoming.readable, archive == nil else { return }
        let generation = epoch
        Task { @MainActor [weak self] in
            guard let self, self.epoch == generation, let bus = self.bus,
                  Registration(bus.link) == incoming, self.verified, self.archive == nil else { return }
            self.changed(bus.conditions)
        }
    }

    /// Drop the private snapshot, not the protected files. Only confirmed
    /// removal or a verified different owner can retire a saved library.
    private func seal() {
        epoch = UUID()
        widgetRecovery = WidgetRecovery()
        archive = nil
        owner = nil
        stopWork()
        postponed.removeAll()
        unsavedStops.removeAll()
        sceneWarnings.removeAll()
        library = RoomLibrary()
        problem = false
        guard let bus else { return }
        bindMemo()
        bus.memo = ""
        bus.widgets = []
        bus.scheduledWidget = nil
        bus.scheduledWidgetsBySide = [:]
        bus.selectedWidget = nil
        bus.customScene = false
        bus.contentRevision = UUID()
    }

    private func changed(_ state: RoomConditions) {
        guard let bus else { return }
        let last = previous
        previous = state
        if !state.foreground {
            stopWork(leavingForeground: true)
            return
        }
        // Link restores protected credentials at its earlier foreground callback.
        // Consult its live snapshot so initial launch cannot erase an existing pairing.
        guard verified else {
            if archive != nil || owner != nil { seal() }
            return
        }
        if owner != bus.link.owner || archive == nil {
            mount(scope: bus.link.owner)
        }
        guard archive != nil else { return }
        if !last.foreground {
            sceneWarnings.removeAll()
            emit()
        }
        if state.modal || state.phoneBusy || state.manualRest || state.autoRest { network.revoke() }
        if !state.ready, transfer?.remote == true { transfer = nil }
        if state.night != last.night || state.phase != last.phase { refreshScene() }
        updatePrompt()
        if pulse == nil || last.ready != state.ready || last.presenceAllowed != state.presenceAllowed {
            reschedule()
        }
    }

    private func stopWork(leavingForeground: Bool = false) {
        operationCycle = UUID()
        pulse?.cancel()
        pulse = nil
        if leavingForeground { delivery.suspend() }
        else { delivery.stop() }
        network.revoke()
        clearPrompt()
        shot = nil
        transfer = nil
    }

    private func mount(scope: String?) {
        guard verified, scope == bus?.link.owner else { return }
        stopWork()
        epoch = UUID()
        widgetRecovery = WidgetRecovery()
        bindMemo()
        owner = scope
        postponed.removeAll()
        unsavedStops.removeAll()
        sceneWarnings.removeAll()
        archive = nil
        library = RoomLibrary()
        let store = RoomArchive(root: root, scope: scope, erasure: erasure)
        do {
            // Honor unfinished removals from earlier releases. Record a verified
            // owner change before deletion can remove just the old index.
            if defaults.bool(forKey: resetKey) { try store.erase() }
            var snapshot = try store.load { defaults.set(true, forKey: resetKey) }
            try restoreStops(in: store, to: &snapshot)
            library = snapshot
            defaults.removeObject(forKey: resetKey)
            archive = store
            problem = false
        } catch { problem = true }
        emit()
        bus?.preparationsChanged()
    }

    private func suspendForErasure() {
        awaitingErasure = true
        seal()
    }

    /// Link calls this on every confirmed attempt, including recovery before
    /// the library was ever mounted. No index or old owner is needed to erase
    /// the room's private directory. Files selected by the owner live outside it.
    private func eraseOwnerData() throws {
        if !awaitingErasure { suspendForErasure() }
        defaults.set(true, forKey: resetKey)
        do {
            guard UIApplication.shared.isProtectedDataAvailable else {
                throw RoomFailure("Private storage unavailable")
            }
            try RoomArchive(root: root, scope: nil, erasure: erasure).erase()
            defaults.removeObject(forKey: resetKey)
            defaults.removeObject(forKey: stopFallbackKey)
            awaitingErasure = false
            problem = false
        } catch {
            problem = true
            throw error
        }
    }

    func retry() {
        guard let bus, verified else { return }
        mount(scope: bus.link.owner)
        updatePrompt()
        reschedule()
    }

    func requireActive(remote: Bool) throws -> RoomBus {
        guard !Task.isCancelled, let bus, available else { throw RoomFailure("Content or owner unavailable") }
        if remote && (owner == nil || bus.link.status != .ready) { throw RoomFailure("Connection unavailable") }
        return bus
    }

    func commit(_ edit: (inout RoomLibrary) throws -> Void) throws {
        _ = try requireActive(remote: false)
        guard let archive else { throw RoomFailure("Private storage unavailable") }
        var next = library
        try edit(&next)
        guard next != library else { return }
        try archive.publish(next)
        // All pending refusals are already included in this snapshot.
        // A cleanup error leaves them marked for retry, never as grants.
        try? finishStops(in: archive)
        widgetRecovery.keep(Set(next.panels.map(\.name)))
        let revisions = Set(next.panels.map(\.access.revision))
        postponed = postponed.filter { revisions.contains($0.key) }
        for old in library.panels {
            let replacement = next.panel(old.name)
            if replacement?.access != old.access || replacement?.asset != old.asset {
                network.revoke(name: old.name)
            }
        }
        if let shot, !next.actions.values.contains(shot.asset) { self.shot = nil }
        delivery.cancelIfChanged(in: next)
        let changed = library.notices != next.notices || library.attempted != next.attempted
        library = next
        emit()
        if changed { bus?.preparationsChanged() }
        updatePrompt()
    }

    func begin(slot: String, remote: Bool) throws -> Transfer {
        _ = try requireActive(remote: remote)
        guard transfer == nil, let archive else { throw RoomFailure("Asset transfer busy") }
        let token = Transfer(epoch: epoch, slot: slot, archive: archive, remote: remote)
        transfer = token
        return token
    }

    func verify(_ token: Transfer) throws {
        guard epoch == token.epoch, transfer?.id == token.id, archive === token.archive else {
            throw RoomFailure("Transfer cancelled")
        }
        _ = try requireActive(remote: token.remote)
    }

    func finish(_ token: Transfer) {
        if transfer?.id == token.id { transfer = nil }
    }

    func cancelTransfer(matching slot: String) {
        if transfer?.slot == slot { transfer = nil }
    }

    func pin(_ text: String) throws { try commit { $0.memo = SpaceInput.memo(text) } }

    private func emit() {
        guard let bus else { return }
        if bus.memo != library.memo { bus.memo = library.memo }
        let widgets = library.panels.map {
            RoomWidget(id: $0.name, name: $0.name, full: $0.layout.size == "full", right: $0.layout.side == "right", words: $0.words)
        }
        if bus.widgets != widgets { bus.widgets = widgets }
        updateWindow()
        refreshScene()
    }

    private func resolve(_ word: String) -> String? {
        guard available else { return nil }
        let key = SpokenText.key(word)
        if word.isEmpty { return library.panels.last?.name }
        guard !key.isEmpty else { return nil }
        return library.panels.last(where: { $0.words.contains { SpokenText.key($0) == key } })?.name ??
            library.panels.last(where: { SpokenText.key($0.name) == key })?.name
    }

    func play(_ asset: RoomAsset) throws {
        let bus = try requireActive(remote: true)
        guard let archive, !bus.media.video, !bus.browserVisible,
              FileManager.default.fileExists(atPath: archive.file(asset).path) else {
            throw RoomFailure("Action unavailable")
        }
        sceneWarnings.remove(asset.id)
        shot = Shot(asset: asset)
        refreshScene()
    }

    // A one-shot owns only its playback token. Re-evaluate the live room,
    // light and activity on completion, even if the base changed meanwhile.
    var displayedScene: RoomAsset? {
        guard available, let state = bus?.conditions else { return nil }
        return visible(phase: state.phase, dark: state.night)
    }

    private func visible(phase: RoomPhase, dark: Bool) -> RoomAsset? {
        if let shot { return shot.asset }
        let day = library.day, night = library.night
        let alternate = dark ? day : night
        let candidates = [library.loop(phase: phase, dark: dark), library.background(dark: dark), alternate]
        return candidates.compactMap { $0 }.first {
            !sceneWarnings.contains($0.id) && ($0.kind != .image || $0.pixels?.safeForDisplay(panorama: true) != false)
        }
    }

    private func refreshScene() {
        guard let bus else { return }
        let show = displayedScene != nil
        if bus.customScene != show { bus.customScene = show }
        bus.contentRevision = UUID()
    }

    private func render(size: CGSize, panel: RoomPanel, phase: RoomPhase, dark: Bool) -> AnyView {
        guard let bus, let archive, available,
              let asset = visible(phase: phase, dark: dark) else { return AnyView(EmptyView()) }
        let token = shot?.id
        let captured = epoch
        let view = RoomPanorama(size: size, panel: panel, asset: asset, url: archive.file(asset),
                                active: bus.conditions.foreground && !bus.browserVisible,
                                request: token) { [weak self] success in
            self?.sceneEnded(asset, request: token, epoch: captured, success: success)
        }
        return AnyView(view.id(captured))
    }

    func sceneEnded(_ asset: RoomAsset, request: UUID?, epoch captured: UUID, success: Bool) {
        guard available, epoch == captured, request == shot?.id else { return }
        guard displayedScene == asset else { return }
        if !success { sceneWarnings.insert(asset.id) }
        shot = nil
        refreshScene()
    }

    private func mayServe(_ panel: SavedPanel) -> Bool {
        guard available, owner != nil, let bus, !bus.conditions.modal, !bus.conditions.phoneBusy,
              !bus.conditions.autoRest, !bus.conditions.manualRest,
              let live = library.panel(panel.name) else { return false }
        return panel.asset == live.asset && panel.access.revision == live.access.revision &&
            panel.access.allowed == live.access.allowed
    }

    private func widget(_ name: String) -> AnyView {
        guard let archive, let panel = library.panel(name), mayServe(panel) else { return AnyView(EmptyView()) }
        let captured = epoch
        let renderID = [captured.uuidString, panel.asset.id.uuidString, panel.access.allowed.joined(separator: ",")]
        let view = WidgetCanvas(panel: panel, url: archive.file(panel.asset), network: network,
                                recovery: widgetRecovery, monitorVisible: { [weak bus] in
            guard let bus else { return false }
            return bus.conditions.foreground && !bus.conditions.pendingDecision && !bus.browserVisible &&
                !bus.phoneCardVisible && !bus.trainingVisible && bus.media.invitation == nil
        }) { [weak self] in
            guard let self, self.epoch == captured else { return false }
            return self.mayServe(panel)
        }
        return AnyView(view.id(renderID))
    }
}
#endif

#if os(iOS)
// MARK: - Civil clock and dedicated preparation conversation

extension MuseContent {
    /// A change to required presence can leave conversation access open.
    /// Record the cancellation now even when RoomConditions will not change.
    private func revokeScheduledRetries() {
        defer { delivery.stop() }
        guard available, let owner, owner == bus?.link.verifiedMediaOwner,
              let archive, let pending = library.pendingNotices, !pending.isEmpty else { return }
        do {
            // A failed widget save can leave a confirmed denial ahead of
            // the index. Only that exact pending host may join the closure.
            guard try archive.matchesPublished(library, applyingStops: {
                self.stopPending($0, host: $1)
            }) else { return }
            try commit { next in
                for name in pending.keys { next.closePending(for: name) }
            }
        } catch {
            // The in-memory revision already denies the old writer. The
            // scheduler rechecks the same revision and storage on its next tick.
            return
        }
    }

    private func reschedule() {
        pulse?.cancel()
        guard available else { pulse = nil; return }
        tick()
        pulse = Task { [weak self] in
            while !Task.isCancelled {
                let remaining = 30 - Date.now.timeIntervalSince1970.truncatingRemainder(dividingBy: 30)
                do { try await Task.sleep(for: .seconds(max(0.05, remaining))) } catch { return }
                self?.tick()
            }
        }
    }

    private func updateWindow() {
        var calendar = Calendar.autoupdatingCurrent
        calendar.timeZone = delivery.zone()
        let dueBySide = library.scheduledBySide(at: RoomMinute(at: now(), calendar: calendar))
        if bus?.scheduledWidgetsBySide != dueBySide { bus?.scheduledWidgetsBySide = dueBySide }
        let due = dueBySide.values.min()
        if bus?.scheduledWidget != due { bus?.scheduledWidget = due }
    }

    func tick() {
        guard available else { return }
        updateWindow()
        delivery.tick(self)
    }
}

// MARK: - Host approval, bound to an owner epoch and a full widget revision

extension MuseContent {
    private var canPrompt: Bool {
        guard let bus, owner != nil, available,
              !bus.conditions.modal, !bus.phoneBusy, !bus.phoneCardVisible, !bus.phonePromptVisible, !bus.browserVisible,
              !bus.trainingVisible,
              !bus.conditions.manualRest, !bus.conditions.autoRest, bus.media.invitation == nil else { return false }
        return true
    }

    private func authority(forSpeech token: UUID) -> WidgetAuthority? {
        guard let bus, canPrompt, let prompt, prompt.id == token, bus.spokenPromptID == token,
              valid(prompt), !bus.conditions.muted, !bus.conditions.holdInput,
              bus.link.status == .ready, bus.chatAllowed else { return nil }
        return WidgetAuthority(bus, on: .prompt)
    }

    private func clearPrompt() {
        if let waitingForVerification { bus?.retireQuestion(waitingForVerification) }
        verification?.cancel()
        verification = nil
        if let prompt, bus?.spokenPromptID == prompt.id { bus?.spokenPromptID = nil }
        waitingForVerification = nil
        prompt = nil
    }

    private func valid(_ question: Prompt) -> Bool {
        guard available, question == prompt, question.epoch == epoch, owner != nil,
              let access = library.panel(question.name)?.access else { return false }
        return access.revision == question.revision && access.pending.contains(question.host) &&
            postponed[question.revision]?.contains(question.host) != true
    }

    func updatePrompt() {
        if bus?.phonePromptVisible == true || bus?.trainingVisible == true { clearPrompt(); return }
        if let prompt {
            if valid(prompt), waitingForVerification == prompt.id {
                bus?.spokenPromptID = nil
                return
            }
            if valid(prompt), canPrompt { return }
            clearPrompt()
        }
        guard canPrompt else { return }
        for panel in library.panels {
            let revision = panel.access.revision
            guard let host = panel.access.pending.first(where: { postponed[revision]?.contains($0) != true })
            else { continue }
            prompt = Prompt(epoch: epoch, name: panel.name, revision: revision, host: host)
            return
        }
    }

    func promptAppeared(_ question: Prompt) {
        if valid(question), canPrompt, waitingForVerification == nil {
            bus?.spokenPromptID = question.id
            bus?.activity()
        }
    }

    func promptDisappeared(_ question: Prompt) {
        if bus?.spokenPromptID == question.id { bus?.spokenPromptID = nil }
    }

    func later(_ question: Prompt) {
        guard valid(question) else { return }
        postponed[question.revision, default: []].insert(question.host)
        clearPrompt()
        updatePrompt()
    }

    func choose(_ decision: WidgetAccess.Choice, for question: Prompt) {
        // A second tap can arrive before the local verification sheet opens.
        // A refusal on that same visible question cancels the queued request.
        let cancelling = decision == .decline && waitingForVerification == question.id
        guard let bus, valid(question), canPrompt, bus.spokenPromptID == question.id || cancelling,
              let access = WidgetAuthority(bus, on: .prompt) else { return }
        if decision == .decline || access.canGrant {
            apply(decision, to: question)
            return
        }
        guard waitingForVerification == nil else { return }
        let policy = bus.trainingPolicyRevision
        let proof = bus.trainingPhoneRevision
        let presence = bus.chatPermissionRevision
        let request = OwnerQuestion(id: question.id, kind: .widget,
            title: cabinText("Widget network access", "ウィジェットの通信許可", "小组件网络访问", "小工具網路存取"),
            message: question.name + "\n\n" + question.host,
            action: decision == .remember ? cabinText("Always allow", "常に許可", "始终允许", "始終允許")
                                         : cabinText("Allow this version", "この版だけ許可", "允许此版本", "允許此版本")) { [weak self, weak bus] in
                guard let self, let bus, self.waitingForVerification == question.id, self.valid(question),
                      bus.trainingPolicyRevision == policy, bus.trainingPhoneRevision == proof,
                      bus.chatPermissionRevision == presence, bus.passcodeSet else { return false }
                return true
            }
        waitingForVerification = question.id
        bus.spokenPromptID = nil
        verification = Task { [weak self, weak bus] in
            guard let bus, !Task.isCancelled, self?.valid(question) == true else { return }
            // Do not turn an intervening reconnection into an implicit
            // approval. A local owner can explicitly confirm this one choice.
            let allowed: Bool
            if WidgetAuthority(bus, on: .prompt) == access {
                if let verify = bus.authorizeQuestion { allowed = await verify(request) }
                else { allowed = await bus.authorizeOwner?() == true }
            } else { allowed = false }
            guard !Task.isCancelled, let self, self.waitingForVerification == question.id else { return }
            self.verification = nil
            self.waitingForVerification = nil
            if self.valid(question), WidgetAuthority(bus, on: .prompt) == access {
                // Cancelling PIN review declines only the original request.
                self.apply(allowed ? decision : .decline, to: question)
            } else {
                self.clearPrompt()
                self.updatePrompt()
            }
        }
    }

    /// Suppression is bound to the random revision of exactly one named
    /// widget. Even the emergency preference contains no owner, widget name
    /// or hostname. It cannot grant access or match a later full save.
    private static func stopKey(_ revision: UUID, _ host: String) -> String {
        Data(SHA256.hash(data: Data((revision.uuidString + "/" + host).utf8))).base64EncodedString()
    }

    var widgetStopsPending: Bool { !unsavedStops.isEmpty }

    func stopPending(_ panel: SavedPanel, host: String) -> Bool {
        unsavedStops.contains(Self.stopKey(panel.access.revision, host))
    }

    private func restoreStops(in store: RoomArchive, to snapshot: inout RoomLibrary) throws {
        let keys = try store.loadWidgetStops().union(defaults.stringArray(forKey: stopFallbackKey) ?? [])
        guard !keys.isEmpty else { return }
        for index in snapshot.panels.indices {
            let access = snapshot.panels[index].access
            for host in access.hosts {
                let key = Self.stopKey(access.revision, host)
                guard keys.contains(key) else { continue }
                try snapshot.panels[index].access.decide(.decline, hosts: [host], revision: access.revision)
                unsavedStops.insert(key)
            }
        }
        if unsavedStops.isEmpty {
            try store.clearWidgetStops()
            defaults.removeObject(forKey: stopFallbackKey)
        }
    }

    private func finishStops(in store: RoomArchive) throws {
        guard widgetStopsPending else { return }
        try store.clearWidgetStops()
        defaults.removeObject(forKey: stopFallbackKey)
        unsavedStops.removeAll()
    }

    func retryWidgetStops() throws {
        _ = try requireActive(remote: false)
        guard let archive, widgetStopsPending else { return }
        try archive.publish(library)
        try finishStops(in: archive)
    }

    /// A refusal takes effect before the first write. A late page callback
    /// must see the revoked permission even if the disk is full.
    private func refuse(host: String, name: String, revision: UUID) throws {
        _ = try requireActive(remote: false)
        guard let archive else { throw RoomFailure("Private storage unavailable") }
        var next = library
        try next.edit(name, revision: revision) { live in
            try live.access.decide(.decline, hosts: [host], revision: revision)
        }
        if next != library {
            unsavedStops.insert(Self.stopKey(revision, host))
            library = next
            network.revoke(name: name)
            do { try archive.saveWidgetStops(unsavedStops) }
            catch {
                // This independent marker also survives a locked/unlocked
                // cycle when the protected directory could not be written.
                defaults.set(unsavedStops.sorted(), forKey: stopFallbackKey)
            }
            emit()
            updatePrompt()
        }
        try retryWidgetStops()
    }

    var widgetStopExplanation: String {
        cabinText("Access stopped. The denial couldn't be saved to the library. Check free space, then retry in room settings.",
                  "通信を停止しました。拒否の設定を保存できませんでした。空き容量を確認し、部屋の設定で保存を再試行してください。",
                  "已停止访问。拒绝决定未能写入资料库。请检查可用空间，然后在房间设置中重试保存。",
                  "已停止存取。拒絕決定未能寫入資料庫。請檢查可用空間，然後在房間設定中重試儲存。")
    }

    private func apply(_ choice: WidgetAccess.Choice, to question: Prompt) {
        guard valid(question) else { return }
        do {
            if choice == .decline {
                try refuse(host: question.host, name: question.name, revision: question.revision)
                return
            }
            try commit { library in
                try library.edit(question.name, revision: question.revision) { panel in
                    try panel.access.decide(choice, hosts: [question.host], revision: question.revision)
                }
            }
        } catch {
            if choice == .decline, unsavedStops.contains(Self.stopKey(question.revision, question.host)) {
                bus?.notify(widgetStopExplanation)
            } else {
                bus?.notify(cabinText("Couldn’t save that decision. Review access in room settings.",
                                      "許可を保存できませんでした。部屋の設定でご確認ください。",
                                      "未能保存此决定。请在房间设置中查看访问权限。",
                                      "未能儲存此決定。請在房間設定中檢視存取權限。"))
            }
            // An effective refusal may already have advanced to another host.
            if prompt == question { later(question) }
            updatePrompt()
        }
    }

    var settingsAuthority: WidgetAuthority? {
        guard let bus, available else { return nil }
        return WidgetAuthority(bus, on: .settings)
    }

    func setAccess(_ choice: WidgetAccess.Choice, panel: SavedPanel, host: String) async throws {
        try setAccess(choice, panel: panel, host: host, displayed: settingsAuthority)
    }

    /// Commit synchronously with the owner's tap. An old menu cannot transfer
    /// its grant to a reopened sheet or to a newly trusted phone.
    func setAccess(_ choice: WidgetAccess.Choice, panel: SavedPanel, host: String,
                   displayed: WidgetAuthority?) throws {
        _ = try requireActive(remote: false)
        guard let displayed, let current = settingsAuthority, current.sameWindow(as: displayed),
              choice == .decline || (displayed.canGrant && current == displayed) else {
            throw RoomFailure("Owner verification required")
        }
        if choice == .decline {
            try refuse(host: host, name: panel.name, revision: panel.access.revision)
            return
        }
        guard !stopPending(panel, host: host) else { throw RoomFailure("Permission save pending") }
        try commit { library in
            try library.edit(panel.name, revision: panel.access.revision) { current in
                guard current.access.choices[host] == panel.access.choices[host] else {
                    throw RoomFailure("Permission already changed")
                }
                try current.access.decide(choice, hosts: [host], revision: panel.access.revision)
            }
        }
    }

    private func spoken(_ input: String, token: UUID, started: WidgetAuthority?) -> Bool {
        guard let prompt, token == prompt.id, token == bus?.spokenPromptID, canPrompt,
              valid(prompt) else { return false }
        let key = SpokenText.key(input)
        let negative = ["no", "deny", "decline", "dontallow", "いいえ", "拒否", "許可しない", "だめ"]
        let words = SpokenText.normalized(input).split(whereSeparator: { !$0.isLetter })
        if negative.contains(key) || words.contains(where: { ["no", "never", "decline", "deny"].contains(String($0)) }) ||
            ["いいえ", "拒否", "許可しない", "だめ", "butno", "dontallow"].contains(where: key.contains) {
            choose(.decline, for: prompt)
            return true
        }
        guard !SpokenText.question(input), !input.contains("？") else { return false }
        let choice: WidgetAccess.Choice
        if ["yes", "allowonce", "allow", "はい", "今回だけ", "今回のみ許可", "この版だけ許可", "許可"].contains(key) {
            choice = .revision
        } else if ["alwaysallow", "remember", "いつも許可", "常に許可"].contains(key) {
            choice = .remember
        } else { return false }
        if let started, started.canGrant, started == authority(forSpeech: token) {
            apply(choice, to: prompt)
        }
        return true
    }
}
#endif
