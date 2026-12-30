import Foundation

/// Keep an unreadable directory distinct from an actual outstanding call.
/// No call, thread, voice or timing data is stored in the pause marker.
@MainActor final class LinkWakeArchive {
    private let endings: LinkEndOperations
    private let folder: @MainActor (String) throws -> URL
    private var scope: String?
    private var marker: URL?
    private var stored = false
    private(set) var restoredDeadline: Date?

    init(endings: LinkEndOperations, folder: @escaping @MainActor (String) throws -> URL) {
        self.endings = endings
        self.folder = folder
    }

    var paused: Bool { endings.paused || (scope != nil && marker == nil) }
    var expiryDeadline: Date? { marker == nil ? nil : restoredDeadline }

    func reset() {
        scope = nil
        marker = nil
        stored = false
        restoredDeadline = nil
        endings.reset()
    }

    private static func markerDate(_ url: URL) throws -> Date? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.intValue == 1,
                  let date = attributes[.modificationDate] as? Date,
                  try Data(contentsOf: url) == Data([1]) else { throw LinkFailure.storage }
            return date
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    func load(_ owner: String) {
        let changed = scope != owner
        guard changed || marker == nil else { return }
        if changed {
            scope = owner
            marker = nil
            stored = false
            restoredDeadline = nil
        }
        var priorPause = false
        do {
            let location = try folder(owner).appendingPathComponent("wake-pause")
            let written = try Self.markerDate(location)
            priorPause = written != nil && !stored
            if priorPause, let written {
                // No call data survives a restart. Bound a recovered marker by
                // the cleanup lifetime without claiming an acknowledgement.
                restoredDeadline = min(Date(), written).addingTimeInterval(600)
            }
            stored = written != nil
            marker = location
        } catch {
            // Retry this same owner on reconnection or explicit admission.
            // The absent URL continues to block unattended listening.
            marker = nil
        }
        if changed {
            endings.load(owner, restorePause: priorPause)
        } else if marker != nil {
            // Preserve in-flight cleanup and immutable retries for this VM.
            if priorPause { endings.restorePause() }
            endings.onChange()
        }
    }

    func prepare(_ owner: String) throws {
        guard scope == owner else { throw LinkFailure.closed }
        load(owner)
        guard marker != nil else { throw LinkFailure.locked }
    }

    func markAdmission(_ owner: String) throws {
        try prepare(owner)
        guard let marker else { throw LinkFailure.locked }
        do {
            #if os(iOS)
            try Data([1]).write(to: marker, options: [.atomic, .completeFileProtection])
            #else
            try Data([1]).write(to: marker, options: .atomic)
            #endif
            stored = true
        } catch {
            self.marker = nil
            endings.onChange()
            throw LinkFailure.storage
        }
    }

    func explicitResume(_ owner: String) {
        do { try prepare(owner) } catch { return }
        if !endings.closing { restoredDeadline = nil }
        endings.explicitResume()
    }

    func expireRecovered(at date: Date) {
        guard marker != nil, let restoredDeadline, date >= restoredDeadline else { return }
        self.restoredDeadline = nil
        endings.expireStorageHold()
    }

    func clearIfResolved(active: Bool) {
        guard !active, !endings.closing, !endings.paused, stored, let marker else { return }
        do {
            try FileManager.default.removeItem(at: marker)
            stored = false
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            stored = false
        } catch {
            self.marker = nil
            // Re-evaluate the file on recovery. A missing directory blocks
            // listening on its own, without an irreversible in-memory hold.
            stored = false
        }
    }
}

#if os(iOS)
import AVFAudio
import UIKit

/// Media keeps a handle to an authorized reservation. Only this coordinator
/// creates admissions, selects the VM and hands cleanup to a separate task.
@MainActor final class LinkCalls {
    private(set) weak var link: MuseLink?
    private var active: LinkMediaLease?
    private let endings = LinkEndOperations()
    private var cleanups = [UUID: Task<Void, Never>]()
    var idleForRegistration: Bool {
        active == nil && cleanups.isEmpty && !endings.closing && endings.retryCount == 0
    }
    private var notifiedPause = false
    private var notifiedClosing = false
    private var expiry: Task<Void, Never>?
    private lazy var wake = LinkWakeArchive(endings: endings, folder: LinkOwnerStore.folder)

    func install(_ owner: MuseLink, bus: RoomBus) {
        link = owner
        endings.onChange = { [weak self] in self?.publishEndState() }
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
        bus.linkAudio.resumeWake = { [weak self] in
            guard let self, self.active == nil, let scope = self.link?.scope else { return }
            self.wake.explicitResume(scope)
        }
        bus.onReset { [weak self] in self?.reset() }
        bus.onChange { [weak self] state in
            if !state.foreground || state.manualRest || !state.presenceAllowed || state.muted || state.phoneBusy {
                self?.active?.end("stopped")
            }
        }
    }

