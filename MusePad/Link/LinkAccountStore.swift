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
        var continuation: Data?

        var destinations: LinkChatContinuity? {
            guard account == nil, let continuation else { return nil }
            return try? JSONDecoder().decode(LinkChatContinuity.self, from: continuation)
        }
    }

    // A retry of an interrupted erase must not reach into a new owner's room.
    // The journal invokes the capture step once, before revoking the old scope.
    var pendingDestinations: LinkChatContinuity?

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

    static func checkedIdentity(_ data: Data) throws -> LinkIdentity {
        guard let identity = try? JSONDecoder().decode(LinkIdentity.self, from: data) else {
            throw LinkVaultIssue.corrupt
        }
        let bytes = identity.mac.split(separator: ":", omittingEmptySubsequences: false)
        guard bytes.count == 6, bytes.allSatisfy({ part in
            part.utf8.count == 2 && part.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }), let first = UInt8(bytes[0], radix: 16), first & 3 == 2 else { throw LinkVaultIssue.corrupt }
        return identity
    }

    static func checkedEntry(_ data: Data, for identity: LinkIdentity) throws -> Entry {
        guard let entry = try? JSONDecoder().decode(Entry.self, from: data),
              entry.installation == identity.installation,
              entry.sdk != nil || entry.repair == true,
              entry.sdk.map({ LinkRules.acceptSDK($0) == $0 }) ?? true,
              entry.repair != true || (entry.sdk == nil && entry.account == nil) else {
            throw LinkVaultIssue.corrupt
        }
        if let account = entry.account {
            guard entry.sdk != nil, account.node == identity.node,
                  LinkRules.token(account.access) != nil, LinkRules.token(account.refresh) != nil,
                  !account.refresh.hasSuffix(":"), LinkRules.vmID(account.boundVM) != nil,
                  account.host == LinkRules.noiseHost, [LinkRules.primary, LinkRules.alternate].contains(account.api)
            else { throw LinkVaultIssue.corrupt }
        }
        return entry
    }

    private func identity(afterRemoval: Bool = false) throws -> LinkIdentity {
        let url = try Self.folder("LinkInstall").appendingPathComponent("identity")
        return try Self.identity(at: url, afterRemoval: afterRemoval)
    }

    static func identity(at url: URL, afterRemoval: Bool = false) throws -> LinkIdentity {
        do {
            return try Self.checkedIdentity(Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // First use. A surviving keychain item is still checked below.
        } catch LinkVaultIssue.corrupt where afterRemoval {
            // A valid removal record commits the deletion. No prior owner
            // data or credential remains by the time this is reached.
        } catch LinkVaultIssue.corrupt { throw LinkVaultIssue.corrupt }
        catch { throw LinkFailure.locked }
        let fresh = LinkIdentity()
        try JSONEncoder().encode(fresh).write(to: url, options: [.atomic, .completeFileProtection])
        return fresh
    }

    static func checkedLookup(_ status: OSStatus, data: Data?, identity: LinkIdentity) throws -> Entry {
        if status == errSecItemNotFound { return Entry(installation: identity.installation) }
        if status == errSecDecode { throw LinkVaultIssue.corrupt }
        guard status == errSecSuccess else { throw LinkFailure.locked }
        guard let data else { throw LinkVaultIssue.corrupt }
        return try checkedEntry(data, for: identity)
    }

    func load() throws -> (LinkIdentity, Entry) {
        let device = try identity()
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        return (device, try Self.checkedLookup(status, data: result as? Data, identity: device))
    }

    func save(_ entry: Entry) throws {
        try store(JSONEncoder().encode(entry), matching: query)
    }

    private func store(_ data: Data, matching query: [String: Any]) throws {
        let changes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let update = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw LinkFailure.storage }
        let new = query.merging(changes) { _, value in value }
        guard SecItemAdd(new as CFDictionary, nil) == errSecSuccess else { throw LinkFailure.storage }
    }

    func erase() throws { try erase(matching: query) }

    private func erase(matching query: [String: Any]) throws {
        let code = SecItemDelete(query as CFDictionary)
        guard code == errSecSuccess || code == errSecItemNotFound else { throw LinkFailure.storage }
    }

    private var removalQuery: [String: Any] {
        var lookup = query
        lookup[kSecAttrAccount as String] = "pending-removal"
        return lookup
    }

    private func savedRemoval() throws -> LinkReset? {
        var lookup = removalQuery
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        if status == errSecDecode { throw LinkVaultIssue.corrupt }
        guard status == errSecSuccess else { throw LinkFailure.locked }
        guard let data = value as? Data else { throw LinkVaultIssue.corrupt }
        let url = URL.applicationSupportDirectory.appendingPathComponent("LinkInstall", isDirectory: true)
            .appendingPathComponent("identity")
        let device: LinkIdentity
        do { device = try Self.checkedIdentity(Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { throw LinkVaultIssue.corrupt }
        return try LinkRemovalRecord.decode(data, installation: device.installation)
    }

    static func removeIfPresent(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
    }

    func eraseStorage(eraseOwnerData: @escaping () throws -> Void) -> LinkEraseJournal.Storage {
        // Reading and removing must not require creating a directory first.
        let marker = URL.applicationSupportDirectory.appendingPathComponent("LinkInstall", isDirectory: true)
            .appendingPathComponent("reset")
        return LinkEraseJournal.Storage(
            readFile: {
                do { return try LinkReset.decode(Data(contentsOf: marker)) }
                catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
            },
            markFile: { action in
                _ = try Self.folder("LinkInstall")
                try Data([action.rawValue]).write(to: marker, options: [.atomic, .completeFileProtection])
            },
            clearFile: { try Self.removeIfPresent(marker) },
            readBackup: { try self.savedRemoval() },
            markBackup: { action, installation in
                let value = try LinkRemovalRecord.encode(action, installation: installation)
                try self.store(value, matching: self.removalQuery)
            },
            clearBackup: { try self.erase(matching: self.removalQuery) },
            eraseRegistration: { try self.erase() },
            eraseOwner: { try LinkOwnerStore.clear() },
            eraseOwnerData: eraseOwnerData,
            finish: { action in
                let device = try self.identity(afterRemoval: true)
                if action.preservesDestinations {
                    let held = self.pendingDestinations.flatMap { try? JSONEncoder().encode($0) }
                    do {
                        try self.save(.init(installation: device.installation, repair: true, continuation: held))
                    } catch {
                        // A registration must still be retired even if Keychain
                        // cannot accommodate a large optional list of names.
                        guard held != nil else { throw error }
                        try self.save(.init(installation: device.installation, repair: true))
                    }
                }
                return device
            })
    }
}

final class LinkRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let start: URLRequest
    private var hops = 0
    private let metricsLock = NSLock()
    private var didNotSend = false

    // Do not infer a safe retry from an offline notification which may have
    // arrived after submission. Require evidence for the entire redirect chain.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didFinishCollecting metrics: URLSessionTaskMetrics) {
        let records = metrics.transactionMetrics
        metricsLock.withLock {
            didNotSend = !records.isEmpty && records.allSatisfy {
                $0.requestStartDate == nil && $0.countOfRequestBodyBytesSent == 0
                    && $0.countOfRequestHeaderBytesSent == 0
            }
        }
    }

    var provenUnsent: Bool { metricsLock.withLock { didNotSend } }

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
        let after = LinkRetryAfter.parse(response.value(forHTTPHeaderField: "Retry-After"),
                                         responseDate: response.value(forHTTPHeaderField: "Date"))
        return .http(response.statusCode, after)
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
        let redirects = LinkRedirects(request)
        let session = URLSession(configuration: config, delegate: redirects, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let stream: URLSession.AsyncBytes
        let response: URLResponse
        do { (stream, response) = try await session.bytes(for: request) }
        catch {
            if request.url?.path == "/device_token/refresh", redirects.provenUnsent {
                throw LinkRotationIssue.notSent
            }
            throw error
        }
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

    func discovery(_ account: LinkAccount) async throws -> LinkObject {
        try await send(request(.discovery, for: account))
    }

    func machine(_ account: LinkAccount) async throws -> LinkVM {
        let response = try await discovery(account)
        return try LinkVM.select(response, preferred: account.preferred, bound: account.boundVM)
    }
}

