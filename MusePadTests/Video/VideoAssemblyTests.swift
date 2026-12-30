import XCTest
@testable import MusePad

final class VideoAssemblyTests: XCTestCase {
    // Minimal synthetic slice headers. Native decoder tests use a complete
    // synthetic I_PCM frame in VideoDecoderTests.
    private let sps = Data([0x67, 66, 0, 31, 0x80])
    private let pps = Data([0x68, 0xc0])
    private let idr = Data([0x65, 0xb8, 123, 89])
    private let predicted = Data([0x41, 0xe0, 7])

    private func packet(_ seq: UInt16, _ time: UInt32, _ data: Data, marker: Bool = true) throws -> VideoRTP {
        var envelope = Data([128, marker ? 255 : 127])
        envelope.videoAppend(seq)
        envelope.videoAppend(time)
        envelope.videoAppend(UInt32(201))
        envelope.append(data)
        return try XCTUnwrap(VideoRTP(envelope))
    }

    private func aggregate(_ nals: [Data]) -> Data {
        var result = Data([0x78])
        for nal in nals {
            result.videoAppend(UInt16(nal.count))
            result.append(nal)
        }
        return result
    }

    func testFragmentedIDRAcrossWrapAndChangingParameters() throws {
        var assembly = VideoAssembly()
        let setup = aggregate([sps, pps])
        let headers = try assembly.add(packet(65_534, 8, setup, marker: false))
        XCTAssertTrue(headers.accepted)
        XCTAssertNil(headers.unit)
        let first = try packet(65_535, 8, Data([0x7c, 0x85, 0xb8]), marker: false)
        XCTAssertNil(assembly.add(first).unit)
        let last = try packet(0, 8, Data([0x7c, 0x45, 123, 89]))
        let frame = try XCTUnwrap(assembly.add(last).unit)
        XCTAssertEqual(frame.sample, Data([0, 0, 0, 4]) + idr)
        XCTAssertTrue(frame.idr)
        XCTAssertFalse(assembly.needsIDR)
        XCTAssertFalse(assembly.add(last).accepted)
        let next = try XCTUnwrap(assembly.add(packet(1, 3008, predicted)).unit)
        XCTAssertFalse(next.idr)
        var replacement = sps
        replacement[3] = 32
        let changed = aggregate([replacement, predicted])
        XCTAssertTrue(try assembly.add(packet(2, 6008, changed)).requestPicture)
        let refresh = try XCTUnwrap(assembly.add(packet(3, 9008, idr)).unit)
        XCTAssertEqual(refresh.sequenceSet, replacement)
        XCTAssertEqual(refresh.pictureSet, pps)
    }

    func testEmptyFUABodiesStillCarrySequenceAndNALIdentity() throws {
        for bodies in [
            [Data([0xb8]), Data(), Data([123, 89])],
            [Data(), Data([0xb8, 123, 89]), Data()]
        ] {
            var assembly = VideoAssembly()
            let setup = try packet(65_533, 40, aggregate([sps, pps]), marker: false)
            XCTAssertTrue(assembly.add(setup).accepted)
            let start = try packet(65_534, 40, Data([0x7c, 0x85]) + bodies[0], marker: false)
            let part = try packet(65_535, 40, Data([0x7c, 0x05]) + bodies[1], marker: false)
            let end = try packet(0, 40, Data([0x7c, 0x45]) + bodies[2])
            for fragment in [start, part] {
                let result = assembly.add(fragment)
                XCTAssertTrue(result.accepted)
                XCTAssertFalse(result.requestPicture)
                XCTAssertNil(result.unit)
            }
            let complete = assembly.add(end)
            XCTAssertTrue(complete.accepted)
            XCTAssertFalse(complete.requestPicture)
            XCTAssertEqual(complete.unit?.sample, Data([0, 0, 0, 4]) + idr)
            XCTAssertFalse(assembly.needsIDR)
            XCTAssertNotNil(try assembly.add(packet(1, 3_040, predicted)).unit)
        }
    }

    func testEmptyFUADoesNotConcealGapTruncationOrHeaderMismatch() throws {
        for middle in [
            try packet(4, 12, Data([0x7c, 0x05]), marker: false), // actual sequence gap
            try packet(3, 12, Data([0x7c]), marker: false),       // no FU header
            try packet(3, 12, Data([0x7c, 0x01]), marker: false), // different type
            try packet(3, 12, Data([0x3c, 0x05]), marker: false), // different NRI
            try packet(3, 12, Data([0x7c, 0x05])),                // premature marker
            try packet(3, 13, Data([0x7c, 0x05]), marker: false)  // changed timestamp
        ] {
            var assembly = VideoAssembly()
            XCTAssertNotNil(try assembly.add(packet(1, 11, aggregate([sps, pps, idr]))).unit)
            let start = try packet(2, 12, Data([0x7c, 0x85, 0xb8]), marker: false)
            XCTAssertTrue(assembly.add(start).accepted)
            let invalid = assembly.add(middle)
            XCTAssertFalse(invalid.accepted)
            XCTAssertTrue(invalid.requestPicture)
            XCTAssertTrue(assembly.needsIDR)
            let n = middle.sequence + 1
            XCTAssertNil(try assembly.add(packet(n, 12, Data([0x7c, 0x45, 123, 89]))).unit)
            XCTAssertNil(try assembly.add(packet(n + 1, 14, predicted)).unit)
            XCTAssertNotNil(try assembly.add(packet(n + 2, 15, idr)).unit)
        }
    }

