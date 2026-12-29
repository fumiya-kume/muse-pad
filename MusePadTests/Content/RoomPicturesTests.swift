#if os(iOS)
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import MusePad

final class RoomPicturesTests: XCTestCase {
    /// The encoder owns files under a per-test inbox. Keep both source clips
    /// through all asynchronous AV reads, then tear down the directory once.
    private func inbox() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.removeItem(at: folder)
            }
        }
        return folder
    }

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
        let url = try inbox().appendingPathComponent("disguised.mp4")
        try data.write(to: url)
        do {
            _ = try await RoomPictures.inspectVideo(url, bytes: data, id: UUID())
            XCTFail("A renamed still should not play")
        } catch is RoomFailure { }
    }

    private func writeMovie(at url: URL, moving: Bool) async throws -> Data {
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        defer { if writer.status == .writing { writer.cancelWriting() } }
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
            guard buffers.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 15)) else {
                throw RoomFailure("Test H.264 writer rejected a frame")
            }
        }
        writer.endSession(atSourceTime: CMTime(value: 15, timescale: 15))
        lane.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed, FileManager.default.fileExists(atPath: url.path) else {
            throw RoomFailure("Test H.264 writer did not finalize its output")
        }
        let bytes = try Data(contentsOf: url)
        XCTAssertTrue(bytes.dropFirst(4).prefix(4).elementsEqual("ftyp".utf8))
        return bytes
    }

    @MainActor
    func testSceneCommandsWithInstalledPictureAndMovie() async throws {
        let fixture = RoomFixture()
        defer { fixture.close() }
        let url = try inbox().appendingPathComponent("gesture.mp4")
        fixture.source["interior.png"] = try png()
        let background: RoomCommand.Object = ["path": "interior.png"]
        let night = try await fixture.command(.background, ["path": "interior.png", "time": "night"])
        XCTAssertEqual(night["kind"] as? String, "image")
        XCTAssertTrue(fixture.bus.customScene)
        XCTAssertTrue(fixture.model.library.day == nil && fixture.model.library.night != nil)
        let day = try await fixture.command(.background, background)
        XCTAssertEqual(day["shown_now"] as? Bool, true)
        XCTAssertNil(fixture.model.library.night)
        let saved = try XCTUnwrap(fixture.model.library.day)
        fixture.source["invalid.mp4"] = fixture.source["interior.png"]
        do {
            _ = try await fixture.command(.background, ["path": "invalid.mp4"])
            XCTFail("Rejected media must never become the background")
        } catch is RoomFailure {}
        XCTAssertEqual(fixture.model.library.day, saved)
        let gesture = try await writeMovie(at: url, moving: true)
        fixture.source["gesture.mp4"] = gesture
        let add = try await fixture.command(.add, ["name": "working", "path": "gesture.mp4"])
        XCTAssertEqual(add["saved"] as? String, "think")
        let inventory = try await fixture.command(.inventory)
        XCTAssertEqual(inventory["actions"] as? [String], ["think"])
        let response = try await fixture.command(.play, ["name": "thinking"])
        XCTAssertEqual(response["plays"] as? String, "once")
        XCTAssertGreaterThan(response["seconds"] as? Double ?? 0, 0)
        let first = try XCTUnwrap(fixture.model.shot)
        let epoch = fixture.model.epoch
        var next = fixture.bus.conditions
        next.phase = .think
        fixture.bus.update(next)
        XCTAssertEqual(fixture.model.shot, first)
        _ = try await fixture.command(.play, ["name": "think"])
        let second = try XCTUnwrap(fixture.model.shot)
        XCTAssertNotEqual(first.id, second.id)
        fixture.model.sceneEnded(first.asset, request: first.id, epoch: epoch, success: true)
        XCTAssertEqual(fixture.model.shot, second)
        fixture.model.sceneEnded(second.asset, request: second.id, epoch: epoch, success: true)
        XCTAssertNil(fixture.model.shot)
        XCTAssertEqual(fixture.model.library.loop(phase: fixture.bus.conditions.phase, dark: false), second.asset)
        let clear = try await fixture.command(.clear)
        XCTAssertEqual(clear["scene"] as? String, "avatar")
        XCTAssertFalse(fixture.bus.customScene)
        XCTAssertEqual(fixture.model.library.actions.count, 1)
        let remove = try await fixture.command(.forget, ["name": "think"])
        XCTAssertEqual(remove["removed"] as? Bool, true)
        XCTAssertTrue(fixture.model.library.actions.isEmpty)
    }

    @MainActor
    func testRealMotionAndFrozenMovie() async throws {
        let folder = try inbox()
        let moving = folder.appendingPathComponent("moving.mp4")
        let frozen = folder.appendingPathComponent("frozen.mp4")
        let motionBytes = try await writeMovie(at: moving, moving: true)
        let frozenBytes = try await writeMovie(at: frozen, moving: false)
        XCTAssertNotEqual(motionBytes, frozenBytes)

        // Exercise the same bounded copy and inspection as a Files import. AV
        // validation and playback only see the archive's own private copies.
        let fixture = RoomFixture(local: true)
        defer { fixture.close() }
        let archive = try XCTUnwrap(fixture.model.archive)
        let accepted = try await fixture.model.receive(.day, source: .picker(moving))
        XCTAssertEqual(accepted.kind, .video)
        XCTAssertEqual(accepted.pixels?.width, 320)
        XCTAssertEqual(accepted.pixels?.height, 160)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(accepted.duration), 0.5)
        let installed = archive.file(accepted)
        XCTAssertNotEqual(installed, moving)
        XCTAssertEqual(try Data(contentsOf: installed), motionBytes)

        do {
            _ = try await fixture.model.receive(.day, source: .picker(frozen))
            XCTFail("A stationary video must not replace the installed room")
        } catch let error as RoomFailure {
            XCTAssertEqual(error.reason, "Movie has no visible motion")
        }
        XCTAssertEqual(fixture.model.library.day, accepted)
        XCTAssertEqual(try Data(contentsOf: moving), motionBytes)
        XCTAssertEqual(try Data(contentsOf: frozen), frozenBytes)
        XCTAssertEqual(try Data(contentsOf: installed), motionBytes)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
        XCTAssertEqual(remaining.filter { $0.hasSuffix(".mp4") }, [installed.lastPathComponent])

        let silent = try await RoomPictures.silentTrack(installed)
        let video = try await silent.loadTracks(withMediaType: .video)
        let audio = try await silent.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1)
        XCTAssertTrue(audio.isEmpty)
    }
}
#endif
