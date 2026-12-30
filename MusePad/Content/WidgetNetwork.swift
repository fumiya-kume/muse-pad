#if os(iOS)
import Foundation
import Darwin
import Network
import Security

/// The only outward route for a widget. The view and the owner service can both
/// invalidate it synchronously. WebKit receives the data alone, never these sockets.
@MainActor final class WidgetNetwork {
    private var active = [UUID: WidgetFetch]()
    var permits: (SavedPanel) -> Bool = { _ in false }
    #if DEBUG
    /// Exercise real admission and cancellation without starting DNS or a socket.
    var holdBeforeLookup = false
    #endif

    func request(_ text: String, panel: SavedPanel, page: UUID,
                 completion: @escaping (WidgetHTTP?) -> Void) {
        guard permits(panel), active.count < 4, let target = try? WidgetDestination(text, allowed: panel.access.allowed) else {
            completion(nil)
            return
        }
        let key = UUID()
        let fetch = WidgetFetch(panel: panel.name, page: page, destination: target) { [weak self] result in
            self?.active[key] = nil
            completion(result)
        }
        active[key] = fetch
        #if DEBUG
        if holdBeforeLookup { return }
        #endif
        fetch.begin()
    }

    func revoke(name: String? = nil, page: UUID? = nil) {
        let matches = active.values.filter { (name == nil || name == $0.panel) && (page == nil || page == $0.page) }
        for job in matches { job.finish(nil) }
    }
}

@MainActor private final class WidgetFetch {
    let panel: String
    let page: UUID
    private let target: WidgetDestination
    private var completion: ((WidgetHTTP?) -> Void)?
    private var socket: NWConnection?
    private var deadline: Task<Void, Never>?
    private var received = Data()
    private var sent = false

    init(panel: String, page: UUID, destination: WidgetDestination, completion: @escaping (WidgetHTTP?) -> Void) {
        self.panel = panel
        self.page = page
        target = destination
        self.completion = completion
    }

    func begin() {
        let host = target.host
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            self?.finish(nil)
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let address = Self.publicAddress(host)
            Task { @MainActor [weak self] in
                guard let self, self.completion != nil else { return }
                guard let address else { self.finish(nil); return }
                self.connect(address)
            }
        }
    }

    func finish(_ result: WidgetHTTP?) {
        let callback = completion
        completion = nil
        deadline?.cancel()
        deadline = nil
        socket?.stateUpdateHandler = nil
        socket?.cancel()
        socket = nil
        received.removeAll(keepingCapacity: false)
        callback?(result)
    }

    // Resolve once, without suffix search. Reject the entire set on mixed
    // public/private answers. The socket connects to the approved numeric address.
    private nonisolated static func publicAddress(_ host: String) -> Data? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = Int32(IPPROTO_TCP)
        var head: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host + ".", nil, &hints, &head) == 0, let first = head else { return nil }
        defer { freeaddrinfo(first) }
        var current: UnsafeMutablePointer<addrinfo>? = first
        var result: Data?
        while let item = current?.pointee {
            current = item.ai_next
            guard let pointer = item.ai_addr else { return nil }
            let bytes: [UInt8]
            if item.ai_family == AF_INET, Int(item.ai_addrlen) >= MemoryLayout<sockaddr_in>.size {
                var v4 = UnsafeRawPointer(pointer).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                bytes = withUnsafeBytes(of: &v4) { Array($0) }
            } else if item.ai_family == AF_INET6, Int(item.ai_addrlen) >= MemoryLayout<sockaddr_in6>.size {
                let address = UnsafeRawPointer(pointer).assumingMemoryBound(to: sockaddr_in6.self).pointee
                guard address.sin6_scope_id == 0 else { return nil }
                var v6 = address.sin6_addr
                bytes = withUnsafeBytes(of: &v6) { Array($0) }
            } else { return nil }
            guard WidgetHost.internetAddress(bytes) else { return nil }
            if result == nil || bytes.count == 4 { result = Data(bytes) }
        }
        return result
    }

    private func connect(_ bytes: Data) {
        let address: NWEndpoint.Host
        if bytes.count == 4, let ip = IPv4Address(bytes) { address = .ipv4(ip) }
        else if bytes.count == 16, let ip = IPv6Address(bytes) { address = .ipv6(ip) }
        else { finish(nil); return }
        let host = target.host
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        host.withCString { sec_protocol_options_set_tls_server_name(security, $0) }
        sec_protocol_options_add_tls_application_protocol(security, "http/1.1")
        sec_protocol_options_set_verify_block(security, { _, certificate, complete in
            let trust = sec_trust_copy_ref(certificate).takeRetainedValue()
            let policy = SecPolicyCreateSSL(true, host as CFString)
            guard SecTrustSetPolicies(trust, policy) == errSecSuccess,
                  SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { complete(false); return }
            complete(SecTrustEvaluateWithError(trust, nil))
        }, .global(qos: .utility))
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let connection = NWConnection(host: address, port: .https, using: parameters)
        socket = connection
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.completion != nil else { return }
                switch state {
                case .ready: self.send()
                case .cancelled, .failed: self.finish(nil)
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func send() {
        guard !sent, let socket else { return }
        sent = true
        socket.send(content: WidgetHTTP.request(target), completion: .contentProcessed { [weak self] error in
            Task { @MainActor [weak self] in
                if error != nil { self?.finish(nil) }
                else { self?.read() }
            }
        })
    }

    private func read() {
        guard let socket, completion != nil else { return }
        socket.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, end, error in
            Task { @MainActor [weak self] in
                guard let self, self.completion != nil else { return }
                guard error == nil else { self.finish(nil); return }
                if let data {
                    guard data.count <= WidgetHTTP.wireLimit - self.received.count else { self.finish(nil); return }
                    self.received.append(data)
                }
                if end { self.finish(try? WidgetHTTP(received: self.received)) }
                else if data?.isEmpty == false { self.read() }
                else { self.finish(nil) }
            }
        }
    }
}
#endif