    func testLossPoisonsUnitAndPreventsDependentDecodeUntilIDR() throws {
        var assembly = VideoAssembly()
        XCTAssertNil(try assembly.add(packet(1, 1, aggregate([sps, pps, predicted]))).unit)
        XCTAssertNotNil(try assembly.add(packet(2, 2, idr)).unit)
        let first = try packet(3, 3, Data([0x7c, 0x85, 0xb8]), marker: false)
        _ = assembly.add(first)
        let lost = try assembly.add(packet(5, 3, Data([0x7c, 0x45, 4])))
        XCTAssertTrue(lost.requestPicture && !lost.accepted)
        XCTAssertNil(try assembly.add(packet(6, 3, idr)).unit)
        XCTAssertNil(try assembly.add(packet(7, 4, predicted)).unit)
        XCTAssertNotNil(try assembly.add(packet(8, 5, idr)).unit)
        _ = try assembly.add(packet(9, 6, predicted, marker: false))
        let missingMarker = try assembly.add(packet(10, 7, predicted))
        XCTAssertNil(missingMarker.unit)
        XCTAssertTrue(missingMarker.requestPicture)
    }

    func testMalformedAndInterruptedAggregateCannotInstallParameters() throws {
        var assembly = VideoAssembly()
        let truncated = aggregate([sps, pps]) + Data([0, 20, 7])
        XCTAssertFalse(try assembly.add(packet(1, 1, truncated)).accepted)
        XCTAssertNil(try assembly.add(packet(2, 2, idr)).unit)
        let malformed = [
            Data([0x7c, 0xc5, 1]), Data([0x7c, 0x45, 1]), Data([0x7c, 0x85, 1]),
            Data([0x7c, 0x85]), Data([0x78, 0, 0]), Data([0xff, 1, 2]),
            aggregate([Data([0x78])]), aggregate(Array(repeating: Data([9, 1]), count: 257))
        ]
        for (i, payload) in malformed.enumerated() {
            let result = try assembly.add(packet(UInt16(i + 3), UInt32(i + 3), payload))
            XCTAssertFalse(result.accepted)
            XCTAssertTrue(result.requestPicture)
        }
    }

    func testAccessUnitSizeCapAndMultiSlice() throws {
        var assembly = VideoAssembly()
        let body = Data(repeating: 7, count: 60_000)
        for n in 0..<35 {
            var part = Data([0x7c, n == 0 ? 0x85 : 0x05])
            part.append(body)
            let result = try assembly.add(packet(UInt16(n), 1, part, marker: false))
            XCTAssertEqual(result.accepted, n < 34)
        }
        let many = aggregate([sps, pps, idr, idr])
        let image = try XCTUnwrap(assembly.add(packet(35, 2, many)).unit)
        XCTAssertEqual(image.sample.count, 16)
        XCTAssertEqual(image.sample.video32(8), 4)
    }

    func testDisplayOrientationIsCarriedUntilCancelled() throws {
        var assembly = VideoAssembly()
        let rotation = Data([6, 47, 3, 0x48, 0, 0x10, 0x80])
        let start = aggregate([sps, pps, rotation, idr])
        let frame = try XCTUnwrap(assembly.add(packet(0, 17, start)).unit)
        XCTAssertTrue(frame.orientation.flipX)
        XCTAssertEqual(frame.orientation.counterclockwise, 16_384)
        XCTAssertEqual(try assembly.add(packet(1, 18, predicted)).unit?.orientation, frame.orientation)
        let cancel = aggregate([Data([6, 47, 1, 0x80, 0x80]), predicted])
        XCTAssertEqual(try assembly.add(packet(2, 19, cancel)).unit?.orientation, VideoOrientation())
    }
}

extension VideoAssemblyTests {
    func testMissingTailDoesNotContaminateTheNextPictureAcrossTimestampWrap() throws {
        var stream = VideoAssembly()
        _ = try stream.add(packet(1, .max - 1, aggregate([sps, pps, idr])))
        let start = try packet(2, .max, Data([0x7c, 0x85, 0xb8, 0x91]), marker: false)
        XCTAssertTrue(stream.add(start).accepted)
        let invalid = try stream.add(packet(4, 0, predicted))
        XCTAssertTrue(invalid.requestPicture)
        XCTAssertNil(invalid.unit)
        let late = try stream.add(packet(3, .max, Data([0x7c, 0x45, 0x32])))
        XCTAssertFalse(late.accepted)
        XCTAssertNil(try stream.add(packet(5, 1, predicted)).unit)
        let recovered = try XCTUnwrap(stream.add(packet(6, 2, idr)).unit)
        XCTAssertEqual(recovered.sample, Data([0, 0, 0, 4]) + idr)
        XCTAssertFalse(stream.needsIDR)
    }
}
