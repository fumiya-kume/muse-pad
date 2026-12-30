import Foundation

struct VideoOrientation: Equatable {
    var flipX = false
    var flipY = false
    var counterclockwise: UInt16 = 0
}

struct VideoAccessUnit {
    let time: UInt32
    let idr: Bool
    let sequenceSet: Data
    let pictureSet: Data
    let orientation: VideoOrientation
    let sample: Data
}

struct VideoAssemblyResult {
    var accepted = false
    var requestPicture = false
    var unit: VideoAccessUnit?
}

/// Keep parameter sets by ID so an update for another slice cannot change the
/// format of the current picture. Only a completed access unit can update them.
private struct VideoParameters {
    private var sequences = [Int: Data]()
    private var pictures = [Int: (sequence: Int, bytes: Data)]()
    private var orientation = VideoOrientation()
    private var active: (sequence: Data, picture: Data)?
    private var bytes = 0

    mutating func complete(_ nals: [Data], time: UInt32, needsIDR: Bool) throws -> VideoAssemblyResult {
        var sliceID: Int?
        var keyframe: Bool?
        var sample = Data()
        for nal in nals {
            let type = nal[0] & 31
            switch type {
            case 7:
                guard (5...65_535).contains(nal.count) else { throw VideoError.sample }
                var reader = VideoBits(nal, limit: 128)
                _ = try reader.read(24)
                let id = try reader.unsigned()
                guard id < 32 else { throw VideoError.sample }
                bytes += nal.count - (sequences[id]?.count ?? 0)
                sequences[id] = nal
                continue
            case 8:
                guard (2...65_535).contains(nal.count) else { throw VideoError.sample }
                var reader = VideoBits(nal, limit: 128)
                let id = try reader.unsigned(), sequenceID = try reader.unsigned()
                guard id < 256, sequenceID < 32 else { throw VideoError.sample }
                bytes += nal.count - (pictures[id]?.bytes.count ?? 0)
                pictures[id] = (sequenceID, nal)
                continue
            case 6:
                if let value = Self.displayOrientation(nal) { orientation = value }
            case 1, 2, 5:
                var reader = VideoBits(nal, limit: 128)
                _ = try reader.unsigned() // first_mb_in_slice
                let kind = try reader.unsigned()
                let id = try reader.unsigned()
                let idr = type == 5
                guard kind <= 9, id < 256, sliceID == nil || sliceID == id,
                      keyframe == nil || keyframe == idr else { throw VideoError.sample }
                sliceID = id
                keyframe = idr
            default: break
            }
            sample.videoAppend(UInt32(nal.count))
            sample.append(nal)
        }
        guard bytes <= VideoAssembly.limit else { throw VideoError.sample }
        guard let id = sliceID, let idr = keyframe else { return VideoAssemblyResult(accepted: true) }
        guard let picture = pictures[id], let sequence = sequences[picture.sequence] else {
            return VideoAssemblyResult(accepted: true, requestPicture: true)
        }
        let changed = sequence != active?.sequence || picture.bytes != active?.picture
        guard idr || (!needsIDR && !changed) else {
            return VideoAssemblyResult(accepted: true, requestPicture: true)
        }
        active = (sequence, picture.bytes)
        let unit = VideoAccessUnit(time: time, idr: idr, sequenceSet: sequence, pictureSet: picture.bytes,
                                   orientation: orientation, sample: sample)
        return VideoAssemblyResult(accepted: true, unit: unit)
    }

    /// H.264 display_orientation SEI. Do not infer a rotation from unrelated
    /// extension IDs when there is no negotiated RTP header extension map.
    private static func displayOrientation(_ nal: Data) -> VideoOrientation? {
        var stream = VideoBits(nal, limit: 65_536)
        while stream.remaining >= 16 {
            guard let kind = try? stream.extended(), let size = try? stream.extended(),
                  size <= stream.remaining / 8 else { return nil }
            if kind == 47 {
                guard size >= 1, let cancel = try? stream.read(1) else { return nil }
                if cancel == 1 { return VideoOrientation() }
                guard size >= 3, let x = try? stream.read(1), let y = try? stream.read(1),
                      let angle = try? stream.read(16) else { return nil }
                return VideoOrientation(flipX: x != 0, flipY: y != 0, counterclockwise: UInt16(angle))
            }
            stream.position += size * 8
        }
        return nil
    }
}

private struct VideoBits {
    private var bytes = [UInt8]()
    var position = 0
    var remaining: Int { bytes.count * 8 - position }

    init(_ nal: Data, limit: Int) {
        var zeros = 0
        for octet in nal.dropFirst().prefix(limit) {
            if zeros == 2 && octet == 3 {
                zeros = 0
                continue
            }
            bytes.append(octet)
            zeros = octet == 0 ? zeros + 1 : 0
        }
    }

