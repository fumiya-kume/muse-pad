#if os(iOS) || os(macOS) || os(Linux)
import Foundation
#if canImport(Compression)
import Compression
#endif

/// A small, read-only ZIP for widgets. Archives never create paths, links or directories on
/// disk. Every request resolves to a validated in-memory entry belonging to this widget.
struct RoomArchive {
    private static let maxBytes = 12 * 1024 * 1024
    private static let invalid = RoomIssue("Invalid widget archive. Use a ZIP with stored or deflated files.")
    private let bytes: [UInt8]

    init(_ data: Data) throws {
        guard (22...RoomFormat.zip.byteLimit(widget: true)).contains(data.count) else { throw Self.invalid }
        bytes = Array(data)
    }

    func read() throws -> [String: Data] {
        // End of central directory plus a possible 16-bit comment.
        guard let end = try stride(from: bytes.count - 22, through: max(0, bytes.count - 65_557), by: -1)
            .first(where: { try int32($0) == 0x06054b50 && $0 + 22 + int16($0 + 20) == bytes.count }),
              try int32(end + 4) == 0, try int16(end + 8) == int16(end + 10) else { throw Self.invalid }
        let entries = try int16(end + 10)
        guard (1...100).contains(entries) else { throw RoomIssue("Use 1–100 entries in the widget ZIP.") }
        let directory = try int32(end + 16)
        guard try directory + int32(end + 12) == end else { throw Self.invalid }

        var cursor = directory
        var total = 0
        var files = [String: Data]()
        for _ in 0..<entries {
            guard cursor + 46 <= end, try int32(cursor) == 0x02014b50 else { throw Self.invalid }
            let flags = try int16(cursor + 8)
            let method = try int16(cursor + 10)
            let checksum = try int32(cursor + 16)
            let compressed = try int32(cursor + 20)
            let size = try int32(cursor + 24)
            let nameLength = try int16(cursor + 28)
            let offset = try int32(cursor + 42)
            let next = try cursor + 46 + nameLength + int16(cursor + 30) + int16(cursor + 32)
            let nameStart = cursor + 46
            guard next <= end, (1...1024).contains(nameLength), flags & 1 == 0,
                  method == 0 || method == 8, try int16(cursor + 34) == 0,
                  let name = String(bytes: bytes[nameStart..<(nameStart + nameLength)], encoding: .utf8),
                  Self.safePath(name), files[name] == nil else { throw Self.invalid }
            cursor = next
            guard offset + 30 <= directory, try int32(offset) == 0x04034b50,
                  try int16(offset + 6) == flags, try int16(offset + 8) == method,
                  try int16(offset + 26) == nameLength else { throw Self.invalid }
            let start = try offset + 30 + nameLength + int16(offset + 28)
            guard start + compressed <= directory,
                  bytes[(offset + 30)..<(offset + 30 + nameLength)] == bytes[nameStart..<(nameStart + nameLength)] else {
                throw Self.invalid
            }
            if name.hasSuffix("/") { continue }

            total += size
            guard total <= Self.maxBytes else { throw RoomIssue("The widget ZIP exceeds 12 MiB when expanded.") }
            let source = bytes[start..<(start + compressed)]
            let payload: Data
            if method == 0 {
                guard size == compressed else { throw Self.invalid }
                payload = Data(source)
            } else {
                payload = try Self.inflate(source, size: size)
            }
            guard Self.crc32(payload) == UInt32(checksum) else { throw Self.invalid }
            files[name] = payload
        }
        guard cursor == end else { throw Self.invalid }
        // Accept an archive exported as one enclosing folder.
        if files["index.html"] == nil,
           let root = files.keys.first?.split(separator: "/").first,
           files.keys.allSatisfy({ $0.hasPrefix(root + "/") }) {
            var lifted = [String: Data]()
            for (key, value) in files { lifted[String(key.dropFirst(root.count + 1))] = value }
            files = lifted
        }
        guard let page = files["index.html"], !page.isEmpty, String(data: page, encoding: .utf8) != nil else {
            throw RoomIssue("The widget ZIP must contain index.html in UTF-8.")
        }
        return files
    }

    private func int16(_ index: Int) throws -> Int {
        guard index >= 0, index + 2 <= bytes.count else { throw Self.invalid }
        return Int(bytes[index]) | (Int(bytes[index + 1]) << 8)
    }

    private func int32(_ index: Int) throws -> Int {
        try int16(index) | (int16(index + 2) << 16)
    }

    private static func safePath(_ path: String) -> Bool {
        guard !path.hasPrefix("/"), !path.contains("//"), !path.contains("\\"), !path.contains(":"),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return false }
        return !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    }

    private static func inflate(_ source: ArraySlice<UInt8>, size: Int) throws -> Data {
        #if canImport(Compression)
        // One extra byte prevents a too-small declaration from silently truncating the entry.
        var data = Data(count: size + 1)
        let written = source.withUnsafeBytes { input in
            data.withUnsafeMutableBytes { output -> Int in
                guard let src = input.baseAddress, let dst = output.baseAddress else { return -1 }
                return compression_decode_buffer(dst.assumingMemoryBound(to: UInt8.self), output.count,
                                                 src.assumingMemoryBound(to: UInt8.self), input.count,
                                                 nil, COMPRESSION_ZLIB)
            }
        }
        guard written == size else { throw Self.invalid }
        data.removeLast()
        return data
        #else
        throw RoomIssue("Deflated ZIP files require the Apple Compression framework.")
        #endif
    }

    private static let crcTable: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 == 1 ? (c >> 1) ^ 0xedb88320 : c >> 1 }
        return c
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var c = UInt32.max
        for byte in data { c = crcTable[Int((c ^ UInt32(byte)) & 0xff)] ^ (c >> 8) }
        return c ^ UInt32.max
    }
}
#endif
