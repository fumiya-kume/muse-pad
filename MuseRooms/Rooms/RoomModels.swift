#if os(iOS) || os(macOS) || os(Linux)
import Foundation

/// Errors sent over the gadget link must never include a file URL, credential or response body.
struct RoomIssue: LocalizedError, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
    var errorDescription: String? { description }
}

struct RoomArguments {
    let values: [String: Any]

    func string(_ key: String, default fallback: String = "") -> String {
        (values[key] as? String ?? fallback).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func choice(_ key: String, _ choices: [String]) throws -> String {
        let value = string(key).lowercased()
        if value.isEmpty && (values[key] == nil || values[key] is String) { return choices[0] }
        guard choices.contains(value) else { throw RoomIssue("Invalid \(key). Use \(choices.joined(separator: ", ")).") }
        return value
    }

    func name() throws -> String {
        let value = string("name").lowercased()
        guard Self.validName(value) else { throw RoomIssue("Use 1–32 letters a-z, digits, underscores or hyphens.") }
        return value
    }

    static func validName(_ value: String) -> Bool {
        (1...32).contains(value.utf8.count) && value.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    /// Only a path on the paired VM can be requested. The connection separately enforces its root.
    func path() throws -> String {
        let path = string("path")
        let local = path.hasPrefix("sandbox://") ? String(path.dropFirst(10)) : path
        guard !local.isEmpty, local.utf8.count <= 2_048, !local.contains("://"),
              !local.contains(where: { "\\?#\0".contains($0) }),
              !local.split(separator: "/").contains("..") else {
            throw RoomIssue("Give a path on this VM, for example workspace/room.mp4.")
        }
        return path
    }

    func words() throws -> [String] {
        guard let raw = values["words"] as? [String] else { throw RoomIssue("words must be an array of short names.") }
        var result = [String]()
        for word in raw {
            let value = word.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty, value.count <= 16, !result.contains(value) { result.append(value) }
            if result.count == 5 { break }
        }
        return result
    }

    func displaySeconds(inCall: Bool) throws -> Int {
        if let value = values["seconds"] {
            guard let n = value as? Int else { throw RoomIssue("seconds must be a whole number.") }
            return min(600, max(5, n))
        }
        if let value = values["minutes"] {
            guard let n = value as? Int else { throw RoomIssue("minutes must be a whole number.") }
            return min(720, max(1, n)) * 60
        }
        return inCall ? 30 : 600
    }
}

/// Clock time in the device time zone. It survives travel without shifting a daily schedule.
struct RoomTime: Codable, Equatable, Comparable, CustomStringConvertible {
    let minute: Int

    init?(_ value: String) {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...2).contains(parts[0].count), parts[1].count == 2,
              parts.joined().utf8.allSatisfy({ (48...57).contains($0) }),
              let h = Int(parts[0]), let m = Int(parts[1]), h < 24, m < 60 else { return nil }
        minute = h * 60 + m
    }

    init(_ date: Date, calendar: Calendar = .current) {
        minute = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
    }

    private init(minute: Int) { self.minute = minute }
    func shifted(_ by: Int) -> RoomTime { RoomTime(minute: (minute + by + 1440) % 1440) }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.minute < rhs.minute }
    var description: String { String(format: "%02d:%02d", minute / 60, minute % 60) }
    var night: Bool { minute < 360 || minute >= 1080 }
}

struct RoomWindow: Codable, Equatable {
    let from: RoomTime
    let to: RoomTime

    static func parse(_ args: RoomArguments) throws -> Self? {
        let start = args.string("from"), end = args.string("to")
        if start.isEmpty, end.isEmpty, args.values["from"] == nil, args.values["to"] == nil { return nil }
        guard let from = RoomTime(start), let to = RoomTime(end), from != to else {
            throw RoomIssue("Give two different times from and to as HH:MM, or leave out both.")
        }
        return RoomWindow(from: from, to: to)
    }

    func contains(_ t: RoomTime) -> Bool {
        from < to ? (from <= t && t < to) : (from <= t || t < to)
    }
}

struct RoomNotice: Codable, Equatable, Identifiable {
    private static let weekdays = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

    var id: String { name }
    let name: String
    let request: String
    let window: RoomWindow
    let days: [String]
    let side: String
    let size: String
    var lastRun: String?
    var time: String { window.from.description }
    var until: String { window.to.description }
    var asksAt: String { window.from.shifted(-10).description }

    init(_ args: RoomArguments) throws {
        name = try args.name()
        request = args.string("request")
        guard !request.isEmpty, request.count <= 600, request.utf8.count <= 8_192 else {
            throw RoomIssue("A notice request must contain 1–600 characters.")
        }
        guard let from = RoomTime(args.string("time")) else { throw RoomIssue("time must be HH:MM.") }
        let end = args.string("until")
        guard let to = end.isEmpty ? from.shifted(180) : RoomTime(end), from != to else {
            throw RoomIssue("until must be HH:MM and differ from time.")
        }
        window = RoomWindow(from: from, to: to)
        var normalized = [String]()
        for day in args.string("days").lowercased().split(whereSeparator: { $0 == "," || $0.isWhitespace }) {
            let short = String(day.prefix(3))
            guard Self.weekdays.contains(short) else { throw RoomIssue("Use days such as mon,tue,wed.") }
            if !normalized.contains(short) { normalized.append(short) }
        }
        days = normalized
        side = try args.choice("side", ["left", "right"])
        size = try args.choice("size", ["card", "full"])
    }

