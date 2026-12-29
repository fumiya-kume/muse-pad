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
                                     ("ETag", changed && start > 0 ? "two" : "one")], end: true)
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