    func load(scope: String) {
        wake.load(scope)
        wake.expireRecovered(at: Date())
        endings.expire()
        publishEndState()
    }

    fileprivate func markAdmission(_ lease: LinkMediaLease) throws {
        guard active === lease, !lease.admitted, !Task.isCancelled, let link, let authority = link.authority,
              authority.entry.account?.rotation == nil, let vm = authority.entry.account?.boundVM,
              let owner = link.scope, owner == lease.call.scope, link.registered != nil,
              lease.preparation?.matches(scope: owner, vm: vm, call: lease.call.id,
                                         revision: authority.credentialRevision, at: Date()) == true else {
            throw LinkFailure.closed
        }
        lease.preparation = nil
        try wake.markAdmission(lease.call.scope)
    }

    private func publishEndState() {
        wake.clearIfResolved(active: active != nil)
        // On failure establish the durable pause before lifting the temporary
        // one. This leaves no window for unattended microphone activation.
        let unresolved = wake.paused
        let closing = endings.closing || !cleanups.isEmpty
        if let bus = link?.bus, bus.link.closingCall != closing { bus.link.closingCall = closing }
        if let bus = link?.bus, bus.link.awaitingCallEnd != unresolved { bus.link.awaitingCallEnd = unresolved }
        if notifiedPause != wake.paused {
            notifiedPause = wake.paused
            link?.bus?.linkAudio.wakePaused(notifiedPause)
        }
        if notifiedClosing != endings.closing {
            notifiedClosing = endings.closing
            link?.bus?.linkAudio.wakeClosing(notifiedClosing)
        }
        scheduleExpiry()
    }

    private func reserve(video: Bool, events: @escaping LinkAudioPort.Events) throws -> LinkMediaLease {
        guard active == nil, let link, let scope = link.scope, let bus = link.bus,
              let account = link.authority?.entry.account, link.registered != nil, !bus.link.sending,
              bus.conditions.foreground, bus.conditions.presenceAllowed, !bus.conditions.manualRest,
              !bus.conditions.muted, !bus.conditions.phoneBusy,
              AVAudioApplication.shared.recordPermission == .granted else { throw LinkFailure.unavailable }
        let destination = try link.chats.destination()
        try wake.prepare(scope)
        let call = LinkAdmission(scope: scope, node: account.node, destination: destination)
        let lease = LinkMediaLease(origin: self, call: call, video: video,
                                   manual: bus.linkAudio.manualCall, events: events)
        active = lease
        var starting = bus.link
        starting.activeChatID = destination.id
        starting.activeChat = destination.name
        bus.link = starting
        return lease
    }

    func authorize(_ lease: LinkMediaLease) async throws -> LinkSocket {
        guard active === lease, let link, let control = link.registered else { throw LinkFailure.closed }
        let scope = lease.call.scope
        try await endings.prepare(control, scope: scope) { [weak link, weak control] in
            control != nil && link?.registered === control && link?.scope == scope
        }
        guard active === lease, let authority = link.authority, let bound = authority.entry.account?.boundVM,
              let bus = link.bus, scope == link.scope, link.registered === control else { throw LinkFailure.closed }
        let valid = {
            self.active === lease && !lease.admitted && link.authority === authority &&
                authority.entry.account?.boundVM == bound && link.scope == scope && link.registered === control &&
                bus.conditions.foreground && bus.conditions.presenceAllowed && bus.presenceAllowed &&
                !bus.conditions.muted && !bus.conditions.manualRest && !bus.phoneBusy &&
                AVAudioApplication.shared.recordPermission == .granted
        }
        var retry = LinkMediaRetry()
        while true {
            try Task.checkCancellation()
            guard valid() else { throw LinkFailure.closed }
            var connecting = false
            do {
                let vm = try await authority.discover()
                try Task.checkCancellation()
                guard vm.id == bound, valid() else { throw LinkFailure.closed }
                guard !vm.suspended else { throw LinkSuspension(vm: bound) }
                var preparation = LinkMediaPreparation(scope: scope, vm: bound, call: lease.call.id,
                                                        revision: authority.credentialRevision, checked: Date())
                connecting = true
                let socket = try await LinkSocket.connect(vm: vm, media: true)
                guard valid(), !Task.isCancelled, authority.entry.account?.rotation == nil,
                      preparation.take(scope: scope, vm: bound, call: lease.call.id,
                                       revision: authority.credentialRevision, connected: !socket.mux.closed,
                                       admitted: lease.admitted, at: Date()) else {
                    socket.close()
                    throw LinkFailure.closed
                }
                lease.preparation = preparation
                link.mediaConnected(scope: scope)
                return socket
            } catch {
                try Task.checkCancellation()
                guard valid() else { throw LinkFailure.closed }
                let sleeping = (error as? LinkSuspension)?.vm == bound
                if sleeping { link.observedSuspension(scope: scope, vm: bound) }
                guard (connecting || sleeping),
                      retry.reserve(error, manual: lease.manual, admitted: lease.admitted) else { throw error }
                if case LinkFailure.http(let code, _) = error, [401, 403].contains(code) {
                    // The upgrade rejected its VM token. Refresh discovery,
                    // without assuming this means the machine is asleep.
                    continue
                }
                await authority.wakeIfNeeded(bound)
                guard valid() else { throw LinkFailure.closed }
                try await Task.sleep(for: .seconds(sleeping ? 15 : 2))
            }
        }
    }

