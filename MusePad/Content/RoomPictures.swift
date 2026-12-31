#if os(iOS)
import Foundation
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import CoreGraphics

/// Author-supplied pictures and local movies are verified before any index commit.
/// Playback receives only the video track, even when a source also contains audio.
enum RoomPictures {
    private static func canvas(_ data: Data) throws -> SpacePixels? {
        // A small first animation frame may sit on a much larger canvas.
        if data.count >= 10, data.starts(with: "GIF87a".utf8) || data.starts(with: "GIF89a".utf8) {
            let size = Array(data.dropFirst(6).prefix(4))
            return try SpacePixels(Int(size[0]) + 256 * Int(size[1]), Int(size[2]) + 256 * Int(size[3]),
                                   panorama: false)
        }
        if data.count >= 30, data.starts(with: "RIFF".utf8),
           data.dropFirst(8).starts(with: "WEBPVP8X".utf8) {
            func side(_ offset: Int) -> Int {
                1 + data.dropFirst(offset).prefix(3).reversed().reduce(0) { $0 << 8 | Int($1) }
            }
            return try SpacePixels(side(24), side(27), panorama: false)
        }
        return nil
    }

    private static func source(_ data: Data) throws -> CGImageSource {
        // Check the fixed PNG header first. ImageIO can decline extremely
        // long rows before making metadata available to the caller.
        if data.count >= 24,
           data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82]) {
            func number(_ offset: Int) -> Int {
                data.dropFirst(offset).prefix(4).reduce(0) { $0 << 8 | Int($1) }
            }
            _ = try SpacePixels(number(16), number(20), panorama: false)
        }
        _ = try canvas(data)
        guard let source = CGImageSourceCreateWithData(data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0, CGImageSourceGetStatus(source) == .statusComplete
        else { throw SpaceInput.unsupported }
        return source
    }

    private static func dimensions(_ source: CGImageSource, panorama: Bool) throws -> SpacePixels {
        guard let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int,
              let h = info[kCGImagePropertyPixelHeight] as? Int else { throw SpaceInput.unsupported }
        let rotated = (5...8).contains(info[kCGImagePropertyOrientation] as? Int ?? 1)
        return try SpacePixels(rotated ? h : w, rotated ? w : h, panorama: panorama)
    }

    static func inspectSiteImages(_ files: [String: Data]) throws {
        _ = try widgetFiles(files, maximum: nil)
    }

    private static func widgetPixels(_ data: Data, ext: String) throws -> SpacePixels? {
        // A raster signature still requires checking under a misleading file
        // name. A standalone SVG has no bitmap pixel grid of its own.
        guard ext == "gif" || SpaceInput.imageFormats.contains(ext) ||
                data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) ||
                data.starts(with: [255, 216, 255]) || data.starts(with: "GIF87a".utf8) ||
                data.starts(with: "GIF89a".utf8) ||
                (data.starts(with: "RIFF".utf8) && data.dropFirst(8).starts(with: "WEBP".utf8)) else {
            return nil
        }
        return try autoreleasepool {
            let first = try dimensions(source(data), panorama: false)
            if let full = try canvas(data), max(full.width, full.height) > max(first.width, first.height) {
                return full
            }
            return first
        }
    }

    /// All author bytes remain in the archive. Move static inline pictures
    /// into the same virtual directory as ZIP pictures for metadata checks and
    /// rendering. A data refresh never sees these temporary display resources.
    static func widgetFiles(_ input: [String: Data], maximum: Int?) throws -> [String: Data] {
        var files = input
        var pictures = [String: SpacePixels]()
        var inline = [String: [Data: String]]()
        for (name, bytes) in input {
            try Task.checkCancellation()
            let ext = (name as NSString).pathExtension.lowercased()
            if let pixels = try widgetPixels(bytes, ext: ext) {
                pictures[name] = pixels
                continue
            }
            guard ["html", "htm", "css", "js", "mjs", "json", "svg"].contains(ext) else { continue }
            let document = try WidgetInlineImage.map(bytes) { image, kind in
                try Task.checkCancellation()
                if let path = inline[kind]?[image] { return maximum == nil ? nil : "/" + path }
                let pixels = try widgetPixels(image, ext: kind)
                guard maximum != nil else { return nil }
                var path = UUID().uuidString + "." + kind
                while files[path] != nil { path = UUID().uuidString + "." + kind }
                inline[kind, default: [:]][image] = path
                pictures[path] = pixels
                files[path] = image
                return "/" + path
            }
            if maximum != nil { files[name] = document }
        }
        guard let maximum else { return input }

        // Bound the combined pixel cost as well as each edge. A page of tiny
        // icons keeps its native resolution. A gallery of large photos cannot
        // require one 4096-by-4096 buffer per file at the same time.
        var edge = min(SpacePixels.displayLimit, max(1, maximum))
        let budget = SpacePixels.displayLimit * SpacePixels.displayLimit
        while edge > 1 && pictures.values.reduce(0, {
            $0 + min($1.width, edge) * min($1.height, edge)
        }) > budget {
            edge /= 2
        }
        for (name, pixels) in pictures where max(pixels.width, pixels.height) > edge {
            try Task.checkCancellation()
            guard let original = files[name] else { throw SpaceInput.unsupported }
            files[name] = try autoreleasepool {
                guard let frame = thumbnail(try source(original), maximum: edge) else {
                    throw RoomFailure("Damaged picture")
                }
                // A large animation uses its first frame. Small GIFs and
                // transparent artwork that already fit are served byte-for-byte.
                let result = NSMutableData()
                guard let target = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString, 1, nil)
                else { throw SpaceInput.unsupported }
                CGImageDestinationAddImage(target, frame, nil)
                guard CGImageDestinationFinalize(target) else { throw RoomFailure("Damaged picture") }
                return result as Data
            }
        }
        return files
    }

    static func inspectImage(_ data: Data, ext: String, panorama: Bool) async throws -> RoomAsset {
        let limit = try SpaceInput.limit(for: ext, widget: !panorama)
        try SpaceInput.checkSize(data, max: limit)
        let expected: UTType
        switch ext {
        case "png": expected = .png
        case "jpeg", "jpg": expected = .jpeg
        case "webp": expected = .webP
        default: throw SpaceInput.unsupported
        }
        let source = try Self.source(data)
        guard CGImageSourceGetCount(source) == 1,
              let type = CGImageSourceGetType(source), type as String == expected.identifier
        else { throw SpaceInput.unsupported }
        let pixels = try dimensions(source, panorama: panorama)
        try Task.checkCancellation()
        guard thumbnail(source, maximum: 2048) != nil, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { throw RoomFailure("Damaged picture") }
        return RoomAsset(.image, bytes: data.count, pixels: pixels)
    }

    private static func thumbnail(_ source: CGImageSource, maximum: Int) -> CGImage? {
        let bound = min(SpacePixels.displayLimit, max(1, maximum))
        let options: [CFString: Any] = [kCGImageSourceThumbnailMaxPixelSize: bound,
                                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true]
        guard let result = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              max(result.width, result.height) <= bound else { return nil }
        return result
    }

    static func image(_ url: URL, maximum: Int, panorama: Bool = true) async -> CGImage? {
        let limit = (panorama ? 8 : 4) * SpaceInput.mib
        guard url.isFileURL, !Task.isCancelled,
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: limit + 1), data.count <= limit,
              let source = try? Self.source(data), CGImageSourceGetCount(source) == 1,
              (try? dimensions(source, panorama: panorama)) != nil, !Task.isCancelled else { return nil }
        return thumbnail(source, maximum: maximum)
    }

    static func movie(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetAllowsCellularAccessKey: false,
            AVURLAssetAllowsExpensiveNetworkAccessKey: false,
            AVURLAssetAllowsConstrainedNetworkAccessKey: false
        ])
    }

    static func inspectVideo(_ url: URL, bytes: Data, id: UUID) async throws -> RoomAsset {
        try SpaceInput.checkSize(bytes, max: 24 * SpaceInput.mib)
        // Only ISO media containers, never playlist or remote reference assets.
        guard url.isFileURL else { throw SpaceInput.unsupported }
        guard bytes.count >= 16, bytes.dropFirst(4).prefix(4).elementsEqual("ftyp".utf8)
        else { throw SpaceInput.unsupportedMovie }
        do {
            let asset = movie(url)
            let (duration, playable) = try await asset.load(.duration, .isPlayable)
            let seconds = duration.seconds
            guard playable, seconds.isFinite, seconds > 0, seconds <= 900 else { throw SpaceInput.unsupported }
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard tracks.count == 1, let track = tracks.first else { throw SpaceInput.unsupported }
            let formats = try await track.load(.formatDescriptions)
            guard !formats.isEmpty, formats.allSatisfy({ CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264 })
            else { throw RoomFailure("Use an H.264 movie") }
            for description in formats {
                let native = CMVideoFormatDescriptionGetDimensions(description)
                _ = try SpacePixels(Int(native.width), Int(native.height), panorama: false, movie: true)
            }
            let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
            let rotated = natural.applying(transform)
            guard rotated.width.isFinite, rotated.height.isFinite,
                  abs(rotated.width) <= 16_384, abs(rotated.height) <= 16_384 else {
                throw RoomFailure("Invalid movie dimensions")
            }
            let shape = try SpacePixels(Int(abs(rotated.width).rounded()), Int(abs(rotated.height).rounded()),
                                        panorama: true, movie: true)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 192, height: 96)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.08, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
            let offsets = seconds >= 0.5 ? [0.2, 0.5, 0.8] : [0.0]
            var samples = [[UInt8]]()
            for fraction in offsets {
                try Task.checkCancellation()
                let frame = try await generator.image(at: CMTime(seconds: seconds * fraction, preferredTimescale: 600))
                samples.append(try luma(frame.image))
            }
            if seconds >= 0.5 && !SpacePixels.showsMotion(samples) { throw RoomFailure("Movie has no visible motion") }
            return RoomAsset(.video, bytes: bytes.count, pixels: shape, duration: seconds, id: id)
        } catch let failure as RoomFailure { throw failure }
        catch is CancellationError { throw CancellationError() }
        catch { throw RoomFailure("Movie is unavailable or damaged") }
    }

    private static func luma(_ image: CGImage) throws -> [UInt8] {
        let w = 96, h = 48
        var values = [UInt8](repeating: 0, count: w * h)
        try values.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h,
                                          bitsPerComponent: 8, bytesPerRow: w,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                throw RoomFailure("Unable to sample video")
            }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return values
    }

    static func silentTrack(_ url: URL) async throws -> AVComposition {
        guard url.isFileURL else { throw SpaceInput.unsupported }
        let asset = movie(url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let result = AVMutableComposition()
        guard tracks.count == 1, let track = tracks.first,
              let lane = result.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw SpaceInput.unsupported }
        let (range, transform) = try await track.load(.timeRange, .preferredTransform)
        guard range.duration.seconds.isFinite, range.duration.seconds > 0 else { throw SpaceInput.unsupported }
        try lane.insertTimeRange(range, of: track, at: .zero)
        lane.preferredTransform = transform
        return result
    }

    /// Security-scoped access is held for exactly the read. The limit includes any
    /// bytes appended by a provider after the import started.
    static func imported(_ url: URL, limit: Int) async throws -> Data {
        guard url.isFileURL else { throw SpaceInput.unsupported }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard metadata.isRegularFile == true, metadata.isSymbolicLink != true else { throw SpaceInput.unsupported }
            if let size = metadata.fileSize, size > limit { throw SpaceInput.tooLarge }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var data = Data()
            while data.count <= limit {
                try Task.checkCancellation()
                guard let block = try handle.read(upToCount: min(128 * 1024, limit + 1 - data.count)),
                      !block.isEmpty else { break }
                data.append(block)
            }
            try SpaceInput.checkSize(data, max: limit)
            if let size = metadata.fileSize, size != data.count { throw RoomFailure("Incomplete import") }
            return data
        } catch let failure as RoomFailure { throw failure }
        catch { throw RoomFailure("Could not read the selected file") }
    }
}
#endif
