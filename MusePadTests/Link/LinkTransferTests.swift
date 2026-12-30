import Foundation
import XCTest
@testable import MusePad

final class LinkTransferTests: XCTestCase {
    func testAttachmentKeepsUTF8NameTypeAndAllBytes() throws {
        let file = try LinkTransferFile(name: "昼の海.txt", mime: "text/plain", bytes: Data("波の音".utf8))
        let item = try LinkAttachment(file: file.name, mime: file.mime, bytes: file.bytes).item()
        XCTAssertEqual(item["filename"] as? String, file.name)
        XCTAssertEqual(item["mime_type"] as? String, "text/plain")
        XCTAssertEqual(item["type"] as? String, "file")
        XCTAssertEqual(Data(base64Encoded: try XCTUnwrap(item["data_base64"] as? String)), file.bytes)
        XCTAssertThrowsError(try LinkTransferFile(name: "../private", mime: "audio/ogg", bytes: Data([1])))
        XCTAssertThrowsError(try LinkTransferFile(name: "item", mime: "a/b\r\n", bytes: Data([1])))
    }

    @MainActor func testAuthorizationBindsOwnerTargetSessionAndOneAttempt() async throws {
        let file = try LinkTransferFile(name: "a.ogg", mime: "audio/ogg", bytes: Data([0, 1, 2]))
        let peer = LinkTestService()
        let other = LinkTestService()
        let room = LinkDestination(name: "Sunset", id: UUID())
        func grant() throws -> LinkTransferIntent {
            try LinkTransferIntent(file: file, target: .chat(room, "Note"), scope: "test",
                                   channel: peer.mux, access: LinkTransferAccess { true })
        }
        XCTAssertThrowsError(try grant().consume(approved: false, owner: "test", session: peer.mux, current: room))
        XCTAssertThrowsError(try grant().consume(approved: true, owner: "other", session: peer.mux, current: room))
        XCTAssertThrowsError(try grant().consume(approved: true, owner: "test", session: other.mux, current: room))
        XCTAssertThrowsError(try grant().consume(approved: true, owner: "test", session: peer.mux, current: .main))
        let valid = try grant()
        _ = try valid.consume(approved: true, owner: "test", session: peer.mux, current: room)
        XCTAssertThrowsError(try valid.consume(approved: true, owner: "test", session: peer.mux, current: room))
        XCTAssertTrue(peer.seen.isEmpty)
    }

    @MainActor func testVMUploadNameAndAmbiguousOutcome() async throws {
        let peer = LinkTestService()
        let file = try LinkTransferFile(name: "春.txt", mime: "text/plain", bytes: Data("花".utf8))
        let path = "workspace/写真/春.txt"
        func intent() throws -> LinkTransferIntent {
            try LinkTransferIntent(file: file, target: .workspace(path, overwrite: true), scope: "test",
                                   channel: peer.mux, access: LinkTransferAccess { true })
        }
        let denied = try intent()
        XCTAssertThrowsError(try denied.consume(approved: false, owner: "test", session: peer.mux, current: nil))
        do { try await denied.upload(path, overwrite: true, channel: peer.mux); XCTFail() } catch LinkFailure.refused {}
        let approved = try intent()
        _ = try approved.consume(approved: true, owner: "test", session: peer.mux, current: nil)
        do { try await approved.upload(path, overwrite: false, channel: peer.mux); XCTFail() } catch LinkFailure.refused {}
        peer.handle = { request in
            XCTAssertEqual(request.path, "/fs/upload")
            let body = String(decoding: request.body, as: UTF8.self)
            XCTAssertTrue(body.contains("filename=\"春.txt\"\r\nContent-Type: text/plain\r\n\r\n花\r\n--"))
            XCTAssertTrue(body.contains("\r\n\r\n" + path + "\r\n"))
            throw LinkFailure.closed
        }
        do { try await approved.upload(path, overwrite: true, channel: peer.mux); XCTFail() } catch LinkFailure.uncertain {}
        do { try await approved.upload(path, overwrite: true, channel: peer.mux); XCTFail() } catch LinkFailure.refused {}
        XCTAssertEqual(peer.seen.count, 1)
    }
}
