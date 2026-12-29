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
