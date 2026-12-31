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
    private(set) var lightLux: Double?
    let screenPercent: Int?
    let proximity: PhoneRange?
    // If a corrected clock shows less time than we actually observed,
    // preserve the earlier expiry inside the same protected record.
    private var earlierExpiry: Date?
    fileprivate var expiry: Date {
        let day = time.addingTimeInterval(EnvironmentHistory.day)
        return min(day, earlierExpiry ?? day)
    }

    fileprivate mutating func shortenLifetime(by duration: TimeInterval) {
        if duration > 0 { earlierExpiry = expiry.addingTimeInterval(-duration) }
    }

    init(time: Date, lightLux: Double? = nil, screen: Int?, range: PhoneRange?) {
        self.time = time
        self.lightLux = lightLux.flatMap { Illuminance(lux: $0)?.lux }
        screenPercent = screen.flatMap { (0...100).contains($0) ? $0 : nil }
        proximity = range == .unavailable ? nil : range
    }

    fileprivate var withoutMeter: Self? {
        guard screenPercent != nil || proximity != nil else { return nil }
        var entry = self
        entry.lightLux = nil
        return entry
    }

    var lightResult: RoomCommand.Object {
        ["light_lux": lightLux as Any? ?? NSNull(), "screen_percent": screenPercent as Any? ?? NSNull()]
    }
}

/// Stored inside the encrypted, per-owner phone archive. A read filters its
/// own time window without rewriting history based on a possibly bad clock.
struct EnvironmentHistory: Codable, Equatable, Sendable {
    static let day: TimeInterval = 86_400
    private static let rowLimit = 150
    private(set) var rows: [EnvironmentEntry] = []

    /// The wall clock alone cannot distinguish a long shutdown from a
    /// bad date on startup. Preserve displaced windows in the same protected
    /// archive, aging them with observed elapsed time. Never join two clocks.
    private struct PriorWindow: Codable, Equatable, Sendable {
        var rows: [EnvironmentEntry]
        var elapsed: TimeInterval = 0
        // A second correction may mean the first correction was itself
        // wrong. Never expose the displaced readings on a query alone.
        var requiresMeasurement: Bool?

        mutating func advance(_ seconds: TimeInterval) {
            guard let latest = rows.last else { return }
            elapsed += seconds
            let observed = latest.time.addingTimeInterval(elapsed)
            rows.removeAll { $0.expiry <= observed }
        }

        mutating func restore(at date: Date) {
            guard let latest = rows.last else { return }
            let difference = elapsed - max(0, date.timeIntervalSince(latest.time))
            guard difference > 0 else { return }
            for i in rows.indices { rows[i].shortenLifetime(by: difference) }
        }
    }
    // Keep the first displaced window across repeated clock corrections.
    // A later launch may also have real readings after an ordinary absence.
    // Both keys are optional so archives containing only "prior" still load.
    private var prior: PriorWindow?
    private var additional: [PriorWindow]?

    private var windows: [PriorWindow] {
        get { [prior].compactMap { $0 } + (additional ?? []) }
        set {
            prior = newValue.first
            additional = newValue.count > 1 ? Array(newValue.dropFirst()) : nil
        }
    }

    /// Replacing or forgetting the meter must also clear every protected
    /// recovery window, while retaining unrelated screen and phone samples.
    mutating func removeIlluminance() {
        rows = rows.compactMap(\.withoutMeter)
        var saved = windows
        for i in saved.indices { saved[i].rows = saved[i].rows.compactMap(\.withoutMeter) }
        windows = saved.filter { !$0.rows.isEmpty }
    }

    private func recovery(at date: Date, measured: Bool = false) -> Int? {
        var distance = min(Self.day, rows.last.map { abs(date.timeIntervalSince($0.time)) } ?? Self.day)
        // A short correction can leave the suspect sample closer than
        // the last real one. When both windows share the last reading at
        // or before the corrected time, prefer its intact prefix.
        let anchor = rows.last.flatMap { latest in
            latest.time > date ? rows.last(where: { $0.time <= date }) : nil
        }
        var best: Int?
        for (index, window) in windows.enumerated() {
            guard measured || window.requiresMeasurement != true, let last = window.rows.last else { continue }
            if let anchor, anchor == last, let first = rows.first,
               window.rows.contains(where: { $0.time < first.time && date < $0.expiry }) {
                return index
            }
            let gap = abs(date.timeIntervalSince(last.time))
            if gap < distance {
                distance = gap
                best = index
            }
        }
        return best
    }

