import Foundation

enum RoomMovement: Equatable {
    case back, forward, previous, next, none

    init(dx: Double, dy: Double, viewWidth: Double) {
        let threshold = min(60, max(32, viewWidth * 0.046))
        if abs(dx) >= threshold, abs(dx) >= 1.4 * abs(dy) {
            self = dx < 0 ? .forward : .back
        } else if abs(dy) >= 42, abs(dy) >= 1.4 * abs(dx) {
            self = dy < 0 ? .next : .previous
        } else {
            self = .none
        }
    }

    func position(from current: RoomPanel) -> RoomPanel {
        let change = self == .back ? -1 : self == .forward ? 1 : 0
        return RoomPanel(rawValue: current.rawValue + change) ?? current
    }

    func page(from index: Int, count: Int) -> Int? {
        guard count > 0 else { return nil }
        let relative = self == .previous ? -1 : self == .next ? 1 : 0
        return ((index % count) + relative + count) % count
    }
}

struct PanoramaFrame: Equatable {
    var width, height, offsetX, offsetY: Double
    init(width viewport: Double, height screen: Double, panel: RoomPanel, aspect: Double = 2) {
        let ratio = max(0.01, aspect)
        let compact = Self.isCompact(width: viewport, height: screen)
        let side = panel != .center
        let horizontal = side && !compact ? viewport * 0.207 : 0
        let vertical = side && compact ? screen * 0.067 : 0
        width = max(viewport + 2 * horizontal, (screen + 2 * vertical) * ratio)
        height = width / ratio
        offsetX = -Double(panel.rawValue) * horizontal
        offsetY = -vertical
    }

    static func isCompact(width: Double, height: Double) -> Bool {
        width < 750 || width < height * 1.04
    }
}

/// Keep the system hour cycle, numeral system and localized order. Separate
/// the day period only for typography, never infer it from the UI language.
struct CabinTime: Equatable {
    let digits: String
    let period: String?
    let prefix: Bool

    init(_ date: Date) {
        let system = DateFormatter()
        system.locale = .autoupdatingCurrent
        system.timeZone = .autoupdatingCurrent
        system.dateStyle = .none
        system.timeStyle = .short
        self.init(date, using: system)
    }

    init(_ date: Date, using formatter: DateFormatter) {
        let text = formatter.string(from: date).trimmingCharacters(in: .whitespacesAndNewlines)
        let periods: [String?] = [formatter.amSymbol, formatter.pmSymbol]
        for case let symbol? in periods where !symbol.isEmpty {
            let leading = text.hasPrefix(symbol)
            guard leading || text.hasSuffix(symbol) else { continue }
            let time = leading ? text.dropFirst(symbol.count) : text.dropLast(symbol.count)
            digits = String(time).trimmingCharacters(in: .whitespacesAndNewlines)
            period = symbol
            prefix = leading
            return
        }
        digits = text
        period = nil
        prefix = false
    }
}

/// The interval returned for a week ends at the start of the following
/// week. Use the final displayed day so a week ending on the last day of
/// the month does not announce the next month.
struct CabinWeek {
    let days: [Date]
    let heading: String

    init(containing date: Date, calendar: Calendar = .autoupdatingCurrent,
         locale: Locale = .autoupdatingCurrent) {
        let start = calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? date
        days = (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
        let months = DateIntervalFormatter()
        months.locale = locale
        months.calendar = calendar
        months.timeZone = calendar.timeZone
        months.dateTemplate = "yMMMM"
        heading = months.string(from: days.first ?? date, to: days.last ?? date)
    }
}

enum CabinLight: String, CaseIterable {
    case automatic, day, night
    func night(at date: Date, calendar: Calendar = .autoupdatingCurrent) -> Bool {
        if self != .automatic { return self == .night }
        return !(6..<18).contains(calendar.component(.hour, from: date))
    }
}

struct RoomInactivity {
    enum Decision: Equatable { case stay, recenter, dim }
    private(set) var touched: Date
    private(set) var centered = false
    init(now: Date = .now) { touched = now }

