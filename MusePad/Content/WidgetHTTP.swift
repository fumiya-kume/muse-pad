import Foundation

/// A deliberately small HTTPS data profile. The client opens one connection per GET,
/// never stores cookies and never follows redirects, upgrades or authentication challenges.
struct WidgetHTTP {
    static let limit = 512 * 1024
    static let wireLimit = limit + 32 * 1024
    static let invalid = RoomFailure("Unsupported widget response")
    let mime: String
    let bytes: Data

    static func request(_ destination: WidgetDestination) -> Data {
        let lines = ["GET \(destination.target) HTTP/1.1",
                     "Host: \(destination.host)",
                     "Accept: application/json, text/plain, text/csv",
                     "Accept-Encoding: identity", "Connection: close", "", ""]
        return Data(lines.joined(separator: "\r\n").utf8)
    }

    init(received input: Data) throws {
        guard input.count <= Self.wireLimit,
              let separator = input.range(of: Data("\r\n\r\n".utf8)),
              input.distance(from: input.startIndex, to: separator.lowerBound) <= 16_384,
              let header = String(data: input[..<separator.lowerBound], encoding: .ascii) else {
            throw Self.invalid
        }
        let lines = header.components(separatedBy: "\r\n")
        let status = lines[0].split(separator: " ", maxSplits: 2)
        guard status.count >= 2, ["HTTP/1.0", "HTTP/1.1"].contains(String(status[0])),
              status[1] == "200" else { throw Self.invalid }
        var fields = [String: String]()
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, !pair[0].isEmpty,
                  pair[0].utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                      (48...57).contains($0) || $0 == 45 }),
                  pair[1].utf8.allSatisfy({ (32...126).contains($0) || $0 == 9 }) else { throw Self.invalid }
            let name = pair[0].lowercased()
            if ["content-type", "content-encoding", "transfer-encoding", "content-length", "location",
                "upgrade", "trailer"].contains(name) {
                guard fields[name] == nil else { throw Self.invalid }
                fields[name] = pair[1].trimmingCharacters(in: .whitespaces).lowercased()
            }
        }
        guard fields["upgrade"] == nil, fields["location"] == nil, fields["trailer"] == nil,
              (fields["content-encoding"] ?? "identity") == "identity",
              let type = fields["content-type"]?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces),
              ["application/json", "text/plain", "text/csv"].contains(type) ||
              (type.hasPrefix("application/") && type.hasSuffix("+json")) else { throw Self.invalid }
        mime = type
        let payload = input[separator.upperBound...]
        if let transfer = fields["transfer-encoding"] {
            guard transfer == "chunked", fields["content-length"] == nil else { throw Self.invalid }
            bytes = try Self.chunks(payload)
        } else {
            if let raw = fields["content-length"] {
                guard raw.utf8.allSatisfy({ (48...57).contains($0) }), Int(raw) == payload.count else { throw Self.invalid }
            }
            bytes = Data(payload)
        }
        guard !bytes.isEmpty, bytes.count <= Self.limit, String(data: bytes, encoding: .utf8) != nil else {
            throw Self.invalid
        }
    }

    private static func chunks(_ data: Data) throws -> Data {
        let newline = Data([13, 10])
        var cursor = data.startIndex
        var body = Data()
        while cursor < data.endIndex {
            let cap = min(data.endIndex, cursor + 10)
            guard let marker = data.range(of: newline, in: cursor..<cap),
                  let text = String(data: data[cursor..<marker.lowerBound], encoding: .ascii),
                  !text.isEmpty, text.allSatisfy({ $0.isHexDigit }), let size = Int(text, radix: 16),
                  size <= Self.limit - body.count else { throw invalid }
            cursor = marker.upperBound
            let end = cursor + size
            guard end + 2 <= data.endIndex, data[end] == 13, data[end + 1] == 10 else { throw invalid }
            if size == 0 {
                guard end + 2 == data.endIndex else { throw invalid }
                return body
            }
            body.append(contentsOf: data[cursor..<end])
            cursor = end + 2
        }
        throw invalid
    }
}
