import Foundation
import XCTest
@testable import MusePad

final class LinkFilesTests: XCTestCase {
    private let avatar = "/api/gadget/identity/avatar?v=2"

    func testPathEncodingAndMultipart() throws {
        XCTAssertEqual(try LinkPaths.raw("sandbox://workspace/青 50%.png"),
                       "/fs/raw/workspace/%E9%9D%92%2050%25.png")
        XCTAssertEqual(try LinkPaths.raw("/fs/raw/workspace/clip.a"), "/fs/raw/workspace/clip.a")
        for invalid in ["../x", "/workspace/../a", "file:///x", "a//b", "%2e%2e/a", "a#b", "a?b",
                        "https://invalid.example/a", "workspace/\\a", "//host/a", "a\tb", ""] {
            XCTAssertThrowsError(try LinkPaths.raw(invalid))
        }
        XCTAssertThrowsError(try LinkPaths.upload("a", data: Data([1]), filename: "a", mime: "text/plain",
                                                 approved: false))
        let post = try LinkPaths.upload("workspace/a", data: Data("media".utf8), filename: "a",
                                        mime: "text/plain", approved: true, overwrite: true)
        XCTAssertEqual(post.path, "/fs/upload")
        let body = String(decoding: post.body, as: UTF8.self)
        XCTAssertTrue(body.contains("name=\"path\"\r\n\r\nworkspace/a\r\n"))
        XCTAssertTrue(body.contains("name=\"overwrite\"\r\n\r\ntrue\r\n"))
        XCTAssertTrue(body.contains("name=\"file\"; filename=\"a\"\r\nContent-Type: text/plain\r\n\r\nmedia"))
        XCTAssertTrue(body.hasSuffix("--\r\n"))
    }

    func testRenditionAndRevisionSafety() throws {
        let plan = try LinkAvatarPlan(["ok": true, "result": ["updated_ms": 80, "avatar": [
            "image": ["light": avatar, "dark": "https://untrusted.invalid"],
            "still_renditions": ["formats": ["webp"], "sizes": [false, 512, 256, 2049, 1024, 0]],
            "video_variants": ["idle": ["light": avatar], "unknown": ["dark": avatar]]
        ] as LinkObject] as LinkObject], night: true, target: 500)
        XCTAssertEqual(plan.assets.count, 2)
        XCTAssertEqual(plan.assets.first?.path, avatar + "&size=512&format=webp")
        XCTAssertEqual(plan.assets.last?.name, "idle")
        XCTAssertEqual(plan.revision, 80)
        XCTAssertFalse(LinkPaths.avatar(avatar + "#ref"))
        XCTAssertFalse(LinkPaths.avatar(avatar + " "))
        XCTAssertThrowsError(try LinkAvatarPlan(["ok": true, "result": ["updated_ms": true]], night: true, target: 1))
        XCTAssertNil(LinkPaths.strongETag("W/\"1\""))
    }

    @MainActor func testRangeContinuityAndDiskBudget() async throws {
        let peer = LinkTestService()
        var count = 0
        var changed = false
        peer.handle = { [weak peer] request in
            let start = count % 2 == 0 ? 0 : 2
            count += 1
            try peer?.send(request.stream, status: 206, body: Data([1, 2]),
                           headers: [("Content-Range", "bytes \(start)-\(start + 1)/4"),
                                     ("ETag", changed && start > 0 ? "\"two\"" : "\"one\"")], end: true)
        }
        let transfer = LinkFileTransfer(mux: peer.mux, available: { _ in true }, current: { true })
        let path = try LinkPaths.raw("workspace/track")
        let received = try await transfer.fetch(path, cap: 4)
        XCTAssertEqual(received.data, Data([1, 2, 1, 2]))
        changed = true
        do { _ = try await transfer.fetch(path, cap: 4); XCTFail() } catch LinkFailure.invalid {}
        let noSpace = LinkFileTransfer(mux: peer.mux, available: { _ in false }, current: { true })
        do { _ = try await noSpace.fetch(path, cap: 4); XCTFail() } catch LinkFailure.noSpace {}
        let stale = LinkFileTransfer(mux: peer.mux, available: { _ in true }, current: { false })
        do { _ = try await stale.fetch(path, cap: 4); XCTFail() } catch LinkFailure.closed {}
        peer.mux.close()
    }

