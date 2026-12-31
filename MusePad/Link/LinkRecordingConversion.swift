import Foundation

/// The original is streamed from the selected file. Only the encoded parts
/// enter the existing in-memory budget. Reject playlists and renamed files
/// before handing a file URL to a media reader.
enum LinkRecordingSource {
    static let maximumBytes = 1_024 * 1_024 * 1_024

    static func inspect(extension suffix: String, prefix: Data, bytes: Int) throws {
        guard (1...maximumBytes).contains(bytes) else { throw LinkFailure.tooLarge }
        guard prefix.count >= 12, bytes >= prefix.count else { throw LinkFailure.invalid }
        switch suffix.lowercased() {
        case "wav":
            guard prefix.starts(with: "RIFF".utf8), prefix.dropFirst(8).starts(with: "WAVE".utf8)
            else { throw LinkFailure.invalid }
        case "m4a":
            guard prefix.dropFirst(4).starts(with: "ftyp".utf8) else { throw LinkFailure.invalid }
        default:
            throw LinkFailure.invalid
        }
    }

    static func duration(_ seconds: Double) throws -> Int {
        guard seconds.isFinite, seconds > 0 else { throw LinkFailure.invalid }
        guard seconds <= Double(LinkOggOpus.callSamples) / Double(LinkOggOpus.rate) else {
            throw LinkFailure.tooLarge
        }
        let samples = Int((seconds * Double(LinkOggOpus.rate)).rounded())
        guard samples > 0 else { throw LinkFailure.invalid }
        return samples
    }
}

#if os(iOS)
@preconcurrency import AVFoundation
import AudioToolbox

/// Offline decoding and encoding only. No audio session, microphone, temporary
/// file, external reference or source metadata is needed for conversion.
enum LinkRecordingConversion {
    typealias Check = @MainActor (Double) -> Bool

    nonisolated static func read(_ url: URL, authorized: @escaping Check) async throws -> [LinkRecordingPart] {
        try Task.checkCancellation()
        guard url.isFileURL, await authorized(0) else { throw LinkFailure.refused }
        guard url.startAccessingSecurityScopedResource() else { throw LinkFailure.storage }
        defer { url.stopAccessingSecurityScopedResource() }
        return try await convert(url, authorized: authorized)
    }

    /// Also used with app-local synthetic files in the native tests. The
    /// production picker opens one security-scoped URL through read(_:authorized:).
    nonisolated static func convert(_ url: URL, partSamples: Int = LinkOggOpus.partSamples,
                                    authorized: @escaping Check) async throws -> [LinkRecordingPart] {
        try Task.checkCancellation()
        guard url.isFileURL, (1...LinkOggOpus.partSamples).contains(partSamples),
              await authorized(0) else { throw LinkFailure.refused }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize else {
            throw LinkFailure.invalid
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let prefix = try file.read(upToCount: 16) ?? Data()
        try LinkRecordingSource.inspect(extension: url.pathExtension, prefix: prefix, bytes: size)

        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetAllowsCellularAccessKey: false,
            AVURLAssetAllowsExpensiveNetworkAccessKey: false,
            AVURLAssetAllowsConstrainedNetworkAccessKey: false
        ])
        let (duration, readable, protected) = try await asset.load(.duration, .isReadable, .hasProtectedContent)
        guard readable, !protected else { throw LinkFailure.invalid }
        let expected = try LinkRecordingSource.duration(duration.seconds)
        try Task.checkCancellation()
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard tracks.count == 1, let track = tracks.first,
              try await asset.loadTracks(withMediaType: .video).isEmpty else { throw LinkFailure.invalid }
        let formats = try await track.load(.formatDescriptions)
        guard !formats.isEmpty, formats.allSatisfy({ format in
            guard let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else {
                return false
            }
            return (1...2).contains(description.mChannelsPerFrame) &&
                (8_000...96_000).contains(description.mSampleRate)
        }) else { throw LinkFailure.invalid }
        try Task.checkCancellation()
        guard await authorized(0) else { throw LinkFailure.refused }