enum LinkRotationIssue: Error { case notSent }

/// All callers share one authority for refresh. The marker is durable before the first byte is sent.
@MainActor final class LinkAuthority {
    private(set) var entry: LinkVault.Entry
    private(set) var credentialRevision = UUID()
    private let save: (LinkVault.Entry) throws -> Void
    private let api: LinkAPI
    private let now: () -> Date
    private let uptime: () -> TimeInterval
    private var instant: LinkInstant { LinkInstant(wall: now(), elapsed: uptime()) }
    var nextRotation: TimeInterval { entry.account?.refreshIn(at: instant) ?? 10_800 }
    private var refreshTask: Task<Void, Error>?
    private var waking = false
    private var valid = true
    var revoked: (() -> Void)?

    init(entry: LinkVault.Entry, api: LinkAPI = LinkAPI(), now: @escaping () -> Date = Date.init,
         uptime: @escaping () -> TimeInterval = { LinkInstant.uptime }, save: @escaping (LinkVault.Entry) throws -> Void) {
        self.entry = entry
        self.api = api
        self.now = now
        self.uptime = uptime
        self.save = save
        self.entry.account?.restoreTimers(at: LinkInstant(wall: now(), elapsed: uptime()))
    }

    func invalidate() {
        valid = false
        credentialRevision = UUID()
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
        let rotated = before.rotation != nil || nextRotation <= 0
        if rotated { try await rotate() }
        let current = try account()
        let response: LinkObject
        var revision = credentialRevision
        do {
            response = try await api.discovery(current)
        } catch LinkFailure.http(401, _) where !rotated {
            if try account().refresh == current.refresh { try await rotate() }
            revision = credentialRevision
            response = try await api.discovery(account())
        }
        try Task.checkCancellation()
        var latest = try account()
        guard revision == credentialRevision, latest.rotation == nil else { throw LinkFailure.closed }
        // Selection itself can signal suspension when the VM supplies no
        // socket credentials. Retire stale discovery replies before that too.
        let selected = try LinkVM.select(response, preferred: latest.preferred, bound: latest.boundVM)
        if let bound = latest.boundVM {
            guard bound == selected.id else { throw LinkFailure.unavailable }
        } else {
            latest.boundVM = selected.id
            latest.explicitVM = selected.explicitID
            try commit(latest)
        }
        if latest.explicitVM == nil, let explicit = selected.explicitID, latest.boundVM == explicit {
            latest.explicitVM = explicit
            try commit(latest)
        }
        return selected
    }

