#if os(iOS)
import Foundation

/// One call's callbacks, delivered on MainActor and only up to .ended.
/// PCM is signed 16-bit mono LE at 24 kHz. .ready authorizes the first transmitted frame.
enum LinkVoiceEvent {
    case ready
    case audio(Data)
    case hold(Bool)
    case speechStarted
    case transcript(id: String, text: String)
    case response(id: String, text: String, final: Bool)
    case supplemental(id: String, text: String)
    case pending(Bool)
    case thinking(Bool)
    case remoteStop
    case ended(String?)
}

@MainActor protocol LinkVoiceSession: AnyObject {
    /// A frame is 1...960 samples. Callers control half-duplex and capture pacing.
    func send(_ frame: Data)
    func interrupt()
    func close()
}

@MainActor final class LinkAudioPort {
    typealias Events = (LinkVoiceEvent) -> Void
    /// Owned by Link. False = user speaks first. Throws before any resources were allocated.
    var openVoice: ((Bool, @escaping Events) throws -> any LinkVoiceSession)?
    var sendNote: ((Data, Bool) async throws -> Void)?
    var resumeWake: () -> Void = {}
    /// Owned by Media. Each spokenReply suspends until that message has finished.
    var spokenReply: ((Data?, String) async -> Void)?
    var cancelSpeech: () -> Void = {}
    var wakePaused: (Bool) -> Void = { _ in }
}
#endif
