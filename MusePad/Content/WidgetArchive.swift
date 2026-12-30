import Foundation
#if canImport(zlib)
import zlib
#elseif canImport(Compression)
import Compression
#endif

/// All names live in a virtual directory. Neither the archive nor a document gets a
/// filesystem root. A validated collection is serialized as one immutable revision.
struct WidgetSite: Codable, Equatable {
    private(set) var files: [String: Data]
    static let expandedLimit = 12 * SpaceInput.mib

    init(html: Data) throws {
        try SpaceInput.checkSize(html, max: 2 * SpaceInput.mib)
        try SpaceInput.validateHTML(html)
        files = ["index.html": html]
        #if os(iOS)
        try RoomPictures.inspectSiteImages(files)
        #endif
    }

    init(zip: Data) throws {
        try SpaceInput.checkSize(zip, max: 4 * SpaceInput.mib)
        let contents = try WidgetArchive(bytes: zip).read()
        guard let index = contents["index.html"] else { throw RoomFailure("Missing index.html") }
        try SpaceInput.validateHTML(index)
        if let json = contents["data.json"] { try SpaceInput.validateJSON(json) }
        #if os(iOS)
        try RoomPictures.inspectSiteImages(contents)
        #endif
        files = contents
    }

    func replacingData(_ bytes: Data) throws -> WidgetSite {
        try SpaceInput.validateJSON(bytes)
        guard !files.keys.contains(where: { $0 != "data.json" && $0.lowercased() == "data.json" }) else {
            throw RoomFailure("Ambiguous data.json entry")
        }
        #if os(iOS)
        try RoomPictures.inspectSiteImages(["data.json": bytes])
        #endif
        var revised = self
        revised.files["data.json"] = bytes
        guard revised.files.count <= 100,
              revised.files.values.reduce(0, { $0 + $1.count }) <= Self.expandedLimit else {
            throw SpaceInput.tooLarge
        }
        return revised
    }

    func payload() throws -> Data {
        guard let data = try? PropertyListEncoder().encode(self) else { throw RoomFailure("Widget storage unavailable") }
        return data
    }

    /// A data refresh must work from the author's original bytes. Only the
    /// renderer requests a bounded presentation with private image resources.
    static func open(at url: URL, displayMaximum: Int? = nil) throws -> Self {
        let missing = RoomFailure("Missing widget content")
        guard url.isFileURL, let handle = try? FileHandle(forReadingFrom: url) else { throw missing }
        defer { try? handle.close() }
        let limit = 13 * SpaceInput.mib
        guard let data = try? handle.read(upToCount: limit + 1) else { throw missing }
        guard data.count <= limit else { throw SpaceInput.tooLarge }
        guard let site = try? PropertyListDecoder().decode(Self.self, from: data),
              site.files["index.html"] != nil else { throw missing }
        guard site.files.count <= 100, site.files.values.reduce(0, { $0 + $1.count }) <= Self.expandedLimit
        else { throw SpaceInput.tooLarge }
        #if os(iOS)
        if let displayMaximum {
            var presentation = site
            presentation.files = try RoomPictures.widgetFiles(site.files, maximum: displayMaximum)
            return presentation
        }
        try RoomPictures.inspectSiteImages(site.files)
        #endif
        return site
    }

    static func safePath(_ path: String) -> Bool {
        let blocked = CharacterSet(charactersIn: ":\\?#%").union(.controlCharacters)
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return (1...1024).contains(path.utf8.count) && path.rangeOfCharacter(from: blocked) == nil &&
            parts.allSatisfy { name in
                !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 &&
                    name.first != " " && name.last != " " && name.last != "."
            }
    }
}