    func wakeIfNeeded(_ vm: String) async {
        let reserved = instant
        guard !Task.isCancelled, !waking, var current = try? account(),
              current.reserveWake(vm, at: reserved), let request = try? api.request(.wake(vm), for: current)
        else { return }
        // A lost response or suspension may follow a successful wake command.
        do { try commit(current) } catch { return }
        waking = true
        defer { waking = false }
        var status: Int?
        var retry: TimeInterval?
        do { _ = try await api.send(request) }
        catch LinkFailure.http(let code, let after) { status = code; retry = after }
        catch { return }
        // A token rotation may have completed while the request was in flight.
        guard var latest = try? account(), latest.owner == current.owner,
              latest.finishWake(vm, reserved: reserved, status: status, retry: retry, now: instant) else { return }
        do { try commit(latest) }
        catch {
            // Retain the stricter limit in this session until a later write
            // can persist it. The global reservation is already durable.
            if valid && entry.account?.owner == latest.owner { entry.account = latest }
        }
    }

    func rotate() async throws {
        if let existing = refreshTask { return try await existing.value }
        try Task.checkCancellation()
        let current = try account()
        guard let sdk = entry.sdk else { throw LinkFailure.authentication }
        if current.rotation != nil {
            let remaining = nextRotation
            if remaining > 0 { throw LinkFailure.retryAfter(remaining) }
        }
        let request = try api.request(.rotate(sdk), for: current)
        let task = Task { @MainActor [weak self] () throws -> Void in
            guard let self else { throw LinkFailure.closed }
            try Task.checkCancellation()
            var paired = try self.account()
            guard paired.owner == current.owner, paired.refresh == current.refresh else { throw LinkFailure.closed }
            // If a response arrives but we can no longer write Keychain, the
            // original durable marker still covers the entire request timeout.
            paired.markRotation(at: self.instant, timeout: request.timeoutInterval)
            try self.commit(paired)
            self.credentialRevision = UUID()
            let response: LinkObject
            do { response = try await self.api.send(request) }
            catch {
                guard var latest = try? self.account(), latest.owner == current.owner,
                      latest.refresh == current.refresh else { throw LinkFailure.closed }
                switch error {
                case LinkFailure.http(401, _):
                    self.revoked?()
                    self.invalidate()
                    throw LinkFailure.revoked
                case LinkFailure.http(503, _), LinkRotationIssue.notSent:
                    latest.clearRotation()
                default:
                    latest.markRotation(at: self.instant)
                }
                try self.commit(latest)
                throw error
            }
            var latest = try self.account()
            guard latest.owner == current.owner, latest.refresh == current.refresh else { throw LinkFailure.closed }
            do {
                try latest.commitRefresh(response, now: self.now(), uptime: self.uptime())
                try self.commit(latest)
            } catch {
                // A successful response with unusable data or an unsaved
                // replacement does not authorize reusing the old pair.
                if var failed = try? self.account() {
                    failed.markRotation(at: self.instant)
                    try? self.commit(failed)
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
