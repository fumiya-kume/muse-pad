import Foundation

/// Apple may withhold leading samples during Opus startup, even with
/// primeMethod set to none. Retain only samples the decoder produced.
/// Assemble at 48 kHz before filtering to keep the decimation phase stable
/// across odd-length fragments. At rest this holds less than one packet.
struct VideoOpusPlayout {
    private var samples = [Float]()
    private var down = VideoSpeechRate()
    var pending: Int { samples.count }

    mutating func append(_ block: [Float]) throws -> Data? {
        guard block.count <= 960 else { throw VideoError.sample }
        samples.append(contentsOf: block)
        guard samples.count >= 960 else { return nil }
        let frame = Array(samples.prefix(960))
        samples.removeFirst(960)
        return VoicePCM.bytes(down.downsample(frame))
    }

    mutating func reset() { self = VideoOpusPlayout() }
}

#if canImport(AVFAudio)
import AVFAudio
import AudioToolbox

/// Private to the serial media queue. One pair of native converters per call,
/// carrying 20 ms speech packets without any container or camera track.
final class VideoOpus {
    private let pcm: AVAudioFormat
    private let opus: AVAudioFormat
    private let encoder: AVAudioConverter
    private let decoder: AVAudioConverter
    private var up = VideoSpeechRate()
    private var playout = VideoOpusPlayout()
    private var silent = true

    init() throws {
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 960, mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let pcm = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let opus = AVAudioFormat(streamDescription: &description),
              let encoder = AVAudioConverter(from: pcm, to: opus),
              let decoder = AVAudioConverter(from: opus, to: pcm) else { throw VideoError.codec }
        encoder.bitRate = 32_000
        encoder.primeMethod = .none
        decoder.primeMethod = .none
        self.pcm = pcm
        self.opus = opus
        self.encoder = encoder
        self.decoder = decoder
    }

    static func available() -> Bool {
        do {
            let probe = try VideoOpus()
            for _ in 0..<6 {
                if let packet = try probe.encode(Data(count: 960)), try probe.decode(packet)?.count == 960 {
                    return true
                }
            }
        } catch { return false }
        return false
    }

    func resetInput() {
        encoder.reset()
        up = VideoSpeechRate()
        silent = true
    }

    func encode(_ frame: Data) throws -> Data? {
        guard frame.count == 960, let input = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 960),
              let target = input.floatChannelData?[0] else { throw VideoError.codec }
        let isSilent = frame.allSatisfy { $0 == 0 }
        if isSilent && !silent {
            // Nothing retained by filter or codec may leak across a hold.
            resetInput()
        }
        silent = isSilent
        let samples = up.upsample(VoicePCM.samples(frame))
        input.frameLength = 960
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { target.update(from: base, count: source.count) }
        }
        let output = AVAudioCompressedBuffer(format: opus, packetCapacity: 1,
                                             maximumPacketSize: max(1_275, encoder.maximumOutputPacketSize))
        var given = false
        var error: NSError?
        let status = encoder.convert(to: output, error: &error) { _, disposition in
            guard !given else { disposition.pointee = .noDataNow; return nil }
            given = true
            disposition.pointee = .haveData
            return input
        }
        guard status != .error, error == nil else { throw VideoError.codec }
        guard output.packetCount == 1, output.byteLength > 0 else { return nil }
        let description = output.packetDescriptions?.pointee
        let offset = Int(description?.mStartOffset ?? 0)
        let size = Int(description?.mDataByteSize ?? output.byteLength)
        guard offset >= 0, (1...1_275).contains(size),
              offset <= Int(output.byteLength) - size else { throw VideoError.codec }
        let packet = Data(bytes: output.data.advanced(by: offset), count: size)
        guard VideoOpusFrame.valid(packet) else { throw VideoError.codec }
        return packet
    }

    func resetOutput() {
        decoder.reset()
        playout.reset()
    }

    func decode(_ packet: Data) throws -> Data? {
        guard VideoOpusFrame.valid(packet),
              let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 960) else { throw VideoError.sample }
        let input = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: 1_275)
        packet.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: packet.count)
        input.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0,
            mVariableFramesInPacket: 960, mDataByteSize: UInt32(packet.count))
        input.byteLength = UInt32(packet.count)
        input.packetCount = 1
        var given = false
        var error: NSError?
        let status = decoder.convert(to: output, error: &error) { _, disposition in
            guard !given else { disposition.pointee = .noDataNow; return nil }
            given = true
            disposition.pointee = .haveData
            return input
        }
        guard status != .error, error == nil, given, output.frameLength <= output.frameCapacity else {
            resetOutput()
            throw VideoError.sample
        }
        guard output.frameLength > 0 else { return nil }
        guard let data = output.floatChannelData?[0] else {
            resetOutput()
            throw VideoError.sample
        }
        let samples = Array(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
        return try playout.append(samples)
    }
}
#endif
