import Foundation

/// Only a final, short, unambiguous on-device result may leave the recognizer.
/// The rest of the application never receives a transcript of this decision.
enum PhoneVoiceWord: Equatable {
    case yes, no

    private static func parse(_ raw: String) -> PhoneVoiceWord? {
        guard raw.utf8.count <= 24,
              !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let value = raw.trimmingCharacters(in: .whitespaces)
            .folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        switch value {
        case "yes", "はい", "是", "是的": return .yes
        case "no", "いいえ", "否", "不", "不是": return .no
        default: return nil
        }
    }

    static func recognize(_ text: String, alternatives: [String], final: Bool, segments: Int,
                          duration: Double, confidence: Float) -> PhoneVoiceWord? {
        let segmentedChinese = segments == 2 && ["是的", "不是"].contains(text.trimmingCharacters(in: .whitespaces))
        guard final, segments == 1 || segmentedChinese, (0.08...1.4).contains(duration),
              confidence >= 0.8, confidence <= 1,
              let word = parse(text), alternatives.allSatisfy({ parse($0) == word }) else { return nil }
        return word
    }
}

extension PhoneReview {
    func spokenAnswer(_ word: PhoneVoiceWord, id: UUID, passcodeSet: Bool) -> PhoneAnswer? {
        guard !passcodeSet, !locked, !local, current, self.id == id else { return nil }
        let action: PhoneAnswer
        if operation?.readScope != nil && choices.isEmpty {
            action = .once
        } else if case .call? = operation, choices.count == 1, let destination = choices.first {
            action = .dial(destination)
        } else { return nil }
        guard permits(action, id: id) else { return nil }
        return word == .yes ? action : .declined
    }
}

/// Input is already 24 kHz mono in 20 ms blocks. Require a quiet boundary
/// after the prompt appears, a single utterance, then a second quiet boundary.
/// A second word while the recognizer is finalizing invalidates the answer.
struct PhoneVoiceWindow {
    enum Step: Equatable { case wait, ready, append, finish, reject }
    private var age = 0
    private var quiet = 0
    private var first: Int?
    private var voiced = 0
    private var peak = 0.0
    private var armed = false
    private(set) var ending = false

    mutating func feed(level: Double) -> Step {
        guard level.isFinite, level >= 0 else { return .reject }
        age += 1
        let loud = level >= 120
        if ending {
            quiet += 1
            return loud || quiet >= 150 ? .reject : .wait
        }
        if !armed {
            quiet = loud ? 0 : quiet + 1
            guard quiet >= 15 else { return age >= 150 ? .reject : .wait }
            armed = true
            quiet = 0
            return .ready
        }
        if loud {
            if first == nil { first = age }
            guard quiet < 15 || voiced == 0 else { return .reject }
            quiet = 0
            peak = max(level, peak)
            voiced += 1
            if let first, age - first >= 70 { return .reject }
        } else if first != nil {
            quiet += 1
            if quiet >= 35 {
                guard voiced >= 4, peak >= 300 else { return .reject }
                ending = true
                quiet = 0
                return .finish
            }
        }
        return .append
    }
}

/// The widget vocabulary is separate from phone consent. No recognized
/// widget word can authorize a call or recurring access to private records.
enum WidgetVoiceWord: String, Equatable {
    case once = "yes"
    case remember = "always allow"
    case decline = "no"

    private static func parse(_ raw: String) -> Self? {
        guard raw.utf8.count <= 64, !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        let text = SpokenText.normalized(raw).trimmingCharacters(in: .whitespaces)
        switch text {
        case "yes", "allow", "allow once", "はい", "許可", "今回だけ", "今回のみ許可", "この版だけ許可": return .once
        case "是", "是的", "允许", "允許", "仅此一次", "僅此一次", "只允许一次", "只允許一次",
             "允许一次", "允許一次", "仅本次允许", "僅本次允許": return .once
        case "always allow", "いつも許可", "常に許可", "始终允许", "始終允許", "一律允许", "一律允許",
             "总是允许", "總是允許", "一直允许", "一直允許": return .remember
        case "否", "不", "不是", "拒绝", "拒絕", "不允许", "不允許", "不同意": return .decline
        case "no", "deny", "decline", "いいえ", "拒否", "許可しない", "だめ": return .decline
        default: return nil
        }
    }

