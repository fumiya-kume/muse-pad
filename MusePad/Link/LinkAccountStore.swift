#if os(iOS)
import Foundation
import Security

/// The keychain entry is one transaction, including rotation state and install binding.
/// The random installation file is excluded from backup and never contains credentials.
@MainActor final class LinkVault {
    struct Entry: Codable {
        var installation: UUID
        var sdk: String?
        var account: LinkAccount?
        var repair: Bool?
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MusePad") + ".link",
         kSecAttrAccount as String: "registration",
         kSecAttrSynchronizable as String: false]
    }

    static func folder(_ name: String) throws -> URL {
        let fm = FileManager.default
        var root = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                              appropriateFor: nil, create: true).appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true,
                               attributes: [.protectionKey: FileProtectionType.complete])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        return root
    }

    func load() throws -> (LinkIdentity, Entry) {
        let url = try Self.folder("LinkInstall").appendingPathComponent("identity")
        let identity: LinkIdentity
        do {
            identity = try JSONDecoder().decode(LinkIdentity.self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            identity = LinkIdentity()
            try JSONEncoder().encode(identity).write(to: url, options: [.atomic, .completeFileProtection])
        } catch { throw LinkFailure.locked }
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        let empty = Entry(installation: identity.installation)
        if status == errSecItemNotFound { return (identity, empty) }
        guard status == errSecSuccess, let data = result as? Data else { throw LinkFailure.locked }
        let entry = try JSONDecoder().decode(Entry.self, from: data)
        guard entry.installation == identity.installation else {
            try erase()
            return (identity, empty)
        }
        guard entry.sdk == nil || LinkRules.acceptSDK(entry.sdk ?? "") != nil,
              entry.account == nil || entry.sdk != nil else { throw LinkFailure.storage }
        return (identity, entry)
    }

    func save(_ entry: Entry) throws {
        let changes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(entry),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let update = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw LinkFailure.storage }
        let new = query.merging(changes) { _, value in value }
        guard SecItemAdd(new as CFDictionary, nil) == errSecSuccess else { throw LinkFailure.storage }
    }

    func erase() throws {
        let code = SecItemDelete(query as CFDictionary)
        guard code == errSecSuccess || code == errSecItemNotFound else { throw LinkFailure.storage }
    }
}

final class LinkRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let start: URLRequest
    private var hops = 0

    init(_ request: URLRequest) { start = request }

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpAdditionalHeaders = ["User-Agent": "MusePad/" + LinkRules.version + " (iPadOS)"]
        return config
    }

    func follow(_ url: URL?, status: Int) -> URLRequest? {
        guard hops < 5, let url, let origin = start.url, LinkRules.sameOrigin(url, origin),
              [301, 302, 303, 307, 308].contains(status),
              start.httpMethod != "POST" || [307, 308].contains(status) else { return nil }
        hops += 1
        var next = start
        next.url = url
        next.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
        return next
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(follow(request.url, status: response.statusCode))
    }

    static func failure(_ response: HTTPURLResponse) -> LinkFailure {
        var retry: TimeInterval?
        if let raw = response.value(forHTTPHeaderField: "Retry-After") {
            retry = TimeInterval(raw)
            if retry == nil {
                let date = DateFormatter()
                date.locale = Locale(identifier: "en_US_POSIX")
                date.timeZone = TimeZone(secondsFromGMT: 0)
                date.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
                retry = date.date(from: raw)?.timeIntervalSinceNow
            }
        }
        return .http(response.statusCode, retry)
    }
}

struct LinkAPI {
    enum Operation {
        case discovery
        case wake(String)
        case rotate(String)
    }
    typealias Sender = (URLRequest) async throws -> LinkObject
    var send: Sender = LinkAPI.fetch

