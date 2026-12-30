#if os(iOS)
import AVFoundation
import Foundation
import Speech

/// A one-shot bridge to on-device recognition. Input and context live only for
/// the current listening epoch. No network recognition fallback is permitted.
@MainActor final class AppleListener {
    enum Result {
        case matched(WakeBridge)
        case request(String)
        case expired
        case failed
    }
    private var service: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var callback: ((Result) -> Void)?
    private var phrases = [String]()
    private var runID = UUID()
    private var elapsed = 0
    private var context = [[Int16]]()
    private var quiet = 0
    private var possibleRequest = false
    private var ending = false
    private var finishTicks = 0
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000,
                                       channels: 1, interleaved: false)
    var active: Bool { task != nil && !ending }
    static var authorized: Bool { SFSpeechRecognizer.authorizationStatus() == .authorized }

    static func permission() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
            }
        default: return false
        }
    }

    static func onDevice(for language: CabinLanguage) -> SFSpeechRecognizer? {
        let locale = Locale(identifier: language.speechIdentifier)
        guard let service = SFSpeechRecognizer(locale: locale), service.isAvailable,
              service.supportsOnDeviceRecognition,
              service.locale.language.languageCode == locale.language.languageCode,
              CabinLanguage.resolve(service.locale.identifier) == language else { return nil }
        return service
    }

    private static func recognizer(personal: String?) -> SFSpeechRecognizer? {
        onDevice(for: CabinLanguage.current.recognitionLanguage(for: personal))
    }
    static func supported(personal: String? = nil) -> Bool {
        authorized && recognizer(personal: personal) != nil
    }

    func begin(personal: String?, result: @escaping (Result) -> Void) throws {
        stop()
        guard Self.authorized, let recognizer = Self.recognizer(personal: personal), format != nil else {
            throw RoomFailure("On-device speech is unavailable for this language.")
        }
        let phrases = personal.map { [$0] } ?? CabinLanguage.current.defaultWakePhrases
        let stream = SFSpeechAudioBufferRecognitionRequest()
        stream.requiresOnDeviceRecognition = true
        stream.shouldReportPartialResults = true
        stream.taskHint = .confirmation
        stream.contextualStrings = phrases
        stream.addsPunctuation = false
        self.service = recognizer
        self.request = stream
        self.phrases = phrases.map(SpokenText.key)
        self.callback = result
        let epoch = runID
        task = recognizer.recognitionTask(with: stream) { [weak self] response, error in
            Task { @MainActor in
                guard let self, self.runID == epoch else { return }
                if let response { self.analyze(response) }
                if error != nil && self.runID == epoch {
                    self.report(self.elapsed > 2_200 && !self.possibleRequest ? .expired : .failed)
                }
            }
        }
    }

    /// A recognition segment can include the delimiter after the name.
    /// Leave questions and quoted words intact for the decision and the chat.
    static func postPhraseRequest(_ suffix: String) -> String? {
        let separators = ",，、.。．:：;；!！…-—"
        let text = suffix.drop(while: { $0.isWhitespace || separators.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.contains(where: { !$0.isWhitespace && !$0.isPunctuation }) else { return nil }
        return String(text.prefix(2_000))
    }

    private func analyze(_ result: SFSpeechRecognitionResult) {
        let transcript = result.bestTranscription
        // Locate the exact end of an entire recognized prefix. Never forward
        // unmatched segments that were spoken before it.
        let segments = Array(transcript.segments.suffix(24))
        for i in segments.indices.reversed() {
            var key = ""
            for j in i..<segments.count {
                key += SpokenText.key(segments[j].substring)
                guard let phrase = phrases.first(where: { key.hasPrefix($0) }) else { continue }
                let end = segments[j].timestamp + segments[j].duration
                let range = segments[j].substringRange
                let raw = transcript.formattedString as NSString
                guard NSMaxRange(range) <= raw.length else { continue }
                var suffix = raw.substring(from: NSMaxRange(range))
                if key.count > phrase.count {
                    // Recognition can put both the name and request in one
                    // segment. Only a final exact prefix can take the text path.
                    let chunk = raw.substring(from: segments[i].substringRange.location)
                    var cursor = chunk.startIndex
                    while cursor < chunk.endIndex && SpokenText.key(String(chunk[..<cursor])).count < phrase.count {
                        cursor = chunk.index(after: cursor)
                    }
                    suffix = String(chunk[cursor...])
                    if let first = suffix.first, first.isASCII && first.isLetter { continue }
                }
                if let request = Self.postPhraseRequest(suffix) {
                    possibleRequest = true
                    if result.isFinal { report(.request(request)) }
                    return
                }
                if possibleRequest && !result.isFinal { return }
                let trailing = Double(elapsed) - (end * 50).rounded(.up)
                // With no usable timing, treat only future samples as post-wake.
                let blocks = end > 0 && trailing >= 0 && trailing <= 64 ? Int(trailing) : 0
                report(.matched(WakeBridge(history: context, afterPhrase: blocks)))
                return
            }
        }
        if result.isFinal { report(.expired) }
    }

    func append(_ pcm: [Int16]) {
        guard let request, let format, pcm.count == 480 else { return }
        if ending {
            finishTicks += 1
            if finishTicks > 100 { report(.failed) }
            return
        }
        guard let sample = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480),
              let pointer = sample.int16ChannelData?[0] else { report(.failed); return }
        sample.frameLength = 480
        pcm.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { pointer.update(from: base, count: source.count) }
        }
        context.append(pcm)
        if context.count > 64 { context.removeFirst() }
        elapsed += 1
        request.append(sample)
        quiet = VoicePCM.rms(pcm) < 120 ? quiet + 1 : 0
        if (possibleRequest && quiet >= 35) || elapsed >= 2_700 {
            ending = true
            request.endAudio()
        }
    }

    private func report(_ outcome: Result) {
        let listener = callback
        stop()
        listener?(outcome)
    }
    func stop() {
        runID = UUID()
        callback = nil
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        service = nil
        elapsed = 0
        context.removeAll()
        quiet = 0
        possibleRequest = false
        ending = false
        finishTicks = 0
        phrases.removeAll()
    }
}
#endif
