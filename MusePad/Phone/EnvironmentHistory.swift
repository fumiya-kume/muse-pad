import Foundation

/// A radio classification describes only the selected connection. No
/// location or identity is inferred from signal strength.
struct PhoneRange: Codable, Equatable, Sendable {
    enum Band: String, Codable, Sendable {
        case unavailable, unknown, away, farther, near, beside
    }
    let owner: Band
    let signal: Int?

    static let unavailable = Self(owner: .unavailable, signal: nil)
    static let unknown = Self(owner: .unknown, signal: nil)
    static let away = Self(owner: .away, signal: nil)
    var close: Bool { owner == .near || owner == .beside }

    static func measure(_ readings: [Int], previous: Band?) -> Self {
        let samples = readings.filter { (-127 ... -1).contains($0) }.prefix(5).sorted()
        guard samples.count >= 3 else { return .unknown }
        let middle = samples[(samples.count - 1) / 2] + samples[samples.count / 2]
        let median = Int((Double(middle) / 2).rounded())
        let beside: Int
        let near: Int
        switch previous {
        case .beside: beside = -52; near = -74
        case .near: beside = -47; near = -74
        case .farther: beside = -47; near = -69
        default: beside = -50; near = -72
        }
        return Self(owner: median >= beside ? .beside : (median >= near ? .near : .farther),
                    signal: median)
    }

    var result: RoomCommand.Object {
        var fields: RoomCommand.Object = ["owner": owner.rawValue]
        switch owner {
        case .unavailable:
            fields["note"] = "No selected, supported iPhone with Bluetooth access."
        case .unknown:
            fields["note"] = "Connection pending or insufficient verified signal samples. Presence is unknown."
        case .away:
            fields["note"] = "The selected iPhone is disconnected. This does not establish anyone’s location."
        case .farther, .near, .beside:
            fields["distance"] = owner == .beside ? "very close" : (owner == .near ? "nearby" : "farther away")
            fields["signal_dbm"] = signal
        }
        return fields
    }
}

struct EnvironmentEntry: Codable, Equatable, Sendable {
    let time: Date
    let lightLux: Int?
    let screenPercent: Int?
    let proximity: PhoneRange?

    init(time: Date, lightLux: Int? = nil, screen: Int?, range: PhoneRange?) {
        self.time = time
        self.lightLux = lightLux.flatMap { $0 >= 0 ? $0 : nil }
        screenPercent = screen.flatMap { (0...100).contains($0) ? $0 : nil }
        proximity = range == .unavailable ? nil : range
    }

    var lightResult: RoomCommand.Object {
        ["light_lux": lightLux as Any? ?? NSNull(), "screen_percent": screenPercent as Any? ?? NSNull()]
    }
}

/// Stored inside the encrypted, per-owner phone archive. A read filters its
/// own time window without rewriting history based on a possibly bad clock.
struct EnvironmentHistory: Codable, Equatable, Sendable {
    static let day: TimeInterval = 86_400
    private(set) var rows: [EnvironmentEntry] = []

    /// The wall clock alone cannot distinguish a long shutdown from a
    /// bad date on startup. Keep one previous window in the same protected
    /// archive, aging it with observed elapsed time. Never join two clocks.
    private struct PriorWindow: Codable, Equatable, Sendable {
        var rows: [EnvironmentEntry]
        var elapsed: TimeInterval = 0

        mutating func advance(_ seconds: TimeInterval) {
            guard let latest = rows.last else { return }
            elapsed += seconds
            let cutoff = latest.time.addingTimeInterval(elapsed - EnvironmentHistory.day)
            rows.removeAll { $0.time <= cutoff }
        }
    }
    private var prior: PriorWindow?

    private func matchesPrior(_ date: Date) -> Bool {
        guard let previous = prior?.rows.last, let latest = rows.last else { return false }
        let distance = abs(date.timeIntervalSince(previous.time))
        return distance < Self.day && distance < abs(date.timeIntervalSince(latest.time))
    }

    static func plausible(_ date: Date) -> Bool {
        // A reset clock near the system epoch cannot produce a fresh sample.
        (1_735_689_600 ..< 4_102_444_800).contains(date.timeIntervalSince1970)
    }

    mutating func record(_ entry: EnvironmentEntry, now: Date, stableClock: Bool = false,
                         elapsed: TimeInterval = 0) {
        guard Self.plausible(now), Self.plausible(entry.time), elapsed.isFinite, elapsed >= 0,
              (0...20).contains(now.timeIntervalSince(entry.time)),
              entry.screenPercent != nil || entry.lightLux != nil || entry.proximity != nil else { return }
        if matchesPrior(entry.time), let previous = prior {
            // The clock returned to the protected window. Discard the
            // provisional readings, even if this sample is too soon.
            rows = previous.rows
            prior = nil
        }
        if let last = rows.last {
            let gap = entry.time.timeIntervalSince(last.time)
            let detached = gap >= Self.day || gap <= -580
            if detached {
                guard stableClock else { return }
                // Never use the apparent jump itself as evidence that the
                // previous readings have expired.
                if prior == nil { prior = PriorWindow(rows: rows) }
                rows = []
            } else if gap < 580 {
                return
            } else if stableClock, prior == nil, gap - elapsed > 580 {
                // A shorter clock error can still push the oldest rows
                // beyond the wall-clock limit before their actual expiry.
                prior = PriorWindow(rows: rows)
            }
        }
        prior?.advance(elapsed)
        if prior?.rows.isEmpty == true { prior = nil }
        rows.removeAll { now.timeIntervalSince($0.time) >= Self.day }
        rows.append(entry)
        if rows.count > 150 { rows.removeFirst(rows.count - 150) }
    }

    func visible(at now: Date, proximity: Bool) -> [EnvironmentEntry] {
        guard Self.plausible(now) else { return [] }
        let readings = matchesPrior(now) ? (prior?.rows ?? []) : rows
        return readings.filter {
            Self.plausible($0.time) && (0..<Self.day).contains(now.timeIntervalSince($0.time)) &&
                (!proximity || ($0.proximity != nil && $0.proximity != .unavailable))
        }.sorted { $0.time < $1.time }
    }

    func result(at now: Date, logging: Bool, proximity: Bool,
                zone: TimeZone = .autoupdatingCurrent) -> RoomCommand.Object {
        guard logging else { return ["logging": false] }
        let header = proximity ? "time,owner,signal_dbm" : "time,light_lux,screen_percent"
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = "MM-dd HH:mm"
        let lines = visible(at: now, proximity: proximity).map { row in
            let stamp = formatter.string(from: row.time)
            if proximity {
                return [stamp, row.proximity?.owner.rawValue ?? "",
                        row.proximity?.signal.map(String.init) ?? ""].joined(separator: ",")
            }
            return [stamp, row.lightLux.map(String.init) ?? "",
                    row.screenPercent.map(String.init) ?? ""].joined(separator: ",")
        }
        return ["logging": true, "count": lines.count, "csv": ([header] + lines).joined(separator: "\n")]
    }
}
