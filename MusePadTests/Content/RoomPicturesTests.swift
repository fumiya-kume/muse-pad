#if os(iOS)
import AVFoundation
import Dispatch
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import MusePad

final class RoomPicturesTests: XCTestCase {
    /// An encoder workspace, a Files source, and the app's archive are separate.
    /// The support directory keeps the test inbox out of the disposable tmp tree.
    private func inbox() throws -> URL {
        let manager = FileManager.default
        let support = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                      appropriateFor: nil, create: true)
        let folder = support.appendingPathComponent("PictureTest-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false,
                                    attributes: [.protectionKey: FileProtectionType.complete])
        addTeardownBlock { try Self.removeAndVerify(folder) }
        var options = URLResourceValues()
        options.isExcludedFromBackup = true
        var directory = folder
        try directory.setResourceValues(options)
        return folder
    }

    private static func removeAndVerify(_ directory: URL) throws {
        let manager = FileManager.default
        do {
            try manager.removeItem(at: directory)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // A concurrent cleanup can finish first. A successful parent
            // listing below must prove absence, including in this case.
        }
        let siblings = try manager.contentsOfDirectory(atPath: directory.deletingLastPathComponent().path)
        guard !siblings.contains(directory.lastPathComponent) else {
            throw RoomFailure("Picture test directory is still present after cleanup")
        }
    }

    func testInboxCleanupRequiresConfirmedAbsenceAndPreservesSiblings() throws {
        let folder = try inbox()
        let child = folder.appendingPathComponent("owned", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let control = folder.appendingPathComponent("kept")
        let data = Data([4, 5, 6])
        try data.write(to: control, options: [.atomic, .completeFileProtection])
        try data.write(to: child.appendingPathComponent("own"), options: [.atomic, .completeFileProtection])
        try Self.removeAndVerify(child)
        try Self.removeAndVerify(child)
        XCTAssertThrowsError(try Self.removeAndVerify(child.appendingPathComponent("no-readable-parent")))
        XCTAssertEqual(try Data(contentsOf: control), data)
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
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        do {
            _ = try await RoomPictures.inspectVideo(url, bytes: data, id: UUID())
            XCTFail("A renamed still should not play")
        } catch is RoomFailure { }
    }

    private func writeMovie(at url: URL, moving: Bool) async throws -> Data {
        let work = url.deletingLastPathComponent().appendingPathComponent("encoded-" + UUID().uuidString + ".mp4")
        try await SyntheticMovie(url: work, moving: moving).write()
        let bytes = try Data(contentsOf: work)
        XCTAssertTrue(bytes.dropFirst(4).prefix(4).elementsEqual("ftyp".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try bytes.write(to: url, options: [.atomic, .completeFileProtection])
        XCTAssertEqual(try Data(contentsOf: url), bytes)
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
        XCTAssertEqual(try Data(contentsOf: url), gesture)
        let archive = try XCTUnwrap(fixture.model.archive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.file(second.asset).path))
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
        let source = RoomPictures.movie(installed)
        let tracks = try await source.loadTracks(withMediaType: .video)
        let lane = try XCTUnwrap(tracks.first)
        let formats = try await lane.load(.formatDescriptions)
        XCTAssertFalse(formats.isEmpty)
        XCTAssertTrue(formats.allSatisfy { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264 })
        XCTAssertTrue(audio.isEmpty)
    }
}

/// One second of original H.264 test material. AVFoundation asks for frames on
/// a single serial queue. The writer, readiness callback and watchdog never
/// mutate state from different queues, even when a finish callback arrives late.
private final class SyntheticMovie: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MusePadTests.picture.encoder", qos: .userInitiated)
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let moving: Bool
    private let count = 15
    private var next = 0
    private var finishing = false
    private var continuation: CheckedContinuation<Void, Error>?
    private var deadline = DispatchTime.now()

    init(url: URL, moving: Bool) throws {
        self.moving = moving
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let compression: [String: Any] = [AVVideoAllowFrameReorderingKey: false, AVVideoMaxKeyFrameIntervalKey: 1]
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 160,
            AVVideoCompressionPropertiesKey: compression
        ]
        let track = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        track.expectsMediaDataInRealTime = false
        input = track
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: track,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                         kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 160])
    }

    func write() async throws {
        defer { withExtendedLifetime(self) {} }
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
            queue.async {
                self.continuation = result
                guard self.writer.canAdd(self.input) else { self.fail("cannot add track"); return }
                self.writer.add(self.input)
                guard self.writer.startWriting() else { self.fail("start failed"); return }
                self.writer.startSession(atSourceTime: .zero)
                self.deadline = .now() + .seconds(60)
                self.checkProgress()
                self.input.requestMediaDataWhenReady(on: self.queue) { [weak self] in self?.appendReadyFrames() }
            }
        }
    }

    private func checkProgress() {
        queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
            guard let self, self.continuation != nil else { return }
            if self.writer.status == .failed || self.writer.status == .cancelled {
                self.fail("writer terminated")
            } else if DispatchTime.now() >= self.deadline {
                self.fail("no progress for 60 seconds")
            } else {
                self.checkProgress()
            }
        }
    }

    private func appendReadyFrames() {
        guard continuation != nil, !finishing else { return }
        guard writer.status == .writing else { fail("unexpected writer state"); return }
        while next < count && input.isReadyForMoreMediaData {
            guard let pool = adaptor.pixelBufferPool else { fail("pixel pool unavailable"); return }
            var output: CVPixelBuffer?
            let allocation = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output)
            guard allocation == kCVReturnSuccess, let buffer = output else {
                fail("pixel allocation \(allocation)")
                return
            }
            guard draw(buffer) else { fail("pixel buffer unavailable"); return }
            let stamp = CMTime(value: Int64(next), timescale: 15)
            guard adaptor.append(buffer, withPresentationTime: stamp) else { fail("frame rejected"); return }
            next += 1
            deadline = .now() + .seconds(60)
        }
        guard next == count else { return }
        finishing = true
        writer.endSession(atSourceTime: CMTime(value: Int64(count), timescale: 15))
        input.markAsFinished()
        writer.finishWriting { [weak self] in
            self?.queue.async { [weak self] in
                guard let self, let result = self.continuation else { return }
                guard self.writer.status == .completed else { self.fail("finalization failed"); return }
                self.continuation = nil
                result.resume(returning: ())
            }
        }
    }

    private func draw(_ buffer: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetWidth(buffer) == 320, CVPixelBufferGetHeight(buffer) == 160,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetBytesPerRow(buffer) >= 320 * 4,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
        guard let bytes = CVPixelBufferGetBaseAddress(buffer) else {
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return false
        }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let center = moving ? next * 16 + 32 : 160
        for y in 0..<160 {
            let row = bytes.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
            row.initialize(repeating: 0xff154131, count: 320)
            if abs(y - 80) < 20 {
                row.advanced(by: center - 20).update(repeating: 0xffffffff, count: 41)
            }
        }
        return CVPixelBufferUnlockBaseAddress(buffer, []) == kCVReturnSuccess
    }

    private func fail(_ reason: String) {
        guard let result = continuation else { return }
        continuation = nil
        let phase = finishing ? "finishing" : "writing"
        let variant = moving ? "motion" : "frozen"
        let status = writer.status
        let detail = writer.error.map { error -> String in
            let failure = error as NSError
            return " \(failure.domain) \(failure.code)"
        } ?? ""
        if status == .writing { writer.cancelWriting() }
        result.resume(throwing: RoomFailure(
            "H.264 \(variant), \(phase) \(next)/\(count), status \(status.rawValue): \(reason)\(detail)"
        ))
    }
}
#endif