    @MainActor func testMissingWeakOrMalformedTagUsesOnlyOneWholeResponse() async throws {
        for tag: String? in [nil, "W/\"first\"", "bare"] {
            let peer = LinkTestService()
            let path = try LinkPaths.raw("workspace/song.mp3")
            var requests = 0
            peer.handle = { [weak peer] request in
                guard request.kind == 2 else { return }
                requests += 1
                XCTAssertEqual(request.path, path)
                var headers = [(String, String)]()
                if let tag { headers.append(("ETag", tag)) }
                if requests == 1 {
                    XCTAssertEqual(request.headers["range"], "bytes=0-4")
                    headers.append(("Content-Range", "bytes 0-1/5"))
                    try peer?.send(request.stream, status: 206, body: Data([4, 3]), headers: headers, end: true)
                } else {
                    XCTAssertNil(request.headers["range"])
                    XCTAssertNil(request.headers["if-none-match"])
                    headers.append(("Content-Length", "5"))
                    headers.append(("Content-Type", "audio/mpeg"))
                    try peer?.send(request.stream, status: 200, body: Data([4, 3, 2, 1, 0]),
                                   headers: headers, end: true)
                }
            }
            let transfer = LinkFileTransfer(mux: peer.mux, available: { $0 == 5 }, current: { true })
            let received = try await transfer.fetch(path, cap: 5)
            XCTAssertEqual(received.data, Data([4, 3, 2, 1, 0]))
            XCTAssertEqual(received.mime, "audio/mpeg")
            XCTAssertEqual(requests, 2)
            peer.mux.close()
        }
    }

    @MainActor func testCompleteSingleRangeNeedsNoValidator() async throws {
        let peer = LinkTestService()
        peer.handle = { [weak peer] request in
            try peer?.send(request.stream, status: 206, body: Data([1, 2, 3]),
                           headers: [("Content-Range", "bytes 0-2/3")], end: true)
        }
        let transfer = LinkFileTransfer(mux: peer.mux, available: { $0 == 3 }, current: { true })
        let received = try await transfer.fetch(LinkPaths.raw("workspace/file"), cap: 6)
        XCTAssertEqual(received.data, Data([1, 2, 3]))
        XCTAssertEqual(peer.seen.count, 1)
        peer.mux.close()
    }

    @MainActor func testStrongTagCannotDisappearOrWeaken() async throws {
        for next: String? in [nil, "W/\"one\""] {
            let peer = LinkTestService()
            var count = 0
            peer.handle = { [weak peer] request in
                guard request.kind == 2 else { return }
                count += 1
                let first = count == 1
                XCTAssertEqual(request.headers["range"], first ? "bytes=0-3" : "bytes=2-3")
                var headers = [("Content-Range", first ? "bytes 0-1/4" : "bytes 2-3/4")]
                if let tag = first ? "\"one\"" : next { headers.append(("ETag", tag)) }
                try peer?.send(request.stream, status: 206, body: Data([1, 2]), headers: headers, end: true)
            }
            let transfer = LinkFileTransfer(mux: peer.mux, available: { _ in true }, current: { true })
            do { _ = try await transfer.fetch(LinkPaths.raw("track"), cap: 4); XCTFail() } catch LinkFailure.invalid {}
            XCTAssertEqual(count, 2)
            peer.mux.close()
        }
    }

