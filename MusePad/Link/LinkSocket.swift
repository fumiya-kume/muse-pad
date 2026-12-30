import Foundation

extension LinkAssemblies {
    /// A suspension between fragments can outlive consent. Propagate
    /// failure to drain(), which closes this partially written session.
    @MainActor static func sendPieces(_ envelope: Data, authorized: (() -> Bool)?,
                                      write: @MainActor (Data) async throws -> Void) async throws {
        for piece in try split(envelope) {
            guard authorized?() != false else { throw LinkFailure.refused }
            try await write(piece)
        }
    }
}

#if os(iOS)
/// Separates the handshake from the long-lived encrypted socket. Only the
/// multiplexer sink may seal records once the two transport keys are installed.
@MainActor final class LinkSocket {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private var outbound: LinkCipher?
    private var inbound: LinkCipher?
    private var receiving: Task<Void, Never>?
    private var ping: Task<Void, Never>?
    private var writeTimer: Task<Void, Never>?
    private var assemblies = LinkAssemblies()
    var hasPartialEnvelope: Bool { assemblies.retained > 0 }
    private var pingID: UUID?
    private var pingDeadline: Task<Void, Never>?
    private var stopped = false
    private(set) lazy var mux = LinkMultiplexer(authorizedSink: { [weak self] data, authorized in
        guard let self else { throw LinkFailure.closed }
        try await self.transmit(data, authorized: authorized)
    })

    private init(vm: LinkVM, media: Bool) throws {
        let url = try LinkRules.socketURL(vm: vm.id, media: media)
        var request = URLRequest(url: url)
        request.setValue("Bearer " + vm.auth, forHTTPHeaderField: "Authorization")
        let config = LinkRedirects.configuration()
        config.timeoutIntervalForRequest = 60
        session = URLSession(configuration: config, delegate: LinkRedirects(request), delegateQueue: nil)
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 128 * 1024
    }

    static func connect(vm: LinkVM, media: Bool) async throws -> LinkSocket {
        let socket = try LinkSocket(vm: vm, media: media)
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(media ? 35 : 20)) } catch { return }
            socket.close(LinkFailure.timeout)
        }
        defer { timeout.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await socket.begin()
                try Task.checkCancellation()
            } onCancel: {
                Task { @MainActor in socket.close(CancellationError()) }
            }
            return socket
        } catch {
            let response = socket.task.response as? HTTPURLResponse
            socket.close(error)
            if let response, response.statusCode >= 300 { throw LinkRedirects.failure(response) }
            throw error
        }
    }

    private func begin() async throws {
        var handshake = LinkHandshake()
        task.resume()
        try await task.send(.data(handshake.first))
        guard case .data(let response) = try await task.receive() else { throw LinkFailure.invalid }
        let pair = try handshake.finish(response)
        try await task.send(.data(pair.reply))
        guard !stopped else { throw LinkFailure.closed }
        outbound = pair.send
        inbound = pair.receive
        mux.shutdown = { [weak self] in self?.close() }
        receiving = Task { [weak self] in
            while let self, !self.stopped {
                do { try await self.receive() }
                catch { self.close(error) }
            }
        }
        ping = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self, !self.stopped else { return }
                self.assemblies.expire(now: Date())
                self.checkNow()
            }
        }
    }

    /// A newly connected media path can prompt an immediate health check
    /// of the existing control channel without disturbing a healthy stream.
    func checkNow() {
        guard !stopped, pingID == nil else { return }
        let token = UUID()
        pingID = token
        pingDeadline = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            if self?.pingID == token { self?.close(LinkFailure.timeout) }
        }
        task.sendPing { [weak self] error in
            Task { @MainActor in
                guard let self, self.pingID == token else { return }
                self.pingDeadline?.cancel()
                self.pingDeadline = nil
                self.pingID = nil
                if error != nil { self.close() }
            }
        }
    }

    private func receive() async throws {
        let message = try await task.receive()
        guard case .data(let data) = message else { return }
        guard !stopped, let plain = try inbound?.open(data) else { throw LinkFailure.closed }
        if let envelope = try assemblies.consume(plain) {
            try mux.receive(envelope)
        }
    }

    private func transmit(_ data: Data, authorized: (() -> Bool)?) async throws {
        guard !stopped else { throw LinkFailure.closed }
        writeTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            self?.close(LinkFailure.timeout)
        }
        defer { writeTimer?.cancel(); writeTimer = nil }
        try await LinkAssemblies.sendPieces(data, authorized: authorized) { piece in
            guard let sealed = try outbound?.seal(piece) else { throw LinkFailure.closed }
            try await task.send(.data(sealed))
        }
    }

    func close(_ reason: Error = LinkFailure.closed) {
        guard !stopped else { return }
        stopped = true
        outbound = nil
        inbound = nil
        assemblies = LinkAssemblies()
        receiving?.cancel()
        receiving = nil
        ping?.cancel()
        ping = nil
        pingDeadline?.cancel()
        pingDeadline = nil
        pingID = nil
        writeTimer?.cancel()
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
        mux.close(reason)
    }
}
#endif
