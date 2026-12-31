#if os(iOS)
import Combine
import CryptoKit
import Darwin
import Foundation
import SwiftUI

private final class FixedReleaseRoute: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor final class RoomReleases: ObservableObject {
    enum State { case initial, checking, unavailable, cancelled, current, unpublished, newer }
    typealias Loader = @MainActor () async throws -> [PublishedBuild]
    typealias Remove = @MainActor (URL) throws -> Void
    typealias Metadata = @MainActor (URL) throws -> Void

    @Published private(set) var state = State.initial
    @Published private(set) var refreshOptIn = false
    @Published private(set) var cleanupPending = false
    @Published private(set) var cannotCheckSharing = false
    @Published private(set) var pageState = ReleasePageState.idle
    private var pageTicket = UUID()
    private var pageTask: Task<Void, Never>?
    private var result: ReleaseReport?
    private let launched: ContinuousClock.Instant
    private let instant: () -> ContinuousClock.Instant
    private let now: () -> Date
    private let load: Loader
    private var lastAttempt: ContinuousClock.Instant?
    private var lastFailed = false
    private var lastCompletion: ContinuousClock.Instant?
    private var check: Task<ReleaseReport?, Never>?
    private var checkID = UUID()
    private var wakeup: Task<Void, Never>?
    private var refresh: Task<Void, Never>?
    private var refreshID: UUID?
    private var chatObservation: AnyCancellable?
    private var chatRecovery: Task<Void, Never>?
    private weak var bus: RoomBus?
    private var consent: Consent?
    private let uptime: () -> TimeInterval
    private typealias Consent = ReleaseConsent
    private var retryOnReconnect = false
    private var connection = UUID()
    private var grantSession = UUID()

    // Foreground entry always retires the old chat writer. A confirmed
    // refusal can outlive it only while the registration, release grant
    // and actual phone restrictions are unchanged.
    private struct NoticeAuthority: Equatable {
        let session: UUID
        let revision: UInt64
        let policy: UUID?
    }

    private func noticeAuthority(_ bus: RoomBus) -> NoticeAuthority {
        NoticeAuthority(session: grantSession, revision: bus.noticePermissionRevision, policy: bus.noticePolicyID)
    }

    // A refusal may arrive after the receipt was published but while the
    // protected setting is unavailable. Keep the decision, not the response
    // or an extra copy on disk. Losing this proof must never replay a POST.
    private struct PendingRefusal: Equatable {
        let saved: Consent
        let retry: Consent
        let installed: String
        let authority: NoticeAuthority
        let connection: UUID
    }
    private var pendingRefusal: PendingRefusal?
    private struct ChatAvailability: Equatable {
        let owner: String?
        let generation: UInt64
        let deviceChatGeneration: UUID?
        let connected: Bool
        let available: Bool

        init(_ value: RoomLinkState) {
            owner = value.verifiedMediaOwner
            generation = value.chatGeneration
            deviceChatGeneration = value.deviceChatGeneration
            connected = value.status == .ready && !value.suspended
            available = connected && !value.awaitingCallEnd &&
                !value.closingCall && value.chatStorage == .ready &&
                !value.chatCreating && !value.sending && value.activeChat == nil
        }
    }
    private let record: URL
    private var receiptFile: URL { record.appendingPathExtension("versions") }
    private var stagingFile: URL { record.appendingPathExtension("pending") }
    private var stagingChecked = false

    // An off setting has no capability to post or resume work. Only the
    // same verified registration can reuse its duplicate-suppression data.
    private struct PastShares: Codable {
        let registration: Data
        let receipts: Consent.Receipts

        static func digest(_ owner: String) -> Data {
            Data(SHA256.hash(data: Data(owner.utf8)))
        }

        var valid: Bool { registration.count == 32 && receipts.valid }
    }

