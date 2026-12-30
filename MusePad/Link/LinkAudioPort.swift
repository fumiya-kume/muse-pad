import Foundation

/// One call's callbacks, delivered on MainActor and only up to .ended.
/// PCM is signed 16-bit mono LE at 24 kHz. .ready authorizes the first transmitted frame.
enum LinkVoiceEvent: Equatable {
    case ready
    case audio(Data)
    case hold(Bool)
    case speechStarted
    /// The previous input was suppressed or another item was observed.
    /// A following caption remains valid, but cannot complete that input.
    case inputRetired
    case transcript(id: String, text: String)
    case response(id: String, text: String, final: Bool)
    case supplemental(id: String, text: String)
    case pending(Bool)
    case thinking(Bool)
    case remoteStop
    case ended(String?)
}

#if os(iOS)
import SwiftUI

@MainActor protocol LinkVoiceSession: AnyObject {
    /// A frame is 1...960 samples. Callers control half-duplex and capture pacing.
    func send(_ frame: Data)
    /// Revoke buffered microphone input without cancelling an incoming reply.
    func discardInput()
    func interrupt()
    func close()
}

extension LinkVoiceSession {
    func discardInput() {}
}

@MainActor final class LinkAudioPort {
    var video: (any MediaVideoAdapter)?
    typealias Events = (LinkVoiceEvent) -> Void
    /// Owned by Link. False = user speaks first. Throws before any resources were allocated.
    /// Set only during the synchronous reservation after an explicit Talk press.
    var manualCall = false
    var openVoice: ((Bool, @escaping Events) throws -> any LinkVoiceSession)?
    var reserveVideo: (@escaping Events) throws -> LinkVideoTicket = { _ in throw LinkFailure.unavailable }
    var speechItemBegan: ((String) -> Void)?
    var sendNote: ((Data, Bool, @escaping @MainActor () -> Bool) async throws -> Void)?
    var training: LinkTrainingService?

    func trainingRoute(_ label: WakeLabel, _ preflight: TrainerPreflight,
                       manualHandoffApproved: Bool = false) throws -> LinkTrainingRoute {
        guard let training else { throw LinkFailure.unavailable }
        return try training.route(label, preflight, manualHandoffApproved: manualHandoffApproved)
    }

    func prepareTraining(_ route: LinkTrainingRoute, _ preflight: TrainerPreflight,
                         _ recordings: [Data]) async throws -> LinkTrainingTicket {
        guard let training else { throw LinkFailure.unavailable }
        return try await training.prepare(route, preflight, recordings)
    }

    var resumeWake: () -> Void = {}
    /// Owned by Media. Each spokenReply suspends until that message has finished.
    var spokenReply: ((Data?, String) async -> Void)?
    /// Invalidate delayed chat playback as well as audio already in progress.
    var stopSpeech: () -> Void = {}
    var cancelSpeech: () -> Void = {}
    var wakePaused: (Bool) -> Void = { _ in }
    /// Hold unattended listening while the first acknowledgement is in flight.
    /// A normal end does not need a failure warning or a settings change.
    var wakeClosing: (Bool) -> Void = { _ in }
}
@MainActor protocol MediaVideoAdapter: AnyObject {
    var available: Bool { get }
    func open(events: @escaping LinkAudioPort.Events) throws -> any LinkVoiceSession
    func surface() -> AnyView
}
#endif
