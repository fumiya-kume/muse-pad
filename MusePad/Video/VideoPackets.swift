import Foundation

extension Data {
    mutating func videoAppend<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    /// Callers establish the packet bounds once before reading the fields.
    func video16(_ offset: Int) -> UInt16 {
        UInt16(self[startIndex + offset]) << 8 | UInt16(self[startIndex + offset + 1])
    }

    func video32(_ offset: Int) -> UInt32 {
        UInt32(video16(offset)) << 16 | UInt32(video16(offset + 2))
    }

    mutating func videoSetLength(_ size: Int) {
        self[startIndex + 2] = UInt8(truncatingIfNeeded: size >> 8)
        self[startIndex + 3] = UInt8(truncatingIfNeeded: size)
    }
}

/// RFC 4571 permits empty (null) frames. An unfinished record is retained for
/// the next read. No read or retained frame can exceed 64 KiB.
struct VideoTCPFrames {
    private var buffer = Data()

    static func wrap(_ payload: Data) -> Data? {
        guard let length = UInt16(exactly: payload.count) else { return nil }
        var packet = Data()
        packet.videoAppend(length)
        packet.append(payload)
        return packet
    }

    mutating func accept(_ block: Data, deliver: (Data) -> Void) throws {
        guard block.count <= 65_536 else { throw VideoError.sample }
        buffer.append(block)
        var offset = 0
        while buffer.count - offset >= 2 {
            let count = Int(buffer.video16(offset))
            let end = offset + count + 2
            guard end <= buffer.count else { break }
            if count > 0 { deliver(buffer.subdata(in: (offset + 2)..<end)) }
            offset = end
        }
        if offset > 0 { buffer = Data(buffer.dropFirst(offset)) }
    }
}

struct VideoRTP {
    let source: UInt32
    let type: UInt8
    let sequence: UInt16
    let timestamp: UInt32
    let marked: Bool
    let payload: Data

    static func isControl(_ packet: Data) -> Bool {
        packet.count >= 2 && (192...223).contains(packet[packet.startIndex + 1])
    }

    static func headerSize(_ packet: Data) -> Int? {
        guard packet.count >= 12, let first = packet.first, first >> 6 == 2, !isControl(packet)
        else { return nil }
        var length = 12 + 4 * Int(first & 15)
        if first & 16 != 0 {
            guard length + 4 <= packet.count else { return nil }
            length += 4 + 4 * Int(packet.video16(length + 2))
        }
        return length < packet.count ? length : nil
    }

    init?(_ data: Data) {
        guard let header = Self.headerSize(data) else { return nil }
        let packet = Data(data)
        let padding: Int
        if packet[0] & 32 != 0 {
            padding = Int(packet[packet.count - 1])
            guard padding > 0 else { return nil }
        } else { padding = 0 }
        guard header + padding < packet.count else { return nil }
        source = packet.video32(8)
        type = packet[1] & 127
        sequence = packet.video16(2)
        timestamp = packet.video32(4)
        marked = packet[1] & 128 != 0
        payload = packet.subdata(in: header..<(packet.count - padding))
    }

    static let pictureLoss = Data([0x81, 206, 0, 2, 0, 0, 0, 101, 0, 0, 0, 201])
}

/// Sequence is per packet. Time is per 20 ms input block, including a priming
/// block for which the encoder has not yet produced a packet.
struct VideoVoiceClock {
    private(set) var index: UInt64
    private(set) var timestamp: UInt32

    init(sequence: UInt16 = .random(in: .min ... .max),
         timestamp: UInt32 = .random(in: .min ... .max)) {
        index = UInt64(sequence)
        self.timestamp = timestamp
    }

    mutating func packet(_ frame: Data?) -> (index: UInt64, data: Data)? {
        defer { timestamp &+= 960 }
        guard let frame, !frame.isEmpty else { return nil }
        var data = Data([0x80, 111])
        data.videoAppend(UInt16(truncatingIfNeeded: index))
        data.videoAppend(timestamp)
        data.videoAppend(UInt32(100))
        data.append(frame)
        defer { index += 1 }
        return (index, data)
    }
}

/// A proposed index is not committed until packet authentication and structural
/// validation have both succeeded. Each protocol and SSRC owns its own window.
struct VideoReplay {
    private(set) var highest: UInt64?
    private var mask: UInt64 = 0

