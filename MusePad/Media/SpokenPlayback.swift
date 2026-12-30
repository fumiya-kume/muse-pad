import Foundation

/// Only apply to voiced playback. The owner's volume is a separate, final
/// multiplier. Neither microphone samples nor the Music app enter this path.
struct SpokenPlayback {
    static let ceiling = pow(10.0, 14.0 / 20.0)
    private(set) var gain = 1.0
    private var quietFrames = 0

    mutating func level(_ samples: [Int16]) -> [Int16] {
        guard !samples.isEmpty else { return [] }
        let rms = VoicePCM.rms(samples)
        guard rms >= 300 else {
            // Never turn a block treated as silence by the playback gate
            // into a new audible reply. Do not train gain on room noise.
            quietFrames = min(VoicePCM.rate, quietFrames + samples.count)
            if quietFrames >= VoicePCM.rate / 2 { gain = 1 }
            return samples
        }
        quietFrames = 0
        let peak = samples.reduce(1) { max($0, abs(Int($1))) }
        let headroom = max(1, 30_000 / Double(peak))
        let requested = min(Self.ceiling, max(1, 3_400 / rms), headroom)
        let from = min(gain, headroom)
        // A peak gets immediate protection using the full 20 ms block.
        // Recover gently to avoid breathing between adjacent syllables.
        let seconds = Double(samples.count) / Double(VoicePCM.rate)
        let coefficient = 1 - exp(-seconds / (requested > from ? 0.08 : 0.016))
        gain = min(headroom, from + coefficient * (requested - from))
        if requested == 1 && rms >= 3_400 { gain = 1 }
        guard gain > 1 || from > 1 else { return samples }
        let delta = (gain - from) / Double(samples.count)
        var result = samples
        for index in result.indices {
            let scale = from + delta * Double(index + 1)
            result[index] = Int16(clamping: Int(Double(samples[index]) * scale))
        }
        return result
    }
}

#if os(iOS)
import AudioToolbox
import AVFoundation

/// The decoder and its callbacks stay inside the lifetime of an immutable
/// memory buffer. No private announcement is copied to a scratch file.
enum RecordedSpeech {
    static func wave(_ input: Data, maximumSeconds: Int, allowPrefix: Bool) async -> Data? {
        guard !input.isEmpty, !Task.isCancelled, (1...180).contains(maximumSeconds) else { return nil }
        let storage = input as NSData
        return withExtendedLifetime(storage) {
            var opened: AudioFileID?
            let status = AudioFileOpenWithCallbacks(Unmanaged.passUnretained(storage).toOpaque(), {
                context, offset, length, target, written in
                RecordedSpeech.read(context, offset, length, target, written)
            }, nil, { context in RecordedSpeech.size(context) }, nil, kAudioFileMP3Type, &opened)
            guard status == noErr, let file = opened else { return nil }
            defer { AudioFileClose(file) }
            var wrapped: ExtAudioFileRef?
            guard ExtAudioFileWrapAudioFileID(file, false, &wrapped) == noErr, let audio = wrapped else { return nil }
            defer { ExtAudioFileDispose(audio) }
            guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                             sampleRate: Double(VoicePCM.rate), channels: 1, interleaved: true),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(VoicePCM.block))
            else { return nil }
            var description = format.streamDescription.pointee
            guard ExtAudioFileSetProperty(audio, kExtAudioFileProperty_ClientDataFormat,
                                           UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &description) == noErr
            else { return nil }
            var adjust = SpokenPlayback()
            var output = [Int16]()
            let limit = maximumSeconds * VoicePCM.rate
            while !Task.isCancelled {
                var count = buffer.frameCapacity
                buffer.frameLength = count
                guard ExtAudioFileRead(audio, &count, buffer.mutableAudioBufferList) == noErr,
                      count <= buffer.frameCapacity else { return nil }
                if count == 0 { break }
                guard let source = buffer.int16ChannelData?[0] else { return nil }
                let amount = min(Int(count), limit - output.count)
                if amount < Int(count) && !allowPrefix { return nil }
                output += adjust.level(Array(UnsafeBufferPointer(start: source, count: amount)))
                if output.count == limit && allowPrefix { break }
            }
            guard !Task.isCancelled, !output.isEmpty else { return nil }
            return VoicePCM.waveFile(output, at: VoicePCM.rate)
        }
    }

    private static func size(_ context: UnsafeMutableRawPointer?) -> Int64 {
        guard let context else { return 0 }
        return Int64(Unmanaged<NSData>.fromOpaque(context).takeUnretainedValue().length)
    }

    private static func read(_ context: UnsafeMutableRawPointer?, _ offset: Int64, _ length: UInt32,
                             _ target: UnsafeMutableRawPointer?, _ written: UnsafeMutablePointer<UInt32>?) -> OSStatus {
        guard let context, let target, let written, offset >= 0 else { return kAudio_ParamError }
        let source = Unmanaged<NSData>.fromOpaque(context).takeUnretainedValue()
        guard offset < Int64(source.length) else { written.pointee = 0; return noErr }
        let count = min(Int(length), source.length - Int(offset))
        target.copyMemory(from: source.bytes.advanced(by: Int(offset)), byteCount: count)
        written.pointee = UInt32(count)
        return noErr
    }
}
#endif