    /// The legacy grant omitted the chat generation. An explicit null or
    /// fields from a withdrawal cannot be used as an intact legacy grant.
    private struct ActiveGrant: Decodable {
        private enum Field: String, CodingKey { case deviceChatGeneration, sharing, registration, receipts }
        let value: Consent

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            value = try Consent(from: decoder)
            guard !fields.contains(.sharing), !fields.contains(.registration), !fields.contains(.receipts),
                  !fields.contains(.deviceChatGeneration) || value.deviceChatGeneration != nil else {
                throw RoomFailure("Inconsistent update setting")
            }
        }
    }

    /// Only deletion uses this view. A damaged destination must not make
    /// prior submissions unreadable or become an implicit new permission.
    private struct WithdrawalHistory: Decodable {
        private enum Field: String, CodingKey {
            case owner, last, announced, announcedThrough, registration, receipts
        }
        let owner: String
        let receipts: Consent.Receipts?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            owner = try fields.decode(String.self, forKey: .owner)
            guard !fields.contains(.registration), !fields.contains(.receipts),
                  try CabinVersion(fields.decode(String.self, forKey: .last)) != nil else {
                throw RoomFailure("Unverified update history")
            }
            if !fields.contains(.announced) && !fields.contains(.announcedThrough) {
                receipts = nil
                return
            }
            let versions = try fields.decode(Set<String>.self, forKey: .announced)
            let through = fields.contains(.announcedThrough) ? try fields.decode(String.self, forKey: .announcedThrough) : nil
            let saved = Consent.Receipts(versions: versions, through: through)
            guard saved.valid else { throw RoomFailure("Invalid version receipts") }
            receipts = saved
        }
    }

    private let preferences: UserDefaults
    private let remove: Remove
    private let metadata: Metadata
    private static let pendingKey = "room.updateSharingRemovalPending"
    private static let withdrawn = Data(#"{"sharing":false}"#.utf8)
    private var awaitingOwnerErase = false
    private var eligible = false
    private var owner: String?

    let current: String
    var installedDate: String? { result?.installedDate }
    var catalog: [PublishedBuild] { result?.catalog ?? [] }

    init(current: String? = nil, record: URL? = nil, preferences: UserDefaults = .standard,
         remove: @escaping Remove = { try FileManager.default.removeItem(at: $0) },
         metadata: Metadata? = nil,
         now: @escaping () -> Date = { Date() },
         instant: @escaping () -> ContinuousClock.Instant = { .now },
         uptime: @escaping () -> TimeInterval = { LinkInstant.uptime }, load: Loader? = nil) {
        self.current = current ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
        self.record = record ?? URL.applicationSupportDirectory.appending(path: "RoomReleaseSetting.json")
        self.preferences = preferences
        self.remove = remove
        self.metadata = metadata ?? { try Self.excludeFromBackup($0) }
        self.now = now
        self.instant = instant
        self.uptime = uptime
        self.launched = instant()
        self.load = load ?? { try await RoomReleases.fetch() }
    }

    var message: String {
        switch state {
        case .initial: return cabinText("Not checked yet", "未確認", "尚未检查", "尚未檢查")
        case .checking: return cabinText("Checking published releases…", "公開版を確認中…", "正在检查公开版本…", "正在檢查公開版本…")
        case .cancelled: return cabinText("Check interrupted. Try again.", "確認を中断しました。もう一度お試しください。", "检查已中断，请重试。", "檢查已中斷，請再試一次。")
        case .unavailable: return cabinText("Couldn’t check releases. Try again when online.",
                                            "公開版を確認できません。オンライン時に再試行してください。",
                  "无法检查公开版本。请联网后重试。", "無法檢查公開版本。請連上網路後再試一次。")
        case .current: return cabinText("You have the latest published version.", "最新の公開版です。", "已安装最新的公开版本。", "已安裝最新的公開版本。")
        case .unpublished: return cabinText("This build is not listed in published releases.", "公開版にこのビルドはありません。",
                  "这个版本未列入公开版本列表。", "這個版本未列入公開版本列表。")
        case .newer: return cabinText("New release", "新しい公開版", "有新版本", "有新版本") + " " + (result?.available?.id ?? "")
        }
    }

    func install(in bus: RoomBus) {
        self.bus = bus
        // Chat repair does not necessarily change RoomConditions. Published
        // values arrive before assignment, so revoke immediately, then consult
        // the live owner and file only after the new link state is installed.
        chatObservation = bus.$link.map(ChatAvailability.init).removeDuplicates().dropFirst()
            .sink { [weak self] availability in self?.chatChanged(availability) }
        bus.onChange { [weak self] status in self?.changed(status) }
        bus.onReset { [weak self] in self?.resetOwner() }
        bus.onOwnerErase(.updates) { [weak self] in
            guard let self else { throw RoomFailure("Update settings unavailable") }
            try self.eraseConsent()
            self.awaitingOwnerErase = false
        }
        bus.register(RoomCommand("muserooms.update", "Check official MusePad release notes. Installation stays with the owner.",
                                 optional: ["install": .init(.boolean, "Ask about installation options")],
                                 timeoutMS: 60_000) { [weak self] fields in
            guard let self else { throw RoomFailure("Updates unavailable") }
            let report = try await self.checkedReport()
            return report.response(installRequested: LinkWire.bool(fields["install"]) == true, handoff: self.pageState)
        })
        bus.register(RoomCommand("muserooms.history", "Read published MusePad changes, newest version first.",
                                 optional: ["version": .init(.string, "Exact published version"),
                                            "since": .init(.string, "Only versions newer than this release")]) { [weak self] fields in
            guard let self else { throw RoomFailure("History unavailable") }
            let report = try await self.checkedReport()
            let builds = try ReleaseCatalog.history(report.catalog, exact: fields["version"] as? String,
                                                    since: fields["since"] as? String)
            let entries: [[String: Any]] = builds.map { entry in
                ["version": entry.id, "date": entry.date, "changes": entry.changes.map { ["what": $0] }]
            }
            return ["current": report.current, "versions": entries]
        })
        changed(bus.conditions)
    }

    private func chatChanged(_ next: ChatAvailability) {
        cancelRefresh()
        if next.owner != owner {
            // Even a fast change away and back invalidates a late reply.
            grantSession = UUID()
            pendingRefusal = nil
        }
        // A fast disconnect and reconnect can be coalesced into one
        // RoomConditions observation. Ordinary chat activity is not a retry.
        if !next.connected {
            connection = UUID()
            retryOnReconnect = false
        }
        guard next.available, next.owner != nil else { return }
        chatRecovery = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self, let bus = self.bus,
                  ChatAvailability(bus.link) == next else { return }
            self.chatRecovery = nil
            self.changed(bus.conditions)
        }
    }

    private func changed(_ status: RoomConditions) {
        chatRecovery?.cancel()
        chatRecovery = nil
        let ownerChanged = owner != status.owner
        owner = status.owner
        if ownerChanged || !status.foreground || !status.ready {
            connection = UUID()
            retryOnReconnect = false
        }
        if ownerChanged { discardPageState() }
        else if !status.foreground { cancelPage() }
        if ownerChanged || !canCheck {
            interrupt()
            cancelRefresh()
        }
        let active = !awaitingOwnerErase && canCheck && status.linked &&
            owner != nil && bus?.link.verifiedMediaOwner == owner
        if active != eligible || ownerChanged {
            eligible = active
            schedule()
        }

        if ownerChanged {
            forgetConsent()
            cannotCheckSharing = false
            cleanupPending = preferences.bool(forKey: Self.pendingKey)
        }
        if preferences.bool(forKey: Self.pendingKey) {
            forgetConsent()
            cleanupPending = true
        }
        // A force quit can leave an unpublished sibling, even before the
        // first grant. Never read or promote it, including before pairing.
        if status.foreground, !stagingChecked {
            do { try cleanStaging() }
            catch {
                // Protection can prevent both saving a refusal and removing
                // the interrupted write. Keep its proof in memory only. No
                // retry may read the staging file or bypass this cleanup.
                if let pendingRefusal, let bus, stillCurrent(pendingRefusal, on: bus) {
                    cancelRefresh()
                    return
                }
                forgetConsent()
                cannotCheckSharing = true
                return
            }
        }
        guard !awaitingOwnerErase, let owner, bus?.link.verifiedMediaOwner == owner else {
            forgetConsent()
            return
        }
        if status.foreground, consent == nil {
            do {
                try restoreSetting(for: owner)
                cannotCheckSharing = false
            } catch { cannotCheckSharing = true; return }
        }
        if status.foreground, !recoverRefusal() { return }
        if status.foreground, let saved = consent {
            let observed = saved.observing(current)
            if observed != saved {
                guard recordMatches(saved) else { return }
                do {
                    try persist(observed) {
                        self.consent == saved && self.owner == owner && self.bus?.link.verifiedMediaOwner == owner &&
                            !self.awaitingOwnerErase && !self.cleanupPending && !self.preferences.bool(forKey: Self.pendingKey) &&
                            self.recordMatches(saved)
                    }
                    consent = observed
                } catch {
                    if (try? (activeRecord() == saved)) == false {
                        forgetConsent()
                        cannotCheckSharing = true
                    }
                    return
                }
            }
        }
        guard maySend else { cancelRefresh(); return }
        guard !retryOnReconnect, refresh == nil, versionChanged, let saved = consent, let bus,
              let send = bus.postUpdate, let choice = saved.destination(for: bus.link.deviceChatGeneration),
              recordMatches(saved) else { return }
        if choice != saved {
            // A full destination repair forfeits the previous first-post
            // reservation. Publish a new destination before even subscribing.
            do {
                try persist(choice) {
                    self.maySend && self.consent == saved && self.recordMatches(saved) &&
                        bus.link.deviceChatGeneration == choice.deviceChatGeneration
                }
            } catch { return }
            consent = choice
        }
        let ticket = UUID()
        let permission = bus.chatPermissionRevision
        let authority = noticeAuthority(bus)
        let generation = bus.link.chatGeneration
        let connection = self.connection
        refreshID = ticket
        refresh = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.refreshID == ticket {
                    self.refresh = nil
                    self.refreshID = nil
                }
            }
            // This check remains valid after committing the new version. The
            // writer also calls it while the POST is waiting to leave the queue.
            let authorized: @MainActor () -> Bool = { [weak self] in
                guard let self, self.refreshID == ticket, self.maySend, let bus = self.bus,
                      bus.chatPermissionRevision == permission, self.noticeAuthority(bus) == authority,
                      bus.link.chatGeneration == generation,
                      bus.link.deviceChatGeneration == choice.deviceChatGeneration else { return false }
                return self.consent?.owner == choice.owner && self.consent?.thread == choice.thread
            }
            let wait = choice.retryWait(at: LinkInstant(wall: self.now(), elapsed: self.uptime()))
            if wait > 0 {
                do { try await Task.sleep(for: .seconds(wait), clock: .continuous) } catch { return }
            }
            guard !Task.isCancelled, authorized(), self.versionChanged, self.consent == choice,
                  self.recordMatches(choice) else { return }
            guard let sent = choice.submitted(self.current) else { return }
            var committed = false
            do {
                try await send(choice.notice(self.current), choice.thread, authorized) {
                    try Task.checkCancellation()
                    guard authorized(), self.versionChanged, self.consent == choice,
                          self.recordMatches(choice) else { throw CancellationError() }
                    // Reservation can still lose its destination or permission.
                    // Publish only at handoff, after every reversible check.
                    try LinkMultiplexer.Admission.atHandoff { permitted in
                        try self.persist(sent) {
                            permitted() && authorized() && self.consent == choice && self.recordMatches(choice)
                        }
                        self.consent = sent
                        committed = true
                    }
                }
            } catch {
                if !Task.isCancelled, authorized() { self.retryOnReconnect = true }
                // A disconnect can cancel this operation just after a refusal
                // arrived. Permit repair of the exact stored choice, without
                // reauthorizing the cancelled writer or any withdrawn grant.
                guard self.refreshID == nil || self.refreshID == ticket, self.pendingRefusal == nil,
                      let bus = self.bus, let saved = self.consent, saved == (committed ? sent : choice),
                      let retry = choice.recovering(self.current, saved: saved, failure: error, now: self.now(),
                                                    uptime: self.uptime())
                else { return }
                self.pendingRefusal = PendingRefusal(saved: saved, retry: retry, installed: self.current,
                                                     authority: authority, connection: connection)
                guard self.recoverRefusal() else { return }
                if !self.retryOnReconnect, self.refreshID == nil {
                    self.changed(bus.conditions)
                }
            }
        }
    }

    private func restoreSetting(for owner: String) throws {
        guard try recordExists() else { return }
        let data = try Data(contentsOf: record)
        // A pending withdrawal always takes precedence, including if a
        // stale positive setting becomes readable during cleanup.
        guard !cleanupPending, let value = try? JSONDecoder().decode(ActiveGrant.self, from: data).value,
              value.owner == owner, CabinVersion(value.last) != nil,
              let resumed = value.restored(at: LinkInstant(wall: now(), elapsed: uptime())) else {
            _ = try withdrawnReceipts(in: data, for: owner)
            cleanupPending = true
            return
        }
        if resumed != value {
            try persist(resumed) {
                self.owner == owner && self.bus?.link.verifiedMediaOwner == owner && !self.awaitingOwnerErase &&
                    !self.cleanupPending && !self.preferences.bool(forKey: Self.pendingKey) && self.recordMatches(value)
            }
        }
        consent = resumed
        refreshOptIn = true
    }

    private func stillCurrent(_ pending: PendingRefusal, on bus: RoomBus) -> Bool {
        pendingRefusal == pending && current == pending.installed && consent == pending.saved &&
            !awaitingOwnerErase && !cleanupPending && refreshOptIn && !preferences.bool(forKey: Self.pendingKey) &&
            owner == pending.saved.owner && bus.link.verifiedMediaOwner == owner &&
            noticeAuthority(bus) == pending.authority && (bus.noticePermissionPending || bus.chatAllowed)
    }

    private func recoverRefusal() -> Bool {
        guard let pending = pendingRefusal else { return true }
        guard let bus, stillCurrent(pending, on: bus) else { pendingRefusal = nil; return false }
        // Releases runs before the phone service on a foreground transition.
        // Keep the original refusal and deadline until settings are restored.
        guard bus.conditions.foreground, !bus.noticePermissionPending, bus.chatAllowed else { return false }
        do {
            // A different, absent or invalid record permanently retires this
            // decision. A read error only defers it. The next attempt must
            // still match both the in-memory grant and the entire live file.
            guard try activeRecord() == pending.saved else {
                pendingRefusal = nil
                return false
            }
            try persist(pending.retry) {
                self.stillCurrent(pending, on: bus) && bus.conditions.foreground && !bus.noticePermissionPending &&
                    bus.chatAllowed && self.recordMatches(pending.saved)
            }
        } catch {
            if !stillCurrent(pending, on: bus) || (try? (activeRecord() == pending.saved)) == false {
                pendingRefusal = nil
            }
            return false
        }
        pendingRefusal = nil
        consent = pending.retry
        retryOnReconnect = connection == pending.connection
        return true
    }

    private func activeRecord() throws -> Consent? {
        guard try recordExists() else { return nil }
        let data = try Data(contentsOf: record)
        return try? JSONDecoder().decode(ActiveGrant.self, from: data).value
    }

    private func recordMatches(_ value: Consent) -> Bool {
        (try? activeRecord()) == value
    }

    private func cancelRefresh() {
        chatRecovery?.cancel()
        chatRecovery = nil
        refreshID = nil
        refresh?.cancel()
        refresh = nil
    }

    private var canCheck: Bool {
        guard let bus else { return false }
        let status = bus.conditions
        return status.foreground && !status.inCall && !status.phoneBusy && !bus.media.inCall && !bus.phoneBusy
    }

    private var versionChanged: Bool {
        consent?.needsNotice(for: current) == true
    }

    private var maySend: Bool {
        guard canCheck, let bus, let choice = consent, !awaitingOwnerErase, !cleanupPending,
              !preferences.bool(forKey: Self.pendingKey), bus.link.verifiedMediaOwner == choice.owner else { return false }
        let status = bus.conditions
        return status.linked && status.ready && !bus.noticePermissionPending && bus.chatAllowed && !status.pendingDecision &&
            !status.manualRest && status.owner == choice.owner && refreshOptIn &&
            ChatAvailability(bus.link).available && bus.postUpdate != nil
    }

    private func schedule() {
        wakeup?.cancel()
        guard eligible, check == nil else { return }
        let delay = max(Duration.zero, instant().duration(to: automaticDeadline))
        wakeup = Task { [weak self] in
            do { try await Task.sleep(for: delay, clock: .continuous) } catch { return }
            guard !Task.isCancelled, let self, self.eligible else { return }
            self.wakeup = nil
            await self.lookup()
        }
    }

    var nextCheck: Date? {
        let sample = instant()
        guard let lastCompletion, ReleaseCadence.reuse(completion: lastCompletion, now: sample) else { return nil }
        let deadline = lastCompletion.advanced(by: .seconds(ReleaseCadence.sharedSeconds))
        return ReleaseCadence.displayed(deadline, at: sample, now: now())
    }

    private var automaticDeadline: ContinuousClock.Instant {
        ReleaseCadence.next(launch: launched, lastAttempt: lastAttempt, failed: lastFailed)
    }

    var nextAutomaticCheck: Date {
        ReleaseCadence.displayed(automaticDeadline, at: instant(), now: now())
    }

    private var safeToLeave: Bool {
        guard let bus else { return false }
        return bus.conditions.allowsReleaseTransition(on: bus)
    }

    typealias OpenPage = @MainActor (URL, @escaping @MainActor (Bool) -> Void) -> Void

    /// Only the visible owner's button can request an external page. There
    /// is no installer or managed schedule in this distribution.
    func requestPage(authorized: @escaping @MainActor () -> Bool, open: @escaping OpenPage) {
        guard let bus, bus.conditions.foreground, authorized(), pageState != .waiting, pageState != .opening,
              let page = URL(string: ReleaseCatalog.page) else { return }
        let owner = bus.link.owner
        let permission = bus.chatPermissionRevision
        let token = UUID()
        pageTicket = token
        let attempt: @MainActor () -> Bool = { [weak self, weak bus] in
            guard let self, self.pageTicket == token else { return true }
            guard let bus, bus.conditions.foreground, owner == bus.link.owner,
                  permission == bus.chatPermissionRevision, authorized() else {
                self.pageState = .cancelled
                return true
            }
            guard self.safeToLeave else { return false }
            self.pageState = .opening
            open(page) { [weak self] accepted in
                guard let self, self.pageTicket == token, self.pageState == .opening else { return }
                guard self.bus?.link.owner == owner else { self.discardPageState(); return }
                self.pageState = accepted ? .opened : .failed
            }
            return true
        }
        guard !attempt() else { return }
        pageState = .waiting
        pageTask = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                if attempt() { return }
            }
        }
    }

    func cancelPage() {
        guard pageState == .waiting else { return }
        discardPageState(next: .cancelled)
    }

    /// An issued system handoff cannot be recalled. Discard its callback and
    /// visible status when the owner changes, even if it never completes.
    private func discardPageState(next: ReleasePageState = .idle) {
        pageTicket = UUID()
        pageTask?.cancel()
        pageTask = nil
        if pageState != next { pageState = next }
    }

    var pageMessage: String {
        switch pageState {
        case .idle: return ""
        case .waiting:
            return cabinText("Waiting for calls, recording, speech and approvals to finish. Stay on this screen to open the release page.",
                             "通話、録音、読み上げ、確認操作が終了するのを待っています。この画面のままお待ちください。",
                      "正在等待通话、录音、朗读和确认操作结束。请留在本页以便打开发布页面。", "正在等候通話、錄音、朗讀和確認操作結束。請停留在本頁以便開啟發佈頁面。")
        case .opening: return cabinText("Opening the release page…", "公開版ページを開いています…", "正在打开发布页面…", "正在開啟發佈頁面…")
        case .opened: return cabinText("The system accepted the request to open the release page. No installation was started.", "システムが公開版ページを開く要求を受け付けました。インストールは開始していません。",
                  "系统已接受打开发布页面的请求，尚未开始安装。", "系統已接受開啟發佈頁面的要求，尚未開始安裝。")
        case .failed: return cabinText("The release page could not be opened.", "公開版ページを開けませんでした。", "无法打开发布页面。", "無法開啟發佈頁面。")
        case .cancelled: return cabinText("Opening the page was cancelled.", "公開版ページへの移動を取り消しました。", "已取消打开发布页面。", "已取消開啟發佈頁面。")
        }
    }

    func lookup() async {
        _ = try? await checkedReport()
    }

    /// The UI and both commands share a lookup. Only a completed successful
    /// request grants its callers a report. A stale task cannot overwrite a retry.
    private func checkedReport() async throws -> ReleaseReport {
        try Task.checkCancellation()
        guard canCheck else { throw RoomFailure("Release check interrupted") }
        if ReleaseCadence.reuse(completion: lastCompletion, now: instant()) {
            guard let result else { throw RoomFailure("Release check unavailable") }
            return result
        }
        if check == nil {
            wakeup?.cancel()
            let id = UUID()
            checkID = id
            lastCompletion = nil
            result = nil
            state = .checking
            check = Task { [weak self, load, current] in
                let outcome: ReleaseReport?
                do {
                    try Task.checkCancellation()
                    let catalog = try await load()
                    try Task.checkCancellation()
                    outcome = ReleaseReport(current: current, catalog: catalog)
                } catch {
                    if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                        if self?.checkID == id { self?.cancelLookup() }
                        return nil
                    }
                    outcome = nil
                }
                guard let self, self.checkID == id else { return nil }
                guard self.canCheck else { self.interrupt(); return nil }
                self.check = nil
                self.lastAttempt = self.instant()
                self.lastCompletion = self.lastAttempt
                self.lastFailed = outcome == nil
                self.result = outcome
                switch outcome?.status {
                case .newer: self.state = .newer
                case .current: self.state = .current
                case .unpublished: self.state = .unpublished
                case nil: self.state = .unavailable
                }
                self.schedule()
                return outcome
            }
        }
        let id = checkID
        let outcome = await check?.value
        try Task.checkCancellation()
        guard id == checkID, canCheck else { throw RoomFailure("Release check interrupted") }
        guard let outcome else { throw RoomFailure("Release check unavailable") }
        return outcome
    }

    private func interrupt() {
        checkID = UUID()
        guard let check else { return }
        self.check = nil
        check.cancel()
        state = .cancelled
    }

    func cancelLookup() {
        guard check != nil else { return }
        interrupt()
        // Never cache cancellation as a result. A manual retry can run now,
        // but a timer already due must not immediately undo the user's choice.
        lastAttempt = instant()
        lastFailed = false
        schedule()
    }

    private nonisolated static func fetch() async throws -> [PublishedBuild] {
        let settings = URLSessionConfiguration.ephemeral
        settings.httpShouldSetCookies = false
        settings.httpCookieStorage = nil
        settings.urlCredentialStorage = nil
        settings.urlCache = nil
        settings.timeoutIntervalForRequest = 12
        settings.timeoutIntervalForResource = 20
        let session = URLSession(configuration: settings, delegate: FixedReleaseRoute(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        // One deadline for all pages. Expiration is a failed check eligible
        // for backoff, distinct from the owner cancelling an active lookup.
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        return try await withThrowingTaskGroup(of: [PublishedBuild].self) { tasks in
            defer { tasks.cancelAll() }
            tasks.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                throw URLError(.timedOut)
            }
            tasks.addTask {
                var scan = ReleaseCatalog.Scan()
                while let url = scan.url {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                    var request = URLRequest(url: url)
                    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                    request.setValue("MusePad", forHTTPHeaderField: "User-Agent")
                    let (stream, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
                          http.value(forHTTPHeaderField: "Content-Range") == nil,
                          http.expectedContentLength <= Int64(scan.remaining) else {
                        throw RoomFailure("Release service unavailable")
                    }
                    var data = Data()
                    for try await byte in stream {
                        guard data.count < scan.remaining else { throw RoomFailure("Oversized catalog") }
                        if data.count.isMultiple(of: 4096) { try Task.checkCancellation() }
                        data.append(byte)
                    }
                    try Task.checkCancellation()
                    if let result = try scan.include(data, link: http.value(forHTTPHeaderField: "Link")) {
                        guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                        return result
                    }
                }
                throw RoomFailure("Incomplete release catalog")
            }
            guard let result = try await tasks.next() else { throw RoomFailure("Release service unavailable") }
            return result
        }
    }

    private func persist(_ value: Consent, allowed: @MainActor () -> Bool = { true }) throws {
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write(JSONEncoder().encode(value), to: record, allowed: allowed)
    }

    private static func excludeFromBackup(_ target: URL) throws {
        var file = target
        var metadata = URLResourceValues()
        metadata.isExcludedFromBackup = true
        try file.setResourceValues(metadata)
    }

    private func cleanStaging() throws {
        stagingChecked = false
        try deleteFile(stagingFile)
        stagingChecked = true
    }

    /// One synchronous writer, one recoverable sibling for both settings and
    /// receipts. A failure at any step before rename leaves the live file
    /// byte-for-byte intact. No fallible metadata step follows publication.
    private func write(_ data: Data, to target: URL, allowed: @MainActor () -> Bool = { true }) throws {
        try cleanStaging()
        let staged = stagingFile
        do {
            // Exclude even an interrupted partial write. Reapply after writing
            // because editing a file can reset its backup metadata.
            try Data().write(to: staged, options: [.withoutOverwriting, .completeFileProtection])
            try Self.excludeFromBackup(staged)
            let output = try FileHandle(forWritingTo: staged)
            do {
                try output.write(contentsOf: data)
                try output.synchronize()
                try output.close()
            } catch {
                try? output.close()
                throw error
            }
            try metadata(staged)
            _ = try recordExists(target)
            guard try recordExists(staged),
                  try stagingFile.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true,
                  try Data(contentsOf: staged) == data else { throw RoomFailure("Invalid staged update settings") }
            guard allowed() else { throw CancellationError() }
            let status = staged.withUnsafeFileSystemRepresentation { source in
                target.withUnsafeFileSystemRepresentation { destination -> Int32 in
                    guard let source, let destination else { return -1 }
                    return Darwin.rename(source, destination)
                }
            }
            guard status == 0 else { throw RoomFailure("Could not publish update settings") }
        } catch {
            try? cleanStaging()
            throw error
        }
    }

    var cleanupMessage: String {
        if cannotCheckSharing {
            return cabinText("Update sharing is paused. Unlock this iPad and check again. If the registration or version history cannot be verified, the saved setting stays unchanged.",
                             "更新の共有を停止しています。iPadをロック解除して再確認してください。登録や版の履歴を確認できない場合、保存した設定は変更しません。",
                             "已暂停版本分享。请解锁此 iPad 后重新检查。若无法核实注册信息或版本记录，已保存的设置将保持不变。",
                             "已暫停版本分享。請解鎖此 iPad 後重新檢查。若無法核實註冊資訊或版本記錄，已儲存的設定將保持不變。")
        }
        if needsRemovalConfirmation {
            return cabinText("Sharing is off. Delete this unusable setting, then turn sharing on again for a new destination. Submitted versions stay recorded.",
                             "共有はオフです。使えない設定を削除し、再びオンにすると新しい宛先を使えます。送信済みの版の記録は残ります。",
                             "分享已关闭。删除无效设置后重新开启分享即可使用新目标对话。已提交的版本记录会保留。",
                             "分享已關閉。刪除無效設定後重新開啟分享即可使用新的目標對話。已提交的版本記錄會保留。")
        }
        return cabinText("Sharing is off. Removing the sharing settings didn’t finish. Retry deletion before sharing again.",
                  "共有はオフです。共有設定の削除が完了しませんでした。再び共有する前に削除を再試行してください。",
                  "分享已关闭，但分享设置尚未删除完毕。再次分享前，请重试删除。", "分享已關閉，但分享設定尚未刪除完畢。再次分享前，請重試刪除。")
    }

    var needsRemovalConfirmation: Bool { cleanupPending && !preferences.bool(forKey: Self.pendingKey) }

    func recheckSharing() {
        guard cannotCheckSharing, let bus else { return }
        changed(bus.conditions)
    }

    func optIn(_ enable: Bool) {
        guard !awaitingOwnerErase, !cannotCheckSharing else { return }
        if !enable {
            do { try eraseConsent(keepingReceipts: true) } catch { bus?.notify(cleanupMessage) }
            return
        }
        guard !cleanupPending, !preferences.bool(forKey: Self.pendingKey),
              let owner = bus?.link.verifiedMediaOwner, owner == self.owner, CabinVersion(current) != nil,
              bus?.conditions.foreground == true, !refreshOptIn else { return }
        guard let bus, bus.link.chatStorage == .ready else {
            self.bus?.notify(cabinText("Check the chat destination in Settings.", "設定で会話の保存先を確認してください。",
                                       "请在“设置”中核对对话目标。", "請在「設定」中核對對話對象。"))
            return
        }
        do {
            // A temporarily unavailable setting is not proof of a new grant.
            guard try !recordExists() else { throw RoomFailure("Update setting unavailable") }
            var receipts: Consent.Receipts?
            if try recordExists(receiptFile) {
                let past = try JSONDecoder().decode(PastShares.self, from: Data(contentsOf: receiptFile))
                guard past.valid else { throw RoomFailure("Invalid version receipts") }
                if past.registration == PastShares.digest(owner) { receipts = past.receipts }
            }
            let choice = Consent(owner: owner, last: current, thread: UUID(), receipts: receipts,
                                 deviceChatGeneration: bus.link.deviceChatGeneration)
            try persist(choice) {
                !self.awaitingOwnerErase && !self.cleanupPending && !self.preferences.bool(forKey: Self.pendingKey) &&
                    self.owner == owner && bus.link.verifiedMediaOwner == owner && bus.conditions.foreground &&
                    bus.link.chatStorage == .ready && bus.link.deviceChatGeneration == choice.deviceChatGeneration &&
                    (try? self.recordExists()) == false
            }
            do {
                try deleteFile(receiptFile)
            } catch {
                // Even if the grant was published before deletion of old
                // receipts failed, never leave its authority active.
                do { try eraseConsent(keepingReceipts: true) }
                catch { bus.notify(cleanupMessage); return }
                throw error
            }
            consent = choice
            refreshOptIn = true
        } catch {
            bus.notify(cabinText("Couldn’t save update preferences.", "更新の設定を保存できませんでした。", "无法保存更新设置。", "無法儲存更新設定。"))
        }
    }

    private func resetOwner() {
        eligible = false
        owner = nil
        discardPageState()
        wakeup?.cancel()
        interrupt()
        awaitingOwnerErase = true
        forgetConsent()
    }

    private func forgetConsent() {
        cancelRefresh()
        grantSession = UUID()
        pendingRefusal = nil
        retryOnReconnect = false
        consent = nil
        if refreshOptIn { refreshOptIn = false }
    }

    /// A failed metadata read is not proof of absence. Never recursively
    /// remove a directory or follow a replacement link at this file path.
    private func recordExists(_ target: URL? = nil) throws -> Bool {
        do {
            let info = try FileManager.default.attributesOfItem(atPath: (target ?? record).path)
            guard (info[.type] as? FileAttributeType) == .typeRegular else {
                throw RoomFailure("Unexpected update settings file")
            }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    private func deleteFile(_ target: URL) throws {
        guard try recordExists(target) else { return }
        do { try remove(target) } catch {
            if try recordExists(target) { throw error }
        }
        guard try !recordExists(target) else { throw RoomFailure("Update settings still present") }
    }

    private func withdrawnReceipts(in data: Data, for owner: String) throws -> PastShares? {
        if data == Self.withdrawn { return nil }
        if let past = try? JSONDecoder().decode(PastShares.self, from: data) {
            guard past.valid, past.registration == PastShares.digest(owner),
                  let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(fields.keys) == ["registration", "receipts"] else {
                throw RoomFailure("Invalid version receipts")
            }
            return past
        }
        let history = try JSONDecoder().decode(WithdrawalHistory.self, from: data)
        guard history.owner == owner else { throw RoomFailure("Unverified update setting") }
        return history.receipts.map { PastShares(registration: PastShares.digest(owner), receipts: $0) }
    }

    private func eraseConsent(keepingReceipts: Bool = false) throws {
        forgetConsent()
        // Revoke independently of the protected file. This flag holds no
        // identity, version or conversation data and survives a failed write.
        cleanupPending = true
        preferences.set(true, forKey: Self.pendingKey)
        if keepingReceipts {
            try cleanStaging()
            if try recordExists() {
                guard let owner, bus?.link.verifiedMediaOwner == owner else {
                    throw RoomFailure("Unverified update setting")
                }
                let original = try Data(contentsOf: record)
                @MainActor func matches(_ expected: Data) -> Bool {
                    self.owner == owner && self.bus?.link.verifiedMediaOwner == owner &&
                        self.preferences.bool(forKey: Self.pendingKey) && (try? self.recordExists()) == true &&
                        (try? Data(contentsOf: self.record)) == expected
                }
                let sanitized: Data
                if let past = try withdrawnReceipts(in: original, for: owner) {
                    // Sanitize *before* the second write. An interrupted move
                    // leaves enough to retry, without a destination or grant.
                    sanitized = try JSONEncoder().encode(past)
                    try write(sanitized, to: record) { matches(original) }
                    _ = try recordExists(receiptFile)
                    try write(sanitized, to: receiptFile) { matches(sanitized) }
                } else {
                    do {
                        try write(Self.withdrawn, to: record) { matches(original) }
                        sanitized = Self.withdrawn
                    } catch {
                        // A full volume can still permit removal if there
                        // are no receipts and the original file is intact.
                        sanitized = original
                    }
                }
                guard matches(sanitized) else { throw RoomFailure("Changed update setting") }
                try deleteFile(record)
            }
            try cleanStaging()
        } else {
            // A blocked path must not prevent cleanup of any other path.
            var failure: Error?
            for file in [record, receiptFile] {
                do {
                    guard try recordExists(file) else { continue }
                    try? write(Self.withdrawn, to: file)
                    try deleteFile(file)
                } catch { failure = error }
            }
            do { try cleanStaging() } catch { failure = error }
            if let failure { throw failure }
        }
        preferences.removeObject(forKey: Self.pendingKey)
        cleanupPending = false
        cannotCheckSharing = false
    }
}

private struct PublishedNotesView: View {
    let notes: ReleaseNotes

    var body: some View {
        let parts = notes.parts(in: .current)
        if parts.isEmpty {
            Text(cabinText("No release notes were provided.", "この版には変更内容の記載がありません。",
                           "此版本未提供更新说明。", "此版本未提供更新說明。"))
                .foregroundStyle(.secondary)
        }
        ForEach(parts.indices, id: \.self) { index in
            let part = parts[index]
            VStack(alignment: .leading, spacing: 6) {
                if part.original {
                    Text(cabinText("Original text from the publisher", "配布元の原文",
                                   "发布者提供的原文", "發佈者提供的原文"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                }
                Text(verbatim: part.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }
}

struct VersionPage: View {
    @ObservedObject var releases: RoomReleases
    @EnvironmentObject var bus: RoomBus
    @EnvironmentObject private var room: RoomController
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var criterion = Filter.all
    @State private var selectedVersion = ""
    private enum Filter { case all, exact, newer }

    private let inSettings: Bool

    init(releases: RoomReleases, inSettings: Bool = false) {
        self.releases = releases
        self.inSettings = inSettings
    }

    private var history: [PublishedBuild] {
        guard criterion != .all else { return releases.catalog }
        let version = releases.catalog.contains { $0.id == selectedVersion } ? selectedVersion : releases.catalog.first?.id
        return (try? ReleaseCatalog.history(releases.catalog, exact: criterion == .exact ? version : nil,
                                            since: criterion == .newer ? version : nil)) ?? []
    }

    private func openPage() {
        let session = room.accessSession
        releases.requestPage(authorized: { [weak room] in
            guard let room else { return false }
            return room.foreground && room.settingsAllowed && room.accessSession == session && room.overlay != nil
        }) { url, complete in
            openURL(url) { accepted in Task { @MainActor in complete(accepted) } }
        }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("MusePad", value: releases.current)
                LabeledContent(cabinText("Release date", "公開日", "发布日期", "發佈日期"),
                               value: releases.installedDate.map { ReleaseCatalog.displayedDate($0) } ?? cabinText("Not published or unknown", "未公開または未確認", "未发布或尚未确认", "未發佈或尚未確認"))
                Text(releases.message)
                if releases.state == .checking {
                    Button(cabinText("Cancel check", "確認をキャンセル", "取消检查", "取消檢查"), role: .cancel) {
                        releases.cancelLookup()
                    }.accessibilityIdentifier("releases.cancel")
                } else {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        VStack(alignment: .leading) {
                            Button {
                                Task { await releases.lookup() }
                            } label: {
                                Text(cabinText("Check for updates", "アップデートを確認", "检查更新", "檢查更新"))
                                    .lineLimit(nil).fixedSize(horizontal: false, vertical: true).frame(minHeight: 44)
                            }
                            .disabled(bus.media.inCall || bus.phoneBusy || releases.nextCheck != nil)
                            .accessibilityIdentifier("releases.check")
                            if let next = releases.nextCheck {
                                HStack {
                                    Text(cabinText("Check again in", "再確認まで", "距下次检查还有", "距離下次檢查還有"))
                                    Text(next, style: .timer).monospacedDigit()
                                }.font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } footer: {
                Text(cabinText("Release checks contact GitHub without credentials.", "公開版の確認では認証情報を使わずにGitHubに接続します。",
                          "检查公开版本时将连接 GitHub，不会发送凭据。", "檢查公開版本時會連線至 GitHub，不會傳送憑證。"))
            }
            Section {
                LabeledContent(cabinText("Automatic installation", "自動インストール", "自动安装", "自動安裝"),
                               value: cabinText("Unavailable", "利用不可", "不可用", "無法使用"))
                if releases.pageState == .waiting {
                    Button(cabinText("Cancel opening the release page", "公開版ページへの移動を取り消す", "取消打开发布页面", "取消開啟發佈頁面"), role: .cancel) {
                        releases.cancelPage()
                    }.accessibilityIdentifier("releases.cancelOpen")
                } else {
                    Button(action: openPage) {
                        Text(cabinText("Open MusePad releases in browser", "ブラウザでMusePadの公開版を見る",
                                      "在浏览器中查看 MusePad 公开版本", "在瀏覽器中查看 MusePad 公開版本"))
                            .lineLimit(nil).fixedSize(horizontal: false, vertical: true).frame(minHeight: 44)
                    }
                    .disabled(releases.pageState == .opening)
                    .accessibilityIdentifier("releases.open")
                }
                if !releases.pageMessage.isEmpty { Text(releases.pageMessage) }
            } header: {
                Text(cabinText("Installation options", "更新方法", "更新方式", "更新方式"))
            } footer: {
                Text(cabinText("This build cannot install or schedule updates. Obtain a signed build from your distributor or build with Xcode. Opening release notes only shows information.",
                               "このビルドでは更新のインストールやその時刻の予約はできません。配布元から署名済みアプリを導入するか、Xcodeでビルドしてください。公開版ページでは情報を確認できます。",
                          "此版本无法安装更新或安排更新时间。请通过分发方获取已签名的版本，或使用 Xcode 构建。发布页面仅提供信息。", "此版本無法安裝更新或排定更新時間。請透過發行者取得已簽署的版本，或使用 Xcode 建置。發佈頁面僅提供資訊。"))
            }
            if room.registrationAvailable {
                Section {
                    RoomReminderLink()
                } footer: {
                    Text(cabinText("Choose an hour for a daily reminder to check for updates.",
                                   "毎日、選んだ時刻に更新の確認をお知らせできます。",
                                   "可选择每天提醒检查更新的时间。", "可選擇每天提醒檢查更新的時間。"))
                }
            }
            if bus.link.verifiedMediaOwner != nil {
                Section {
                    Toggle(cabinText("Share new version with Muse", "新しいバージョンをMuseに知らせる",
                              "向 Muse 分享新版本信息", "與 Muse 分享新版本資訊"),
                           isOn: Binding(get: { releases.refreshOptIn }, set: releases.optIn))
                        .disabled(releases.cleanupPending || releases.cannotCheckSharing)
                    if releases.cannotCheckSharing {
                        Text(releases.cleanupMessage)
                        Button(cabinText("Check again", "再確認", "重新检查", "重新檢查")) { releases.recheckSharing() }
                            .accessibilityIdentifier("releases.recheckSharing")
                    } else if releases.cleanupPending {
                        Text(releases.cleanupMessage)
                        Button(releases.needsRemovalConfirmation
                               ? cabinText("Delete setting", "設定を削除", "删除设置", "刪除設定")
                               : cabinText("Retry deletion", "削除を再試行", "重试删除", "重試刪除")) { releases.optIn(false) }
                            .accessibilityIdentifier("releases.retryDeletion")
                    }
                } footer: {
                    Text(cabinText("After a version change, send the app name and previous and current versions once to a dedicated device conversation. Ask Muse to check supported features again.",
                                   "版が変わると、端末専用の会話にアプリ名と変更前後の版を一度だけ送り、対応機能の再確認をMuseに依頼します。",
                              "版本变更后，将应用名称和变更前后的版本号发送到设备专用对话，请 Muse 重新确认支持的功能。每个新版本仅发送一次。", "版本變更後，將 App 名稱和變更前後的版本號碼傳送至裝置專用對話，請 Muse 重新確認支援的功能。每個新版本僅傳送一次。"))
                    Text(cabinText("Turning sharing off removes update permission and its destination. Until unpairing, this iPad keeps a registration fingerprint and up to 4,096 submitted versions, including unconfirmed sends. It skips discarded versions and earlier ones.",
                                   "オフにすると更新を知らせる許可と宛先を削除します。連携解除まで、このiPadに登録の照合値と送信した版を最大4,096件（結果不明を含む）残し、上限で外れた版とそれ以前は通知しません。",
                                   "关闭分享会删除更新通知的授权和目标对话。解除配对前，此 iPad 会保留注册校验值和最多 4,096 个已提交的版本号（含结果未知的版本），并跳过超出上限而移除的版本及更早版本。",
                                   "關閉分享會刪除更新通知的授權和目標對話。解除配對前，此 iPad 會保留註冊驗證值和最多 4,096 個已提交的版本號（含結果不明的版本），並略過超出上限而移除的版本及更早版本。"))
                    Text(cabinText("To prevent duplicate first posts, this iPad also keeps irreversible destination fingerprints until unpairing. Older records are converted once chats can be verified and saved.",
                                   "初回投稿の重複を防ぐため、宛先に戻せない照合値も連携解除まで残します。旧記録は読み書きができ、会話先を確認できた時に変換します。",
                                   "为防止重复发送首条消息，还会保留无法还原目标对话的校验值，直到解除配对。旧记录在可读写且能确认对话时转换。",
                                   "為避免重複傳送第一則訊息，也會保留無法還原目標對話的驗證值，直到解除配對。舊記錄在可讀寫且能確認對話時轉換。"))
                }
            }
            Section(cabinText("Release history", "更新履歴", "版本历史", "版本記錄")) {
                if releases.catalog.isEmpty {
                    Text(cabinText("No published changes loaded.", "公開済みの変更は読み込まれていません。",
                              "尚未载入已发布的更新说明。", "尚未載入已發佈的更新說明。"))
                        .foregroundStyle(.secondary)
                }
                if !releases.catalog.isEmpty {
                    Picker(cabinText("Show", "表示範囲", "显示范围", "顯示範圍"), selection: $criterion) {
                        Text(cabinText("All releases", "すべての公開版", "所有公开版本", "所有公開版本")).tag(Filter.all)
                        Text(cabinText("One version", "指定した版のみ", "仅指定版本", "僅指定版本")).tag(Filter.exact)
                        Text(cabinText("Newer versions", "指定した版より新しいもの", "比指定版本更新的版本", "比指定版本更新的版本")).tag(Filter.newer)
                    }
                    if criterion != .all {
                        Picker(cabinText("Version", "版", "版本", "版本"), selection: $selectedVersion) {
                            ForEach(releases.catalog) { version in Text(version.id).tag(version.id) }
                        }
                    }
                    if history.isEmpty { Text(cabinText("No matching releases.", "該当する公開版はありません。", "没有匹配的公开版本。", "沒有符合的公開版本。")) }
                }
                ForEach(history) { release in
                    DisclosureGroup(release.id + "  ·  " + ReleaseCatalog.displayedDate(release.date)) {
                        PublishedNotesView(notes: release.notes)
                    }
                }
            }
        }
        .navigationTitle(cabinText("Versions and updates", "バージョンと更新", "版本和更新", "版本與更新"))
        .navigationBarBackButtonHidden(inSettings)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top, spacing: 0) {
            if inSettings {
                // Keep a named button available even when the sheet's own
                // controls consume the toolbar or the list has been scrolled.
                let title = RoomSettings.pageTitle
                Button { dismiss() } label: {
                    Label(title, systemImage: "chevron.backward")
                        .font(.headline)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .accessibilityLabel(title)
                .accessibilityHint(cabinText("Returns to the settings list.", "設定の一覧に戻ります。", "返回设置列表。", "返回設定列表。"))
                .accessibilityIdentifier("releases.return")
                .background(.regularMaterial)
            }
        }
        .onChange(of: releases.catalog, initial: true) { _, versions in
            if !versions.contains(where: { $0.id == selectedVersion }) { selectedVersion = versions.first?.id ?? "" }
        }
        .onDisappear { releases.cancelPage() }
    }
}
#endif
