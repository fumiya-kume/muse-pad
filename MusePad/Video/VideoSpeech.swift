import Foundation

/// A streaming half-band low-pass filter. One history per direction, with
/// 23 samples of group delay at 48 kHz. Both phases have unit gain when
/// interpolating and the same filter rejects aliases before decimation.
struct VideoSpeechRate {
    private static let radius = 23
    private static let taps: [(Int, Float)] = {
        let r = radius
        let side = stride(from: 1, through: r, by: 2).map { i -> Double in
            let x = Double(i) * .pi
            return sin(x / 2) / x * (1 + cos(x / Double(r + 1))) / 2
        }
        let gain = 0.25 / side.reduce(0, +)
        return side.enumerated().map { (2 * $0.offset + 1, Float($0.element * gain)) }
    }()

    private var history = [Float](repeating: 0, count: 2 * VideoSpeechRate.radius)

    private mutating func filter(_ input: [Float], step: Int, gain: Float) -> [Float] {
        let buffer = history + input
        let radius = Self.radius
        var result = [Float]()
        result.reserveCapacity(input.count / step)
        for i in stride(from: radius, to: radius + input.count, by: step) {
            var value = buffer[i] * 0.5
            for (offset, weight) in Self.taps { value += (buffer[i - offset] + buffer[i + offset]) * weight }
            result.append(value * gain)
        }
        history = Array(buffer.suffix(2 * radius))
        return result
    }

    mutating func upsample(_ mono: [Int16]) -> [Float] {
        var expanded = [Float](repeating: 0, count: 2 * mono.count)
        for i in mono.indices { expanded[2 * i] = Float(mono[i]) / 32_768 }
        return filter(expanded, step: 1, gain: 2)
    }

    mutating func downsample(_ mono: [Float]) -> [Int16] {
        filter(mono, step: 2, gain: 1).map { sample in
            guard sample.isFinite else { return 0 }
            return Int16(clamping: Int((min(1, max(-1, sample)) * 32_768).rounded()))
        }
    }
}

enum VideoOpusFrame {
    /// Opus TOC durations expressed in the RTP clock. Only 20 ms mono
    /// packets enter this converter, regardless of the number of subframes.
    static func valid(_ bytes: Data) -> Bool {
        guard let toc = bytes.first, bytes.count <= 1_275, toc & 4 == 0 else { return false }
        let config = Int(toc >> 3)
        let duration: Int
        switch config {
        case 0...11: duration = [480, 960, 1_920, 2_880][config & 3]
        case 12...15: duration = (config & 1) == 0 ? 480 : 960
        default: duration = 120 << (config & 3)
        }
        let count: Int
        switch toc & 3 {
        case 0: count = 1
        case 1, 2: count = 2
        default:
            guard bytes.count >= 2 else { return false }
            count = Int(bytes[bytes.startIndex + 1] & 63)
        }
        return duration * count == 960
    }
}

/// Media supplies up to two 20 ms blocks at once. Pace those independently
/// on the wire, with limited catch-up for the authorized wake buffer.
struct VideoVoiceQueue {
    private var samples = Data()
    private var next = 0.0
    private static let block = 960
    var pending: Int { samples.count / Self.block }

    mutating func discard() { samples = Data() }
    mutating func silencePending() {
        // Keep the next 20 ms slot, without dragging a backlog into a new turn.
        samples = Data(count: pending > 0 ? Self.block : 0)
    }

    mutating func add(_ frame: Data) {
        guard !frame.isEmpty, frame.count <= 1_920, frame.count.isMultiple(of: 2) else { return }
        // Actual capture may also be digital silence. An explicit gate
        // transition is the only reason to replace an earlier valid block.
        samples.append(frame)
        let limit = 8 * Self.block
        if samples.count > limit { samples = Data(samples.suffix(limit)) }
    }

    mutating func take(now: Double) -> Data? {
        guard now >= next, pending > 0 else { return nil }
        let block = Data(samples.prefix(Self.block))
        let spacing = pending > 3 ? 0.02 / 3 : 0.02
        next = max(now + 0.02 / 3, max(next, now - 0.004) + spacing)
        samples = Data(samples.dropFirst(Self.block))
        return block
    }
}

/// A private decision can begin while the serial encoder queue is backlogged.
/// Revoke the current generation synchronously. A previously captured packet
/// must still hold its original generation at the point of handoff to Network.
final class VideoCaptureBarrier {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    var current: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }
    @discardableResult
    func revoke() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        return generation
    }
    func ifCurrent(_ value: UInt64, _ action: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        if generation == value { action() }
    }
}

/// The main actor can revoke the active capture synchronously. Only the
/// serial media queue touches the pacer, encoder or applied generation.
final class VideoVoiceSender {
    private let gate = VideoCaptureBarrier()
    private var generation: UInt64 = 0
    private var frames = VideoVoiceQueue()

    var current: UInt64 { gate.current }

    @discardableResult
    func revoke() -> UInt64 { gate.revoke() }

    func applyRevocation(_ value: UInt64) -> Bool {
        guard value == gate.current, generation != value else { return false }
        frames.silencePending()
        generation = value
        return true
    }

    func enqueue(_ frame: Data, captured: UInt64) -> Bool {
        guard generation == captured, gate.current == captured else { return false }
        frames.add(frame)
        return true
    }

    func sendNext(now: Double, prepare: (Data) throws -> Data?, deliver: (Data) -> Void) rethrows {
        let preparedFor = generation
        guard preparedFor == gate.current, let frame = frames.take(now: now),
              let packet = try prepare(frame) else { return }
        gate.ifCurrent(preparedFor) { deliver(packet) }
    }

    func discard() { frames.discard() }
}

/// Video has no response.cancel event. Flush immediately and discard the old
/// talkspurt until a marked boundary, a receive gap or a short quiet run.
struct VideoTalkspurt {
    private var last: Double?
    private var audible: Double?
    private var interrupted = false

    mutating func interrupt(now: Double) {
        interrupted = audible.map { now - $0 < 0.25 } ?? false
    }

    mutating func play(now: Double, marked: Bool, audible isAudible: Bool) -> Bool {
        if marked || last.map({ now - $0 >= 0.2 }) == true || audible.map({ now - $0 >= 0.2 }) == true {
            interrupted = false
        }
        last = now
        if isAudible { audible = now }
        return !interrupted
    }
}