    /// Trigger ten minutes early, including when that falls on the previous day. Derive the
    /// day first, then set the clock so the dates remain correct across daylight saving changes.
    func dueDay(at now: Date, calendar: Calendar = .current) -> String? {
        for delta in 0...1 {
            guard let day = calendar.date(byAdding: .day, value: delta, to: now) else { continue }
            let weekday = Self.weekdays[calendar.component(.weekday, from: day) - 1]
            guard days.isEmpty || days.contains(weekday) else { continue }
            var parts = calendar.dateComponents([.era, .year, .month, .day], from: day)
            parts.hour = window.from.minute / 60
            parts.minute = window.from.minute % 60
            guard let show = calendar.date(from: parts) else { continue }
            let key = "\(parts.era ?? 1)-\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
            let elapsed = now.timeIntervalSince(show) + 600
            if (0...3600).contains(elapsed), key != lastRun { return key }
        }
        return nil
    }

    var message: String {
        """
        [Scheduled notice "\(name)" for MuseRooms on iPad] \(request)
        Make the widget now. Use widget.save with name "\(name)", side \(side), size \(size), from \(time), to \(until).
        If it is a ZIP widget that reads data.json, update its data with widget.save_data.
        This is an automatic request. No chat reply is needed.
        """
    }

    var report: [String: String] {
        ["name": name, "time": time, "until": until, "request": request,
         "days": days.joined(separator: ","), "side": side, "size": size]
    }
}

enum RoomFormat: String, Codable {
    case png, jpg, jpeg, webp, heic, heif
    case mp4, mov, m4v
    case html, htm, zip, json

    var isImage: Bool { [.png, .jpg, .jpeg, .webp, .heic, .heif].contains(self) }
    var isMovie: Bool { [.mp4, .mov, .m4v].contains(self) }
    var isPage: Bool { self == .html || self == .htm || self == .zip }
    var kind: String {
        if isImage { return "image" }
        if isMovie { return "video" }
        return self == .zip ? "zip" : "html"
    }

    func byteLimit(widget: Bool) -> Int {
        if self == .json { return 256 * 1024 }
        if widget { return (self == .html || self == .htm ? 2 : 4) * 1024 * 1024 }
        return (isMovie ? 24 : 8) * 1024 * 1024
    }
}

struct RoomAsset: Codable, Equatable {
    let id: UUID
    let format: RoomFormat
    let updated: Date
    var width = 0
    var height = 0
    var duration = 0.0
    var fileCount = 1

    var filename: String { id.uuidString + "." + format.rawValue }
    func url(in directory: URL) -> URL { directory.appendingPathComponent(filename) }
}

struct RoomWidgetRecord: Codable, Equatable {
    let name: String
    let asset: RoomAsset
    let right: Bool
    let full: Bool
    let window: RoomWindow?
    var words: [String]
    var hosts: RoomWidgetHosts
    var dataAsset: RoomAsset?

    var report: [String: Any] {
        let from: Any? = window?.from.description, to: Any? = window?.to.description
        return ["name": name, "kind": asset.format.kind, "side": right ? "right" : "left",
                "size": full ? "full" : "card", "from": from ?? NSNull(), "to": to ?? NSNull(),
                "hosts": hosts.report, "words": words]
    }
}

struct RoomWidget: Identifiable, Equatable {
    let record: RoomWidgetRecord
    let directory: URL

    var id: String { name }
    var name: String { record.name }
    var full: Bool { record.full }
    var right: Bool { record.right }
    var words: [String] { record.words }
    var file: URL { record.asset.url(in: directory) }
    var dataFile: URL? { record.dataAsset?.url(in: directory) }
    var hostNames: [String] { record.hosts.requested }
    func scheduled(at date: Date) -> Bool { record.window?.contains(RoomTime(date)) ?? false }
}

struct RoomLibrary: Codable, Equatable {
    var day: RoomAsset?
    var night: RoomAsset?
    var actions: [String: RoomAsset] = [:]
    var widgets: [RoomWidgetRecord] = []
    var notices: [RoomNotice] = []
    var noticeChat = UUID()
    var memo = ""

    var filenames: Set<String> {
        let assets = [day, night].compactMap { $0 } + Array(actions.values) +
            widgets.map(\.asset) + widgets.compactMap(\.dataAsset)
        return Set(assets.map(\.filename))
    }

    func scene(night isNight: Bool) -> RoomAsset? {
        guard let day else { return night }
        if isNight, let night, night.updated >= day.updated { return night }
        return day
    }

    static func canonicalAction(_ name: String) -> String {
        let aliases = ["connecting": "connect", "waking": "connect", "listening": "listen",
                       "thinking": "think", "working": "think", "speaking": "speak", "sleeping": "sleep"]
        let suffix = name.hasSuffix("-night") ? "-night" : ""
        let base = String(name.dropLast(suffix.count))
        return (aliases[base] ?? base) + suffix
    }

    func action(_ name: String, night: Bool) -> RoomAsset? {
        let key = Self.canonicalAction(name)
        if night, let special = actions[key + "-night"] { return special }
        return actions[key]
    }
}
#endif