    @MainActor func testUnverifiableReplacementCannotOverwriteGoodData() async throws {
        enum Fault: CaseIterable { case prefix, length, tag, morePartial, declaredLength, tooBig, disk, scope }
        for fault in Fault.allCases {
            let peer = LinkTestService()
            var count = 0
            peer.handle = { [weak peer] request in
                guard request.kind == 2 else { return }
                count += 1
                if count == 1 {
                    try peer?.send(request.stream, status: 206, body: Data([1, 2]),
                                   headers: [("ETag", "W/\"1\""), ("Content-Range", "bytes 0-1/4")], end: true)
                    return
                }
                XCTAssertNil(request.headers["range"])
                var headers = [("ETag", fault == .tag ? "W/\"2\"" : "W/\"1\"")]
                var body = Data([1, 2, 3, 4])
                switch fault {
                case .prefix: body[0] = 9
                case .length: body.removeLast()
                case .declaredLength: headers.append(("Content-Length", "3"))
                case .tooBig: body.append(5)
                case .morePartial:
                    headers.append(("Content-Range", "bytes 2-3/4"))
                    body = Data([3, 4])
                default: break
                }
                try peer?.send(request.stream, status: fault == .morePartial ? 206 : 200, body: body,
                               headers: headers, end: true)
            }
            let transfer = LinkFileTransfer(mux: peer.mux, available: { _ in fault != .disk || count < 2 },
                                            current: { fault != .scope || count < 2 })
            var published = Data([7])
            do {
                published = try await transfer.fetch(LinkPaths.raw("track"), cap: 8).data
                XCTFail("Unexpected publication for \(fault)")
            } catch LinkFailure.closed where fault == .scope || fault == .tooBig {
                // An inline oversized reply can reset the still-writing stream.
            } catch LinkFailure.noSpace where fault == .disk {
            } catch LinkFailure.tooLarge where fault == .tooBig {
            } catch LinkFailure.invalid where fault != .scope && fault != .disk && fault != .tooBig {}
            XCTAssertEqual(published, Data([7]))
            XCTAssertEqual(count, 2)
            peer.mux.close()
        }
    }

    @MainActor func testRangeAndWholeReplacementShareAnnouncementDeadline() async throws {
        for fallback in [true, false] {
            let peer = LinkTestService()
            var time = ContinuousClock().now
            var count = 0
            peer.handle = { [weak peer] request in
                guard request.kind == 2 else { return }
                count += 1
                time = time.advanced(by: .seconds(count == 1 ? 30 : 15))
                let whole = fallback && count == 2
                var headers = [(String, String)]()
                if !fallback { headers.append(("ETag", "\"file\"")) }
                if !whole { headers.append(("Content-Range", count == 1 ? "bytes 0-1/4" : "bytes 2-3/4")) }
                try peer?.send(request.stream, status: whole ? 200 : 206,
                               body: whole ? Data([1, 2, 1, 2]) : Data([1, 2]), headers: headers, end: true)
            }
            var transfer = LinkFileTransfer(mux: peer.mux, available: { _ in true }, current: { true })
            transfer.clock = { time }
            do { _ = try await transfer.fetch(LinkPaths.raw("voice"), cap: 524_288); XCTFail() }
            catch LinkFailure.timeout {}
            XCTAssertEqual(count, 2)
            peer.mux.close()
        }
    }

    @MainActor func testRetryAndNotModified() async throws {
        let peer = LinkTestService()
        var waits = [Int]()
        var replies = [202, 202, 304, 200, 404]
        peer.handle = { [weak peer] request in
            let status = replies.removeFirst()
            try peer?.send(request.stream, status: status, body: Data([3, 4]),
                           headers: [("Retry-After", "100")], end: true)
        }
        var transfer = LinkFileTransfer(mux: peer.mux, available: { _ in true }, current: { true })
        transfer.wait = { waits.append($0) }
        let hit = try await transfer.fetch(avatar, service: .gadget, cap: 16, cached: "\"strong\"")
        XCTAssertTrue(hit.unchanged)
        XCTAssertTrue(hit.data.isEmpty)
        XCTAssertEqual(waits, [60, 60])
        let full = try await transfer.fetch(avatar, service: .gadget, cap: 16)
        XCTAssertEqual(full.data, Data([3, 4]))
        do { _ = try await transfer.fetch(avatar, service: .gadget, cap: 16); XCTFail() } catch LinkFailure.missing {}
        peer.mux.close()
    }
}
