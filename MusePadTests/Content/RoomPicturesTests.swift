#if os(iOS)
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import MusePad

final class RoomPicturesTests: XCTestCase {
    private func png() throws -> Data {
        let bytes = NSMutableData()
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 320, height: 160, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(red: 0.2, green: 0.42, blue: 0.38, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 320, height: 160))
        let output = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        return bytes as Data
    }

    func testStillFormatAndDisguisedMovie() async throws {
        let data = try png()
        let image = try await RoomPictures.inspectImage(data, ext: "png", panorama: true)
        XCTAssertEqual(image.pixels?.width, 320)
        do {
            _ = try await RoomPictures.inspectImage(data, ext: "jpeg", panorama: false)
            XCTFail("Rejected input should retain its type")
        } catch is RoomFailure { }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        do {
            _ = try await RoomPictures.inspectVideo(url, bytes: data, id: UUID())
            XCTFail("A renamed still should not play")
        } catch is RoomFailure { }
    }

    private func writeMovie(at url: URL, moving: Bool) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 160]
        let lane = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let buffers = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: lane,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                         kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 160])
        guard writer.canAdd(lane) else { throw XCTSkip("H.264 encoder unavailable") }
        writer.add(lane)
        guard writer.startWriting() else { throw XCTSkip("Simulator could not start an H.264 encoder") }
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(buffers.pixelBufferPool)
        for index in 0..<15 {
            let deadline = Date().addingTimeInterval(3)
            while !lane.isReadyForMoreMediaData && Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard lane.isReadyForMoreMediaData else { writer.cancelWriting(); throw RoomFailure("Encoder stopped") }
            var output: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output), kCVReturnSuccess)
            let buffer = try XCTUnwrap(output)
            CVPixelBufferLockBaseAddress(buffer, [])
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt32.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer) / 4
            let center = moving ? index * 16 + 32 : 160
            for y in 0..<160 {
                for x in 0..<320 {
                    bytes[y * stride + x] = abs(x - center) < 21 && abs(y - 80) < 20 ? 0xffffffff : 0xff154131
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(buffers.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 15)))
        }
        lane.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    func testRealMotionAndFrozenMovie() async throws {
        for moving in [true, false] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
            defer { try? FileManager.default.removeItem(at: url) }
            try await writeMovie(at: url, moving: moving)
            let data = try Data(contentsOf: url)
            do {
                let movie = try await RoomPictures.inspectVideo(url, bytes: data, id: UUID())
                XCTAssertTrue(moving)
                XCTAssertEqual(movie.pixels?.height, 160)
                let silent = try await RoomPictures.silentTrack(url)
                let audio = try await silent.loadTracks(withMediaType: .audio)
                XCTAssertTrue(audio.isEmpty)
            } catch let error as RoomFailure {
                XCTAssertFalse(moving)
                XCTAssertEqual(error.reason, "Movie has no visible motion")
            }
        }
    }
}
#endif
