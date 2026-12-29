#if os(iOS) || os(macOS) || os(Linux)
import Foundation
#if os(iOS)
import AVFoundation
import ImageIO
#endif

/// UUID filenames are never derived from a VM path or a display name. Install a new version
/// before switching the small manifest, so a failed download cannot destroy the old one.
struct RoomDisk {
    let directory: URL
    private var manifest: URL { directory.appendingPathComponent("library.json") }

    static var standard: RoomDisk {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return RoomDisk(directory: support.appendingPathComponent("RoomLibrary", isDirectory: true))
    }

    private static var writeOptions: Data.WritingOptions {
        #if os(iOS)
        return [.atomic, .completeFileProtection]
        #else
        return .atomic
        #endif
    }

    private func prepare() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        #endif
    }

    func load() throws -> RoomLibrary {
        let manager = FileManager.default
        guard manager.fileExists(atPath: manifest.path) else { return RoomLibrary() }
        var library = try JSONDecoder().decode(RoomLibrary.self, from: Data(contentsOf: manifest))
        func present(_ asset: RoomAsset) -> Bool { manager.fileExists(atPath: asset.url(in: directory).path) }
        if let day = library.day, !present(day) { library.day = nil }
        if let night = library.night, !present(night) { library.night = nil }
        library.actions = library.actions.filter { present($0.value) }
        library.widgets.removeAll { !present($0.asset) }
        for i in library.widgets.indices {
            if let data = library.widgets[i].dataAsset, !present(data) { library.widgets[i].dataAsset = nil }
        }
        // Delete only our own abandoned files, for example after a power loss during import.
        let live = library.filenames
        for name in (try? manager.contentsOfDirectory(atPath: directory.path)) ?? [] where !live.contains(name) {
            let parts = name.split(separator: ".")
            if parts.count == 2, UUID(uuidString: String(parts[0])) != nil, RoomFormat(rawValue: String(parts[1])) != nil {
                try? manager.removeItem(at: directory.appendingPathComponent(name))
            }
        }
        return library
    }

    func save(_ library: RoomLibrary, replacing old: RoomLibrary) throws {
        try prepare()
        try JSONEncoder().encode(library).write(to: manifest, options: Self.writeOptions)
        for name in old.filenames.subtracting(library.filenames) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    func erase() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        // Invalidate the manifest first, even if unlinking individual media files later fails.
        if FileManager.default.fileExists(atPath: manifest.path) { try FileManager.default.removeItem(at: manifest) }
        try FileManager.default.removeItem(at: directory)
    }

    func discard(_ file: RoomAsset) {
        try? FileManager.default.removeItem(at: file.url(in: directory))
    }

    static func read(_ url: URL, limit: Int) throws -> Data {
        guard url.isFileURL else { throw RoomIssue("Choose a local file.") }
        let attrs = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink != true else { throw RoomIssue("Choose a regular file.") }
        if let count = attrs.fileSize, count > limit { throw RoomIssue("The file exceeds the size limit.") }
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        var data = Data()
        while let block = try stream.read(upToCount: min(65_536, limit + 1 - data.count)), !block.isEmpty {
            data.append(block)
            if data.count > limit { throw RoomIssue("The file exceeds the size limit.") }
        }
        guard !data.isEmpty else { throw RoomIssue("The file is empty.") }
        return data
    }

    func stage(_ data: Data, format: RoomFormat, widget: Bool, local: Bool = false) async throws -> RoomAsset {
        guard !data.isEmpty, data.count <= format.byteLimit(widget: widget) else {
            throw RoomIssue("Empty file or file size limit exceeded.")
        }
        try Task.checkCancellation()
        var asset = RoomAsset(id: UUID(), format: format, updated: Date())
        let url = asset.url(in: directory)
        do {
            try prepare()
            let attrs = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
            if let free = attrs[.systemFreeSize] as? NSNumber, free.int64Value < Int64(data.count + 32 * 1024 * 1024) {
                throw RoomIssue("There is not enough free storage for this file.")
            }
            switch format {
            case .zip:
                asset.fileCount = try RoomArchive(data).read().count
            case .htm, .html:
                guard String(data: data, encoding: .utf8) != nil else { throw RoomIssue("Use a UTF-8 HTML file.") }
            case .json:
                guard (try? JSONSerialization.jsonObject(with: data)) != nil else {
                    throw RoomIssue("Use a valid JSON object or array.")
                }
            default:
                break
            }
            try data.write(to: url, options: Self.writeOptions)
            if format.isMovie || format.isImage {
                #if os(iOS)
                if format.isMovie {
                    let (w, h, duration) = try await RoomMedia.validateMovie(url, header: data.prefix(12), checkMotion: !local)
                    asset.width = w
                    asset.height = h
                    asset.duration = duration
                } else {
                    (asset.width, asset.height) = try RoomMedia.imageSize(url)
                }
                if !widget && !local, !Self.panorama(width: asset.width, height: asset.height) {
                    throw RoomIssue("Use a wide room panorama, ideally 2048×1024. See scene.brief.")
                }
                #else
                throw RoomIssue("Image and video validation requires iPadOS.")
                #endif
            }
            try Task.checkCancellation()
            return asset
        } catch {
            discard(asset)
            throw error
        }
    }

    /// Accept existing Android scenes and common wide video exports as well as iPad panoramas.
    static func panorama(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0 else { return false }
        return (1.70...3.1).contains(Double(width) / Double(height))
    }
}

