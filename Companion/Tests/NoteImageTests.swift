import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import MusePadPhone

final class NoteImageTests: XCTestCase {
    private var temporaryImage: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
    }

    func testTransferThumbnailAppliesOrientationAndBoundsTheLongEdge() throws {
        let file = temporaryImage
        defer { try? FileManager.default.removeItem(at: file) }
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 3200, height: 320,
                                             bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        bitmap.setFillColor(red: 0.4, green: 0.2, blue: 0.8, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 3200, height: 320))
        let image = try XCTUnwrap(bitmap.makeImage())
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(
            file as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let fields = [kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue]
        CGImageDestinationAddImage(writer, image, fields as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))

        let thumbnail = try NoteImage.decodeThumbnail(from: file)
        XCTAssertGreaterThan(thumbnail.width, 0)
        XCTAssertGreaterThan(thumbnail.height, thumbnail.width)
        XCTAssertLessThanOrEqual(thumbnail.height, 2400)
        XCTAssertEqual(Double(thumbnail.height) / Double(thumbnail.width), 10, accuracy: 0.1)
    }

    func testEmptyOversizeAndMalformedFilesAreRejectedBeforeRecognition() throws {
        let empty = temporaryImage, malformed = temporaryImage, oversized = temporaryImage
        defer {
            for file in [empty, malformed, oversized] { try? FileManager.default.removeItem(at: file) }
        }
        try Data().write(to: empty)
        XCTAssertThrowsError(try NoteImage.decodeThumbnail(from: empty)) {
            XCTAssertEqual($0 as? CompanionNoteInput.Problem, .largeImage)
        }
        try Data([0x01, 0x02, 0x03]).write(to: malformed)
        XCTAssertThrowsError(try NoteImage.decodeThumbnail(from: malformed)) {
            XCTAssertEqual($0 as? CompanionNoteInput.Problem, .unreadableImage)
        }
        try Data().write(to: oversized)
        let handle = try FileHandle(forWritingTo: oversized)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 33_554_433)
        XCTAssertThrowsError(try NoteImage.decodeThumbnail(from: oversized)) {
            XCTAssertEqual($0 as? CompanionNoteInput.Problem, .largeImage)
        }
    }

    func testImageLimitsGuardEachDimensionBeforeMultiplication() {
        XCTAssertNoThrow(try NoteImage.validateDimensions(width: 10_000, height: 8_000))
        XCTAssertNoThrow(try NoteImage.validateDimensions(width: 1, height: 32_768))
        for (width, height) in [(0, 1), (1, 0), (32_769, 1), (1, 32_769),
                                (10_000, 8_001), (Int.max, Int.max)] {
            XCTAssertThrowsError(try NoteImage.validateDimensions(width: width, height: height)) {
                XCTAssertEqual($0 as? CompanionNoteInput.Problem, .largeImage)
            }
        }
    }

    func testCancelledTransferStopsBeforeAccessingTheTemporaryFile() async throws {
        let absent = temporaryImage
        let operation = Task { () throws -> Void in
            withUnsafeCurrentTask { task in
                if let task { task.cancel() }
            }
            _ = try NoteImage.decodeThumbnail(from: absent)
        }
        do {
            try await operation.value
            XCTFail("A cancelled transfer should stop immediately.")
        } catch is CancellationError {}
    }
}