    mutating func touch(at now: Date = .now) {
        touched = now
        centered = false
    }

    mutating func event(at now: Date, sleepMinutes: Int, protected: Bool) -> Decision {
        guard !protected else { return .stay }
        let elapsed = now.timeIntervalSince(touched)
        if sleepMinutes > 0, elapsed >= Double(sleepMinutes) * 60 { return .dim }
        if elapsed >= 60, !centered {
            centered = true
            return .recenter
        }
        return .stay
    }
}

struct CabinTimer: Codable, Equatable {
    private(set) var minutes = 5
    private(set) var end: Date?
    private(set) var held: TimeInterval?
    var running: Bool { end != nil }
    var started: Bool { running || held != nil }

    mutating func choose(_ value: Int) {
        guard !started else { return }
        minutes = min(180, max(1, value))
    }

    func seconds(at now: Date) -> Int {
        let duration = end?.timeIntervalSince(now) ?? held ?? Double(minutes * 60)
        return Int(ceil(max(0, duration)))
    }

    func finished(at now: Date) -> Bool { running && seconds(at: now) == 0 }

    mutating func start(at now: Date) {
        guard !running else { return }
        end = now.addingTimeInterval(held ?? Double(minutes * 60))
        held = nil
    }

    mutating func pause(at now: Date) {
        guard let end, end > now else { return }
        held = end.timeIntervalSince(now)
        self.end = nil
    }

    mutating func reset() {
        end = nil
        held = nil
    }

    mutating func cancel() { self = .init() }
}

struct AttemptDelay: Codable, Equatable {
    private(set) var failures = 0
    private(set) var until: Date?
    func remaining(at now: Date) -> Int {
        Int(ceil(max(0, until?.timeIntervalSince(now) ?? 0)))
    }
    mutating func failed(at now: Date) {
        guard remaining(at: now) == 0 else { return }
        failures = min(10, failures + 1)
        if failures >= 5 {
            until = now.addingTimeInterval(Double(min(900, 30 << (failures - 5))))
        }
    }
    static func validPIN(_ value: String) -> Bool {
        (4...8).contains(value.utf8.count) && value.utf8.allSatisfy { (48...57).contains($0) }
    }
}

enum EnrollmentInput {
    static let prefix = "mgst_"

    // A full paste at the caret may include the prefix already in the
    // secure editor. Never truncate the original body to make it fit.
    static func editing(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return value }
        let rest = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.hasPrefix(prefix) && rest.count >= 48 ? rest : value
    }

    static func count(_ value: String) -> Int {
        value.trimmingCharacters(in: .whitespacesAndNewlines).count
    }

    static func token(_ value: String) -> String? { LinkRules.acceptSDK(value) }
}

/// A displayed sheet has its own idle clock. Room events (music, status and
/// widget refreshes) cannot keep an authenticated screen alive.
struct RoomReviewTimer {
    enum Screen: Equatable {
        case sheet(UUID)
        case widget(UUID)
    }

    private(set) var screen: Screen?
    private(set) var deadline: ContinuousClock.Instant?

    static func minutes(for sleepMinutes: Int) -> Int {
        sleepMinutes > 0 ? min(sleepMinutes, 15) : 15
    }

    mutating func show(_ next: Screen?, sleepMinutes: Int, at now: ContinuousClock.Instant) {
        guard next != screen else { return }
        screen = next
        deadline = next == nil ? nil : now.advanced(by: .seconds(Self.minutes(for: sleepMinutes) * 60))
    }

    mutating func input(on current: Screen, sleepMinutes: Int, at now: ContinuousClock.Instant) {
        guard current == screen, let deadline, now < deadline else { return }
        self.deadline = now.advanced(by: .seconds(Self.minutes(for: sleepMinutes) * 60))
    }

    func expired(at now: ContinuousClock.Instant) -> Screen? {
        guard let deadline, now >= deadline else { return nil }
        return screen
    }
}