    static func recognize(_ text: String, alternatives: [String], final: Bool, segments: Int,
                          duration: Double, confidence: Float) -> Self? {
        guard final, (1...5).contains(segments), (0.08...1.4).contains(duration),
              (0.8...1).contains(confidence), let choice = parse(text),
              alternatives.allSatisfy({ parse($0) == choice }) else { return nil }
        return choice
    }
}

enum PhoneVoiceEvent: Equatable {
    case waiting, listening, processing, touch, answer(PhoneVoiceWord), widget(WidgetVoiceWord)
}

@MainActor protocol PhoneVoiceListener: AnyObject {
    func append(_ frame: [Int16])
    func stop()
}

/// One instance per live voice conversation. The media layer owns the
/// microphone and can withdraw this input instantly. Only the visible phone
/// prompt can attach a one-shot listener. No queued caption is a voice answer.
@MainActor final class PhoneVoiceInput {
    enum Readiness { case blocked, waiting, ready }
    typealias Callback = @MainActor (PhoneVoiceEvent) -> Void
    typealias Open = @MainActor (@escaping Callback) -> (any PhoneVoiceListener)?
    let id = UUID()
    var readiness: () -> Readiness = { .blocked }
    var onVisibility: (Bool) -> Void = { _ in }
    private let open: Open
    private let uptime: () -> Double
    private var listenAfter: Double?
    /// Also reject microphone blocks buffered before the recognition window.
    var discardBefore: (Double) -> Void = { _ in }
    private var prompt: UUID?
    private var generation = UUID()
    private var permitted: (() -> Bool)?
    private var report: Callback?
    private var listener: (any PhoneVoiceListener)?
    private var active = false

    init(uptime: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }, open: @escaping Open) {
        self.open = open
        self.uptime = uptime
    }

    func visibility(_ visible: Bool) {
        active = visible
        if !visible { cancel() }
        onVisibility(visible)
    }

    /// Start at visible presentation, independently of request arrival. A
    /// touch can always end the prompt while the microphone is still closed.
    func displayed(_ id: UUID, permitted: @escaping () -> Bool, report: @escaping Callback) {
        guard active, prompt == nil else { report(.touch); return }
        let boundary = uptime() + 2
        listenAfter = boundary
        discardBefore(boundary)
        begin(id, permitted: permitted, report: report)
    }

    func begin(_ id: UUID, permitted: @escaping () -> Bool, report: @escaping Callback) {
        guard active, prompt == nil, permitted(), readiness() != .blocked else { report(.touch); return }
        prompt = id
        generation = UUID()
        self.permitted = permitted
        self.report = report
        report(.waiting)
    }

    func route(_ frame: [Int16]) {
        guard let id = prompt else { return }
        guard active, permitted?() == true, frame.count == 480 else { cancel(); return }
        if let listenAfter, uptime() < listenAfter { return }
        switch readiness() {
        case .blocked: cancel()
        case .waiting: playback()
        case .ready:
            if listener == nil {
                let attempt = generation
                guard let opened = open({ [weak self] event in
                    guard let self, self.generation == attempt else { return }
                    self.receive(event, id: id)
                }) else {
                    cancel()
                    return
                }
                guard prompt == id, generation == attempt else { opened.stop(); return }
                listener = opened
            }
            listener?.append(frame)
        }
    }

    func playback() {
        if listener != nil { cancel() }
    }

    func cancel(_ id: UUID? = nil) {
        guard let current = prompt, id == nil || current == id else { return }
        end(.touch)
    }

    private func receive(_ event: PhoneVoiceEvent, id: UUID) {
        guard prompt == id else { return }
        guard active, permitted?() == true, readiness() == .ready,
              listenAfter.map({ uptime() >= $0 }) != false else { cancel(); return }
        switch event {
        case .answer, .widget, .touch: end(event)
        default: report?(event)
        }
    }

    private func end(_ event: PhoneVoiceEvent) {
        let complete = report
        report = nil
        permitted = nil
        prompt = nil
        listenAfter = nil
        generation = UUID()
        listener?.stop()
        listener = nil
        complete?(event)
    }
}
