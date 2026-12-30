#if os(iOS)
import AVFoundation
import Speech
import UIKit

/// The call already owns a microphone. This listener neither starts capture
/// nor requests a permission. No audio file, network fallback or caption is made.
@MainActor final class PhoneOnDevice: PhoneVoiceListener {
    private let service: SFSpeechRecognizer
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private let format: AVAudioFormat
    private var task: SFSpeechRecognitionTask?
    private var report: PhoneVoiceInput.Callback?
    private var window = PhoneVoiceWindow()

    init?(_ callback: @escaping PhoneVoiceInput.Callback) {
        guard DeviceAudio.microphoneGranted, AppleListener.authorized,
              let recognizer = SFSpeechRecognizer(locale: Locale(identifier: cabinText("en-US", "ja-JP"))),
              recognizer.supportsOnDeviceRecognition, recognizer.isAvailable,
              let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000,
                                      channels: 1, interleaved: false) else { return nil }
        service = recognizer
        format = pcm
        report = callback
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.taskHint = .confirmation
        request.addsPunctuation = false
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard error != nil || result?.isFinal == true else { return }
            let word: PhoneVoiceWord?
            if error == nil, let result, let segment = result.bestTranscription.segments.first {
                let transcript = result.bestTranscription
                word = PhoneVoiceWord.recognize(transcript.formattedString,
                    alternatives: result.transcriptions.map(\.formattedString), final: result.isFinal,
                    segments: transcript.segments.count, duration: segment.duration, confidence: segment.confidence)
            } else { word = nil }
            Task { @MainActor [weak self] in
                guard let self, let report = self.report else { return }
                guard self.window.ending, self.permitted, let word else { report(.touch); return }
                report(.answer(word))
            }
        }
    }

    private var permitted: Bool {
        AppleListener.authorized && DeviceAudio.microphoneGranted && service.isAvailable &&
            service.supportsOnDeviceRecognition && UIApplication.shared.applicationState == .active &&
            UIApplication.shared.isProtectedDataAvailable && !AVAudioSession.sharedInstance().isOtherAudioPlaying
    }

    func append(_ frame: [Int16]) {
        guard let report else { return }
        guard permitted, frame.count == 480 else { report(.touch); return }
        switch window.feed(level: VoicePCM.rms(frame)) {
        case .wait: return
        case .reject: report(.touch)
        case .ready: report(.listening)
        case .finish:
            request.endAudio()
            report(.processing)
        case .append:
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480),
                  let destination = buffer.int16ChannelData?[0] else { report(.touch); return }
            buffer.frameLength = 480
            frame.withUnsafeBufferPointer { samples in
                if let source = samples.baseAddress { destination.update(from: source, count: samples.count) }
            }
            request.append(buffer)
        }
    }

    func stop() {
        report = nil
        if !window.ending { request.endAudio() }
        task?.cancel()
        task = nil
    }
}
#endif
