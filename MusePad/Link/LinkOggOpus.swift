import Foundation

/// Inspect an existing, single-stream Ogg Opus attachment. Only container
/// and packet timing metadata is read. No audio is decoded or rewritten.
enum LinkOggOpus {
    static let rate = 48_000
    static let partSamples = 8 * 60 * rate
    static let callSamples = 64 * 60 * rate

    static func samples(in data: Data) throws -> Int {
        guard data.count <= LinkRecordingLimits.part else { throw LinkFailure.tooLarge }
        let bytes = Array(data)
        var cursor = 0
        var stream: UInt32?
        var page: UInt32 = 0
        var packet: [UInt8] = []
        var skip: Int?
        var tags = false
        var position: Int?
        var played = 0
        while cursor < bytes.count {
            try Task.checkCancellation()
            let start = cursor
            guard bytes.count - start >= 27, bytes[start...].starts(with: "OggS".utf8),
                  bytes[start + 4] == 0 else { throw LinkFailure.invalid }
            let flags = bytes[start + 5]
            let serial = word(bytes, start + 14)
            let count = Int(bytes[start + 26])
            let table = start + 27
            guard flags & 0xf8 == 0, (flags & 1 != 0) == !packet.isEmpty,
                  (flags & 2 != 0) == (page == 0), serial == (stream ?? serial),
                  word(bytes, start + 18) == page, count > 0, table + count <= bytes.count else {
                throw LinkFailure.invalid
            }
            stream = serial
            page += 1
            cursor = table + count
            let lengths = bytes[table..<cursor]
            let end = cursor + lengths.reduce(0) { $0 + Int($1) }
            let final = flags & 4 != 0
            guard end <= bytes.count, final == (end == bytes.count),
                  checksum(bytes, start, end) == word(bytes, start + 22) else {
                throw LinkFailure.invalid
            }

            let granule = UInt64(word(bytes, start + 6)) | UInt64(word(bytes, start + 10)) << 32
            var completedHeader = false
            var samples = 0
            var last = 0
            for index in lengths.indices {
                let length = lengths[index]
                let next = cursor + Int(length)
                packet.append(contentsOf: bytes[cursor..<next])
                cursor = next
                if length == 255 { continue }
                if skip == nil {
                    skip = try preSkip(packet)
                    completedHeader = true
                } else if !tags {
                    try checkTags(packet)
                    tags = true
                    completedHeader = true
                } else {
                    last = try packetSamples(packet)
                    samples += last
                }
                packet.removeAll(keepingCapacity: true)
                if completedHeader && index + 1 != lengths.endIndex { throw LinkFailure.invalid }
            }
            if completedHeader {
                guard !final, granule == 0 else { throw LinkFailure.invalid }
            } else if samples == 0 {
                guard !final, page > 1, granule == UInt64.max else { throw LinkFailure.invalid }
            } else {
                guard let skip, let time = Int(exactly: granule) else { throw LinkFailure.invalid }
                // The first granule can include an offset. Later completed
                // packets advance this clock exactly, apart from end trimming.
                let advance = position.map { time - $0 } ?? min(time, samples)
                guard advance == samples || (final && advance > samples - last && advance < samples) else {
                    throw LinkFailure.invalid
                }
                position = time
                played += advance
                guard played - skip <= partSamples else { throw LinkFailure.tooLarge }
                if final {
                    guard packet.isEmpty, played > skip else { throw LinkFailure.invalid }
                    return played - skip
                }
            }
        }
        throw LinkFailure.invalid
    }

    private static func preSkip(_ data: [UInt8]) throws -> Int {
        guard data.count >= 19, data.starts(with: "OpusHead".utf8), data[8] == 1,
              data[9] > 0 else { throw LinkFailure.invalid }
        let channels = Int(data[9])
        if data[18] == 0 {
            guard channels <= 2, data.count == 19 else { throw LinkFailure.invalid }
        } else {
            guard data.count == 21 + channels, data[19] > 0, data[20] <= data[19] else {
                throw LinkFailure.invalid
            }
            let outputs = Int(data[19]) + Int(data[20])
            guard outputs <= 255, data.dropFirst(21).allSatisfy({ $0 == 255 || Int($0) < outputs }) else {
                throw LinkFailure.invalid
            }
        }
        return Int(data[10]) | Int(data[11]) << 8
    }

    private static func checkTags(_ data: [UInt8]) throws {
        guard data.count >= 16, data.starts(with: "OpusTags".utf8) else { throw LinkFailure.invalid }
        var cursor = 12 + Int(word(data, 8))
        guard cursor <= data.count - 4 else { throw LinkFailure.invalid }
        let count = Int(word(data, cursor))
        cursor += 4
        guard count <= (data.count - cursor) / 4 else { throw LinkFailure.invalid }
        for _ in 0..<count {
            guard cursor <= data.count - 4 else { throw LinkFailure.invalid }
            cursor += 4 + Int(word(data, cursor))
            guard cursor <= data.count else { throw LinkFailure.invalid }
        }
    }

    /// The Opus table of contents declares frame duration and count. Cross
    /// check page positions so a shorter final timestamp cannot hide a long part.
    private static func packetSamples(_ packet: [UInt8]) throws -> Int {
        guard let toc = packet.first else { throw LinkFailure.invalid }
        let configuration = Int(toc >> 3)
        let frame: Int
        switch configuration {
        case 0..<12: frame = [480, 960, 1_920, 2_880][configuration & 3]
        case 12..<16: frame = configuration.isMultiple(of: 2) ? 480 : 960
        default: frame = 120 << (configuration & 3)
        }
        let frames: Int
        switch toc & 3 {
        case 0: frames = 1
        case 1, 2: frames = 2
        default:
            guard packet.count >= 2 else { throw LinkFailure.invalid }
            frames = Int(packet[1] & 63)
        }
        guard frames > 0, frame * frames <= 5_760 else { throw LinkFailure.invalid }
        return frames * frame
    }