    func request(_ operation: Operation, for account: LinkAccount) throws -> URLRequest {
        guard [LinkRules.primary, LinkRules.alternate].contains(account.api),
              account.host == LinkRules.noiseHost, LinkRules.token(account.access) != nil else {
            throw LinkFailure.invalidHost
        }
        var auth = "Bearer " + account.access
        let path: String
        var json: LinkObject?
        var seconds: TimeInterval = 15
        switch operation {
        case .discovery:
            path = "/fetch_vms"
        case .rotate(let sdk):
            guard LinkRules.acceptSDK(sdk) != nil, LinkRules.token(account.refresh) != nil,
                  !account.refresh.hasSuffix(":") else { throw LinkFailure.authentication }
            auth = account.refreshAuthorization
            path = "/device_token/refresh"
            json = ["device_id": account.node, "sdk_token": sdk]
        case .wake(let vm):
            guard LinkRules.vmID(vm) != nil else { throw LinkFailure.invalid }
            seconds = 10
            path = "/vm/wake"
            json = ["vm_id": vm]
        }
        guard let url = URL(string: account.api + path) else { throw LinkFailure.invalidHost }
        var request = URLRequest(url: url, timeoutInterval: seconds)
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.setValue("1.0.0", forHTTPHeaderField: "X-API-Version")
        if let json {
            request.httpMethod = "POST"
            request.httpBody = try LinkWire.encode(json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    static func fetch(_ request: URLRequest) async throws -> LinkObject {
        let config = LinkRedirects.configuration()
        config.timeoutIntervalForResource = request.timeoutInterval
        let session = URLSession(configuration: config, delegate: LinkRedirects(request), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, let origin = request.url, let url = http.url,
              LinkRules.sameOrigin(url, origin) else { throw LinkFailure.invalidHost }
        guard (200...299).contains(http.statusCode) else { throw LinkRedirects.failure(http) }
        guard http.expectedContentLength <= 1_048_576 else { throw LinkFailure.tooLarge }
        var data = Data()
        for try await byte in stream {
            guard data.count < 1_048_576 else { throw LinkFailure.tooLarge }
            data.append(byte)
        }
        return data.isEmpty ? [:] : try LinkWire.object(data)
    }

    func machine(_ account: LinkAccount) async throws -> LinkVM {
        let response = try await send(request(.discovery, for: account))
        return try LinkVM.select(response, preferred: account.preferred, bound: account.boundVM)
    }
}

/// All callers share one authority for refresh. The marker is durable before the first byte is sent.
@MainActor final class LinkAuthority {
    private(set) var entry: LinkVault.Entry
    private let save: (LinkVault.Entry) throws -> Void
    private let api: LinkAPI
    private let now: () -> Date
    private var refreshTask: Task<Void, Error>?
    private var valid = true
    var revoked: (() -> Void)?

    init(entry: LinkVault.Entry, api: LinkAPI = LinkAPI(), now: @escaping () -> Date = Date.init,
         save: @escaping (LinkVault.Entry) throws -> Void) {
        self.entry = entry
        self.api = api
        self.now = now
        self.save = save
    }

    func invalidate() {
        valid = false
        refreshTask?.cancel()
        entry.account = nil
        entry.sdk = nil
    }

    private func account() throws -> LinkAccount {
        guard let current = entry.account, valid else { throw LinkFailure.closed }
        return current
    }

    private func commit(_ account: LinkAccount) throws {
        guard valid, account.owner == entry.account?.owner else { throw LinkFailure.closed }
        var next = entry
        next.account = account
        try save(next)
        entry = next
    }

    func discover() async throws -> LinkVM {
        let before = try account()
        let rotated = before.rotation != nil || now().timeIntervalSince(before.saved) >= 10_800
        if rotated { try await rotate() }
        let current = try account()
        let selected: LinkVM
        do {
            selected = try await api.machine(current)
        } catch LinkFailure.http(401, _) where !rotated {
            if try account().refresh == current.refresh { try await rotate() }
            selected = try await api.machine(account())
        }
        try Task.checkCancellation()
        var latest = try account()
        if let bound = latest.boundVM {
            guard bound == selected.id else { throw LinkFailure.unavailable }
        } else {
            latest.boundVM = selected.id
            try commit(latest)
        }
        return selected
    }

    func wakeIfNeeded(_ vm: String) async {
        guard !Task.isCancelled, var current = try? account(), current.reserveWake(vm, at: now()),
              let request = try? api.request(.wake(vm), for: current) else { return }
        // A lost response or suspension may follow a successful wake command.
        do { try commit(current) } catch { return }
        _ = try? await api.send(request)
    }

    func rotate() async throws {
        if let existing = refreshTask { return try await existing.value }
        var current = try account()
        guard let sdk = entry.sdk else { throw LinkFailure.authentication }
        if let previous = current.rotation {
            let remaining = 300 - now().timeIntervalSince(previous)
            if remaining > 0 { throw LinkFailure.retryAfter(remaining) }
        }
        let request = try api.request(.rotate(sdk), for: current)
        current.rotation = now()
        try commit(current)
        let task = Task { @MainActor [weak self] () throws -> Void in
            guard let self, self.valid else { throw LinkFailure.closed }
            do {
                let response = try await self.api.send(request)
                var updated = try self.account()
                try updated.commitRefresh(response, now: self.now())
                try self.commit(updated)
            } catch LinkFailure.http(401, _) {
                if self.valid { self.revoked?() }
                throw LinkFailure.revoked
            } catch {
                if var failed = try? self.account() {
                    failed.rotation = self.now()
                    try self.commit(failed)
                }
                throw error
            }
        }
        refreshTask = task
        defer { refreshTask = nil }
        try await task.value
    }
}
#endif
