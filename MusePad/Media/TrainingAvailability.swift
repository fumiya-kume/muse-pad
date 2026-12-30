import Foundation

struct ApprovedTrainer {
    let receipt: TrainerPreflight
    let owner: String
    let generation: UUID
    let manual: Bool

    func current(owner: String?, generation: UUID, now: Date = Date()) -> Bool {
        self.owner == owner && self.generation == generation &&
        receipt.isCurrent(now: now) && (receipt.destination != .ownerComputer || manual)
    }
}

/// Long-lived capabilities for a single registration. The foreground,
/// occupancy and approval checks still run separately for each invocation.
enum TrainingAvailability {
    static let status = "wakeword.status"
    static let record = "wakeword.record"
    static let send = "wakeword.send"
    static let add = "wakeword.add"
    static let erase = "wakeword.delete_recordings"

    static func commands(owner: String, generation: UUID, chat: LinkDestination?,
                         approval: ApprovedTrainer?, microphone: Bool, enrollment: WakeEnrollment?,
                         download: Bool, now: Date = Date()) -> Set<String> {
        var result: Set<String> = [status]
        let retained = enrollment.flatMap { $0.valid && $0.route.belongsTo(owner: owner) ? $0 : nil }
        if retained != nil { result.insert(erase) }
        guard let chat else { return result }
        let checked = approval?.current(owner: owner, generation: generation, now: now) == true
        if checked && microphone { result.insert(record) }
        guard let set = retained, set.route.appliesTo(owner: owner, chat: chat) else { return result }
        if checked && approval?.receipt.destination == set.route.destination && set.transfer != .sent {
            result.insert(send)
        }
        // A job may take longer than the one-hour preparation check. Its
        // original recordings and exact owner + chat binding are still required.
        if download && set.transfer != .recorded { result.insert(add) }
        return result
    }
}
