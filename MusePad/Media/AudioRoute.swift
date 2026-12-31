import Foundation

/// Volatile session state. Port identifiers stay in memory and never enter
/// remote results, settings, recordings or diagnostics.
struct AudioRoute: Equatable {
    struct Port: Equatable {
        let kind: String
        let id: String
        let source: Int?
    }

    let category: String
    let mode: String
    let inputs: [Port]
    let outputs: [Port]
    let inputChannels: Int
    let outputChannels: Int
    let rate: Double
    let bufferDuration: Double
    let inputLatency: Double
    let outputLatency: Double

    init(category: String, mode: String, inputs: [Port], outputs: [Port],
         inputChannels: Int, outputChannels: Int, rate: Double, bufferDuration: Double,
         inputLatency: Double, outputLatency: Double) {
        self.category = category
        self.mode = mode
        self.inputs = inputs
        self.outputs = outputs
        self.inputChannels = inputChannels
        self.outputChannels = outputChannels
        self.rate = rate.isFinite ? rate : 0
        self.bufferDuration = bufferDuration.isFinite ? max(0, bufferDuration) : 0
        self.inputLatency = PlaybackGate.latency(inputLatency)
        self.outputLatency = PlaybackGate.latency(outputLatency)
    }

    func usable(input: Bool) -> Bool {
        rate > 0 && outputChannels > 0 && !outputs.isEmpty &&
        (!input || (inputChannels > 0 && !inputs.isEmpty))
    }
}

/// Remember what the active converter and playback gate were configured
/// against. Ignore delayed notifications from our own category changes when
/// the new session already has the same actual route. A real change retires
/// this observation, so a delayed second notice cannot stop another action.
struct AudioRouteWatch {
    private(set) var active: AudioRoute?
    private var nextCheck = 0.0

    mutating func set(_ route: AudioRoute?) {
        active = route
        nextCheck = 0
    }

    mutating func changed(now: Double, notified: Bool, read: () -> AudioRoute) -> Bool {
        guard let active, notified || now >= nextCheck else { return false }
        nextCheck = now + 0.25
        guard active != read() else { return false }
        set(nil)
        return true
    }
}

/// Input ownership and recognition failures have different lifecycles.
/// Only the former can be retried after a route or availability change.
struct AudioInputRecovery {
    private(set) var retryAt: Double?
    private var delay = 1.0
    var waiting: Bool { retryAt != nil }
    func permits(_ now: Double) -> Bool { retryAt.map { now >= $0 } ?? true }

    mutating func failed(_ now: Double) {
        retryAt = now + delay
        delay = min(60, delay * 2)
    }

    mutating func available(_ now: Double) {
        guard let retryAt else { return }
        self.retryAt = min(retryAt, now + 0.5)
    }

    mutating func reset() { self = AudioInputRecovery() }
}

/// iPadOS controls gain on the separate Music output. Keep the user's local
/// speech gain independent of this session's request to duck other audio.
struct AudioMix {
    enum Purpose {
        case standby, recording, conversation, announcement, invitation, reply, cue, effect, music
        var duckOthers: Bool {
            switch self {
            case .standby, .effect, .music: return false
            case .recording, .conversation, .announcement, .invitation, .reply, .cue: return true
            }
        }
    }

    private(set) var purpose: Purpose?
    var gain: Float = 1
    var ducking: Bool { purpose?.duckOthers == true }

    /// A 0.1 linear factor gives 20 dB of attenuation at every nonzero
    /// app volume. Always derive from the current gain, never a saved level.
    var musicGain: Float {
        guard gain.isFinite, purpose != .recording else { return 0 }
        return min(1, max(0, gain)) * (ducking ? 0.1 : 1)
    }

    struct ReleaseRetry: Equatable {
        let id = UUID()
        let delay: TimeInterval
    }
    private var pending: ReleaseRetry?

    mutating func activate(_ purpose: Purpose) {
        pending = nil
        self.purpose = purpose
    }

    mutating func release() {
        pending = nil
        purpose = nil
    }

    /// Only one retry can own a failed deactivation. A new activation
    /// retires the previous ticket even when its purpose is identical.
    mutating func deactivate(retrying prior: ReleaseRetry? = nil,
                             operation: () throws -> Void) -> ReleaseRetry? {
        guard purpose != nil, pending == prior else { return nil }
        do {
            try operation()
            release()
            return nil
        } catch {
            let next = ReleaseRetry(delay: min(60, (prior?.delay ?? 0.5) * 2))
            pending = next
            return next
        }
    }
}
