import Foundation

/// Narrow protobuf reader for the service envelope. Unknown fields are skipped
/// after checking their wire bounds, including paired deprecated group tags.
struct LinkProto {
    enum Value {
        case number(UInt64), data(Data), other
    }
    private(set) var fields = [(Int, Value)]()

    init(_ raw: Data) throws {
        var offset = raw.startIndex
        func take(_ count: Int) throws -> Data {
            guard count >= 0, count <= raw.endIndex - offset else { throw LinkFailure.invalid }
            defer { offset += count }
            return raw[offset..<(offset + count)]
        }
        func integer() throws -> UInt64 {
            var result: UInt64 = 0
            for index in 0..<10 {
                guard offset < raw.endIndex else { throw LinkFailure.invalid }
                let byte = raw[offset]
                offset += 1
                if index == 9 && byte > 1 { throw LinkFailure.invalid }
                result |= UInt64(byte & 127) << (7 * index)
                if byte < 128 { return result }
            }
            throw LinkFailure.invalid
        }
        var stack = [Int]()
        while offset < raw.endIndex {
            let tag = try integer()
            guard tag >> 3 > 0, tag >> 3 < (1 << 29) else { throw LinkFailure.invalid }
            let id = Int(tag >> 3)
            let value: Value
            switch tag & 7 {
            case 0: value = .number(try integer())
            case 1: _ = try take(8); value = .other
            case 2:
                guard let size = Int(exactly: try integer()) else { throw LinkFailure.invalid }
                value = .data(try take(size))
            case 3:
                guard stack.count < 8 else { throw LinkFailure.invalid }
                if stack.isEmpty { fields.append((id, .other)) }
                stack.append(id)
                continue
            case 4:
                guard stack.popLast() == id else { throw LinkFailure.invalid }
                continue
            case 5: _ = try take(4); value = .other
            default: throw LinkFailure.invalid
            }
            guard fields.count < 4096 else { throw LinkFailure.tooLarge }
            if stack.isEmpty { fields.append((id, value)) }
        }
        guard stack.isEmpty, fields.count <= 4096 else { throw LinkFailure.invalid }
    }

    private func unique(_ id: Int) throws -> Value? {
        let values = fields.filter { $0.0 == id }
        guard values.count <= 1 else { throw LinkFailure.invalid }
        return values.first?.1
    }

    func number(_ id: Int) throws -> UInt64 {
        guard let item = try unique(id) else { return 0 }
        guard case .number(let value) = item else { throw LinkFailure.invalid }
        return value
    }
    func integer(_ id: Int) throws -> Int {
        guard let result = Int(exactly: try number(id)) else { throw LinkFailure.invalid }
        return result
    }
    func bytes(_ id: Int) throws -> Data {
        guard let item = try unique(id) else { return Data() }
        guard case .data(let value) = item else { throw LinkFailure.invalid }
        return value
    }
    func text(_ id: Int) throws -> String {
        guard let value = String(data: try bytes(id), encoding: .utf8) else { throw LinkFailure.invalid }
        return value
    }

    static func variable(_ value: UInt64) -> Data {
        var number = value
        var output = Data()
        while number > 127 {
            output.append(UInt8(truncatingIfNeeded: number) | 0x80)
            number >>= 7
        }
        output.append(UInt8(number))
        return output
    }
    static func number(_ id: Int, _ value: UInt64) -> Data {
        variable(UInt64(id) << 3) + variable(value)
    }
    static func bytes(_ id: Int, _ value: Data) -> Data {
        variable((UInt64(id) << 3) | 2) + variable(UInt64(value.count)) + value
    }
    static func text(_ id: Int, _ value: String) -> Data {
        bytes(id, Data(value.utf8))
    }
}

enum LinkService: UInt64 { case daemon = 0, gadget = 6 }

struct LinkRequest {
    var method: String
    var path: String
    var service: LinkService
    var headers: [(String, String)]
    var body: Data

    init(_ path: String, service: LinkService = .daemon, method: String = "GET",
         headers: [(String, String)] = [], body: Data = Data()) {
        self.method = method
        self.path = path
        self.service = service
        self.body = body
        self.headers = headers + [("x-request-id", UUID().uuidString), ("x-app-id", "musegadget")]
    }

