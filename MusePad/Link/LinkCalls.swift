#if os(iOS)
import Foundation
import AVFAudio
import UIKit

/// Media keeps a handle to an authorized reservation. Only this coordinator
/// creates admissions, selects the VM and hands cleanup to a separate task.
@MainActor final class LinkCalls {
    private(set) weak var link: MuseLink?
    private var active: LinkMediaLease?
    private var queue = LinkEndQueue()
    private var cleanup: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retryID = UUID()
    private var generation = UUID()
    private var expiry: Task<Void, Never>?
    private var loaded: String?
    private var marker: URL?

    func install(_ owner: MuseLink, bus: RoomBus) {
        link = owner
        bus.linkAudio.openVoice = { [weak self] greeting, events in
            guard let self else { throw LinkFailure.closed }
            let session = try self.reserve(video: false, events: events)
            session.start(greeting: greeting)
            return session
        }
        bus.linkAudio.reserveVideo = { [weak self] events in
            guard let self else { throw LinkFailure.closed }
            return try self.reserve(video: true, events: events)
        }
        bus.linkAudio.resumeWake = { [weak self, weak bus] in
            guard let self, self.active == nil, self.cleanup == nil else { return }
            self.queue.explicitResume()
            self.storeState()
            bus?.linkAudio.wakePaused(self.queue.paused)
        }
        bus.onReset { [weak self] in self?.reset() }
        bus.onChange { [weak self] state in
            if !state.foreground || state.manualRest || !state.presenceAllowed || state.muted || state.phoneBusy {
                self?.active?.end("stopped")
            }
        }
    }

    /// Only a pause marker survives termination. No call, thread, voice or
    /// timing data is written to disk. Retries exist solely in volatile memory.
    func load(scope: String) {
        guard loaded != scope else { return }
        loaded = scope
        marker = try? LinkOwnerStore.folder(scope).appendingPathComponent("wake-pause")
        if marker == nil || marker.map({ FileManager.default.fileExists(atPath: $0.path) }) == true {
            queue.restorePause()
            link?.bus?.linkAudio.wakePaused(true)
        }
    }

    fileprivate func markAdmission(_ lease: LinkMediaLease) throws {
        guard let marker, active === lease, link?.scope == lease.call.scope else { throw LinkFailure.closed }
        try Data([1]).write(to: marker, options: [.atomic, .completeFileProtection])
    }

    private func storeState() {
        guard !queue.paused, active == nil, let marker else { return }
        do {
            if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
        } catch { queue.restorePause() }
    }

    private func reserve(video: Bool, events: @escaping LinkAudioPort.Events) throws -> LinkMediaLease {
        guard active == nil, let link, let scope = link.scope, let bus = link.bus,
              let account = link.authority?.entry.account, link.registered != nil, !bus.link.sending,
              bus.conditions.foreground, bus.conditions.presenceAllowed, !bus.conditions.manualRest,
              !bus.conditions.muted, !bus.conditions.phoneBusy,
              AVAudioApplication.shared.recordPermission == .granted else { throw LinkFailure.unavailable }
        let destination = try link.chats.destination()
        let call = LinkAdmission(scope: scope, node: account.node, destination: destination)
        let lease = LinkMediaLease(origin: self, call: call, video: video, events: events)
        active = lease
        bus.link.activeChat = destination.name
        return lease
    }

    func authorize(_ lease: LinkMediaLease) async throws -> LinkSocket {
        await cleanup?.value
        if let mux = link?.registered, retry == nil, !queue.pending.isEmpty { authorized(mux) }
        await retry?.value
        try Task.checkCancellation()
        guard active === lease, let link, let authority = link.authority, let account = authority.entry.account,
              lease.call.scope == link.scope, let control = link.registered else { throw LinkFailure.closed }
        let vm = try await authority.discover()
        try Task.checkCancellation()
        guard vm.id == account.boundVM, active === lease, link.registered === control else { throw LinkFailure.closed }
        let socket = try await LinkSocket.connect(vm: vm, media: true)
        guard active === lease, lease.call.scope == link.scope, link.registered === control, !Task.isCancelled else {
            socket.close()
            throw LinkFailure.closed
        }
        return socket
    }