/// Literal image URLs in author-supplied resources can be inspected without
/// evaluating markup or script. The browser policy also blocks raw data images,
/// including URLs assembled later by script. Do not interpret an ordinary plus
/// sign in base64 as a form-encoded space.
enum WidgetInlineImage {
    static func map(_ bytes: Data, replace: (Data, String) throws -> String?) rethrows -> Data {
        guard let text = String(data: bytes, encoding: .utf8) else { return bytes }
        var cursor = text.startIndex
        var copied = text.startIndex
        var result = Data()
        while let head = text.range(of: "data:image/", options: [.caseInsensitive, .literal],
                                    range: cursor..<text.endIndex) {
            cursor = head.upperBound
            let header = text[cursor...].prefix(160)
            guard let comma = header.firstIndex(of: ",") else { continue }
            let fields = header[..<comma].lowercased().split(separator: ";")
            guard let kind = fields.first else { continue }
            let ext: String
            switch kind {
            case "png", "apng", "x-png": ext = "png"
            case "jpeg", "jpg", "pjpeg": ext = "jpg"
            case "gif", "webp": ext = String(kind)
            case "svg+xml": ext = "svg"
            default: continue
            }

            let start = text.index(after: comma)
            let prior: Character? = head.lowerBound == text.startIndex ? nil : text[text.index(before: head.lowerBound)]
            let quoted = prior == "'" || prior == "\"" || prior == "\u{60}"
            let encoded = fields.last == "base64"
            var body = text[start...].prefix { value in
                if value == "#" || (encoded && value == ",") { return false }
                if quoted { return value != prior }
                return !value.isWhitespace && !"'\"\u{60})<>".contains(value)
            }
            // Keep width and density descriptors in an HTML srcset.
            if encoded, quoted, let space = body.lastIndex(where: { $0.isWhitespace }),
               let suffix = body.last, suffix == "w" || suffix == "x" {
                let descriptor = body[body.index(after: space)...].dropLast()
                if !descriptor.isEmpty && descriptor.allSatisfy({ $0.isNumber || $0 == "." }) {
                    body = body[..<space]
                }
            }
            cursor = body.endIndex
            guard !body.isEmpty, var data = decode(body) else { continue }
            if encoded {
                var compact = Data(data.filter { $0 != 9 && $0 != 10 && $0 != 12 && $0 != 13 && $0 != 32 })
                // HTML's base64 decoder also accepts an unpadded final group.
                if compact.count % 4 == 2 { compact.append(61) }
                if compact.count % 4 == 3 { compact.append(61) }
                guard let decoded = Data(base64Encoded: compact), !decoded.isEmpty else { continue }
                data = decoded
            }
            if let path = try replace(data, ext) {
                result.append(contentsOf: text[copied..<head.lowerBound].utf8)
                result.append(contentsOf: path.utf8)
                copied = cursor
            }
        }
        guard copied != text.startIndex else { return bytes }
        result.append(contentsOf: text[copied...].utf8)
        return result
    }

    private static func decode(_ body: Substring) -> Data? {
        var source = body.utf8.makeIterator()
        var data = Data()
        data.reserveCapacity(body.utf8.count)
        while let byte = source.next() {
            if byte == 37 {
                guard let one = source.next(), let two = source.next(),
                      let high = Character(Unicode.Scalar(one)).hexDigitValue,
                      let low = Character(Unicode.Scalar(two)).hexDigitValue else { return nil }
                data.append(UInt8(high * 16 + low))
            } else {
                data.append(byte)
            }
        }
        return data
    }
}

private struct WidgetArchive {
    let bytes: Data
    init(bytes: Data) { self.bytes = bytes }
    private let malformed = RoomFailure("Malformed ZIP archive")
    private let checksum = RoomFailure("Damaged ZIP entry")

    private func read16(_ at: Int) throws -> Int {
        guard at >= 0, at <= bytes.count - 2 else { throw malformed }
        return Int(bytes[bytes.startIndex + at]) | Int(bytes[bytes.startIndex + at + 1]) << 8
    }

    private func read32(_ at: Int) throws -> Int {
        let low = try read16(at)
        let high = try read16(at + 2)
        return low | high << 16
    }

    private func contents(_ at: Int, _ length: Int) throws -> Data {
        guard at >= 0, length >= 0, at <= bytes.count - length else { throw malformed }
        let offset = bytes.startIndex + at
        return bytes.subdata(in: offset..<(offset + length))
    }

    private struct Entry {
        let name: String
        let filename: Data
        let directory: Bool
        let version: Int
        let flags: Int
        let method: Int
        let crc: Int
        let packed: Int
        let expanded: Int
        let offset: Int
    }

