#if os(iOS)
import Combine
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

    @Published private(set) var state = State.initial
    @Published private(set) var refreshOptIn = false
    @Published private(set) var cleanupPending = false
    private var result: ReleaseReport?
    private let launched: Date
    private let now: () -> Date
    private let load: Loader
    private var lastAttempt: Date?
    private var lastCompletion: Date?
    private var check: Task<ReleaseReport?, Never>?
    private var checkID = UUID()
    private var wakeup: Task<Void, Never>?
    private var refresh: Task<Void, Never>?
    private var refreshID: UUID?
    private var chatObservation: AnyCancellable?
    private var chatRecovery: Task<Void, Never>?
    private weak var bus: RoomBus?
    private var consent: Consent?
    private struct Consent: Codable, Equatable { let owner: String; var last: String; let thread: UUID }
    private struct ChatAvailability: Equatable {
        let owner: String?
        let generation: UInt64
        let available: Bool

        init(_ value: RoomLinkState) {
            owner = value.verifiedMediaOwner
            generation = value.chatGeneration
            available = value.status == .ready && value.chatStorage == .ready &&
                !value.chatCreating && !value.sending && value.activeChat == nil
        }
    }
    private let record: URL
    private let preferences: UserDefaults
    private let remove: Remove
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
         now: @escaping () -> Date = { Date() }, load: Loader? = nil) {
        self.current = current ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
        self.record = record ?? URL.applicationSupportDirectory.appending(path: "RoomReleaseSetting.json")
        self.preferences = preferences
        self.remove = remove
        self.now = now
        self.launched = now()
        self.load = load ?? { try await RoomReleases.fetch() }
    }

    var message: String {
        switch state {
        case .initial: return cabinText("Not checked yet", "未確認")
        case .checking: return cabinText("Checking published releases…", "公開版を確認中…")
        case .cancelled: return cabinText("Check interrupted. Try again.", "確認を中断しました。もう一度お試しください。")
        case .unavailable: return cabinText("Couldn’t check releases. Try again when online.",
                                            "公開版を確認できません。オンライン時に再試行してください。")
        case .current: return cabinText("You have the latest published version.", "最新の公開版です。")
        case .unpublished: return cabinText("This build is not listed in published releases.", "公開版にこのビルドはありません。")
        case .newer: return cabinText("New release", "新しい公開版") + " " + (result?.available?.id ?? "")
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
                                 timeoutMS: 60_000) { [weak self] _ in
            guard let self else { throw RoomFailure("Updates unavailable") }
            let report = try await self.checkedReport()
            return report.update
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

        if ownerChanged { forgetConsent() }
        guard !awaitingOwnerErase, let owner, bus?.link.verifiedMediaOwner == owner else {
            forgetConsent()
            return
        }
        if preferences.bool(forKey: Self.pendingKey) {
            forgetConsent()
            cleanupPending = true
        }
        if status.foreground, !cleanupPending, consent == nil, let data = try? Data(contentsOf: record) {
            if data == Self.withdrawn {
                cleanupPending = true
            } else if let value = try? JSONDecoder().decode(Consent.self, from: data), value.owner == owner {
                consent = value
                refreshOptIn = true
            }
        }
        guard maySend else { cancelRefresh(); return }
        guard refresh == nil, versionChanged, let choice = consent, let bus,
              let send = bus.postUpdate else { return }
        let ticket = UUID()
        let permission = bus.chatPermissionRevision
        let generation = bus.link.chatGeneration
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
                guard let self, self.refreshID == ticket, self.maySend,
                      self.bus?.chatPermissionRevision == permission,
                      self.bus?.link.chatGeneration == generation else { return false }
                return self.consent?.owner == choice.owner && self.consent?.thread == choice.thread
            }
            guard !Task.isCancelled, authorized(), self.versionChanged else { return }
            try? await send("MusePad " + self.current, choice.thread, authorized) {
                try Task.checkCancellation()
                guard authorized(), self.versionChanged, self.consent == choice,
                      try self.recordExists(),
                      try JSONDecoder().decode(Consent.self, from: Data(contentsOf: self.record)) == choice
                else { throw CancellationError() }
                // Link has checked local storage and the subscription. Mark the
                // version only at the POST boundary. A lost reply is not proof
                // of non-delivery, so never undo this marker on failure.
                var sent = choice
                sent.last = self.current
                try self.persist(sent)
                self.consent = sent
            }
        }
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
        guard let choice = consent, let last = CabinVersion(choice.last),
              let installed = CabinVersion(current) else { return false }
        return last != installed
    }

    private var maySend: Bool {
        guard canCheck, let bus, let choice = consent, !awaitingOwnerErase, !cleanupPending,
              !preferences.bool(forKey: Self.pendingKey), bus.link.verifiedMediaOwner == choice.owner else { return false }
        let status = bus.conditions
        return status.linked && status.ready && bus.chatAllowed && !status.pendingDecision &&
            !status.manualRest && status.owner == choice.owner && refreshOptIn &&
            ChatAvailability(bus.link).available && bus.postUpdate != nil
    }

    private func schedule() {
        wakeup?.cancel()
        guard eligible, check == nil else { return }
        let deadline = ReleaseCadence.next(launch: launched, lastAttempt: lastAttempt)
        let delay = max(0, deadline.timeIntervalSince(now()))
        wakeup = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, let self, self.eligible else { return }
            self.wakeup = nil
            await self.lookup()
        }
    }

    /// Only the visible owner's button uses this handoff. No command or
    /// timer can open another application or launch an installer.
    func openReleasePage(_ open: (URL) -> Void) {
        guard canCheck, let page = URL(string: ReleaseCatalog.page) else { return }
        open(page)
    }

    func lookup() async {
        _ = try? await checkedReport()
    }

    /// The UI and both commands share a lookup. Only a completed successful
    /// request grants its callers a report. A stale task cannot overwrite a retry.
    private func checkedReport() async throws -> ReleaseReport {
        try Task.checkCancellation()
        guard canCheck else { throw RoomFailure("Release check interrupted") }
        if ReleaseCadence.reuse(completion: lastCompletion, now: now()) {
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
                self.lastAttempt = self.now()
                self.lastCompletion = self.lastAttempt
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
        lastAttempt = now()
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
        guard let url = URL(string: ReleaseCatalog.endpoint) else { throw RoomFailure("Invalid release channel") }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("MusePad", forHTTPHeaderField: "User-Agent")
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == url, http.expectedContentLength <= 1_048_576 else { throw RoomFailure("Release service unavailable") }
        var data = Data()
        for try await byte in stream {
            guard data.count < 1_048_576 else { throw RoomFailure("Oversized catalog") }
            data.append(byte)
        }
        return try ReleaseCatalog.parse(data)
    }

    private func persist(_ value: Consent) throws {
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write(JSONEncoder().encode(value))
    }

    private func write(_ data: Data) throws {
        var file = record
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        var metadata = URLResourceValues()
        metadata.isExcludedFromBackup = true
        try file.setResourceValues(metadata)
    }

    var cleanupMessage: String {
        cabinText("Sharing is off. The saved conversation setting couldn’t be removed. Retry deletion before sharing again.",
                  "共有はオフです。保存した会話の設定を削除できませんでした。再び共有する前に削除を再試行してください。")
    }

    func optIn(_ enable: Bool) {
        guard !awaitingOwnerErase else { return }
        if !enable {
            do { try eraseConsent() } catch { bus?.notify(cleanupMessage) }
            return
        }
        guard !cleanupPending, !preferences.bool(forKey: Self.pendingKey),
              let owner = bus?.link.verifiedMediaOwner, owner == self.owner, CabinVersion(current) != nil,
              bus?.conditions.foreground == true, !refreshOptIn else { return }
        let choice = Consent(owner: owner, last: current, thread: UUID())
        do {
            try persist(choice)
            consent = choice
            refreshOptIn = true
        } catch {
            // Even the backup exclusion step can fail after writing the grant.
            do { try eraseConsent() } catch { bus?.notify(cleanupMessage); return }
            bus?.notify(cabinText("Couldn’t save update preferences.", "更新の設定を保存できませんでした。"))
        }
    }

    private func resetOwner() {
        eligible = false
        owner = nil
        wakeup?.cancel()
        interrupt()
        awaitingOwnerErase = true
        forgetConsent()
    }

    private func forgetConsent() {
        cancelRefresh()
        consent = nil
        if refreshOptIn { refreshOptIn = false }
    }

    /// A failed metadata read is not proof of absence. Never recursively
    /// remove a directory or follow a replacement link at this file path.
    private func recordExists() throws -> Bool {
        do {
            let info = try FileManager.default.attributesOfItem(atPath: record.path)
            guard (info[.type] as? FileAttributeType) == .typeRegular else {
                throw RoomFailure("Unexpected update settings file")
            }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    private func eraseConsent() throws {
        forgetConsent()
        // Revoke independently of the protected file. This flag holds no
        // identity, version or conversation data and survives a failed write.
        cleanupPending = true
        preferences.set(true, forKey: Self.pendingKey)
        if try recordExists() {
            // Remove the conversation ID even if unlink fails. If replacement
            // fails, still attempt deletion. Only verified absence completes it.
            try? write(Self.withdrawn)
            do { try remove(record) } catch {
                if try recordExists() { throw error }
            }
            guard try !recordExists() else { throw RoomFailure("Update settings still present") }
        }
        preferences.removeObject(forKey: Self.pendingKey)
        cleanupPending = false
    }
}

struct VersionPage: View {
    @ObservedObject var releases: RoomReleases
    @EnvironmentObject var bus: RoomBus
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            Section {
                LabeledContent("MusePad", value: releases.current)
                LabeledContent(cabinText("Release date", "公開日"),
                               value: releases.installedDate ?? cabinText("Not published or unknown", "未公開または未確認"))
                Text(releases.message)
                if releases.state == .checking {
                    Button(cabinText("Cancel check", "確認をキャンセル"), role: .cancel) {
                        releases.cancelLookup()
                    }.accessibilityIdentifier("releases.cancel")
                } else {
                    Button(cabinText("Check for updates", "アップデートを確認")) {
                        Task { await releases.lookup() }
                    }
                    .disabled(bus.media.inCall || bus.phoneBusy)
                    .accessibilityIdentifier("releases.check")
                }
                Button(cabinText("View MusePad releases", "MusePadの公開版を確認")) {
                    releases.openReleasePage { openURL($0) }
                }
                .disabled(bus.media.inCall || bus.phoneBusy)
                .accessibilityIdentifier("releases.open")
            } footer: {
                Text(cabinText("Automatic installation is off. Install a signed build through your distributor or build this app in Xcode. Release checks contact GitHub without credentials.",
                               "自動インストールはオフです。配布元から署名済みのアプリを導入するか、Xcodeでビルドしてください。公開版の確認では認証情報を使わずにGitHubに接続します。"))
            }
            if bus.link.verifiedMediaOwner != nil {
                Section {
                    Toggle(cabinText("Share new version with Muse", "新しいバージョンをMuseに知らせる"),
                           isOn: Binding(get: { releases.refreshOptIn }, set: releases.optIn))
                        .disabled(releases.cleanupPending)
                    if releases.cleanupPending {
                        Text(releases.cleanupMessage)
                        Button(cabinText("Retry deletion", "削除を再試行")) { releases.optIn(false) }
                            .accessibilityIdentifier("releases.retryDeletion")
                    }
                } footer: {
                    Text(cabinText("After an update, send the app name and version once to a dedicated conversation.",
                                   "更新後にアプリ名とバージョンだけを、専用の会話に一度送信します。"))
                }
            }
            Section(cabinText("Release history", "更新履歴")) {
                if releases.catalog.isEmpty {
                    Text(cabinText("No published changes loaded.", "公開済みの変更は読み込まれていません。"))
                        .foregroundStyle(.secondary)
                }
                ForEach(releases.catalog) { release in
                    DisclosureGroup(release.id + "  ·  " + release.date) {
                        ForEach(release.changes.indices, id: \.self) { row in Text(release.changes[row]) }
                    }
                }
            }
        }.navigationTitle(cabinText("Versions and updates", "バージョンと更新"))
    }
}
#endif
