import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Never attach an endpoint, session description or media secret to an error.
enum VideoError: Error {
    case endpoint, admission, protection, codec, sample
}

struct VideoEndpoint: Equatable {
    let host: String
    let port: UInt16
    let identity: Int32
    let cosmos: Bool

    init(_ result: LinkObject) throws {
        guard let name = result["host"] as? String, Self.isMediaHost(name),
              let number = LinkWire.integer(result["port"]), let port = UInt16(exactly: number), port > 0,
              let kind = result["vip_type"] as? String else { throw VideoError.endpoint }
        switch kind {
        case "META_AI": identity = 2
        case "HATCH": identity = 8
        default: throw VideoError.endpoint
        }
        if let value = result["enable_media_to_cosmos"] {
            guard let flag = LinkWire.bool(value) else { throw VideoError.endpoint }
            cosmos = flag
        } else {
            cosmos = false
        }
        host = name
        self.port = port
    }

    private static func isMediaHost(_ name: String) -> Bool {
        guard (1...253).contains(name.utf8.count) else { return false }
        let labels = name.lowercased().split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1, let suffix = labels.last,
              !["local", "internal", "localhost", "lan", "home"].contains(String(suffix)),
              suffix.utf8.contains(where: { (97...122).contains($0) }) else { return false }
        return labels.allSatisfy { part in
            (1...63).contains(part.utf8.count) && part.first != "-" && part.last != "-" &&
            part.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        } && name.utf8.allSatisfy { $0 < 128 }
    }
}

/// Only literal unicast addresses may reach the media sockets. DNS and
/// announcements take the same route through this check, including NAT64.
struct VideoAddress: Hashable {
    let bytes: Data
    let text: String

    init?(_ literal: String, family: Int32) {
        guard family == AF_INET || family == AF_INET6, !literal.contains("\0"),
              literal.utf8.count < Int(INET6_ADDRSTRLEN) else { return nil }
        var raw = Data(count: family == AF_INET ? 4 : 16)
        guard raw.withUnsafeMutableBytes({ inet_pton(family, literal, $0.baseAddress) }) == 1 else { return nil }
        if family == AF_INET {
            guard Self.isPublicV4(raw) else { return nil }
        } else if raw.prefix(12) == Data([0, 100, 255, 155] + [UInt8](repeating: 0, count: 8)) {
            guard Self.isPublicV4(Data(raw.suffix(4))) else { return nil }
        } else {
            guard raw[0] >> 5 == 1 else { return nil }
        }
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard raw.withUnsafeBytes({ inet_ntop(family, $0.baseAddress, &output, socklen_t(INET6_ADDRSTRLEN)) }) != nil
        else { return nil }
        bytes = raw
        text = String(cString: output)
    }

    private static func isPublicV4(_ address: Data) -> Bool {
        let a = address[0], b = address[1]
        return a != 0 && a != 10 && a != 127 && a < 224 &&
            !(a == 169 && b == 254) && !(a == 172 && (16...31).contains(b)) &&
            !(a == 192 && b == 168) && !(a == 100 && (64...127).contains(b)) &&
            !(a == 198 && (18...19).contains(b))
    }
}

struct VideoSecrets {
    let clientName = VideoSecrets.randomText(4)
    let serverName = VideoSecrets.randomText(16)
    let clientPassword = VideoSecrets.randomText(24)
    let serverPassword = VideoSecrets.randomText(24)
    let key = LinkWire.randomBytes(30)

    private static func randomText(_ count: Int) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/".utf8)
        // Exactly 64 symbols. All low six-bit patterns have equal probability.
        return String(decoding: LinkWire.randomBytes(count).map { alphabet[Int($0 & 63)] }, as: UTF8.self)
    }

    func offer(endpoint: VideoEndpoint, thread: String?, fingerprint: String,
               certificate: String, serverKey: String) -> Data {
        var header = VideoCompact()
        header.string(1, String(Int64.random(in: 1_000_000_000...9_999_999_999)))
        header.number(3, Int32.random(in: 1..<Int32.max))

        var parameters = VideoCompact()
        parameters.number(1, 0)
        parameters.binary(2, Data())
        parameters.binary(3, Data())
        if let thread { parameters.string(4, thread) }

        var secrets = VideoCompact()
        secrets.string(1, key.base64EncodedString())
        secrets.string(2, clientPassword)
        secrets.string(3, serverPassword)
        secrets.string(4, serverKey)

        var join = VideoCompact()
        join.string(1, clientName)
        join.string(2, serverName)
        join.nested(3, secrets)
        join.string(4, fingerprint)
        join.string(5, certificate)
        join.string(6, endpoint.host + ":" + String(endpoint.port))
        join.number(8, 1)
        join.number(11, 1)
        join.number(12, 2)
        join.number(13, endpoint.identity)
        join.negative(14)
        join.binary(16, parameters.complete)

        var body = VideoCompact()
        body.nested(1, join)
        return header.complete + body.complete
    }
}

/// The offer has only ascending field IDs, with a delta below 16 in each
/// independent structure. The parameter block is binary, including its STOP.
private struct VideoCompact {
    private var data = Data()
    private var previous: UInt8 = 0
    var complete: Data { data + Data([0]) }

    private mutating func field(_ id: UInt8, _ type: UInt8) {
        data.append((id - previous) << 4 | type)
        previous = id
    }

    private mutating func variable(_ value: UInt32) {
        var remainder = value
        while remainder > 127 {
            data.append(UInt8(remainder & 127) | 128)
            remainder >>= 7
        }
        data.append(UInt8(remainder))
    }

