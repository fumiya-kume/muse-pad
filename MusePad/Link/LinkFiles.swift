import Foundation

enum LinkPaths {
    static func file(_ input: String) throws -> String {
        guard input.utf8.count <= 4096, input.rangeOfCharacter(from: .controlCharacters) == nil,
              !input.contains("\\"), !input.contains("?"), !input.contains("#") else {
            throw LinkFailure.invalid
        }
        var value = input
        if value.hasPrefix("sandbox://workspace/") { value.removeFirst("sandbox://".count) }
        else if value.hasPrefix("/fs/raw/") { value.removeFirst("/fs/raw/".count) }
        else if value.hasPrefix("/") { value.removeFirst() }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard !value.isEmpty, !value.contains(":"), !value.hasPrefix("fs/raw/"),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              !(parts.count > 1 && (parts[0].contains("@") || parts[0].contains("."))) else {
            throw LinkFailure.invalid
        }
        let lower = value.lowercased()
        guard !["%2e", "%2f", "%5c", "%00", "%25"].contains(where: lower.contains) else {
            throw LinkFailure.invalid
        }
        return value
    }

    static func raw(_ input: String) throws -> String {
        "/fs/raw/" + LinkWire.escape(try file(input), path: true)
    }

    static func avatar(_ path: String) -> Bool {
        let prefix = "/api/gadget/identity/avatar?"
        return path.hasPrefix(prefix) && path.utf8.count > prefix.utf8.count && path.utf8.count <= 1023 &&
            path.utf8.allSatisfy { (33...126).contains($0) && $0 != 35 && $0 != 92 }
    }

    static func strongETag(_ raw: String?) -> String? {
        guard let text = raw, text.count >= 2, text.first == "\"", text.last == "\"",
              text.dropFirst().dropLast().utf8.allSatisfy({ $0 == 33 || (35...126).contains($0) }) else {
            return nil
        }
        return text
    }

