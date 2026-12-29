#if os(iOS)
import Foundation
import SwiftUI

private final class FixedReleaseRoute: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor final class RoomReleases: ObservableObject {
    enum State { case initial, checking, unavailable, current, unpublished, newer }
    @Published private(set) var catalog: [PublishedBuild] = []
    @Published private(set) var state = State.initial
    @Published private(set) var refreshOptIn = false
    private let launched = Date()
    private var lastCheck: Date?
    private var check: Task<Void, Never>?
    private var wakeup: Task<Void, Never>?
    private var refresh: Task<Void, Never>?
    private var pending = UUID()
    private weak var bus: RoomBus?
    private var consent: Consent?
    private struct Consent: Codable { let owner: String; var last: String; let thread: UUID }
    private let record = URL.applicationSupportDirectory.appending(path: "RoomReleaseSetting.json")
    private var eligible = false

    let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    var version: CabinVersion? { CabinVersion(current) }
    var installedDate: String? { catalog.first { $0.version == version }?.date }
    var newer: PublishedBuild? {
        guard let version, let first = catalog.first, first.version > version else { return nil }
        return first
    }
    var message: String {
        switch state {
        case .initial: return cabinText("Not checked yet", "未確認")
        case .checking: return cabinText("Checking published releases…", "公開版を確認中…")
        case .unavailable: return cabinText("Couldn’t check releases. Try again when online.",
                                            "公開版を確認できません。オンライン時に再試行してください。")
        case .current: return cabinText("You have the latest published version.", "最新の公開版です。")
        case .unpublished: return cabinText("This build is not listed in published releases.", "公開版にこのビルドはありません。")
        case .newer: return cabinText("New release", "新しい公開版") + " " + (newer?.id ?? "")
        }
    }

    func install(in bus: RoomBus) {
        self.bus = bus
        bus.onChange { [weak self] status in self?.changed(status) }
        bus.onReset { [weak self] in self?.clear() }
        bus.register(RoomCommand("muserooms.update", "Check official MusePad release notes. Installation stays with the owner.",
                                 optional: ["install": .init(.boolean, "Ask about installation options")],
                                 timeoutMS: 60_000) { [weak self] _ in
            guard let self else { throw RoomFailure("Updates unavailable") }
            await self.lookup()
            guard self.state != .unavailable else { throw RoomFailure("Release check unavailable") }
            return [
                "current": self.current, "current_date": self.installedDate ?? "unpublished",
                "available": self.newer?.id as Any? ?? NSNull(),
                "available_date": self.newer?.date as Any? ?? NSNull(),
                "automatic": "off", "installing": false,
                "note": "No in-app installer. Review releases and install a trusted signed build through its distribution channel."
            ]
        })
        bus.register(RoomCommand("muserooms.history", "Read published MusePad changes, newest version first.",
                                 optional: ["version": .init(.string, "Exact published version"),
                                            "since": .init(.string, "Only versions newer than this release")]) { [weak self] fields in
            guard let self else { throw RoomFailure("History unavailable") }
            await self.lookup()
            guard self.state != .unavailable else { throw RoomFailure("Release history unavailable") }
            let builds = try ReleaseCatalog.history(self.catalog, exact: fields["version"] as? String,
                                                    since: fields["since"] as? String)
            let entries: [[String: Any]] = builds.map { entry in
                ["version": entry.id, "date": entry.date, "changes": entry.changes.map { ["what": $0] }]
            }
            return ["current": self.current, "versions": entries]
        })
    }