#if os(iOS)
enum RoomMedia {
    static func movie(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetAllowsCellularAccessKey: false
        ])
    }

    static func imageSize(_ url: URL) throws -> (Int, Int) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              (1...16_384).contains(w), (1...16_384).contains(h), w * h <= 64_000_000,
              thumbnail(url, limit: 64) != nil else {
            throw RoomIssue("The image is unreadable or exceeds 64 megapixels.")
        }
        let orientation = info[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation) ? (h, w) : (w, h)
    }

    static func thumbnail(_ url: URL, limit: Int) -> CGImage? {
        guard url.isFileURL, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: limit
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func validateMovie(_ url: URL, header: Data, checkMotion: Bool) async throws -> (Int, Int, Double) {
        let invalid = RoomIssue("Use a playable MP4, MOV or M4V file with a video track.")
        guard header.count >= 8, ["ftyp", "moov", "wide", "free", "mdat"].contains(
            String(decoding: header.dropFirst(4).prefix(4), as: UTF8.self)
        ) else { throw invalid }
        let asset = movie(url)
        guard try await asset.load(.isPlayable), let track = try await asset.loadTracks(withMediaType: .video).first
        else { throw invalid }
        let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
        let size = natural.applying(transform)
        let seconds = try await asset.load(.duration).seconds
        guard (1...8192).contains(abs(size.width)), (1...8192).contains(abs(size.height)),
              seconds.isFinite, seconds > 0 else { throw invalid }
        if checkMotion, seconds >= 0.5 {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.maximumSize = CGSize(width: 128, height: 64)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            var previous: [UInt8]?
            var moved = false
            for fraction in [0.2, 0.5, 0.8] {
                try Task.checkCancellation()
                let time = CMTime(seconds: seconds * fraction, preferredTimescale: 600)
                let frame = try await generator.image(at: time).image
                guard let pixels = luma(frame) else { throw invalid }
                if let previous {
                    let diff = zip(previous, pixels).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                    if Double(diff) / Double(pixels.count) >= 0.4 { moved = true; break }
                }
                previous = pixels
            }
            guard moved else { throw RoomIssue("This clip appears still. Use an image or make a moving loop.") }
        }
        return (Int(abs(size.width).rounded()), Int(abs(size.height).rounded()), seconds)
    }

    private static func luma(_ frame: CGImage) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: 96 * 32)
        let success = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: 96, height: 32, bitsPerComponent: 8,
                                      bytesPerRow: 96, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(frame, in: CGRect(x: 0, y: 0, width: 96, height: 32))
            return true
        }
        return success ? bytes : nil
    }
}
#endif
#endif
