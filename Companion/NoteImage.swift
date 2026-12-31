#if os(iOS)
import CoreGraphics
import CoreTransferable
import Foundation
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import Vision

/// Read the system-provided temporary file only inside its transfer callback.
/// Neither the URL, the image metadata nor a full-size bitmap is retained.
struct NoteImage: Transferable {
    private let thumbnail: CGImage

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            NoteImage(thumbnail: try decodeThumbnail(from: received.file))
        }
    }

    static func validateDimensions(width: Int, height: Int) throws {
        guard (1...32_768).contains(width), (1...32_768).contains(height),
              width * height <= 80_000_000 else { throw CompanionNoteInput.Problem.largeImage }
    }

    static func decodeThumbnail(from file: URL) throws -> CGImage {
        try Task.checkCancellation()
        let byteCount = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let byteCount, (1...33_554_432).contains(byteCount) else {
            throw CompanionNoteInput.Problem.largeImage
        }
        let hints = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(file as CFURL, hints),
              let fields = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = fields[kCGImagePropertyPixelWidth] as? Int,
              let height = fields[kCGImagePropertyPixelHeight] as? Int else {
            throw CompanionNoteInput.Problem.unreadableImage
        }
        try validateDimensions(width: width, height: height)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2400
        ]
        try Task.checkCancellation()
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw CompanionNoteInput.Problem.unreadableImage
        }
        return thumbnail
    }

    /// This nonisolated async function runs outside the UI actor. Cancel
    /// in-progress recognition when the user stops or permission changes.
    static func read(_ item: PhotosPickerItem) async throws -> [String] {
        guard let image = try await item.loadTransferable(type: NoteImage.self) else {
            throw CompanionNoteInput.Problem.unreadableImage
        }
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = false
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try VNImageRequestHandler(cgImage: image.thumbnail, options: [:]).perform([request])
            try Task.checkCancellation()
            let observations = request.results ?? []
            guard observations.count <= CompanionNoteInput.maximumLines else {
                throw CompanionNoteInput.Problem.tooMuchText
            }
            return observations.compactMap { $0.topCandidates(1).first?.string }
        } onCancel: {
            request.cancel()
        }
    }
}
#endif
