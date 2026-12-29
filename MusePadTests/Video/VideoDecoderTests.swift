#if canImport(VideoToolbox) && canImport(CoreImage)
import XCTest
@testable import MusePad

final class VideoDecoderTests: XCTestCase {
    /// A synthetic baseline IDR containing 300 independent I_PCM macroblocks
    /// with constant chroma. The test requires no account, file or camera.
    private func sample(angle: UInt16 = 0) -> VideoAccessUnit {
        var nal = Data([0x65, 0xb8, 0x4a])
        for i in 0..<300 {
            nal.append(contentsOf: [13, 0])
            nal.append(Data(repeating: UInt8(64 + i % 64), count: 256))
            nal.append(Data(repeating: 128, count: 128))
        }
        nal.append(128)
        var data = Data()
        data.videoAppend(UInt32(nal.count))
        data.append(nal)
        return VideoAccessUnit(time: 0, idr: true,
            sequenceSet: Data([0x67, 66, 192, 30, 218, 5, 7, 228]), pictureSet: Data([0x68, 206, 60, 128]),
            orientation: VideoOrientation(counterclockwise: angle), sample: data)
    }

    func testNativeBaselineDecodeAndOrientation() throws {
        XCTAssertTrue(VideoDecoder.available())
        let native = VideoDecoder()
        let frame = try native.image(sample())
        XCTAssertEqual(frame.width, 320)
        XCTAssertEqual(frame.height, 240)
        native.reset()
        let rotated = try native.image(sample(angle: 16_384))
        XCTAssertEqual(rotated.width, 240)
        XCTAssertEqual(rotated.height, 320)
    }

    func testNewDecoderWillNotStartOnDependentPicture() {
        let full = sample()
        let dependent = VideoAccessUnit(time: 3_000, idr: false, sequenceSet: full.sequenceSet,
            pictureSet: full.pictureSet, orientation: full.orientation, sample: full.sample)
        XCTAssertThrowsError(try VideoDecoder().image(dependent))
    }
}
#endif