    mutating func number(_ id: UInt8, _ value: Int32) {
        field(id, 5)
        variable(UInt32(bitPattern: (value << 1) ^ (value >> 31)))
    }

    mutating func string(_ id: UInt8, _ value: String) { binary(id, Data(value.utf8)) }

    mutating func binary(_ id: UInt8, _ value: Data) {
        field(id, 8)
        variable(UInt32(value.count))
        data.append(value)
    }

    mutating func negative(_ id: UInt8) { field(id, 2) }

    mutating func nested(_ id: UInt8, _ value: VideoCompact) {
        field(id, 12)
        data.append(value.complete)
    }
}

struct VideoAnswer {
    let username: String
    let addresses: [VideoAddress]

    init(_ data: Data) throws {
        guard (1...16_384).contains(data.count) else { throw VideoError.admission }
        var reader = VideoAnswerReader(data: Data(data))
        try reader.structure(.header)
        try reader.structure(.body)
        guard reader.cursor == data.count, let name = reader.name else { throw VideoError.admission }
        username = name
        addresses = reader.addresses
    }
}

/// Read in place. Unknown fields, including nested collections, never cause an
/// allocation proportional to an unchecked incoming length or count.
private struct VideoAnswerReader {
    enum Section { case header, body, result, unknown }
    let data: Data
    var cursor = 0
    var name: String?
    var addresses = [VideoAddress]()

    private mutating func byte() throws -> UInt8 {
        guard cursor < data.count else { throw VideoError.admission }
        defer { cursor += 1 }
        return data[cursor]
    }

    private mutating func variable(_ bits: Int) throws -> UInt64 {
        var value: UInt64 = 0
        for shift in stride(from: 0, to: bits, by: 7) {
            let encoded = try byte()
            let payload = UInt64(encoded & 127)
            guard payload < (UInt64(1) << min(7, bits - shift)) else { throw VideoError.admission }
            value |= payload << shift
            if encoded < 128 {
                guard shift == 0 || payload != 0 else { throw VideoError.admission }
                return value
            }
        }
        throw VideoError.admission
    }

    private mutating func signed(_ bits: Int) throws -> Int64 {
        let n = try variable(bits)
        return Int64(n >> 1) ^ -Int64(n & 1)
    }

    private mutating func checkedCount() throws -> Int {
        let n = Int(try variable(32))
        guard n <= data.count - cursor else { throw VideoError.admission }
        return n
    }

    private mutating func text() throws -> String {
        let n = try checkedCount()
        guard let text = String(data: data[cursor..<(cursor + n)], encoding: .utf8) else {
            throw VideoError.admission
        }
        cursor += n
        return text
    }

    mutating func structure(_ section: Section, depth: Int = 1) throws {
        guard depth <= 8 else { throw VideoError.admission }
        var previous = 0
        var seen = Set<Int>()
        while true {
            let field = try byte()
            if field == 0 { break }
            let delta = Int(field >> 4)
            let type = field & 15
            let id = delta == 0 ? Int(try signed(16)) : previous + delta
            guard id <= Int16.max, seen.insert(id).inserted else { throw VideoError.admission }
            previous = id
            switch (section, id) {
            case (.header, 4):
                guard (4...6).contains(type),
                      try signed(1 << type) == 200 else { throw VideoError.admission }
            case (.body, 2):
                guard type == 12 else { throw VideoError.admission }
                try structure(.result, depth: depth + 1)
            case (.result, 1):
                guard type == 8 else { throw VideoError.admission }
                let value = try text()
                guard !value.isEmpty, value.utf8.count <= 507, !value.contains(":"),
                      !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                else { throw VideoError.admission }
                name = value
            case (.result, 2), (.result, 3):
                guard type == 8 else { throw VideoError.admission }
                let value = try text()
                if let candidate = VideoAddress(value, family: id == 2 ? AF_INET : AF_INET6) {
                    addresses.append(candidate)
                }
            default: try skip(type, depth: depth, inCollection: false)
            }
        }
    }

    private mutating func skip(_ type: UInt8, depth: Int, inCollection: Bool) throws {
        switch type {
        case 1, 2:
            if inCollection {
                let value = try byte()
                guard value == 1 || value == 2 else { throw VideoError.admission }
            }
        case 3: _ = try byte()
        case 4...6: _ = try variable(1 << type)
        case 7:
            guard data.count - cursor >= 8 else { throw VideoError.admission }
            cursor += 8
        case 8:
            let length = try checkedCount()
            cursor += length
        case 9, 10:
            guard depth < 8 else { throw VideoError.admission }
            let packing = try byte()
            let count = packing >> 4 == 15 ? try checkedCount() : Int(packing >> 4)
            let item = packing & 15
            guard (1...12).contains(item), count <= data.count - cursor else { throw VideoError.admission }
            for _ in 0..<count { try skip(item, depth: depth + 1, inCollection: true) }
        case 11:
            guard depth < 8 else { throw VideoError.admission }
            let count = try checkedCount()
            if count == 0 { return }
            let pair = try byte()
            guard count <= (data.count - cursor) / 2 else { throw VideoError.admission }
            for _ in 0..<count {
                try skip(pair >> 4, depth: depth + 1, inCollection: true)
                try skip(pair & 15, depth: depth + 1, inCollection: true)
            }
        case 12: try structure(.unknown, depth: depth + 1)
        default: throw VideoError.admission
        }
    }
}