        let audio = try PCM(asset: asset, track: track)
        defer { audio.stop() }
        var limits = LinkRecordingLimits()
        var parts = [LinkRecordingPart]()
        while try audio.ready() {
            let remaining = LinkOggOpus.callSamples - limits.samples
            guard remaining > 0, limits.count < LinkRecordingLimits.files, limits.remaining > 0 else {
                throw LinkFailure.tooLarge
            }
            let stream = try Encoder(maximum: min(remaining, partSamples))
            while !stream.complete {
                try Task.checkCancellation()
                let fraction = min(0.99, Double(limits.samples + stream.frames) / Double(expected))
                guard await authorized(fraction) else { throw LinkFailure.refused }
                // Keep the decoder's working set bounded even for long WAVs.
                try autoreleasepool {
                    for _ in 0..<50 where !stream.complete {
                        try Task.checkCancellation()
                        try stream.step(audio)
                    }
                }
            }
            let part = try stream.finish(number: limits.count + 1)
            try limits.include(part)
            parts.append(part)
        }
        try Task.checkCancellation()
        // A short codec/container rounding difference is legitimate. Never
        // advertise a truncated decode as the whole selected recording.
        guard !parts.isEmpty, abs(limits.samples - expected) <= LinkOggOpus.rate / 10,
              try file.seekToEnd() == UInt64(size) else { throw LinkFailure.invalid }
        guard await authorized(1) else { throw LinkFailure.refused }
        try Task.checkCancellation()
        return parts
    }

    /// AVFoundation performs the channel mix and sample-rate conversion.
    /// Retain at most one decoded block and consume it across part boundaries.
    private final class PCM {
        private let reader: AVAssetReader
        private let output: AVAssetReaderAudioMixOutput
        private var block: CMBlockBuffer?
        private var offset = 0
        private var remaining = 0
        private var finished = false

        init(asset: AVAsset, track: AVAssetTrack) throws {
            reader = try AVAssetReader(asset: asset)
            output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: Double(LinkOggOpus.rate),
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false
            ])
            guard reader.canAdd(output) else { throw LinkFailure.unavailable }
            reader.add(output)
            guard reader.startReading() else { throw LinkFailure.invalid }
        }

        func stop() {
            if reader.status == .reading { reader.cancelReading() }
            block = nil
        }

        func ready() throws -> Bool {
            if remaining > 0 { return true }
            if finished { return false }
            try Task.checkCancellation()
            guard let sample = output.copyNextSampleBuffer() else {
                guard reader.status == .completed else { throw LinkFailure.invalid }
                finished = true
                return false
            }
            let count = CMSampleBufferGetNumSamples(sample)
            guard (1...LinkOggOpus.rate * 2).contains(count), CMSampleBufferDataIsReady(sample),
                  let format = CMSampleBufferGetFormatDescription(sample),
                  let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  pcm.mSampleRate == Double(LinkOggOpus.rate), pcm.mFormatID == kAudioFormatLinearPCM,
                  pcm.mChannelsPerFrame == 1, pcm.mBytesPerFrame == 4, pcm.mBitsPerChannel == 32,
                  pcm.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  pcm.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
                  let data = CMSampleBufferGetDataBuffer(sample), CMBlockBufferGetDataLength(data) == count * 4
            else { throw LinkFailure.invalid }
            block = data
            offset = 0
            remaining = count
            return true
        }

        func read(_ count: Int, into buffer: AVAudioPCMBuffer) throws -> Int {
            guard count > 0, count <= Int(buffer.frameCapacity), let samples = buffer.floatChannelData?[0]
            else { throw LinkFailure.invalid }
            var written = 0
            while written < count {
                guard try ready(), let block else { break }
                let take = min(count - written, remaining)
                let result = CMBlockBufferCopyDataBytes(block, atOffset: offset * 4, dataLength: take * 4,
                                                        destination: samples.advanced(by: written))
                guard result == noErr else { throw LinkFailure.invalid }
                written += take
                offset += take
                remaining -= take
                if remaining == 0 { self.block = nil }
            }
            buffer.frameLength = AVAudioFrameCount(written)
            return written
        }
    }

    /// Start a fresh native encoder for each independent attachment. No
    /// preroll or samples from a part the owner might remove enter another.
    private final class Encoder {
        private let maximum: Int
        private let converter: AVAudioConverter
        private let input: AVAudioPCMBuffer
        private let output: AVAudioCompressedBuffer
        private var writer = LinkOggOpus.Writer()
        private var exhausted = false
        private(set) var frames = 0
        private(set) var complete = false
        private var priming: Int { Int(converter.primeInfo.leadingFrames) }

        init(maximum: Int) throws {
            self.maximum = maximum
            let rate = Double(LinkOggOpus.rate)
            let frame = UInt32(LinkOggOpus.Writer.frame)
            var format = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatOpus,
                mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: frame, mBytesPerFrame: 0,
                mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
            guard let pcm = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
                  let opus = AVAudioFormat(streamDescription: &format),
                  let converter = AVAudioConverter(from: pcm, to: opus),
                  let input = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: frame)
            else { throw LinkFailure.unavailable }
            converter.bitRate = 24_000
            self.converter = converter
            self.input = input
            output = AVAudioCompressedBuffer(format: opus, packetCapacity: 1,
                maximumPacketSize: max(1_275, converter.maximumOutputPacketSize))
        }

        func step(_ audio: PCM) throws {
            let before = frames
            // Query the converter outside its input callback. The codec can
            // update its priming information once the first packet is ready.
            let leading = priming
            var failure: Error?
            var error: NSError?
            output.byteLength = 0
            output.packetCount = 0
            let status = converter.convert(to: output, error: &error) { [self] requested, disposition in
                disposition.pointee = .endOfStream
                guard !exhausted, failure == nil else { return nil }
                let count = min(Int(requested), Int(input.frameCapacity), maximum - frames)
                guard count > 0, writer.fits(samples: frames + count, priming: leading) else {
                    exhausted = true
                    return nil
                }
                do {
                    let supplied = try audio.read(count, into: input)
                    if supplied == 0 { exhausted = true; return nil }
                    frames += supplied
                    disposition.pointee = .haveData
                    return input
                } catch let problem {
                    failure = problem
                    return nil
                }
            }
            if let failure { throw failure }
            guard error == nil, status != .error, (0...65_535).contains(priming) else {
                throw LinkFailure.unavailable
            }
            // Some codecs emit an extra packet entirely beyond the requested
            // audio at EOF. Never include a whole packet of codec padding.
            if exhausted && writer.packets * LinkOggOpus.Writer.frame >= frames + priming {
                complete = true
                return
            }
            if output.packetCount == 1 {
                let packet = output.packetDescriptions?.pointee
                let offset = Int(packet?.mStartOffset ?? 0)
                let length = Int(packet?.mDataByteSize ?? output.byteLength)
                guard (1...1_275).contains(length), offset >= 0, offset <= Int(output.byteLength) - length else {
                    throw LinkFailure.unavailable
                }
                try writer.append(Data(bytes: output.data.advanced(by: offset), count: length))
            } else if output.packetCount != 0 || (before == frames && status != .endOfStream) {
                throw LinkFailure.unavailable
            }
            complete = status == .endOfStream ||
                ((exhausted || frames == maximum) && writer.packets * LinkOggOpus.Writer.frame >= frames + priming)
        }

        func finish(number: Int) throws -> LinkRecordingPart {
            let data = try writer.finish(samples: frames, priming: priming)
            let file = try LinkTransferFile(name: String(format: "call-%03d.ogg", number),
                                            mime: "audio/ogg", bytes: data)
            let result = try LinkRecordingPart(file)
            guard result.samples == frames else { throw LinkFailure.invalid }
            return result
        }
    }
}
#endif