    func disconnected() {
        active?.end("disconnected")
        retryID = UUID()
        retry?.cancel()
        retry = nil
    }

    private func reset() {
        disconnected()
        generation = UUID()
        expiry?.cancel()
        queue = LinkEndQueue()
        marker = nil
        loaded = nil
        link?.bus?.linkAudio.wakePaused(false)
    }

    /// Do not cancel cleanup on foreground loss. It needs no microphone and
    /// uses only the already established media link for the original owner.
    func finish(_ lease: LinkMediaLease, media: LinkSocket?, stream: LinkVoicePipe?,
                admissionSent: Bool, thread: String?) {
        guard active === lease else { media?.close(); return }
        active = nil
        link?.bus?.link.activeChat = nil
        link?.bus?.reconcileChatLines()
        guard let media, admissionSent else { media?.close(); return }
        let call = lease.call
        let stamp = generation
        let fallback = link?.registered
        guard let notice = try? LinkEndNotice(call: call, thread: thread, now: Date()) else {
            media.close()
            link?.bus?.linkAudio.wakePaused(true)
            return
        }
        let app = UIApplication.shared
        let background = app.beginBackgroundTask(withName: "Finish MusePad conversation") {
            Task { @MainActor in media.close() }
        }
        cleanup = Task { @MainActor [weak self] in
            defer {
                media.close()
                if background != .invalid { app.endBackgroundTask(background) }
                if self?.generation == stamp { self?.cleanup = nil }
            }
            let channel = media.mux.closed ? fallback : media.mux
            let reply: LinkReply?
            if let channel {
                reply = try? await channel.request(notice.request, timeout: 9, cap: 65_536)
            } else { reply = nil }
            guard let self, self.generation == stamp, self.link?.scope == call.scope else { return }
            self.record(notice, reply: reply)
            if !media.mux.closed, let stream {
                let bound = Task {
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    media.close()
                }
                await stream.halfClose()
                bound.cancel()
            }
        }
    }

    private func record(_ notice: LinkEndNotice, reply: LinkReply?) {
        let previous = queue.paused
        if let reply, LinkEndNotice.confirmed(reply) {
            queue.confirmed(notice)
        } else {
            queue.failed(notice, status: reply?.status)
            if !previous {
                link?.bus?.notify(cabinText("Couldn’t confirm the call ended. Wake listening is paused. Re-enable it in Settings.",
                                            "通話終了を確認できず、呼びかけ待機を停止しました。設定から再開できます。"))
            }
        }
        storeState()
        if previous != queue.paused { link?.bus?.linkAudio.wakePaused(queue.paused) }
        scheduleExpiry()
    }

    private func scheduleExpiry() {
        expiry?.cancel()
        guard let first = queue.pending.map(\.end).min() else { return }
        let delay = max(0.01, first.addingTimeInterval(600).timeIntervalSinceNow)
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.queue.expire(at: Date())
            self?.scheduleExpiry()
        }
    }

    func authorized(_ mux: LinkMultiplexer) {
        guard retry == nil, let scope = link?.scope, !queue.pending.isEmpty else { return }
        let token = UUID()
        retryID = token
        retry = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if token == self.retryID { self.retry = nil }
            }
            var seen = Set<String>()
            while !Task.isCancelled, self.link?.scope == scope, self.link?.registered === mux,
                  let item = self.queue.next(scope: scope, now: Date(), skipping: seen) {
                seen.insert(item.id)
                let reply = try? await mux.request(item.request, timeout: 9, cap: 65_536)
                guard self.link?.scope == scope else { return }
                self.record(item, reply: reply)
            }
        }
    }
}

typealias LinkVideoTicket = LinkMediaLease

