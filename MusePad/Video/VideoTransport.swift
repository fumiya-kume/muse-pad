#if os(iOS)
import Foundation
import Network
import CoreGraphics
import Darwin

enum VideoTransfer {
    case ready
    case audio(Data, epoch: UInt64)
    case picture(CGImage?)
    case failed(String)
}

typealias VideoDelivery = @MainActor (VideoTransfer) -> Void

protocol VideoStream: AnyObject {
    func start()
    func send(_ frame: Data)
    func discardInput()
    func interrupt(_ epoch: UInt64)
    func stop()
}

/// Resolution runs independently for each family. A blocking resolver holds
/// neither the media queue nor a reference to the authorized call. Even a
/// stalled lookup cannot delay teardown or the admission deadline.
private final class VideoResolver {
    private static let workers: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "MusePad.video.addresses"
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private var pending = [BlockOperation]()

    func begin(host: String, receive: @escaping (VideoAddress) -> Void) {
        for family in [AF_INET, AF_INET6] {
            let task = BlockOperation()
            task.addExecutionBlock { [weak task] in
                guard task?.isCancelled == false else { return }
                var hints = addrinfo()
                hints.ai_family = family
                hints.ai_socktype = SOCK_DGRAM
                var response: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host, nil, &hints, &response) == 0, let response else { return }
                defer { freeaddrinfo(response) }
                var current: UnsafeMutablePointer<addrinfo>? = response
                var seen = Set<VideoAddress>()
                while let value = current?.pointee, task?.isCancelled == false, seen.count < 8 {
                    current = value.ai_next
                    var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    guard value.ai_family == family,
                          getnameinfo(value.ai_addr, value.ai_addrlen, &buffer, socklen_t(NI_MAXHOST),
                                      nil, 0, NI_NUMERICHOST) == 0,
                          let address = VideoAddress(String(cString: buffer), family: family),
                          seen.insert(address).inserted else { continue }
                    receive(address)
                }
            }
            pending.append(task)
            Self.workers.addOperation(task)
        }
    }

    func stop() {
        for item in pending { item.cancel() }
        pending.removeAll()
    }
}

private final class VideoSocket {
    let path: VideoPath
    let connection: NWConnection
    var ready = false
    var waiting = false
    var receiving = false
    var retryReceiveAt: Double?
    var pending = 0

    func mayContinue(after error: NWError) -> Bool {
        guard case .posix(let code) = error else { return false }
        return path.canDropDatagram(code)
    }
    var frames = VideoTCPFrames()

    init(_ path: VideoPath, port: NWEndpoint.Port) {
        self.path = path
        let host = NWEndpoint.Host(path.address.text)
        if path.tcp {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            connection = NWConnection(host: host, port: port, using: NWParameters(tls: nil, tcp: tcp))
        } else {
            connection = NWConnection(host: host, port: port, using: .udp)
        }
    }

    func cancel() {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}

/// One serial owner for sockets, nomination, consent, packet counters and
/// speech codecs. VideoToolbox and presentation have a separate bounded queue.
final class VideoTransport: VideoStream {
    private let queue = DispatchQueue(label: "MusePad.video.media", qos: .userInitiated)
    private let lock = NSLock()
    private var cancelled = false
    private var closed = false
    private let receive: VideoDelivery
    private let captureSpace = DispatchSemaphore(value: 8)
    private let audioSpace = DispatchSemaphore(value: 12)
    private let endpoint: VideoEndpoint
    private let announced: [VideoAddress]
    private let resolver = VideoResolver()
    private var attempted = Set<VideoAddress>()
    private var sockets = [VideoPath: VideoSocket]()
    private var timer: DispatchSourceTimer?
    private let binding: VideoBinding
    private var consent = VideoConsent()
    private var secure: VideoSecureChannel
    private let speech = VideoVoiceSender()
    private var talkspurt = VideoTalkspurt()
    private var epoch: UInt64 = 0
    private let codec: VideoOpus
    private var assembly = VideoAssembly()
    private let pictures = VideoPictures()
    private var feedback: VideoFeedback?
    private var showing = false
    private var started = false
    private var deadline: Double = 0
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init(endpoint: VideoEndpoint, answer: VideoAnswer, secrets: VideoSecrets,
         codec: VideoOpus, receive: @escaping VideoDelivery) throws {
        self.endpoint = endpoint
        self.announced = answer.addresses
        self.codec = codec
        self.receive = receive
        binding = VideoBinding(answer: answer, secrets: secrets)
        secure = try VideoSecureChannel(master: secrets.key)
    }

    private var stopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func start() {
        queue.async { [weak self] in self?.begin() }
    }