    static func post(_ path: String, json: LinkObject, headers: [(String, String)] = []) throws -> LinkRequest {
        LinkRequest(path, method: "POST", headers: headers + [("Content-Type", "application/json")],
                    body: try LinkWire.encode(json))
    }

    func payload(complete: Bool) throws -> Data {
        guard ["GET", "POST"].contains(method), path.first == "/", !path.hasPrefix("//"),
              !path.contains("#"), path.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw LinkFailure.invalid
        }
        var data = LinkProto.text(1, method) + LinkProto.text(2, path)
        for (name, value) in headers {
            guard !name.isEmpty, name.utf8.allSatisfy({ (33...126).contains($0) }),
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { throw LinkFailure.invalid }
            data += LinkProto.bytes(3, LinkProto.text(1, name) + LinkProto.text(2, value))
        }
        if !body.isEmpty { data += LinkProto.bytes(4, body) }
        if complete { data += LinkProto.number(5, 1) }
        return data
    }
}

struct LinkReply {
    let status: Int
    let headers: [(String, String)]
    var body: Data
    var success: Bool { (200...299).contains(status) }

    func header(_ name: String) throws -> String? {
        let matches = headers.filter { $0.0.caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count <= 1 else { throw LinkFailure.invalid }
        return matches.first?.1
    }

    func checked() throws -> LinkObject {
        guard success else { throw LinkFailure.http(status, nil) }
        let object = try LinkWire.object(body)
        guard LinkWire.validReply(object) else { throw LinkFailure.refused }
        return object
    }
}

enum LinkFrame {
    case reply(LinkReply, end: Bool)
    case chunk(Data, end: Bool)
    case reset(Int)

    static func wrap(service: LinkService, stream: UInt64, kind: Int, data: Data) -> Data {
        let selector = service == .gadget ? LinkProto.number(1, service.rawValue) : Data()
        let frame = LinkProto.number(1, stream) + LinkProto.bytes(kind, data)
        return selector + LinkProto.bytes(2, frame)
    }

    static func chunk(_ data: Data, end: Bool) -> Data {
        var output = LinkProto.bytes(1, data)
        if end { output += LinkProto.number(2, 1) }
        return output
    }

    static func read(_ packet: Data) throws -> (UInt64, LinkFrame) {
        let envelope = try LinkProto(packet)
        let frame = try LinkProto(envelope.bytes(1))
        let id = try frame.number(1)
        let body = frame.fields.filter { (2...5).contains($0.0) }
        guard (1...UInt64(Int64.max)).contains(id), body.count == 1, let variant = body.first,
              case .data(let bytes) = variant.1 else { throw LinkFailure.invalid }
        let payload = try LinkProto(bytes)
        switch variant.0 {
        case 3:
            let status = try payload.integer(1)
            guard (100...599).contains(status) else { throw LinkFailure.invalid }
            var headers = [(String, String)]()
            for field in payload.fields where field.0 == 2 {
                guard case .data(let raw) = field.1, headers.count < 512 else { throw LinkFailure.invalid }
                let header = try LinkProto(raw)
                let name = try header.text(1)
                let value = try header.text(2)
                guard !name.isEmpty, name.utf8.allSatisfy({ (33...126).contains($0) }),
                      value.rangeOfCharacter(from: .controlCharacters) == nil else { throw LinkFailure.invalid }
                headers.append((name, value))
            }
            let reply = LinkReply(status: status, headers: headers, body: try payload.bytes(3))
            return (id, .reply(reply, end: try payload.number(4) != 0))
        case 4: return (id, .chunk(try payload.bytes(1), end: try payload.number(2) != 0))
        case 5:
            _ = try payload.text(2)
            return (id, .reset(try payload.integer(1)))
        default: throw LinkFailure.invalid
        }
    }
}

/// Each envelope has independent fragment numbering. No allocation uses an untrusted
/// multiplication of count by a peer-supplied length.
struct LinkAssemblies {
    static let piece = 65_489
    private static let limit = 16 * 1024 * 1024
    private struct Draft {
        let started: Date
        let count: Int
        var pieces = [Int: Data]()
        var size = 0
    }
    private var drafts = [UInt64: Draft]()
    private(set) var retained = 0

