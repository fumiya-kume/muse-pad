#if canImport(VideoToolbox) && canImport(CoreImage)
import Foundation
import VideoToolbox
import CoreMedia
import CoreImage

/// A decoder belongs to one serial picture queue. Synchronous decompression
/// keeps the callback and the source sample alive until the frame is complete.
/// Neither the network queue nor audio playback waits on this operation.
final class VideoDecoder {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var sps: Data?
    private var pps: Data?
    private var lastTime: UInt32?
    private var timeline: Int64 = 0
    private var decoded: CVPixelBuffer?
    private lazy var context = CIContext(options: [.cacheIntermediates: false])

    static func available() -> Bool {
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) { return true }
        // Some simulators provide software decompression. Probe the platform
        // with Baseline profile, 20 x 15 macroblocks and no image sample.
        let decoder = VideoDecoder()
        do {
            try decoder.configure(sequence: Data([0x67, 66, 192, 30, 218, 5, 7, 228]),
                                  picture: Data([0x68, 206, 60, 128]))
            return true
        } catch { return false }
    }

    private func configure(sequence: Data, picture: Data) throws {
        reset()
        var description: CMVideoFormatDescription?
        let status = sequence.withUnsafeBytes { (a: UnsafeRawBufferPointer) -> OSStatus in
            picture.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> OSStatus in
                guard let first = a.bindMemory(to: UInt8.self).baseAddress,
                      let second = b.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let pointers = [first, second]
                let sizes = [a.count, b.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        guard status == noErr, let description else { throw VideoError.sample }
        let coded = CMVideoFormatDescriptionGetDimensions(description)
        guard (1...4_096).contains(coded.width), (1...4_096).contains(coded.height),
              Int(coded.width) * Int(coded.height) <= 4_096 * 2_160 else { throw VideoError.sample }
        var record = VTDecompressionOutputCallbackRecord(decompressionOutputCallback: { raw, _, status, _, buffer, _, _ in
            guard let raw, status == noErr, let buffer else { return }
            let owner = Unmanaged<VideoDecoder>.fromOpaque(raw).takeUnretainedValue()
            owner.decoded = buffer
        }, decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())
        let created = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault,
            formatDescription: description, decoderSpecification: nil, imageBufferAttributes: nil,
            outputCallback: &record, decompressionSessionOut: &session)
        guard created == noErr, session != nil else { throw VideoError.codec }
        format = description
        sps = sequence
        pps = picture
    }

    func image(_ unit: VideoAccessUnit) throws -> CGImage {
        if unit.sequenceSet != sps || unit.pictureSet != pps || session == nil {
            guard unit.idr else { throw VideoError.sample }
            try configure(sequence: unit.sequenceSet, picture: unit.pictureSet)
        }
        guard let session, let format, !unit.sample.isEmpty, unit.sample.count <= VideoAssembly.limit
        else { throw VideoError.sample }
        var length = unit.sample.count
        var block: CMBlockBuffer?
        let allocated = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: length, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: length, flags: 0, blockBufferOut: &block)
        guard allocated == noErr, let block else { throw VideoError.sample }
        let copied = unit.sample.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> OSStatus in
            guard let address = bytes.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: address, blockBuffer: block,
                                                 offsetIntoDestination: 0, dataLength: bytes.count)
        }
        guard copied == noErr else { throw VideoError.sample }
        if let lastTime { timeline += Int64(Int32(bitPattern: unit.time &- lastTime)) }
        lastTime = unit.time
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: timeline, timescale: 90_000),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let made = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &length, sampleBufferOut: &sample)
        guard made == noErr, let sample else { throw VideoError.sample }
        decoded = nil
        defer { decoded = nil }
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [],
                                                      frameRefcon: nil, infoFlagsOut: nil)
        guard status == noErr, let decoded else { throw VideoError.sample }
        return try render(decoded, format: format, orientation: unit.orientation)
    }

    private func render(_ buffer: CVPixelBuffer, format: CMVideoFormatDescription,
                        orientation: VideoOrientation) throws -> CGImage {
        var image = CIImage(cvPixelBuffer: buffer)
        let clean = CMVideoFormatDescriptionGetCleanAperture(format, originIsAtTopLeft: false)
        let crop = image.extent.intersection(clean)
        if !crop.isNull, !crop.isEmpty { image = image.cropped(to: crop) }
        let size = CMVideoFormatDescriptionGetPresentationDimensions(format, usePixelAspectRatio: true,
                                                                      useCleanAperture: true)
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              !image.extent.isEmpty else { throw VideoError.sample }
        // Preserve non-square pixels and the clean aperture even when reducing
        // rendering cost on high-resolution streams.
        let fit = min(1, 2_048 / max(size.width, size.height))
        let x = (orientation.flipX ? -1.0 : 1.0) * size.width * fit / image.extent.width
        let y = (orientation.flipY ? -1.0 : 1.0) * size.height * fit / image.extent.height
        image = image.transformed(by: CGAffineTransform(scaleX: x, y: y))
        if orientation.counterclockwise != 0 {
            let radians = CGFloat(orientation.counterclockwise) * .pi / 32_768
            image = image.transformed(by: CGAffineTransform(rotationAngle: radians))
        }
        let bounds = image.extent
        image = image.transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        let area = CGRect(x: 0, y: 0, width: bounds.width.rounded(), height: bounds.height.rounded())
        guard let result = context.createCGImage(image, from: area) else { throw VideoError.sample }
        return result
    }

    func reset() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        decoded = nil
        sps = nil
        pps = nil
        lastTime = nil
        timeline = 0
    }

    deinit { reset() }
}

/// Queue depth includes images handed to the main thread but not yet consumed.
/// If either the decoder or UI stalls, request a clean keyframe without ever
/// blocking consent, hangup or microphone delivery.
final class VideoPictures {
    private let queue = DispatchQueue(label: "MusePad.video.decode", qos: .userInitiated)
    private let capacity = DispatchSemaphore(value: 2)
    private let decoder = VideoDecoder()

    func submit(_ unit: VideoAccessUnit, completion: @escaping @MainActor (CGImage?) -> Void) -> Bool {
        guard capacity.wait(timeout: .now()) == .success else { return false }
        let submitted = ProcessInfo.processInfo.systemUptime
        queue.async { [weak self, capacity] in
            guard let self else { capacity.signal(); return }
            let image = autoreleasepool { try? self.decoder.image(unit) }
            if image == nil { self.decoder.reset() }
            DispatchQueue.main.async {
                defer { capacity.signal() }
                let age = ProcessInfo.processInfo.systemUptime - submitted
                completion(age <= 1 ? image : nil)
            }
        }
        return true
    }

    func close() {
        queue.async { [decoder] in decoder.reset() }
    }
}
#endif