    private func begin() {
        guard !started, !closed, !stopped else { return }
        started = true
        deadline = now + 35
        for address in announced { connect(address) }
        resolver.begin(host: endpoint.host) { [weak self] address in
            self?.queue.async { [weak self] in self?.connect(address) }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.poll() }
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
        self.timer = timer
        timer.resume()
    }

    private func connect(_ address: VideoAddress) {
        guard !closed, !stopped, consent.selected == nil, attempted.insert(address).inserted,
              let port = NWEndpoint.Port(rawValue: endpoint.port) else { return }
        for tcp in [false, true] {
            let path = VideoPath(address: address, tcp: tcp)
            let socket = VideoSocket(path, port: port)
            sockets[path] = socket
            socket.connection.stateUpdateHandler = { [weak self, weak socket] state in
                guard let self, let socket, self.owns(socket) else { return }
                switch state {
                case .ready:
                    socket.waiting = false
                    socket.ready = true
                    self.consent.ready(socket.path, now: self.now)
                    self.listen(socket)
                    self.poll()
                case .failed, .cancelled: self.lost(socket)
                case .waiting:
                    // Network.framework can return to .ready on this
                    // connection. Neither freshness clock is reset here.
                    socket.waiting = true
                default: break
                }
            }
            socket.connection.start(queue: queue)
            if tcp {
                queue.asyncAfter(deadline: .now() + 5) { [weak self, weak socket] in
                    guard let self, let socket, self.owns(socket), !socket.ready else { return }
                    self.lost(socket)
                }
            }
        }
    }

    private func owns(_ socket: VideoSocket) -> Bool {
        !closed && !stopped && sockets[socket.path] === socket
    }

    private func lost(_ socket: VideoSocket) {
        guard owns(socket) else { return }
        sockets.removeValue(forKey: socket.path)
        consent.remove(socket.path)
        socket.cancel()
        if consent.selected == socket.path { finish("media_lost") }
    }

    private func listen(_ socket: VideoSocket) {
        guard owns(socket), !socket.receiving, !socket.waiting else { return }
        socket.receiving = true
        socket.retryReceiveAt = nil
        let next: @Sendable (Data?, NWConnection.ContentContext?, Bool, NWError?) -> Void = {
            [weak self, weak socket] data, _, complete, error in
            guard let self, let socket, self.owns(socket) else { return }
            socket.receiving = false
            if let data, !data.isEmpty {
                if socket.path.tcp {
                    do {
                        try socket.frames.accept(data) { packet in self.route(packet, from: socket) }
                    } catch { self.lost(socket); return }
                } else if complete {
                    self.route(data, from: socket)
                }
            }
            if let error, socket.mayContinue(after: error) {
                // Avoid a tight loop on repeated local congestion. The
                // consent and RTP deadlines remain active while waiting.
                socket.retryReceiveAt = self.now + 0.020
            } else if error != nil || (socket.path.tcp && complete) || data == nil {
                self.lost(socket)
            } else { self.listen(socket) }
        }
        if socket.path.tcp {
            socket.connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768, completion: next)
        } else {
            socket.connection.receiveMessage(completion: next)
        }
    }

    private func write(_ data: Data, to socket: VideoSocket) {
        // Discard a whole unsent packet under backpressure. Never split
        // a TCP frame, delay old speech or infer disconnection from a burst.
        guard owns(socket), socket.ready, !socket.waiting, socket.pending < 12 else { return }
        let packet: Data
        if socket.path.tcp {
            guard let framed = VideoTCPFrames.wrap(data) else { return }
            packet = framed
        } else { packet = data }
        socket.pending += 1
        socket.connection.send(content: packet, completion: .contentProcessed { [weak self, weak socket] error in
            guard let self, let socket, self.owns(socket) else { return }
            socket.pending -= 1
            if let error, !socket.mayContinue(after: error) { self.lost(socket) }
        })
    }