    private func directoryEnd() throws -> Int {
        guard bytes.count >= 22 else { throw malformed }
        for position in stride(from: bytes.count - 22, through: max(0, bytes.count - 65_557), by: -1) {
            if try read32(position) == 0x06054b50, try read16(position + 20) == bytes.count - position - 22 {
                return position
            }
        }
        throw malformed
    }

    private func checkExtra(_ offset: Int, _ length: Int) throws {
        var cursor = offset
        while cursor < offset + length {
            guard cursor + 4 <= offset + length else { throw malformed }
            let type = try read16(cursor)
            // ZIP64, alternate filenames, encrypted or patched content are unsupported.
            guard ![0x0001, 0x0017, 0x7075, 0x9901].contains(type) else { throw malformed }
            cursor += 4 + (try read16(cursor + 2))
        }
        guard cursor == offset + length else { throw malformed }
    }

    private func entries(_ end: Int) throws -> ([Entry], Int) {
        let count = try read16(end + 10)
        let start = try read32(end + 16)
        guard (1...100).contains(count), try read16(end + 8) == count, try read32(end + 4) == 0,
              try read32(end + 12) == end - start else { throw malformed }
        var cursor = start
        var expandedTotal = 0
        var output = [Entry]()
        var names = [String: Bool]()
        for _ in 0..<count {
            guard cursor + 46 <= end, try read32(cursor) == 0x02014b50,
                  try read16(cursor + 34) == 0 else { throw malformed }
            let version = try read16(cursor + 6)
            let flags = try read16(cursor + 8)
            let method = try read16(cursor + 10)
            let crc = try read32(cursor + 16)
            let packed = try read32(cursor + 20)
            let expanded = try read32(cursor + 24)
            let nameLength = try read16(cursor + 28)
            let extra = try read16(cursor + 30)
            let comment = try read16(cursor + 32)
            let attributes = try read32(cursor + 38)
            let offset = try read32(cursor + 42)
            let endOfRecord = cursor + 46 + nameLength + extra + comment
            guard version <= 20, (flags & ~0x080e) == 0,
                  method == 8 || (method == 0 && packed == expanded && flags & 6 == 0),
                  endOfRecord <= end, packed <= start, offset <= start - 30 else { throw malformed }
            expandedTotal += expanded
            guard expandedTotal <= WidgetSite.expandedLimit else { throw SpaceInput.tooLarge }
            let raw = try contents(cursor + 46, nameLength)
            guard let text = String(data: raw, encoding: .utf8) else { throw malformed }
            let directory = text.hasSuffix("/")
            let name = directory ? String(text.dropLast()) : text
            let mode = (attributes >> 16) & 0xf000
            guard WidgetSite.safePath(name), !directory || expanded == 0, (attributes & 0x08) == 0,
                  (attributes & 0x10) == 0 || directory,
                  mode == 0 || mode == (directory ? 0x4000 : 0x8000) else { throw malformed }
            let canonical = name.precomposedStringWithCanonicalMapping.lowercased()
            guard names[canonical] == nil, !names.contains(where: { prior, isFolder in
                (!isFolder && canonical.hasPrefix(prior + "/")) || (!directory && prior.hasPrefix(canonical + "/"))
            }) else { throw malformed }
            names[canonical] = directory
            try checkExtra(cursor + 46 + nameLength, extra)
            output.append(Entry(name: name, filename: raw, directory: directory, version: version,
                                flags: flags, method: method, crc: crc, packed: packed,
                                expanded: expanded, offset: offset))
            cursor = endOfRecord
        }
        guard cursor == end else { throw malformed }
        return (output.sorted { $0.offset < $1.offset }, start)
    }