    mutating func read(_ count: Int) throws -> Int {
        guard count <= 30, count <= remaining else { throw VideoError.sample }
        var value = 0
        for _ in 0..<count {
            let byte = bytes[position / 8]
            value = (value << 1) | Int((byte >> (7 - position % 8)) & 1)
            position += 1
        }
        return value
    }

    mutating func unsigned() throws -> Int {
        var zeros = 0
        while try read(1) == 0 {
            zeros += 1
            guard zeros <= 30 else { throw VideoError.sample }
        }
        return (1 << zeros) - 1 + (try read(zeros))
    }

    mutating func extended() throws -> Int {
        var result = 0
        while true {
            let value = try read(8)
            result += value
            if value < 255 { return result }
        }
    }
}

/// RFC 6184 non-interleaved mode. A loss poisons the affected timestamp.
struct VideoAssembly {
    static let limit = 2 * 1_024 * 1_024
    private var parameters = VideoParameters()
    private var expected: UInt16?
    private var current: UInt32?
    private var closed: UInt32?
    private var bytes = 0
    private var nals = [Data]()
    private var fragment = Data()
    private(set) var needsIDR = true

    mutating func requireKeyframe() { needsIDR = true }

    mutating func add(_ packet: VideoRTP) -> VideoAssemblyResult {
        guard packet.source == 201, packet.type == 127 else { return VideoAssemblyResult() }
        let now = packet.timestamp
        var broken = false
        if let expected {
            let offset = Int16(bitPattern: packet.sequence &- expected)
            guard offset >= 0 else { return VideoAssemblyResult() }
            broken = offset != 0
        }
        expected = packet.sequence &+ 1
        guard !broken, closed != now else { return invalidate(now) }
        if let current, current != now {
            _ = invalidate(current)
            broken = true
        }
        current = now
        do {
            try unpack(packet.payload)
            guard packet.marked else {
                return VideoAssemblyResult(accepted: true, requestPicture: broken)
            }
            guard fragment.isEmpty, !nals.isEmpty else { return invalidate(now) }
            var updated = parameters
            var result = try updated.complete(nals, time: now, needsIDR: needsIDR)
            parameters = updated
            if result.unit?.idr == true {
                needsIDR = false
            } else if result.requestPicture || broken {
                needsIDR = true
                result.requestPicture = true
            }
            finish(now)
            return result
        } catch { return invalidate(now) }
    }

    private mutating func finish(_ time: UInt32) {
        closed = time
        current = nil
        nals.removeAll(keepingCapacity: true)
        fragment = Data()
        bytes = 0
    }

    private mutating func invalidate(_ time: UInt32) -> VideoAssemblyResult {
        finish(time)
        needsIDR = true
        return VideoAssemblyResult(requestPicture: true)
    }

    private mutating func append(_ nal: Data) throws {
        guard let first = nal.first, first & 0x80 == 0, (1...23).contains(first & 31),
              nals.count < 256, bytes + nal.count + 4 <= Self.limit else { throw VideoError.sample }
        nals.append(nal)
        bytes += nal.count + 4
    }

    private mutating func unpack(_ payload: Data) throws {
        guard let first = payload.first, first & 0x80 == 0 else { throw VideoError.sample }
        let type = first & 31
        guard fragment.isEmpty || type == 28 else { throw VideoError.sample }
        switch type {
        case 1...23: try append(payload)
        case 24:
            guard payload.count > 3 else { throw VideoError.sample }
            var cursor = 1
            while cursor < payload.count {
                guard cursor + 2 <= payload.count else { throw VideoError.sample }
                let count = Int(payload.video16(cursor))
                cursor += 2
                guard count > 0, count <= payload.count - cursor else { throw VideoError.sample }
                try append(payload.subdata(in: cursor..<(cursor + count)))
                cursor += count
            }
        case 28:
            // RFC 6184 §5.8 allows a FU with no body. Its two headers
            // and sequence number still participate in the same checks.
            guard payload.count >= 2 else { throw VideoError.sample }
            let flags = payload[1]
            let start = flags & 128 != 0, end = flags & 64 != 0
            let nalType = flags & 31
            let header = (first & 0xe0) | nalType
            guard (1...23).contains(nalType), flags & 32 == 0, !(start && end),
                  start == fragment.isEmpty else { throw VideoError.sample }
            if start { fragment.append(header) }
            guard fragment.first == header, bytes + fragment.count + payload.count + 2 <= Self.limit else {
                throw VideoError.sample
            }
            fragment.append(payload.dropFirst(2))
            if end {
                try append(fragment)
                fragment = Data()
            }
        default: throw VideoError.sample
        }
    }
}