    private func route(_ data: Data, from socket: VideoSocket) {
        guard owns(socket), let first = data.first else { return }
        let instant = now
        if let reason = consent.failure(now: instant) { finish(reason); return }
        if first >> 6 == 0 {
            guard let token = binding.verifiedTransaction(data) else { return }
            let nominating = consent.selected == nil
            guard consent.consume(token, path: socket.path, now: instant), nominating else { return }
            resolver.stop()
            let others = sockets.values.filter { $0 !== socket }
            for other in others { lost(other) }
            feedback = VideoFeedback(now: instant)
            timer?.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
            poll() // nominate immediately, then send the first encrypted PLI
            if owns(socket) { publish(.ready) }
            return
        }
        guard consent.selected == socket.path else { return }
        if VideoRTP.isControl(data) {
            secure.acceptReport(data)
            return
        }

        // Commit the replay window only after both authentication and packet
        // interpretation. Malformed packets cannot move the consent clocks.
        var candidate = secure
        guard let packet = candidate.receive(data) else { return }
        if packet.source == 200 {
            let decoded: Data?
            do { decoded = try codec.decode(packet.payload) }
            catch { return }
            // Priming may consume a valid packet without producing a complete
            // playout block. Retire that packet so a replay cannot fill it.
            secure = candidate
            consent.receivedRTP(on: socket.path, now: instant)
            guard let pcm = decoded else { return }
            // Remote energy identifies the talkspurt for local interruption.
            // Only Media knows whether this frame actually enters playback.
            let voiced = VoicePCM.rms(VoicePCM.samples(pcm)) >= 300
            guard talkspurt.play(now: instant, marked: packet.marked, audible: voiced) else { return }
            if audioSpace.wait(timeout: .now()) == .success {
                let frame = VideoTransfer.audio(pcm, epoch: epoch)
                DispatchQueue.main.async { [weak self, audioSpace] in
                    defer { audioSpace.signal() }
                    guard let self, !self.stopped else { return }
                    self.receive(frame)
                }
            }
        } else {
            let result = assembly.add(packet)
            if result.requestPicture { feedback?.recover() }
            guard result.accepted else { return }
            secure = candidate
            consent.receivedRTP(on: socket.path, now: instant)
            if let unit = result.unit { present(unit) }
        }
    }

    private func present(_ unit: VideoAccessUnit) {
        let submitted = pictures.submit(unit) { [weak self] image in
            guard let self, !self.stopped else { return }
            if let image { self.receive(.picture(image)) }
            self.queue.async { [weak self] in
                guard let self, !self.closed, !self.stopped else { return }
                if image != nil {
                    self.feedback?.displayed(now: self.now)
                    self.showing = true
                } else {
                    self.assembly.requireKeyframe()
                    self.feedback?.recover()
                }
            }
        }
        if !submitted {
            assembly.requireKeyframe()
            feedback?.recover()
        }
    }

    private func poll() {
        guard !closed, !stopped else { return }
        let instant = now
        if consent.selected == nil, instant >= deadline { finish("video_timeout"); return }
        if let reason = consent.failure(now: instant) { finish(reason); return }
        // This timer runs on the socket owner queue. Teardown removes
        // the socket, so a pending retry can never outlive its connection.
        for socket in sockets.values {
            if let due = socket.retryReceiveAt, instant >= due, !socket.waiting { listen(socket) }
        }
        for request in consent.checks(now: instant) {
            if let socket = sockets[request.path] { write(binding.request(request), to: socket) }
        }
        guard let path = consent.selected, let socket = sockets[path], owns(socket) else { return }
        do {
            if feedback?.shouldSend(now: instant) == true { write(try secure.requestPicture(), to: socket) }
            if showing, feedback?.stalled(now: instant) == true {
                showing = false
                publish(.picture(nil))
            }
            try speech.sendNext(now: instant, prepare: { frame in
                try self.secure.sendVoice(self.codec.encode(frame))
            }, deliver: { packet in self.write(packet, to: socket) })
        } catch { finish("video_failed") }
    }

    private func publish(_ event: VideoTransfer) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.receive(event)
        }
    }

    func discardInput() {
        let update = speech.revoke()
        // This bypasses the bounded input semaphore. A full buffer must never
        // postpone revocation or preserve samples across a privacy transition.
        queue.async { [weak self] in
            guard let self, !self.closed, !self.stopped else { return }
            if self.speech.applyRevocation(update) { self.codec.resetInput() }
        }
    }

    func send(_ frame: Data) {
        let capture = speech.current
        guard !stopped, frame.count <= 1_920, captureSpace.wait(timeout: .now()) == .success else { return }
        queue.async { [weak self, captureSpace] in
            defer { captureSpace.signal() }
            guard let self, !self.closed, !self.stopped, self.consent.selected != nil else { return }
            if self.speech.enqueue(frame, captured: capture) { self.poll() }
        }
    }

    func interrupt(_ epoch: UInt64) {
        discardInput()
        queue.async { [weak self] in
            guard let self, !self.closed, !self.stopped else { return }
            self.epoch = epoch
            self.talkspurt.interrupt(now: self.now)
            self.codec.resetOutput()
        }
    }

    func stop() {
        lock.lock()
        cancelled = true
        lock.unlock()
        speech.revoke()
        queue.async { self.finish(nil) }
    }

    private func finish(_ reason: String?) {
        guard !closed else { return }
        closed = true
        resolver.stop()
        timer?.cancel()
        timer = nil
        for socket in sockets.values { socket.cancel() }
        sockets.removeAll()
        speech.discard()
        pictures.close()
        if let reason { publish(.failed(reason)) }
    }
}
#endif
