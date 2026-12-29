import Foundation

/// One affirmative device action may satisfy one matching step. An item
/// selection is eligible to finish a short request but is not a saved step.
enum ShortcutCompletion: Equatable {
    case step(QuickStep)
    case selection(Int)

    init?(_ command: String, arguments: [String: Any], result: [String: Any]) {
        guard AudioInput.bool(result["already_done"]) != true,
              AudioInput.bool(result["available"]) != false else { return nil }
        if command == "media.play_item" {
            guard let index = AudioInput.integer(arguments["index"]), index > 0,
                  result["result"] as? String == "sent", AudioInput.integer(result["index"]) == index else { return nil }
            self = .selection(index)
            return
        }
        guard let action = SpokenAction(rawValue: command) else { return nil }
        var step = QuickStep(action: action)
        switch action {
        case .volume, .brightness:
            guard let p = AudioInput.integer(arguments["percent"]), (0...100).contains(p),
                  AudioInput.integer(result["percent"]) == p else { return nil }
            step.percent = p
        case .show:
            guard let name = result["showing"] as? String, !name.isEmpty,
                  let seconds = AudioInput.integer(result["seconds"]), (5...43_200).contains(seconds) else { return nil }
            step.name = name
            step.seconds = seconds
        case .hide:
            guard AudioInput.bool(result["hidden"]) == true else { return nil }
        case .queue:
            guard result["result"] as? String == "shown", (AudioInput.integer(result["count"]) ?? 0) > 0 else { return nil }
        case .next, .previous, .play, .pause, .restart:
            guard let status = result["result"] as? String,
                  ["sent", "already in requested state", "already at the start"].contains(status) else { return nil }
        case .louder, .quieter, .brighter, .dimmer:
            // These are local steps only and cannot be remote device actions.
            return nil
        }
        self = .step(step)
    }
}

/// Scope is the live voice call. Expired successes never carry into a later
/// request. Keep repeated steps distinct, even when the parameters coincide.
struct ExecutedShortcuts {
    private var recent = [(completion: ShortcutCompletion, at: Double)]()
    mutating func add(_ completion: ShortcutCompletion, now: Double) {
        recent.removeAll { now - $0.at > 10 || $0.at > now }
        if recent.count == 32 { recent.removeFirst() }
        recent.append((completion, now))
    }
    func hasSuccess(now: Double) -> Bool {
        recent.contains { (0...10).contains(now - $0.at) }
    }
    func remaining(_ steps: [QuickStep], now: Double) -> [QuickStep] {
        var completed = recent.filter { (0...10).contains(now - $0.at) }.map(\.completion)
        return steps.filter { step in
            var equivalent = step
            if equivalent.action == .show { equivalent.seconds = step.seconds ?? 60 }
            guard let index = completed.firstIndex(of: .step(equivalent)) else { return true }
            completed.remove(at: index)
            return false
        }
    }
}