    private func unpack(_ entry: Entry, endingAt boundary: Int) throws -> Data {
        let start = entry.offset
        guard try read32(start) == 0x04034b50, try read16(start + 4) == entry.version,
              try read16(start + 6) == entry.flags, try read16(start + 8) == entry.method else { throw malformed }
        let length = try read16(start + 26)
        let extra = try read16(start + 28)
        let payload = start + 30 + length + extra
        let end = payload + entry.packed
        guard end <= boundary, try contents(start + 30, length) == entry.filename else { throw malformed }
        try checkExtra(start + 30 + length, extra)
        let descriptor = entry.flags & 8 != 0
        let values = [entry.crc, entry.packed, entry.expanded]
        for (i, value) in values.enumerated() {
            let local = try read32(start + 14 + i * 4)
            guard local == value || (descriptor && local == 0) else { throw malformed }
        }
        if descriptor {
            let descriptorStart = boundary - 12
            if descriptorStart == end + 4 {
                guard try read32(end) == 0x08074b50 else { throw malformed }
            } else if descriptorStart != end { throw malformed }
            for (i, value) in values.enumerated() {
                guard try read32(descriptorStart + i * 4) == value else { throw malformed }
            }
        } else if end != boundary { throw malformed }
        let data = try contents(payload, entry.packed)
        let expanded = entry.method == 8 ? try inflateEntry(data, count: entry.expanded) : data
        guard expanded.count == entry.expanded, Self.checksumOf(expanded) == entry.crc else { throw checksum }
        return expanded
    }

    func read() throws -> [String: Data] {
        let (entries, boundary) = try entries(directoryEnd())
        guard entries.first?.offset == 0 else { throw malformed }
        var output = [String: Data]()
        for (i, entry) in entries.enumerated() {
            try Task.checkCancellation()
            let end = i + 1 == entries.count ? boundary : entries[i + 1].offset
            let data = try unpack(entry, endingAt: end)
            if !entry.directory { output[entry.name] = data }
        }
        if output["index.html"] == nil {
            guard let name = output.keys.first, let folder = name.split(separator: "/").first,
                  entries.allSatisfy({ $0.name.hasPrefix(folder + "/") || ($0.directory && $0.name == folder) })
            else { throw RoomFailure("Expected a single site with index.html") }
            var unwrapped = [String: Data]()
            for (key, value) in output { unwrapped[String(key.dropFirst(folder.count + 1))] = value }
            output = unwrapped
        }
        return output
    }

    private func inflateEntry(_ source: Data, count: Int) throws -> Data {
        guard !source.isEmpty else { throw malformed }
        var decoded = Data(count: count + 1)
        let valid = decoded.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Bool in
            source.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Bool in
                guard let input = src.bindMemory(to: UInt8.self).baseAddress,
                      let output = dst.bindMemory(to: UInt8.self).baseAddress else { return false }
                #if canImport(zlib)
                var decoder = z_stream()
                guard inflateInit2_(&decoder, -Int32(MAX_WBITS), ZLIB_VERSION,
                                    Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return false }
                defer { inflateEnd(&decoder) }
                decoder.next_in = UnsafeMutablePointer(mutating: input)
                decoder.avail_in = uInt(src.count)
                decoder.next_out = output
                decoder.avail_out = uInt(dst.count)
                return inflate(&decoder, Z_FINISH) == Z_STREAM_END && decoder.avail_in == 0 && decoder.avail_out == 1
                #elseif canImport(Compression)
                var decoder = compression_stream(dst_ptr: output, dst_size: dst.count, src_ptr: input,
                                                 src_size: src.count, state: nil)
                guard compression_stream_init(&decoder, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
                else { return false }
                defer { compression_stream_destroy(&decoder) }
                decoder.src_ptr = input
                decoder.src_size = src.count
                decoder.dst_ptr = output
                decoder.dst_size = dst.count
                let status = compression_stream_process(&decoder, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                return status == COMPRESSION_STATUS_END && decoder.src_size == 0 && decoder.dst_size == 1
                #else
                return false
                #endif
            }
        }
        guard valid else { throw malformed }
        decoded.removeLast()
        return decoded
    }

    private static func checksumOf(_ bytes: Data) -> Int {
        #if canImport(zlib)
        return bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
            Int(crc32(0, raw.bindMemory(to: UInt8.self).baseAddress, uInt(raw.count)))
        }
        #else
        // ZIP's IEEE checksum for stored entries on a host without the Apple zlib module.
        var sum = UInt32.max
        for byte in bytes {
            sum ^= UInt32(byte)
            for _ in 0..<8 { sum = (sum >> 1) ^ ((sum & 1) == 0 ? 0 : 0xedb88320) }
        }
        return Int(~sum)
        #endif
    }
}
