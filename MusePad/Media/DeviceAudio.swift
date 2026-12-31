#if os(iOS)
import AVFoundation
import Foundation

/// Restricted to the engine's serial input tap. Copy interleaved hardware audio
/// into fresh, size-limited mono frames before handing ownership across queues.
private final class CaptureConverter {
    let converter: AVAudioConverter
    let target: AVAudioFormat
    private var remainder = [Int16]()

    init(from input: AVAudioFormat) throws {
        guard input.sampleRate >= 8_000, input.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: target) else {
            throw RoomFailure("No usable microphone route.")
        }
        self.target = target
        self.converter = converter
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> [[Int16]] {
        let estimate = ceil(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate)
        guard estimate.isFinite, (1...24_000).contains(estimate),
              let mono = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(estimate) + 64)
        else { return [] }
        var supplied = false
        var failure: NSError?
        let status = converter.convert(to: mono, error: &failure) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return buffer
        }
        guard status != .error, failure == nil,
              let address = mono.int16ChannelData?[0] else { return [] }
        remainder.append(contentsOf: UnsafeBufferPointer(start: address, count: Int(mono.frameLength)))
        var output = [[Int16]]()
        while remainder.count >= 480 {
            output.append(Array(remainder.prefix(480)))
            remainder.removeFirst(480)
        }
        return output
    }
}

private struct CapturedBlock {
    let delivered: Double
    let hardware: Double?
    let duration: Double
    let offset: Double
    let samples: [Int16]
}

@MainActor final class DeviceAudio {
    private let session = AVAudioSession.sharedInstance()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var lead = ReplyLead()
    private var spoken = SpokenPlayback()
    private var loop: Task<Void, Never>?
    private var shortPlayer: AVAudioPlayer?
    private var route = AudioRouteWatch()
    private var captureID = UUID()
    private var boundary = CaptureBoundary()
    /// Reject delayed buffers whose hardware interval began before the gate
    /// reopened. A partial block held by the converter is excluded as well.
    func discardCaptured(before instant: Double) { boundary.discard(before: instant) }
    func heardReply(release: Double, gap: Double) { boundary.heardReply(release: release, gap: gap) }
    func interruptReply(at now: Double, release: Double) {
        boundary.interruptReply(at: now, release: release)
    }
    private var mix = AudioMix()
    private weak var music: LocalMusicPlayer?
    var ducking: Bool { mix.ducking }
    private(set) var installed = false
    private(set) var lastInput = 0.0
    var gain: Float {
        get { mix.gain }
        set {
            mix.gain = min(1, max(0, newValue))
            player?.volume = mix.gain
            shortPlayer?.volume = mix.gain
            music?.setLevel(mix.musicGain)
        }
    }
    var capturing: Bool { installed && engine?.isRunning == true }
    var inputLatency: Double { route.active?.inputLatency ?? PlaybackGate.latency(session.inputLatency) }
    var outputLatency: Double { route.active?.outputLatency ?? PlaybackGate.latency(session.outputLatency) }
    var effectPlaying: Bool { shortPlayer?.isPlaying == true }
    var effectPosition: Double { shortPlayer?.currentTime ?? 0 }