    static func split(_ input: Data, id: UInt64 = UInt64.random(in: .min ... .max)) throws -> [Data] {
        let count = (input.count + piece - 1) / piece
        guard (1...256).contains(count), input.count <= limit else { throw LinkFailure.tooLarge }
        let token = LinkProto.number(1, id)
        let total = LinkProto.number(3, UInt64(count))
        return (0..<count).map { i in
            let segment = input.dropFirst(i * piece).prefix(piece)
            return token + LinkProto.number(2, UInt64(i)) + total + LinkProto.bytes(4, segment)
        }
    }

    mutating func expire(now: Date) {
        let expired = drafts.filter { now.timeIntervalSince($0.value.started) >= 60 }
        for (id, draft) in expired {
            retained -= draft.size
            drafts[id] = nil
        }
    }

    mutating func consume(_ data: Data, now: Date = Date()) throws -> Data? {
        expire(now: now)
        let message = try LinkProto(data)
        let id = try message.number(1)
        let index = try message.integer(2)
        let total = try message.integer(3)
        let value = try message.bytes(4)
        guard (1...256).contains(total), index < total, value.count <= Self.piece,
              !value.isEmpty else { throw LinkFailure.invalid }
        if total == 1, drafts[id] == nil { return Data(value) }
        guard drafts[id] != nil || drafts.count < 16 else { throw LinkFailure.tooLarge }
        var draft = drafts[id] ?? Draft(started: now, count: total)
        guard draft.count == total, draft.pieces[index] == nil else { throw LinkFailure.invalid }
        guard draft.size + value.count <= Self.limit, retained + value.count <= 2 * Self.limit else {
            throw LinkFailure.tooLarge
        }
        draft.pieces[index] = Data(value)
        draft.size += value.count
        retained += value.count
        if draft.pieces.count == total {
            retained -= draft.size
            drafts[id] = nil
            var result = Data(capacity: draft.size)
            for i in 0..<total {
                guard let segment = draft.pieces[i] else { throw LinkFailure.invalid }
                result.append(segment)
            }
            return result
        }
        drafts[id] = draft
        return nil
    }
}

/// Incremental framing keeps incomplete Unicode scalars as bytes.
struct LinkLines {
    let limit: Int
    private var buffer = Data()

    init(limit: Int = 256 * 1024) { self.limit = limit }

    mutating func read(_ data: Data, final: Bool = false) throws -> [Data] {
        var result = [Data]()
        var cursor = data.startIndex
        while cursor != data.endIndex {
            let newline = data[cursor...].firstIndex(of: 10)
            let end = newline ?? data.endIndex
            guard buffer.count + end - cursor <= limit else { throw LinkFailure.tooLarge }
            buffer.append(data[cursor..<end])
            if newline != nil {
                if !buffer.isEmpty { result.append(buffer) }
                buffer = Data()
                cursor = end + 1
            } else { break }
        }
        if final && !buffer.isEmpty { result.append(buffer); buffer = Data() }
        return result
    }
}

struct LinkRecords {
    private var buffer = Data()
    var hasPartialRecord: Bool { !buffer.isEmpty }
    static func encode(_ value: LinkObject) throws -> Data {
        let bytes = try LinkWire.encode(value)
        guard bytes.count <= 256 * 1024 else { throw LinkFailure.tooLarge }
        return withUnsafeBytes(of: UInt32(bytes.count).littleEndian) { Data($0) } + bytes
    }

    mutating func read(_ data: Data) throws -> [LinkObject] {
        buffer.append(data)
        var records = [LinkObject]()
        var cursor = buffer.startIndex
        while buffer.endIndex - cursor >= 4 {
            var length = 0
            for j in 0...3 { length |= Int(buffer[cursor + j]) << (j * 8) }
            guard length <= 4 * 1024 * 1024 else { throw LinkFailure.tooLarge }
            if buffer.endIndex - cursor - 4 < length { break }
            cursor += 4
            if length > 0, let value = try? LinkWire.object(buffer[cursor..<(cursor + length)]) {
                guard records.count < 4096 else { throw LinkFailure.tooLarge }
                records.append(value)
            }
            cursor += length
        }
        if cursor > buffer.startIndex { buffer = Data(buffer[cursor...]) }
        return records
    }
}
