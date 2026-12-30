import Foundation

/// Only complete, owner-approved training sets can be serialized. Local
/// practice uses SoundShape, which cannot enter this capture path.
struct WakeEnrollment: Codable, Equatable {
    enum Transfer: String, Codable {
        case recorded, unconfirmed, sent
    }
    let id: UUID
    let route: LinkTrainingRoute
    let recordings: [Data]
    var transfer: Transfer = .recorded

    var valid: Bool {
        route.trainerVersion == TrainerPreflight.version &&
        WakeLabel(route.label.phrase, reading: route.label.reading) == route.label &&
        recordings.count == TrainerLine.plan.count &&
        recordings.allSatisfy { (16_800...120_000).contains($0.count) && $0.count.isMultiple(of: 960) }
    }
}

struct ApprovedWake: Codable, Equatable {
    let label: WakeLabel
    let bytes: Data
    let digest: Data

    var valid: Bool {
        WakeLabel(label.phrase, reading: label.reading) == label &&
        bytes.count <= 1_000_000 && !bytes.isEmpty && digest.count == 32
    }

    func restore() throws -> TrainedWakeProfile {
        guard valid else { throw TrainerIssue.damaged }
        return try TrainedWakeProfile.restore(bytes, label: label, digest: digest)
    }
}

struct EnrollmentCapture {
    enum Event: Equatable {
        case settling, speaking, accepted, changeDistance, completed, timedOut
        case retry(VoiceSample.Rejection)
    }

    private var mic = VoiceSample()
    private var ambient: Double?
    private var survey = [Double]()
    private(set) var recordings = [Data]()
    private(set) var waitingToMove = false
    private(set) var deadline: Double
    private(set) var promptEnds: Double
    private var measureAfter: Double
    private var retryQuiet = 0
    private var needsQuiet = false
    var count: Int { recordings.count }
    var line: TrainerLine? {
        TrainerLine.plan.indices.contains(count) ? TrainerLine.plan[count] : nil
    }
    init(now: Double, cueLength: Double) {
        deadline = now + 90
        measureAfter = now + max(0, cueLength) + 0.07
        promptEnds = max(now + 1, measureAfter + 0.2)
    }

    /// The next 600 ms protect against a cue entering the next sample.
    mutating func cue(now: Double, length: Double) {
        survey.removeAll(keepingCapacity: true)
        measureAfter = now + max(0, length) + 0.07
        promptEnds = max(now + 0.60, measureAfter + 0.10)
    }

    mutating func moved(now: Double, cueLength: Double) {
        guard waitingToMove else { return }
        waitingToMove = false
        cue(now: now, length: cueLength)
    }

    private mutating func applySurvey() {
        defer { survey.removeAll(keepingCapacity: true) }
        // Ignore a single impact or an early syllable. The lower quartile
        // retains quiet measurements in an otherwise noisy settling window.
        if survey.count >= 4 {
            let ordered = survey.sorted()
            let measured = ordered[(ordered.count - 1) / 4]
            // In a very short window even all of the measured blocks may
            // already be speech. Keep the preceding quiet reference in that case.
            if ordered.count >= 12 || ambient == nil || measured < (ambient ?? 40) * 3 {
                ambient = min(1_500, max(40, measured))
            }
        }
        if let ambient { mic.calibrate(ambient: ambient) }
    }

    mutating func append(_ samples: [Int16], now: Double) -> Event {
        guard line != nil else { return .completed }
        guard now < deadline else { return .timedOut }
        guard !waitingToMove, samples.count == 480, now >= measureAfter else { return .settling }
        if needsQuiet {
            retryQuiet = VoicePCM.rms(samples) < max(160, (ambient ?? 40) * 1.8) ? retryQuiet + 1 : 0
            if retryQuiet >= 12 || now > promptEnds + 2 { needsQuiet = false }
            return .settling
        }
        guard now >= promptEnds else {
            if survey.count < 50 { survey.append(VoicePCM.rms(samples)) }
            return .settling
        }
        if !survey.isEmpty { applySurvey() }
        switch mic.append(samples) {
        case .waiting: return .speaking
        case .rejected(let reason):
            ambient = mic.noiseReference
            mic = VoiceSample()
            if let ambient { mic.calibrate(ambient: ambient) }
            needsQuiet = reason == .long
            retryQuiet = 0
            cue(now: now, length: 0)
            return .retry(reason)
        case .accepted(let pcm):
            ambient = mic.noiseReference
            mic = VoiceSample()
            if let ambient { mic.calibrate(ambient: ambient) }
            recordings.append(VoicePCM.bytes(pcm))
            deadline = now + 90
            cue(now: now, length: 0)
            if count == TrainerLine.plan.count { return .completed }
            if count == 13 { waitingToMove = true; return .changeDistance }
            return .accepted
        }
    }

    mutating func erase() {
        recordings.removeAll()
        survey.removeAll()
        ambient = nil
        mic = VoiceSample()
        waitingToMove = false
    }
}

enum EnrollmentStatus: String {
    case none, waiting, recording, recorded, sent, inUse = "in_use", declined
}