    private static func word(_ bytes: [UInt8], _ start: Int) -> UInt32 {
        UInt32(bytes[start]) | UInt32(bytes[start + 1]) << 8 |
            UInt32(bytes[start + 2]) << 16 | UInt32(bytes[start + 3]) << 24
    }

    // Ogg page CRC covers the entire page with the checksum field cleared.
    private static let pageTable: [UInt32] = (0..<256).map { number in
        var value = UInt32(number) << 24
        for _ in 0..<8 {
            value = (value << 1) ^ (value & 0x8000_0000 == 0 ? 0 : 0x04c1_1db7)
        }
        return value
    }

    private static func checksum(_ bytes: [UInt8], _ start: Int, _ end: Int) -> UInt32 {
        var value: UInt32 = 0
        let field = (start + 22)..<(start + 26)
        for index in start..<end {
            let byte = field.contains(index) ? 0 : bytes[index]
            value = value << 8 ^ pageTable[Int(value >> 24) ^ Int(byte)]
        }
        return value
    }
}

extension LinkOggOpus {
    /// One independently encoded, mono Opus stream. Only the platform codec
    /// produces packets. Group complete packets so even a last, trimmed packet
    /// can end on an ordinary page, without any continuation across files.
    struct Writer {
        static let frame = 960
        private static let maximumPacket = 1_275
        private static let pageSize = 40 // At most 6 lacing values per packet.
        private let serial = UInt32.random(in: 1...UInt32.max)
        private var pages = Data()
        private var pending = [UInt8]()
        private var lengths = [UInt8]()
        private var sequence = 2
        private(set) var packets = 0

        private static func little(_ n: Int, count: Int = 4) -> [UInt8] {
            (0..<count).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) }
        }

        private static let vendor = Array("MusePad".utf8)
        private static var headerBytes: Int { 28 + 19 + 28 + 16 + vendor.count }

        private func page(number: Int, position: Int, flags: UInt8, lacing: [UInt8],
                          body: [UInt8]) -> [UInt8] {
            var page = Array("OggS".utf8)
            page += [0, flags]
            page += Self.little(position, count: 8)
            page += Self.little(Int(serial))
            page += Self.little(number)
            page += [0, 0, 0, 0, UInt8(lacing.count)]
            page += lacing
            page += body
            let crc = LinkOggOpus.checksum(page, 0, page.count)
            page.replaceSubrange(22..<26, with: Self.little(Int(crc)))
            return page
        }

        /// Reserve enough room for every still-buffered codec packet, including
        /// priming, before taking the next source frames. The actual output is
        /// checked again after framing. No partial attachment can be emitted.
        func fits(samples: Int, priming: Int) -> Bool {
            guard (1...LinkOggOpus.partSamples).contains(samples), (0...65_535).contains(priming) else {
                return false
            }
            let required = (samples + priming + Self.frame - 1) / Self.frame
            let future = max(0, required - packets)
            let current = pages.count + Self.headerBytes + lengths.count + pending.count + (pending.isEmpty ? 0 : 27)
            return current + future * (Self.maximumPacket + 6 + 27) <= LinkRecordingLimits.part
        }

        mutating func append(_ packet: Data) throws {
            try Task.checkCancellation()
            guard let first = packet.first, first & 4 == 0, packet.count <= Self.maximumPacket,
                  try LinkOggOpus.packetSamples(Array(packet)) == Self.frame else { throw LinkFailure.invalid }
            if packets > 0 && packets.isMultiple(of: Self.pageSize) {
                pages.append(contentsOf: page(number: sequence, position: packets * Self.frame,
                                              flags: 0, lacing: lengths, body: pending))
                pending.removeAll(keepingCapacity: true)
                lengths.removeAll(keepingCapacity: true)
                sequence += 1
            }
            // Exact multiples of 255 require the trailing zero as well.
            lengths += repeatElement(255, count: packet.count / 255)
            lengths.append(UInt8(packet.count % 255))
            pending.append(contentsOf: packet)
            packets += 1
            guard pages.count + pending.count + lengths.count + Self.headerBytes + 27 <= LinkRecordingLimits.part else {
                throw LinkFailure.tooLarge
            }
        }

        func finish(samples: Int, priming: Int) throws -> Data {
            try Task.checkCancellation()
            guard fits(samples: samples, priming: priming), packets > 0,
                  (packets - 1) * Self.frame < samples + priming, samples + priming <= packets * Self.frame
            else { throw LinkFailure.invalid }
            var head = Array("OpusHead".utf8)
            head += [1, 1]
            head += Self.little(priming, count: 2)
            head += Self.little(LinkOggOpus.rate)
            head += [0, 0, 0]
            var tags = Array("OpusTags".utf8)
            tags += Self.little(Self.vendor.count)
            tags += Self.vendor
            tags += Self.little(0)
            var file = Data(page(number: 0, position: 0, flags: 2, lacing: [UInt8(head.count)], body: head))
            file.append(contentsOf: page(number: 1, position: 0, flags: 0, lacing: [UInt8(tags.count)], body: tags))
            file.append(pages)
            file.append(contentsOf: page(number: sequence, position: samples + priming,
                                         flags: 4, lacing: lengths, body: pending))
            guard file.count <= LinkRecordingLimits.part else { throw LinkFailure.tooLarge }
            return file
        }
    }
}
