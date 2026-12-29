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

@MainActor final class DeviceAudio {
    private let session = AVAudioSession.sharedInstance()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var loop: Task<Void, Never>?
    private var shortPlayer: AVAudioPlayer?
    private var configured = false
    private var captureID = UUID()
    private var boundary = CaptureBoundary()
    /// Reject delayed buffers whose hardware interval began before the gate
    /// reopened. A partial block held by the converter is excluded as well.
    func discardCaptured(before instant: Double) { boundary.discard(before: instant) }
    private(set) var ducking = false
    private(set) var installed = false
    private(set) var lastInput = 0.0
    var gain: Float = 1 {
        didSet {
            player?.volume = gain
            shortPlayer?.volume = gain
        }
    }
    var capturing: Bool { installed && engine?.isRunning == true }
    var inputLatency: Double { PlaybackGate.latency(session.inputLatency) }
    var outputLatency: Double { PlaybackGate.latency(session.outputLatency) }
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

    private func configure(input: Bool, duck: Bool) throws {
        var options: AVAudioSession.CategoryOptions = [.mixWithOthers]
        if input {
            options.insert(.defaultToSpeaker)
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
        if duck { options.insert(.duckOthers) }
        try session.setCategory(input ? .playAndRecord : .playback, mode: .default, options: options)
        try session.setActive(true)
        configured = true
        ducking = duck
    }

    /// The caller decides if it may keep a running input across a standby-to-call
    /// transition. On any error the caller tears it down synchronously.
    func capture(duck: Bool, receive: @escaping @MainActor ([Int16]) -> Void) throws {
        guard Self.microphoneGranted else { throw RoomFailure("Allow microphone access.") }
        if capturing {
            if duck != ducking { try configure(input: true, duck: duck) }
            return
        }
        if installed { stop() }
        try configure(input: true, duck: duck)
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
        let speaker = AVAudioPlayerNode()
        speaker.volume = gain
        engine.attach(speaker)
        engine.connect(speaker, to: engine.mainMixerNode, format: mix)
        engine.mainMixerNode.outputVolume = 1
        self.engine = engine
        self.player = speaker
        playbackFormat = mix
        let id = UUID()
        captureID = id
        boundary = CaptureBoundary()
        let latency = inputLatency
        let stream = AsyncStream<(Double, [Int16])>.makeStream(bufferingPolicy: .bufferingNewest(10))
        let sink = stream.continuation
        source.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate * 0.02),
                          format: format) { input, timestamp in
            let hardware: Double? = timestamp.isHostTimeValid ? AVAudioTime.seconds(forHostTime: timestamp.hostTime) : nil
            let start = CaptureBoundary.firstBlock(delivered: ProcessInfo.processInfo.systemUptime,
                                                   duration: Double(input.frameLength) / format.sampleRate,
                                                   inputLatency: latency, hardware: hardware)
            for (index, block) in conversion.convert(input).enumerated() {
                sink.yield((start + Double(index) * 0.020, block))
            }
        }
        installed = true
        engine.prepare()
        try engine.start()
        lastInput = ProcessInfo.processInfo.systemUptime
        loop = Task { @MainActor [weak self, items = stream.stream] in
            for await (began, block) in items {
                guard !Task.isCancelled, let self, captureID == id else { break }
                lastInput = ProcessInfo.processInfo.systemUptime
                if boundary.permits(start: began) { receive(block) }
            }
        }
    }

    func playPCM(_ mono: [Int16], done: @escaping @MainActor () -> Void) throws {
        guard engine?.isRunning == true, let speaker = player, let mix = playbackFormat,
              (1...96_000).contains(mono.count),
              let output = AVAudioPCMBuffer(pcmFormat: mix, frameCapacity: AVAudioFrameCount(mono.count)),
              let samples = output.floatChannelData?[0] else { throw RoomFailure("Audio output unavailable.") }
        output.frameLength = output.frameCapacity
        for i in mono.indices { samples[i] = Float(mono[i]) / 32_768 }
        speaker.scheduleBuffer(output, completionCallbackType: .dataPlayedBack) { _ in
            Task { @MainActor in done() }
        }
        if !speaker.isPlaying { speaker.play() }
    }

    func flush() { player?.stop() }
    func stopInput() {
        captureID = UUID()
        loop?.cancel()
        loop = nil
        if installed { engine?.inputNode.removeTap(onBus: 0) }
        installed = false
    }

    func playClip(_ clip: AVAudioPlayer, duck: Bool = true) throws {
        if !capturing { try configure(input: false, duck: duck) }
        shortPlayer?.stop()
        shortPlayer = clip
        clip.volume = gain
        guard clip.prepareToPlay(), clip.play() else { throw RoomFailure("Cannot play this sound.") }
    }
    func prepareSpeech() throws { try configure(input: false, duck: true) }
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
        do { try playClip(clip); return clip.duration }
        catch { stopEffect(); return 0 }
    }
    func stop() {
        stopInput()
        stopEffect()
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
        playbackFormat = nil
        if configured { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
        configured = false
        ducking = false
    }
}
#endif