    static var microphoneGranted: Bool { AVAudioApplication.shared.recordPermission == .granted }
    static var microphoneDenied: Bool { AVAudioApplication.shared.recordPermission == .denied }
    static func requestMicrophone() async -> Bool {
        if microphoneGranted { return true }
        if microphoneDenied { return false }
        return await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in continuation.resume(returning: granted) }
        }
    }

    private static func port(_ value: AVAudioSessionPortDescription) -> AudioRoute.Port {
        AudioRoute.Port(kind: value.portType.rawValue, id: value.uid,
                        source: value.selectedDataSource?.dataSourceID.intValue)
    }

    // The voice engine is normally stopped during a phone call. Read the
    // current outputs without activating the session or changing its route.
    var outputPorts: [AudioRoute.Port] { session.currentRoute.outputs.map { Self.port($0) } }

    private func currentRoute() -> AudioRoute {
        let device = session.currentRoute
        let input = session.category == .playAndRecord
        return AudioRoute(category: session.category.rawValue, mode: session.mode.rawValue,
                          inputs: input ? device.inputs.map { Self.port($0) } : [],
                          outputs: device.outputs.map { Self.port($0) },
                          inputChannels: input && session.isInputAvailable ? session.inputNumberOfChannels : 0,
                          outputChannels: session.outputNumberOfChannels, rate: session.sampleRate,
                          bufferDuration: session.ioBufferDuration,
                          inputLatency: input ? session.inputLatency : 0, outputLatency: session.outputLatency)
    }

    func routeChanged(now: Double, notified: Bool = false) -> Bool {
        route.changed(now: now, notified: notified, read: currentRoute)
    }

    static func external(_ route: AVAudioSessionRouteDescription) -> Bool {
        route.outputs.contains { $0.portType != .builtInReceiver && $0.portType != .builtInSpeaker }
    }

    /// Music shares the existing conversation/standby session. Starting a
    /// song must never remove the microphone or change a voice route.
    func acquireMusic(_ source: LocalMusicPlayer) throws -> [AudioRoute.Port] {
        if route.active == nil {
            guard !installed, engine == nil, shortPlayer == nil else { throw RoomFailure("Audio route changed.") }
            do { try configure(input: false, purpose: .music) }
            catch {
                releaseSession()
                throw error
            }
        }
        let ports = outputPorts
        guard !ports.isEmpty, route.active?.outputs == ports else { throw RoomFailure("Audio route changed.") }
        if music !== source {
            let previous = music
            music = source
            previous?.pause(requireTouch: true)
        }
        source.setLevel(mix.musicGain)
        return ports
    }

    func releaseMusic(_ source: LocalMusicPlayer) {
        guard music === source else { return }
        music = nil
        if mix.purpose == .music {
            route.set(nil)
            releaseSession()
        }
    }

    private func configure(input: Bool, purpose: AudioMix.Purpose) throws {
        let privateOutput = Self.external(session.currentRoute)
        var options: AVAudioSession.CategoryOptions = [.mixWithOthers]
        if input {
            if !privateOutput { options.insert(.defaultToSpeaker) }
            options.formUnion([.allowBluetoothA2DP, .allowAirPlay])
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                options.insert(.allowBluetoothHFP)
            } else {
                // The public HFP category bit predates the SDK 26 symbol rename.
                options.insert(AVAudioSession.CategoryOptions(rawValue: 0x4))
            }
            #else
            options.insert(.allowBluetooth)
            #endif
        }
        if purpose.duckOthers { options.insert(.duckOthers) }
        // Silence our own stream until the category transition has proved
        // that a private output has not moved to the built-in speaker.
        music?.setLevel(0)
        var verified = false
        defer {
            // A failed startup must not strand a running song at zero gain.
            if !verified { music?.pause(requireTouch: true) }
        }
        try session.setCategory(input ? .playAndRecord : .playback, mode: .default, options: options)
        try session.setActive(true)
        mix.activate(purpose)
        let active = currentRoute()
        // Reusing the standby tap is safe only with its original input and
        // timing. An engine built for a different route must not be reused.
        guard !privateOutput || Self.external(session.currentRoute), active.usable(input: input),
              !installed || (input && active == route.active) else {
            throw RoomFailure("Audio route changed.")
        }
        route.set(active)
        verified = true
        if let music {
            if music.intent.outputMatches(active.outputs) { music.setLevel(mix.musicGain) }
            else { music.pause(requireTouch: true) }
        }
    }

    /// The caller decides if it may keep a running input across a standby-to-call
    /// transition. On any error the caller tears it down synchronously.
    func capture(_ purpose: AudioMix.Purpose, receive: @escaping @MainActor ([Int16]) -> Void) throws {
        guard Self.microphoneGranted, !AVAudioApplication.shared.isInputMuted else {
            throw RoomFailure("Allow microphone access.")
        }
        if capturing {
            if purpose != self.mix.purpose { try configure(input: true, purpose: purpose) }
            guard capturing, currentRoute() == route.active else { throw RoomFailure("Audio route changed.") }
            return
        }
        if installed { stop() }
        try configure(input: true, purpose: purpose)
        guard session.isInputAvailable, !session.currentRoute.inputs.isEmpty else {
            throw RoomFailure("No microphone input is available.")
        }
        let engine = AVAudioEngine()
        let source = engine.inputNode
        let format = source.outputFormat(forBus: 0)
        let conversion = try CaptureConverter(from: format)
        guard let mix = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1) else {
            throw RoomFailure("No audio output.")
        }
        installSpeaker(on: engine, format: mix)
        let id = UUID()
        captureID = id
        boundary = CaptureBoundary()
        let stream = AsyncStream<CapturedBlock>.makeStream(bufferingPolicy: .bufferingNewest(10))
        let sink = stream.continuation
        source.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate * 0.02),
                          format: format) { input, timestamp in
            // Never feed a reformatted buffer into an old converter, even
            // when a hardware change precedes its notification.
            guard input.format.isEqual(format) else { sink.finish(); return }
            let hardware: Double? = timestamp.isHostTimeValid ? AVAudioTime.seconds(forHostTime: timestamp.hostTime) : nil
            let delivered = ProcessInfo.processInfo.systemUptime
            let duration = Double(input.frameLength) / format.sampleRate
            for (index, block) in conversion.convert(input).enumerated() {
                sink.yield(CapturedBlock(delivered: delivered, hardware: hardware, duration: duration,
                                         offset: Double(index) * 0.020, samples: block))
            }
        }
        installed = true
        engine.prepare()
        try engine.start()
        let activated = currentRoute()
        guard activated.usable(input: true), source.outputFormat(forBus: 0).isEqual(format),
              activated.inputs == route.active?.inputs, activated.outputs == route.active?.outputs else {
            throw RoomFailure("Audio route changed.")
        }
        // The active input's latency can settle when the engine starts.
        route.set(activated)
        lastInput = ProcessInfo.processInfo.systemUptime
        loop = Task { @MainActor [weak self, items = stream.stream] in
            for await packet in items {
                guard !Task.isCancelled, let self, captureID == id else { break }
                lastInput = ProcessInfo.processInfo.systemUptime
                let first = CaptureBoundary.firstBlock(delivered: packet.delivered, duration: packet.duration,
                                                       inputLatency: inputLatency, hardware: packet.hardware)
                if boundary.permits(start: first + packet.offset) { receive(packet.samples) }
            }
            // A converter format change terminates the stream. Let the
            // existing stopped-engine watchdog retire this capture only.
            if !Task.isCancelled, let self, self.captureID == id { self.lastInput = -.infinity }
        }
    }

    func playPCM(_ mono: [Int16], done: @escaping @MainActor () -> Void) throws {
        guard engine?.isRunning == true, let speaker = player, let mix = playbackFormat,
              (1...96_000).contains(mono.count),
              let output = AVAudioPCMBuffer(pcmFormat: mix, frameCapacity: AVAudioFrameCount(mono.count)),
              let samples = output.floatChannelData?[0] else { throw RoomFailure("Audio output unavailable.") }
        let prefix = lead.append(samples: mono.count, at: ProcessInfo.processInfo.systemUptime)
        if prefix > 0 {
            guard let silence = AVAudioPCMBuffer(pcmFormat: mix, frameCapacity: AVAudioFrameCount(prefix)),
                  let target = silence.floatChannelData?[0] else { throw RoomFailure("Audio output unavailable.") }
            silence.frameLength = silence.frameCapacity
            target.update(repeating: 0, count: prefix)
            speaker.scheduleBuffer(silence, completionHandler: nil)
        }
        output.frameLength = output.frameCapacity
        let voice = spoken.level(mono)
        for i in voice.indices { samples[i] = Float(voice[i]) / 32_768 }
        speaker.scheduleBuffer(output, completionCallbackType: .dataPlayedBack) { _ in
            Task { @MainActor in done() }
        }
        if !speaker.isPlaying { speaker.play() }
    }

    func flush() {
        lead.reset()
        spoken = SpokenPlayback()
        player?.stop()
    }
    func stopInput() {
        captureID = UUID()
        loop?.cancel()
        loop = nil
        if installed { engine?.inputNode.removeTap(onBus: 0) }
        installed = false
    }

    func playClip(_ clip: AVAudioPlayer, purpose: AudioMix.Purpose) throws {
        if !capturing { try configure(input: false, purpose: purpose) }
        shortPlayer?.stop()
        shortPlayer = clip
        clip.volume = gain
        guard clip.prepareToPlay(), clip.play() else { throw RoomFailure("Cannot play this sound.") }
    }
    /// Live and synthesized speech share the same adjustable output. PCM
    /// is always scheduled at its native level, even when queued ahead.
    @discardableResult
    func installSpeaker(on engine: AVAudioEngine, format: AVAudioFormat) -> AVAudioPlayerNode {
        let speaker = AVAudioPlayerNode()
        engine.attach(speaker)
        engine.connect(speaker, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 1
        speaker.volume = gain
        self.engine = engine
        player = speaker
        playbackFormat = format
        return speaker
    }

    func prepareSpeech() throws {
        guard engine == nil, gain > 0 else { throw RoomFailure("Audio unavailable.") }
        try configure(input: false, purpose: .reply)
    }

    func playSpeech(_ packet: AVAudioPCMBuffer, done: @escaping @MainActor () -> Void) throws {
        guard mix.purpose == .reply, gain > 0, !installed,
              let active = route.active, active.outputs == outputPorts else {
            throw RoomFailure("Audio route changed.")
        }
        if engine == nil {
            let engine = AVAudioEngine()
            installSpeaker(on: engine, format: packet.format)
            engine.prepare()
            try engine.start()
            let activated = currentRoute()
            guard activated.usable(input: false), activated.outputs == active.outputs else {
                throw RoomFailure("Audio route changed.")
            }
            route.set(activated)
        }
        guard engine?.isRunning == true, let speaker = player,
              playbackFormat?.isEqual(packet.format) == true else {
            throw RoomFailure("Audio output unavailable.")
        }
        speaker.scheduleBuffer(packet, completionCallbackType: .dataPlayedBack) { _ in
            Task { @MainActor in done() }
        }
        if !speaker.isPlaying { speaker.play() }
    }

    func stopEffect() { shortPlayer?.stop(); shortPlayer = nil }

    /// Two original short filtered noise puffs form a nonmusical UI cue.
    @discardableResult
    func cue(ending: Bool = false) -> Double {
        guard gain > 0 else { return 0 }
        let length = ending ? 4_800 : 9_120
        var x = 0.0
        var line = [Int16]()
        for index in 0..<length {
            let t = Double(index) / 24_000
            let second = ending ? 0.085 : 0.17
            let local = t > second ? t - second : t
            let envelope = min(1, local * 220) * exp(-local * (ending ? 45 : 25))
            x = x * 0.85 + Double.random(in: -1...1) * 0.15
            line.append(Int16(x * envelope * (t > second ? 8_000 : 12_000)))
        }
        guard let data = VoicePCM.note(line),
              let clip = try? AVAudioPlayer(data: data) else { return 0 }
        do { try playClip(clip, purpose: .cue); return clip.duration }
        catch { stopEffect(); return 0 }
    }
    func stop() {
        // Repeated voice teardown (including when the microphone is locked)
        // must not repeatedly mute a standalone local playback session.
        if let music, mix.purpose == .music, engine == nil, shortPlayer == nil,
           let active = route.active, active == currentRoute(), music.intent.outputMatches(active.outputs) {
            music.setLevel(mix.musicGain)
            return
        }
        lead.reset()
        spoken = SpokenPlayback()
        route.set(nil)
        stopInput()
        stopEffect()
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
        playbackFormat = nil
        // Ending an announcement or conversation must release duckOthers
        // even while a confirmed local track continues.
        if let music {
            do {
                try configure(input: false, purpose: .music)
                return
            } catch {
                music.pause(requireTouch: true)
            }
        }
        releaseSession()
    }

    private func releaseSession(retrying prior: AudioMix.ReleaseRetry? = nil) {
        let audio = session
        let pending = mix.deactivate(retrying: prior) {
            try audio.setActive(false, options: .notifyOthersOnDeactivation)
        }
        guard let pending else { return }
        // Other app audio must recover even if this owner has signed out
        // and the room's periodic media task is no longer running.
        Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(pending.delay)) } catch { return }
            self?.releaseSession(retrying: pending)
        }
    }
}
#endif