    private mutating func preserveCurrentWindow() {
        windows.append(PriorWindow(rows: rows))
    }

    private mutating func ageWindows(by elapsed: TimeInterval) {
        var windows = self.windows
        for index in windows.indices { windows[index].advance(elapsed) }
        windows.removeAll { $0.rows.isEmpty }
        // All recovery candidates share a single day's row budget. Keep
        // the original anchor and the most recent displaced readings when
        // repeated restarts leave very little observed elapsed time.
        var excess = windows.reduce(0) { $0 + $1.rows.count } - Self.rowLimit
        while excess > 0 {
            let index = windows.count > 1 && windows[0].rows.count < Self.rowLimit ? 1 : 0
            let remove = min(excess, windows[index].rows.count)
            windows[index].rows.removeFirst(remove)
            if windows[index].rows.isEmpty { windows.remove(at: index) }
            excess -= remove
        }
        self.windows = windows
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
        var remaining = elapsed
        if let index = recovery(at: entry.time, measured: stableClock) {
            // A clock reset can land on a real but older day. Retain the
            // displaced day for another verified reading, even if this
            // sample is too soon to append. Age every candidate exactly once.
            var candidates = windows
            var previous = candidates.remove(at: index)
            if !rows.isEmpty { candidates.append(PriorWindow(rows: rows)) }
            for i in candidates.indices { candidates[i].requiresMeasurement = true }
            windows = candidates
            ageWindows(by: elapsed)
            remaining = 0
            previous.advance(elapsed)
            previous.restore(at: entry.time)
            rows = previous.rows
        }
        if let last = rows.last {
            let gap = entry.time.timeIntervalSince(last.time)
            let detached = gap >= Self.day || gap <= -580
            if detached {
                guard stableClock else { return }
                // Never use the apparent jump itself as evidence that the
                // previous readings have expired.
                preserveCurrentWindow()
                rows = []
            } else if gap < 580 {
                return
            } else if stableClock {
                // Even a jump smaller than a sample interval can cross
                // an entry's 24-hour expiry. Keep the same
                // bounded recovery window if wall time alone would evict
                // a reading. It stays hidden until the clock is corrected.
                let observed = last.time.addingTimeInterval(elapsed + now.timeIntervalSince(entry.time))
                if gap - elapsed > 580 || rows.contains(where: { observed < $0.expiry && $0.expiry <= now }) {
                    preserveCurrentWindow()
                }
            }
        }
        ageWindows(by: remaining)
        rows.removeAll { $0.expiry <= now }
        rows.append(entry)
        if rows.count > Self.rowLimit { rows.removeFirst(rows.count - Self.rowLimit) }
    }

    func visible(at now: Date, proximity: Bool) -> [EnvironmentEntry] {
        guard Self.plausible(now) else { return [] }
        let readings = recovery(at: now).map { windows[$0].rows } ?? rows
        return readings.filter {
            Self.plausible($0.time) && $0.time <= now && now < $0.expiry &&
                (!proximity || ($0.proximity != nil && $0.proximity != .unavailable))
        }.sorted { $0.time < $1.time }
    }

    func result(at now: Date, logging: Bool, proximity: Bool,
                zone: TimeZone = .autoupdatingCurrent, includeIlluminance: Bool = true) -> RoomCommand.Object {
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
            let lux = includeIlluminance ? row.lightLux.flatMap { Illuminance(lux: $0)?.csv } : nil
            return [stamp, lux ?? "", row.screenPercent.map(String.init) ?? ""].joined(separator: ",")
        }
        return ["logging": true, "count": lines.count, "csv": ([header] + lines).joined(separator: "\n")]
    }
}