    func estimate(_ sequence: UInt16) -> UInt64? {
        guard let highest else { return UInt64(sequence) }
        let previous = UInt16(truncatingIfNeeded: highest)
        var difference = Int64(sequence) - Int64(previous)
        if difference < -32_768 { difference += 65_536 }
        if difference > 32_768 { difference -= 65_536 }
        let candidate = Int64(highest) + difference
        guard candidate >= 0, candidate < (1 << 48) else { return nil }
        return UInt64(candidate)
    }

    func admits(_ index: UInt64) -> Bool {
        guard let highest, index <= highest else { return true }
        let distance = highest - index
        return distance < 64 && (mask & (UInt64(1) << distance)) == 0
    }

    mutating func accept(_ index: UInt64) {
        if let top = highest, index <= top {
            mask |= UInt64(1) << (top - index)
        } else {
            let advance = index - (highest ?? index)
            mask = (mask << advance) | 1
            highest = index
        }
    }
}

struct VideoPath: Hashable {
    let address: VideoAddress
    let tcp: Bool

    /// A failed UDP datagram does not close an otherwise viable path.
    /// An incomplete TCP frame, by contrast, makes the stream unusable.
    func canDropDatagram(_ code: POSIXErrorCode) -> Bool {
        guard !tcp else { return false }
        switch code {
        case .EINTR, .EAGAIN, .ENOBUFS, .ENETDOWN, .ENETUNREACH, .EHOSTDOWN,
             .EHOSTUNREACH, .ETIMEDOUT, .ECONNREFUSED: return true
        default: return false
        }
    }
}

struct VideoCheck {
    let path: VideoPath
    let transaction: Data
    let time: Double
    let nominate: Bool
}

/// Only authenticated Binding successes reach consume(). Connections and the
/// IP address family participate independently, sharing a single nomination.
struct VideoConsent {
    private var outstanding = [VideoCheck]()
    private var next = [VideoPath: Double]()
    private(set) var selected: VideoPath?
    private var lastConsent: Double?
    private var lastMedia: Double?

    var pending: Int { outstanding.count }

    mutating func ready(_ path: VideoPath, now: Double) {
        if selected == nil, next[path] == nil { next[path] = now }
    }

    mutating func remove(_ path: VideoPath) {
        next[path] = nil
        outstanding.removeAll { $0.path == path }
    }

    mutating func checks(now: Double) -> [VideoCheck] {
        outstanding.removeAll { now - $0.time > 5 }
        var due = [VideoCheck]()
        for (path, time) in next where time <= now {
            let request = VideoCheck(path: path, transaction: LinkWire.randomBytes(12),
                                     time: now, nominate: selected != nil)
            next[path] = now + (request.nominate ? 4 : 0.2)
            outstanding.append(request)
            due.append(request)
        }
        if outstanding.count > 64 { outstanding.removeFirst(outstanding.count - 64) }
        return due
    }

    mutating func consume(_ transaction: Data, path: VideoPath, now: Double) -> Bool {
        guard failure(now: now) == nil,
              let match = outstanding.firstIndex(where: {
                  $0.path == path && $0.transaction == transaction && (0...5).contains(now - $0.time)
              }) else { return false }
        outstanding.remove(at: match)
        if selected == nil {
            selected = path
            outstanding.removeAll()
            next = [path: now]
            lastMedia = now
        }
        lastConsent = now
        return true
    }

    mutating func receivedRTP(on path: VideoPath, now: Double) {
        if selected == path, failure(now: now) == nil { lastMedia = now }
    }

    func failure(now: Double) -> String? {
        if let lastConsent, now - lastConsent >= 30 { return "consent_lost" }
        if let lastMedia, now - lastMedia >= 10 { return "media_lost" }
        return nil
    }
}

struct VideoFeedback {
    private var nextAllowed = -Double.infinity
    private var requested = true
    private var followUp: Double?
    private var firstImage = false
    private var latestImage: Double?
    private var connected: Double

    init(now: Double) { connected = now }

    mutating func recover() { requested = true }

    mutating func displayed(now: Double) {
        if !firstImage {
            firstImage = true
            followUp = now + 1
        }
        latestImage = now
    }

    func stalled(now: Double) -> Bool { now - (latestImage ?? connected) >= 2 }

    mutating func shouldSend(now: Double) -> Bool {
        guard now >= nextAllowed else { return false }
        let due = followUp.map { $0 <= now } ?? false
        guard requested || due || stalled(now: now) else { return false }
        if due { followUp = nil }
        requested = false
        nextAllowed = now + 1
        return true
    }
}
