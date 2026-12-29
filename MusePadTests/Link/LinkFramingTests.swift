import XCTest
import Foundation
@testable import MusePad

final class LinkFramingTests: XCTestCase {
    func testFrameWithKnownBytesAndRepeatedHeaders() throws {
        // Incoming response stream 1, status 200, body "ok", end of response.
        let sample = Data([10, 13, 8, 1, 26, 9, 8, 200, 1, 26, 2, 111, 107, 32, 1])
        let (id, frame) = try LinkFrame.read(sample)
        XCTAssertEqual(id, 1)
        guard case .reply(let response, true) = frame else { return XCTFail() }
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.body, Data("ok".utf8))
        let header = LinkProto.text(1, "ETag") + LinkProto.text(2, "v1")
        let payload = LinkProto.number(1, 206) + LinkProto.bytes(2, header) + LinkProto.bytes(2, header)
        let inner = LinkProto.number(1, 2) + LinkProto.bytes(3, payload)
        let read = try LinkFrame.read(LinkProto.bytes(1, inner))
        guard case .reply(let duplicate, false) = read.1 else { return XCTFail() }
        XCTAssertThrowsError(try duplicate.header("etag"))
        XCTAssertThrowsError(try LinkFrame.read(LinkProto.bytes(1, inner + LinkProto.bytes(5, Data()))))
        XCTAssertThrowsError(try LinkFrame.read(Data(sample.dropLast())))
    }

    func testOutgoingDuplexAndEmptyGet() throws {
        let control = LinkRequest("/api/gadget/control", service: .gadget, method: "POST")
        let bytes = try control.payload(complete: false)
        XCTAssertEqual(try LinkProto(bytes).integer(5), 0)
        let wrapper = LinkFrame.wrap(service: .gadget, stream: 3, kind: 2, data: bytes)
        XCTAssertEqual(try LinkProto(wrapper).integer(1), 6)
        let request = LinkRequest("/safe")
        XCTAssertEqual(try LinkProto(request.payload(complete: true)).integer(5), 1)
        XCTAssertThrowsError(try LinkRequest("//host.invalid").payload(complete: true))
        XCTAssertThrowsError(try LinkRequest("/x\n").payload(complete: true))
        XCTAssertEqual(LinkProto.variable(300), Data([172, 2]))
        XCTAssertEqual(try LinkProto(LinkProto.number(1, .max)).number(1), .max)
        XCTAssertThrowsError(try LinkProto(Data([0])))
        XCTAssertThrowsError(try LinkProto(Data([8]) + Data(repeating: 255, count: 10)))
        XCTAssertThrowsError(try LinkProto(Data([10, 10, 1])))
        XCTAssertThrowsError(try LinkProto(Data([10, 1, 255])).text(1))
        XCTAssertThrowsError(try LinkProto(Data([10, 0])).number(1))
        XCTAssertEqual(try LinkProto(Data([11, 16, 5, 12, 24, 2])).integer(3), 2)
    }

    func testInterleavedReassemblyAndExpiry() throws {
        let source = Data(repeating: 10, count: 140_000)
        let a = try LinkAssemblies.split(source, id: .max)
        let b = try LinkAssemblies.split(source, id: 0)
        XCTAssertEqual(a.count, 3)
        var assembler = LinkAssemblies()
        let time = Date()
        XCTAssertNil(try assembler.consume(a[2], now: time))
        XCTAssertNil(try assembler.consume(b[1], now: time))
        XCTAssertThrowsError(try assembler.consume(b[1], now: time))
        XCTAssertNil(try assembler.consume(a[0], now: time))
        XCTAssertEqual(try assembler.consume(a[1], now: time), source)
        XCTAssertEqual(assembler.retained, LinkAssemblies.piece)
        assembler.expire(now: time.addingTimeInterval(60))
        XCTAssertEqual(assembler.retained, 0)
        for id in 1...16 {
            XCTAssertNil(try assembler.consume(LinkAssemblies.split(source, id: UInt64(id))[0]))
        }
        XCTAssertThrowsError(try assembler.consume(a[0]))
        XCTAssertThrowsError(try assembler.consume(LinkProto.number(3, 257)))
    }

    func testUnicodeAndControlRecords() throws {
        var lines = LinkLines(limit: 50)
        let sample = Data("さかな\n海\n朝".utf8)
        XCTAssertTrue(try lines.read(sample.prefix(1)).isEmpty)
        XCTAssertEqual(try lines.read(sample.dropFirst(), final: true).map { String(decoding: $0, as: UTF8.self) },
                       ["さかな", "海", "朝"])
        XCTAssertThrowsError(try lines.read(Data(count: 51)))
        let record = try LinkRecords.encode(["text": "鈴"])
        var control = LinkRecords()
        XCTAssertTrue(try control.read(record.prefix(2)).isEmpty)
        var rest = Data(record.dropFirst(2))
        rest.append(Data(count: 4))
        rest.append(Data([1, 0, 0, 0, 0]))
        rest.append(record)
        XCTAssertEqual(try control.read(rest).compactMap { $0["text"] as? String }, ["鈴", "鈴"])
        XCTAssertThrowsError(try control.read(Data([1, 0, 64, 0])))
        XCTAssertThrowsError(try LinkRecords.encode(["x": String(repeating: "x", count: 262_144)]))
    }
}