    private func changed(_ status: RoomConditions) {
        let active = status.foreground && status.linked && !status.inCall && !status.phoneBusy
        if active != eligible {
            eligible = active
            if active { schedule() }
            else { wakeup?.cancel() }
        }
        if !status.foreground {
            pending = UUID()
            check?.cancel()
            check = nil
            if state == .checking { state = .initial; lastCheck = nil }
            refresh?.cancel()
        }
        if let owner = status.owner, consent?.owner != owner {
            if let data = try? Data(contentsOf: record),
               let value = try? JSONDecoder().decode(Consent.self, from: data), value.owner == owner {
                consent = value
                refreshOptIn = true
            }
        }
        guard active, status.ready, var choice = consent, choice.owner == status.owner,
              choice.last != current, let send = bus?.postDevice else { return }
        choice.last = current
        guard (try? persist(choice)) != nil else { return }
        consent = choice
        let statement = "MusePad " + current
        refresh = Task { try? await send(statement, choice.thread) }
    }

    private func schedule() {
        wakeup?.cancel()
        guard eligible else { return }
        let deadline = lastCheck?.addingTimeInterval(6 * 3600) ?? launched.addingTimeInterval(180)
        wakeup = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.lookup()
        }
    }

    func lookup() async {
        guard bus?.conditions.foreground == true else { return }
        if let check { await check.value; return }
        if let lastCheck, Date().timeIntervalSince(lastCheck) < 60 { return }
        let id = UUID()
        pending = id
        state = .checking
        let work = Task { [weak self] in
            do {
                let items = try await Self.fetch()
                guard let self, self.pending == id else { return }
                self.catalog = items
                if self.newer != nil { self.state = .newer }
                else if self.catalog.first?.version == self.version { self.state = .current }
                else { self.state = .unpublished }
            } catch {
                guard let self, self.pending == id else { return }
                self.state = .unavailable
            }
        }
        check = work
        await work.value
        guard id == pending else { return }
        lastCheck = Date()
        check = nil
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
        try FileManager.default.createDirectory(at: URL.applicationSupportDirectory, withIntermediateDirectories: true)
        var file = record
        try JSONEncoder().encode(value).write(to: file, options: [.atomic, .completeFileProtection])
        var metadata = URLResourceValues()
        metadata.isExcludedFromBackup = true
        try file.setResourceValues(metadata)
    }

    func optIn(_ enable: Bool) {
        if !enable { clear(); return }
        guard let owner = bus?.link.owner else { return }
        let choice = Consent(owner: owner, last: current, thread: UUID())
        do {
            try persist(choice)
            consent = choice
            refreshOptIn = true
        } catch {
            bus?.notify(cabinText("Couldn’t save update preferences.", "更新の設定を保存できませんでした。"))
        }
    }

    private func clear() {
        refresh?.cancel()
        consent = nil
        refreshOptIn = false
        try? FileManager.default.removeItem(at: record)
    }
}

struct VersionPage: View {
    @ObservedObject var releases: RoomReleases
    @EnvironmentObject var bus: RoomBus

    var body: some View {
        Form {
            Section {
                LabeledContent("MusePad", value: releases.current)
                LabeledContent(cabinText("Release date", "公開日"),
                               value: releases.installedDate ?? cabinText("Not published or unknown", "未公開または未確認"))
                Text(releases.message)
                Button(cabinText("Check for updates", "アップデートを確認")) {
                    Task { await releases.lookup() }
                }.disabled(releases.state == .checking).accessibilityIdentifier("releases.check")
                Link(cabinText("View MusePad releases", "MusePadの公開版を確認"), destination: URL(string: ReleaseCatalog.page)!)
            } footer: {
                Text(cabinText("Automatic installation is off. Install a signed build through your distributor or build this app in Xcode. Release checks contact GitHub without credentials.",
                               "自動インストールはオフです。配布元から署名済みのアプリを導入するか、Xcodeでビルドしてください。公開版の確認では認証情報を使わずにGitHubに接続します。"))
            }
            if bus.link.owner != nil {
                Section {
                    Toggle(cabinText("Share new version with Muse", "新しいバージョンをMuseに知らせる"),
                           isOn: Binding(get: { releases.refreshOptIn }, set: releases.optIn))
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