@MainActor final class LinkMediaLease: LinkVoiceSession {
    private weak var origin: LinkCalls?
    fileprivate let call: LinkAdmission
    private let video: Bool
    private let notify: LinkAudioPort.Events
    private var session: LinkSocket?
    private var pipe: LinkVoicePipe?
    private var main: Task<Void, Never>?
    private var subtitle: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var started = false
    private var authorized = false
    private var admitted = false
    private var ready = false
    private var ended = false
    private var thread: String?
    var onStop: (() -> Void)?

    fileprivate init(origin: LinkCalls, call: LinkAdmission, video: Bool,
                     events: @escaping LinkAudioPort.Events) {
        self.origin = origin
        self.call = call
        self.video = video
        self.notify = events
    }

    fileprivate func start(greeting: Bool) {
        guard !started, !ended, !video else { return }
        started = true
        main = Task { [weak self] in
            guard let self, let origin = self.origin else { return }
            do {
                let media = try await origin.authorize(self)
                guard !self.ended else { media.close(); return }
                self.session = media
                let voice = LinkVoicePipe(call: self.call, mux: media.mux)
                self.pipe = voice
                voice.onAdmission = { [weak self] in
                    guard let self, let origin = self.origin, !self.ended else { throw LinkFailure.closed }
                    try origin.markAdmission(self)
                    self.admitted = true
                }
                voice.onSpeechItem = { [weak self] in self?.origin?.link?.bus?.linkAudio.speechItemBegan?($0) }
                voice.onThread = { [weak self] in self?.thread = $0 }
                voice.onEvent = { [weak self] in self?.emit($0) }
                try await voice.run(greeting: greeting)
                self.end()
            } catch { self.end("voice_failed") }
        }
    }

    func endpoint() async throws -> LinkObject {
        guard !started, video, !ended, let origin else { throw LinkFailure.closed }
        started = true
        let media = try await origin.authorize(self)
        guard !ended else { media.close(); throw LinkFailure.closed }
        session = media
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(35)) } catch { return }
            self?.end("video_timeout")
        }
        let reply = try await media.mux.request(LinkRequest("/voice/calls/media-endpoint"), timeout: 35)
        let object = try reply.checked()
        guard !ended, LinkWire.bool(object["ok"]) == true, let result = object["result"] as? LinkObject else {
            throw LinkFailure.invalid
        }
        authorized = true
        return result
    }

    func join(offer: Data, cosmos: Bool) async throws -> Data {
        guard !ended, !admitted, authorized, video, let session else { throw LinkFailure.closed }
        let request = try call.video(offer: offer, cosmos: cosmos)
        try Task.checkCancellation()
        guard let origin else { throw LinkFailure.closed }
        try origin.markAdmission(self)
        // Once join can leave the iPad, cleanup must retain the authorized
        // destination even if the reply never arrives or cannot be decoded.
        thread = call.destination.thread
        admitted = true
        let response = try await session.mux.request(request, timeout: 35, cap: 65_536)
        guard !ended else { throw LinkFailure.closed }
        return try LinkAdmission.videoAnswer(response)
    }

    var threadID: String? { call.destination.thread }

    func emit(_ event: LinkVoiceEvent) {
        guard !ended, admitted else { return }
        if case .ended(let reason) = event { end(reason); return }
        if case .ready = event {
            guard !ready else { return }
            ready = true
            deadline?.cancel()
            if let client = try? origin?.link?.chats.client() {
                let admission = call
                subtitle = Task { [weak self] in
                    await LinkSupplement.follow(client, call: admission) { [weak self] in self?.emit($0) }
                }
            }
        }
        guard ready else { return }
        notify(event)
    }

    func send(_ frame: Data) { if !ended { pipe?.send(frame) } }
    func discardInput() { if !ended { pipe?.discardInput() } }
    func interrupt() { if !ended { pipe?.interrupt() } }
    func close() { end() }

    func end(_ reason: String? = nil) {
        guard !ended else { return }
        ended = true
        deadline?.cancel()
        pipe?.stop()
        subtitle?.cancel()
        main?.cancel()
        onStop?()
        onStop = nil
        origin?.finish(self, media: session, stream: pipe, admissionSent: admitted, thread: thread)
        session = nil
        pipe = nil
        notify(.ended(reason))
    }
}
#endif