    static func upload(_ input: String, data: Data, filename: String, mime: String,
                       approved: Bool, overwrite: Bool = false, createParent: Bool = true) throws -> LinkRequest {
        guard approved else { throw LinkFailure.refused }
        let path = try file(input)
        guard !data.isEmpty, !filename.isEmpty, filename.utf8.count <= 255,
              filename.rangeOfCharacter(from: .controlCharacters) == nil,
              !filename.contains("\""), !filename.contains("/"), !filename.contains("\\"),
              mime.range(of: #"^[a-zA-Z0-9.+_-]+/[a-zA-Z0-9.+_-]+$"#, options: .regularExpression) != nil,
              mime.rangeOfCharacter(from: .controlCharacters) == nil else { throw LinkFailure.invalid }
        let boundary = "mp-" + UUID().uuidString
        var body = Data()
        func field(_ name: String, _ value: String) {
            let prefix = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n"
            body.append(Data((prefix + value + "\r\n").utf8))
        }
        field("path", path)
        if overwrite { field("overwrite", "true") }
        if !createParent { field("create_parent", "false") }
        let filePart = "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n"
        body.append(Data((filePart + "Content-Type: \(mime)\r\n\r\n").utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return LinkRequest("/fs/upload", method: "POST",
                           headers: [("Content-Type", "multipart/form-data; boundary=" + boundary)], body: body)
    }
}

struct LinkFileResult {
    let data: Data
    let tag: String?
    let mime: String?
    let unchanged: Bool
}

struct LinkRange {
    let start: Int
    let end: Int
    let total: Int

    init(_ value: String) throws {
        guard value.lowercased().hasPrefix("bytes ") else { throw LinkFailure.invalid }
        let fields = value.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        let interval = fields.first?.split(separator: "-", omittingEmptySubsequences: false) ?? []
        func decimal(_ part: Substring) -> Int? {
            part.utf8.allSatisfy { (48...57).contains($0) } ? Int(part) : nil
        }
        guard fields.count == 2, interval.count == 2,
              let first = decimal(interval[0]), let last = decimal(interval[1]), let size = decimal(fields[1]),
              first <= last, last < size else { throw LinkFailure.invalid }
        start = first
        end = last
        total = size
    }
}

@MainActor struct LinkFileTransfer {
    let mux: LinkMultiplexer
    let available: (Int) -> Bool
    let current: () -> Bool
    var wait: (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }

    var clock: () -> ContinuousClock.Instant = { ContinuousClock().now }

    private func read(_ request: LinkRequest, cap: Int, until deadline: ContinuousClock.Instant) async throws -> LinkReply {
        try Task.checkCancellation()
        guard current() else { throw LinkFailure.closed }
        let remaining = clock().duration(to: deadline)
        guard remaining > .zero else { throw LinkFailure.timeout }
        let parts = remaining.components
        let timeout = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        let reply = try await mux.request(request, timeout: timeout, cap: cap, authorized: {
            current() && clock() < deadline
        })
        try Task.checkCancellation()
        guard current() else { throw LinkFailure.closed }
        guard clock() < deadline else { throw LinkFailure.timeout }
        if reply.status == 200 || reply.status == 206 {
            guard !reply.body.isEmpty else { throw LinkFailure.invalid }
            if let size = try reply.header("Content-Length") {
                guard size.utf8.allSatisfy({ (48...57).contains($0) }),
                      Int(size) == reply.body.count else { throw LinkFailure.invalid }
            }
        }
        return reply
    }

    // A weak validator cannot authorize concatenation. Discard the partial
    // representation, keeping its prefix only as a check against a changed file.
    private func whole(_ path: String, service: LinkService, total: Int, prefix: Data, tag: String?,
                       until deadline: ContinuousClock.Instant) async throws -> LinkFileResult {
        let reply = try await read(LinkRequest(path, service: service), cap: total, until: deadline)
        if reply.status == 404 { throw LinkFailure.missing }
        let replacementTag = try reply.header("ETag")
        guard reply.status == 200, try reply.header("Content-Range") == nil,
              reply.body.count == total, reply.body.starts(with: prefix),
              tag == nil || replacementTag == tag else { throw LinkFailure.invalid }
        guard available(total) else { throw LinkFailure.noSpace }
        return LinkFileResult(data: reply.body, tag: replacementTag,
                              mime: try reply.header("Content-Type"), unchanged: false)
    }

    func fetch(_ path: String, service: LinkService = .daemon, cap: Int, cached: String? = nil) async throws -> LinkFileResult {
        guard cap > 0, cap <= 512 * 1024 * 1024 else { throw LinkFailure.tooLarge }
        let avatar = service == .gadget
        guard avatar ? LinkPaths.avatar(path) : path.hasPrefix("/fs/raw/") else { throw LinkFailure.invalid }
        var output = Data()
        var expected: Int?
        var tag: String?
        var mime: String?
        var retries = 0
        var deadline = clock().advanced(by: .seconds(45))
        while true {
            try Task.checkCancellation()
            guard current() else { throw LinkFailure.closed }
            let offset = output.count
            let requested = min(offset + 131_072, expected ?? cap) - 1
            guard requested >= offset else { throw LinkFailure.invalid }
            var headers = [("Range", "bytes=\(offset)-\(requested)")]
            let condition = avatar && offset == 0 ? LinkPaths.strongETag(cached) : nil
            if let condition { headers.append(("If-None-Match", condition)) }
            let request = LinkRequest(path, service: service, headers: headers)
            let result = try await read(request, cap: offset == 0 ? cap : requested - offset + 1, until: deadline)
            let receivedTag = try result.header("ETag")
            let contentType = try result.header("Content-Type")
            switch result.status {
            case 202 where avatar && offset == 0 && retries < 3:
                let seconds = try result.header("Retry-After").flatMap(Int.init) ?? 5
                retries += 1
                try await wait(min(60, max(2, seconds)))
                deadline = clock().advanced(by: .seconds(45))
                continue
            case 304 where condition != nil:
                guard receivedTag == nil || receivedTag == condition else { throw LinkFailure.invalid }
                return LinkFileResult(data: Data(), tag: condition, mime: nil, unchanged: true)
            case 404: throw LinkFailure.missing
            case 416 where expected == offset && offset > 0:
                return LinkFileResult(data: output, tag: tag, mime: mime, unchanged: false)
            case 200, 206: break
            default: throw LinkFailure.http(result.status, nil)
            }
            guard result.body.count <= cap - offset else { throw LinkFailure.tooLarge }
            if result.status == 200 {
                guard offset == 0, try result.header("Content-Range") == nil else { throw LinkFailure.invalid }
                guard available(result.body.count) else { throw LinkFailure.noSpace }
                return LinkFileResult(data: result.body, tag: receivedTag, mime: contentType, unchanged: false)
            }
            guard let rangeValue = try result.header("Content-Range") else { throw LinkFailure.invalid }
            let range = try LinkRange(rangeValue)
            guard range.total <= cap else { throw LinkFailure.tooLarge }
            guard range.start == offset, range.end <= requested,
                  result.body.count == range.end - range.start + 1 else { throw LinkFailure.invalid }
            if offset == 0 {
                tag = receivedTag
                expected = range.total
                mime = contentType
            }
            guard expected == range.total, receivedTag == tag else { throw LinkFailure.invalid }
            guard available(range.total) else { throw LinkFailure.noSpace }
            if offset == 0, result.body.count < range.total, LinkPaths.strongETag(tag) == nil {
                return try await whole(path, service: service, total: range.total, prefix: result.body,
                                       tag: tag, until: deadline)
            }
            output.append(result.body)
            if output.count == range.total {
                return LinkFileResult(data: output, tag: tag, mime: mime, unchanged: false)
            }
            // Announcement audio (up to 512 KiB) shares one budget for all
            // ranges. Larger media retains its per-request timeout.
            if avatar || cap > 524_288 { deadline = clock().advanced(by: .seconds(45)) }
        }
    }
}

struct LinkAvatarPlan {
    static let variants = ["idle", "waking", "working", "making_something", "waiting_for_subagents", "milestone_level_up"]

    struct Asset {
        let name: String
        let path: String
        let video: Bool
        var cap: Int { (video ? 8 : 4) * 1024 * 1024 }
    }

    let revision: Int?
    let assets: [Asset]

    init(_ response: LinkObject, night: Bool, target: Int) throws {
        guard LinkWire.bool(response["ok"]) == true, let result = response["result"] as? LinkObject else {
            throw LinkFailure.refused
        }
        if let raw = result["updated_ms"], !(raw is NSNull) {
            guard let value = LinkWire.integer(raw), value >= 0 else { throw LinkFailure.invalid }
            revision = value
        } else { revision = nil }
        let avatar = result["avatar"] as? LinkObject ?? [:]
        func path(_ raw: Any?) -> String? {
            guard let pair = raw as? LinkObject else { return nil }
            return (night ? ["dark", "light"] : ["light", "dark"])
                .compactMap { pair[$0] as? String }.first(where: LinkPaths.avatar)
        }
        var resultAssets = [Asset]()
        if var still = path(avatar["image"]) {
            if let metadata = avatar["still_renditions"] as? LinkObject,
               let formats = metadata["formats"] as? [String], formats.contains("webp"),
               let values = metadata["sizes"] as? [Any] {
                let sizes = values.compactMap { LinkWire.integer($0) }.filter { (1...2048).contains($0) }.sorted()
                if let size = sizes.first(where: { $0 >= target }) ?? sizes.last {
                    let candidate = still + "&size=\(size)&format=webp"
                    if LinkPaths.avatar(candidate) { still = candidate }
                }
            }
            resultAssets.append(Asset(name: "still", path: still, video: false))
        }
        if let videos = avatar["video_variants"] as? LinkObject {
            for key in Self.variants {
                if let movie = path(videos[key]) { resultAssets.append(Asset(name: key, path: movie, video: true)) }
            }
        }
        assets = resultAssets
    }
}
