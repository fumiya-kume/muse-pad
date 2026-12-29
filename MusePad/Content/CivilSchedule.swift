import Foundation

/// Minutes on the local wall clock. Never add 86,400 seconds to repeat a date.
struct RoomMinute: Codable, Equatable, Comparable, CustomStringConvertible {
    let minutes: Int

    init(_ text: String) throws {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...2).contains(parts[0].utf8.count), parts[1].utf8.count == 2,
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let hour = Int(parts[0]), let minute = Int(parts[1]), hour < 24, minute < 60 else {
            throw RoomFailure("Expected local time HH:MM")
        }
        minutes = hour * 60 + minute
    }

    init(at date: Date, calendar: Calendar = .autoupdatingCurrent) {
        minutes = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
    }

    private init(minutes: Int) { self.minutes = minutes }

    func shifted(by offset: Int) -> Self {
        Self(minutes: (minutes + offset % 1440 + 1440) % 1440)
    }

    var description: String { String(format: "%02d:%02d", minutes / 60, minutes % 60) }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.minutes < rhs.minutes }
}

struct RoomSpan: Codable, Equatable, CustomStringConvertible {
    let from: RoomMinute
    let to: RoomMinute

    init(from: RoomMinute, to: RoomMinute) throws {
        guard from != to else { throw RoomFailure("Use two different times") }
        self.from = from
        self.to = to
    }

    static func window(_ fields: RoomCommand.Object) throws -> Self? {
        if fields["from"] == nil && fields["to"] == nil { return nil }
        guard let from = fields["from"] as? String, let to = fields["to"] as? String else {
            throw RoomFailure("Provide both from and to")
        }
        return try Self(from: RoomMinute(from), to: RoomMinute(to))
    }

    var description: String { "\(from)–\(to)" }

    func contains(_ time: RoomMinute) -> Bool {
        from < to ? time >= from && time < to : time >= from || time < to
    }
}

struct PanelNotice: Codable, Equatable, Identifiable {
    let id: UUID
    let name: String
    let request: String
    let layout: CardLayout
    let span: RoomSpan
    /// ISO weekday, Monday = 1. Empty array means daily.
    let weekdays: [Int]
    let created: Date

    static let dayNames = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    init(_ fields: RoomCommand.Object, at creation: Date) throws {
        id = UUID()
        created = creation
        name = try SpaceInput.name(fields["name"])
        request = try SpaceInput.string(fields["request"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...600).contains(request.count), !request.contains("\0") else {
            throw RoomFailure("Request must have 1 to 600 characters")
        }
        layout = try CardLayout(fields)
        let from = try RoomMinute(SpaceInput.string(fields["time"]))
        let to = try fields["until"].map { try RoomMinute(SpaceInput.string($0)) } ?? from.shifted(by: 180)
        span = try RoomSpan(from: from, to: to)
        var set = Set<Int>()
        if let input = fields["days"] {
            let tokens = try SpaceInput.string(input).lowercased().split { $0.isWhitespace || $0 == "," }
            guard !tokens.isEmpty else { throw RoomFailure("Missing weekdays") }
            for token in tokens {
                guard let i = Self.dayNames.firstIndex(where: {
                    token == $0.lowercased() || token == $0.lowercased().prefix(3)
                }) else { throw RoomFailure("Invalid weekday") }
                set.insert(i + 1)
            }
        }
        weekdays = set.sorted()
    }

    var days: String {
        weekdays.map { String(Self.dayNames[$0 - 1].prefix(3)) }.joined(separator: ",")
    }

    var summary: RoomCommand.Object {
        ["name": name, "time": span.from.description, "until": span.to.description,
         "days": days, "side": layout.side, "size": layout.size, "request": request]
    }

    var receipt: RoomCommand.Object {
        ["saved": name, "asks_at": span.from.shifted(by: -10).description, "shows": span.description,
         "days": days.isEmpty ? "every day" : days,
         "note": "For a preview now, send a separate widget. Automatic preparation starts at the next eligible time."]
    }

    var instruction: String {
        """
        Automatic MusePad request. Do not call, ring or send a chat response.
        Prepare \(name) on the \(layout.side), size \(layout.size), CSS \(layout.canvas), from \(span.from) to \(span.to) local time.
        Use widget.save with that daily window or widget.save_data for its existing matching template.
        Keep it private until the display window. Do not use widget.show.
        Requested information follows.
        \(request)
        """
    }

    struct Occurrence: Equatable {
        let day: Int
        let trigger: Date
    }

    /// The display day defines both the weekday filter and the durable once-only key.
    /// A missing civil time advances to the first valid minute. A repeated time uses its first occurrence.
    func due(at now: Date, after lastDay: Int?, zone: TimeZone = .autoupdatingCurrent) -> Occurrence? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = calendar.startOfDay(for: now)
        for offset in [-1, 0, 1] {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today) else { continue }
            let weekday = (calendar.component(.weekday, from: day) + 5) % 7 + 1
            guard weekdays.isEmpty || weekdays.contains(weekday),
                  let start = calendar.date(bySettingHour: span.from.minutes / 60,
                                            minute: span.from.minutes % 60, second: 0, of: day,
                                            matchingPolicy: .nextTime, repeatedTimePolicy: .first),
                  calendar.isDate(start, inSameDayAs: day) else { continue }
            let trigger = start.addingTimeInterval(-600)
            guard created <= trigger, (0...3600).contains(now.timeIntervalSince(trigger)) else { continue }
            let number = calendar.component(.year, from: day) * 10000 +
                calendar.component(.month, from: day) * 100 + calendar.component(.day, from: day)
            if let lastDay, number <= lastDay { continue }
            return Occurrence(day: number, trigger: trigger)
        }
        return nil
    }
}