    func disconnected() {
        active?.end("disconnected")
        endings.disconnectRetries()
    }

    private func reset() {
        disconnected()
        for task in cleanups.values { task.cancel() }
        cleanups.removeAll()
        expiry?.cancel()
        wake.reset()
        notifiedPause = false
        notifiedClosing = false
        link?.bus?.link.awaitingCallEnd = false
        link?.bus?.link.closingCall = false
        link?.bus?.linkAudio.wakePaused(false)
        link?.bus?.linkAudio.wakeClosing(false)
    }

    /// Do not cancel cleanup on foreground loss. It needs no microphone and
    /// uses only the already established media link for the original owner.
    func finish(_ lease: LinkMediaLease, media: LinkSocket?, stream: LinkVoicePipe?,
                admissionSent: Bool, thread: String?) {
        guard active === lease else { media?.close(); return }
        active = nil
        if let bus = link?.bus {
            var finished = bus.link
            finished.activeChat = nil
            finished.activeChatID = nil
            bus.link = finished
        }
        link?.bus?.reconcileChatLines()
        guard let media, admissionSent else {
            media?.close()
            publishEndState()
            link?.checkSuspendedControl(scope: lease.call.scope)
            return
        }
        let call = lease.call
        let fallback = link?.registered
        guard let notice = try? LinkEndNotice(call: call, thread: thread, now: Date()),
              endings.begin(notice) else {
            media.close()
            endings.restorePause()
            publishEndState()
            return
        }
        let app = UIApplication.shared
        let background = app.beginBackgroundTask(withName: "Finish MusePad conversation") {
            Task { @MainActor in media.close() }
        }
        cleanups[notice.token] = Task { @MainActor [weak self] in
            defer {
                media.close()
                if background != .invalid { app.endBackgroundTask(background) }
                if self?.cleanups.removeValue(forKey: notice.token) != nil { self?.publishEndState() }
            }
            let channel = media.mux.closed ? fallback : media.mux
            let reply: LinkReply?
            let rejection = LinkRejection()
            if let channel {
                reply = try? await channel.request(notice.request, timeout: 9, cap: 65_536,
                                                   rejection: rejection, authorized: { [weak self] in
                    self?.endings.inProgress(notice) == true && self?.link?.scope == call.scope
                })
            } else { reply = nil }
            guard let self, !Task.isCancelled, self.link?.scope == call.scope,
                  self.endings.inProgress(notice) else { return }
            self.endings.finish(notice, reply: reply, rejection: rejection)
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

    private func scheduleExpiry() {
        expiry?.cancel()
        var deadlines = endings.queue.pending.map { $0.end.addingTimeInterval(600) }
        if let restored = wake.expiryDeadline { deadlines.append(restored) }
        guard let first = deadlines.min() else { return }
        let delay = max(0.01, first.timeIntervalSinceNow)
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.wake.expireRecovered(at: Date())
            self.endings.expire()
            self.scheduleExpiry()
        }
    }

    func authorized(_ mux: LinkMultiplexer) {
        guard let scope = link?.scope else { return }
        wake.load(scope)
        wake.expireRecovered(at: Date())
        endings.retry(mux, scope: scope) { [weak self, weak mux] in
            mux != nil && self?.link?.scope == scope && self?.link?.registered === mux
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
    fileprivate let manual: Bool
    fileprivate var preparation: LinkMediaPreparation?
    fileprivate private(set) var admitted = false
    private var ready = false
    private var ended = false
    private var thread: String?
    var onStop: (() -> Void)?

    fileprivate init(origin: LinkCalls, call: LinkAdmission, video: Bool, manual: Bool,
                     events: @escaping LinkAudioPort.Events) {
        self.origin = origin
        self.call = call
        self.video = video
        self.manual = manual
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
