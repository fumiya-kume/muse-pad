import Foundation
import CoreFoundation

struct CabinVersion: Comparable, Hashable {
    let parts: [Int]
    init?(_ text: String) {
        let bare = text.first == "v" ? String(text.dropFirst()) : text
        let fields = bare.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(fields.count), fields.allSatisfy({
            (1...6).contains($0.count) && $0.utf8.allSatisfy { (48...57).contains($0) } &&
                ($0 == "0" || !$0.hasPrefix("0"))
        }) else { return nil }
        parts = fields.compactMap { Int($0) } + Array(repeating: 0, count: 3 - fields.count)
    }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
    var text: String { parts.map(String.init).joined(separator: ".") }
}

struct PublishedBuild: Identifiable, Equatable {
    let version: CabinVersion
    let date: String
    let notes: ReleaseNotes
    var id: String { version.text }
    var changes: [String] { notes.changes(in: .current) }

    init(version: CabinVersion, date: String, notes: ReleaseNotes) {
        self.version = version
        self.date = date
        self.notes = notes
    }

    init(version: CabinVersion, date: String, changes: [String]) {
        self.init(version: version, date: date, notes: ReleaseNotes(changes.joined(separator: "\n")))
    }
}

/// Only completed catalog reads produce a report. An empty catalog is valid, but
/// cannot establish that a development build is the latest published version.
struct ReleaseReport {
    enum Status { case current, unpublished, newer }
    let current: String
    let catalog: [PublishedBuild]

    var installedDate: String? {
        guard let installed = CabinVersion(current) else { return nil }
        return catalog.first { $0.version == installed }?.date
    }

    var available: PublishedBuild? {
        guard let installed = CabinVersion(current), let latest = catalog.first,
              latest.version > installed else { return nil }
        return latest
    }

    var status: Status {
        if available != nil { return .newer }
        return installedDate == nil ? .unpublished : .current
    }

    var update: [String: Any] { response(installRequested: false, handoff: .idle) }

    func response(installRequested: Bool, handoff: ReleasePageState) -> [String: Any] {
        let note: String
        switch status {
        case .current: note = "This is the latest published version."
        case .unpublished: note = "This build has no matching published release."
        case .newer: note = "A newer version is published."
        }
        return [
            "current": current, "current_date": installedDate as Any? ?? NSNull(),
            "available": available?.id as Any? ?? NSNull(),
            "available_date": available?.date as Any? ?? NSNull(),
            "automatic": "off", "installing": false,
            "note": note + (installRequested ? " Installation was requested but this build cannot install updates." :
                            " Release check only.") + handoff.report +
                    " No automatic install schedule. Obtain a signed build from your distributor or build with Xcode."
        ]
    }
}

enum ReleaseCadence {
    typealias Instant = ContinuousClock.Instant
    static let sharedSeconds: TimeInterval = 60

    private static func interval(initial: Bool, failed: Bool) -> TimeInterval {
        initial ? 180 : (failed ? 600 : 6 * 3600)
    }

    static func next(launch: Date, lastAttempt: Date?, failed: Bool = false) -> Date {
        (lastAttempt ?? launch).addingTimeInterval(interval(initial: lastAttempt == nil, failed: failed))
    }

    static func reuse(completion: Date?, now: Date) -> Bool {
        guard let completion else { return false }
        return (0..<sharedSeconds).contains(now.timeIntervalSince(completion))
    }

    /// Use elapsed time, including device sleep, for decisions within a launch.
    static func next(launch: Instant, lastAttempt: Instant?, failed: Bool = false) -> Instant {
        let delay = interval(initial: lastAttempt == nil, failed: failed)
        return (lastAttempt ?? launch).advanced(by: .seconds(delay))
    }

    static func reuse(completion: Instant?, now: Instant) -> Bool {
        guard let completion else { return false }
        return now >= completion && now < completion.advanced(by: .seconds(sharedSeconds))
    }

    /// Only the UI needs a civil date. Recalculate it after a clock correction.
    static func displayed(_ deadline: Instant, at instant: Instant, now: Date) -> Date {
        let remaining = instant.duration(to: deadline).components
        return now.addingTimeInterval(Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18)
    }
}

enum ReleaseCatalog {
    static let repository = "fumiya-kume/muse-pad"
    static let page = "https://github.com/" + repository + "/releases"
    private static let pageSize = 100
    static let endpoint = "https://api.github.com/repos/" + repository + "/releases?per_page=\(pageSize)"
    static let maximumBytes = 1_048_576
    static let maximumPages = 8

    /// The publisher supplies a calendar date. Format that day for the
    /// viewer without applying a time zone offset or changing wire fields.
    static func displayedDate(_ published: String, locale: Locale = .current) -> String {
        let fields = published.split(separator: "-", omittingEmptySubsequences: false)
        guard fields.map({ $0.count }) == [4, 2, 2], let year = Int(fields[0]),
              let month = Int(fields[1]), let day = Int(fields[2]),
              let utc = TimeZone(secondsFromGMT: 0) else { return published }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let components = DateComponents(year: year, month: month, day: day)
        guard components.isValidDate(in: calendar), let date = calendar.date(from: components) else { return published }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = utc
        formatter.dateStyle = .long
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    private struct Entry: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let published_at: String?
        let html_url: String
        let body: String?
    }

    /// Interpret only page numbers from the publisher's Link field. The
    /// request URL is always constructed locally, including for numeric
    /// repository aliases that can appear in pagination metadata.
    private static func pagination(_ field: String?, number: Int) throws -> [String: Int] {
        guard let field else { return [:] }
        let invalid = RoomFailure("Invalid release pagination")
        guard field.utf8.count <= 4096 else { throw invalid }
        var pages = [String: Int]()
        for part in field.split(separator: ",", omittingEmptySubsequences: false) {
            let item = part.trimmingCharacters(in: .whitespaces)
            guard item.first == "<", let end = item.firstIndex(of: ">"),
                  let target = URLComponents(string: String(item[..<end].dropFirst())),
                  target.scheme == "https", target.host == "api.github.com", target.port == nil,
                  target.user == nil, target.password == nil, target.fragment == nil,
                  let query = target.queryItems, query.count == 2,
                  query.contains(URLQueryItem(name: "per_page", value: String(pageSize))),
                  let raw = query.first(where: { $0.name == "page" })?.value,
                  let index = Int(raw), String(index) == raw, (1...maximumPages).contains(index)
            else { throw invalid }
            let path = target.percentEncodedPath
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            let numeric = components.count == 4 && components[0].isEmpty && components[1] == "repositories" &&
                !components[2].isEmpty && components[2].utf8.allSatisfy { (48...57).contains($0) } &&
                components[3] == "releases"
            guard path.lowercased() == "/repos/\(repository)/releases" || numeric else { throw invalid }
            let parameter = item[item.index(after: end)...].filter { $0 != " " && $0 != "\t" }.lowercased()
            guard let relation = ["first", "prev", "next", "last"].first(where: {
                parameter == ";rel=\"\($0)\"" || parameter == ";rel=\($0)"
            }), pages[relation] == nil else { throw invalid }
            pages[relation] = index
        }
        guard pages["first"].map({ $0 == 1 }) != false,
              pages["prev"].map({ $0 == number - 1 }) != false,
              pages["next"].map({ $0 == number + 1 }) != false,
              pages["last"].map({ $0 >= number }) != false else { throw invalid }
        return pages
    }

    /// Nothing can consume a partial history. The page count and byte
    /// budget cover the entire lookup, including drafts and prereleases.
    struct Scan {
        private var number = 1
        private var last: Int?
        private var promised = false
        private var published = false
        private var seen = Set<String>()
        private var builds = [CabinVersion: PublishedBuild]()
        private(set) var remaining = maximumBytes

        var url: URL? {
            guard (1...maximumPages).contains(number) else { return nil }
            return URL(string: number == 1 ? endpoint : endpoint + "&page=\(number)")
        }

        mutating func include(_ bytes: Data, link: String?) throws -> [PublishedBuild]? {
            let invalid = RoomFailure("Incomplete release catalog")
            let current = number
            number = 0 // A failure retires the whole scan.
            guard (1...maximumPages).contains(current), bytes.count <= remaining else { throw invalid }
            remaining -= bytes.count
            let rows = try JSONDecoder().decode([Entry].self, from: bytes)
            guard rows.count <= pageSize, !rows.isEmpty || !promised else { throw invalid }
            let pages = try pagination(link, number: current)
            if let reported = pages["last"] {
                guard last == nil || last == reported else { throw invalid }
                last = reported
            }
            let next = pages["next"] != nil
            if let last {
                guard current <= last, next == (current < last) else { throw invalid }
            }
            let time = ISO8601DateFormatter()
            for row in rows {
                // A shifted or repeated page cannot prove a complete read.
                guard seen.insert(row.tag_name).inserted else { throw invalid }
                guard !row.draft && !row.prerelease else { continue }
                published = true
                guard row.html_url == page + "/tag/" + row.tag_name else {
                    if row.html_url.hasPrefix(page + "/") { throw invalid }
                    continue
                }
                guard let value = CabinVersion(row.tag_name), let stamp = row.published_at,
                      time.date(from: stamp) != nil else { throw invalid }
                if builds[value] == nil {
                    builds[value] = PublishedBuild(version: value, date: String(stamp.prefix(10)),
                                                   notes: ReleaseNotes(row.body ?? ""))
                }
            }
            // When there is no final-page indication, probe the fixed next
            // page after a full response. An empty probe is legitimate only
            // if the publisher did not advertise another page.
            if next || (rows.count == pageSize && last == nil) {
                guard !rows.isEmpty, current < maximumPages, remaining > 0 else { throw invalid }
                number = current + 1
                promised = next
                return nil
            }
            guard !published || !builds.isEmpty else { throw invalid }
            return builds.values.sorted { $0.version > $1.version }
        }
    }

    static func parse(_ bytes: Data) throws -> [PublishedBuild] {
        var scan = Scan()
        guard let builds = try scan.include(bytes, link: nil) else { throw RoomFailure("Incomplete release catalog") }
        return builds
    }

    static func history(_ versions: [PublishedBuild], exact: String?, since: String?) throws -> [PublishedBuild] {
        var result = versions.sorted { $0.version > $1.version }
        if let since {
            guard let lower = CabinVersion(since), versions.contains(where: { $0.version == lower }) else {
                throw RoomFailure("Unknown release")
            }
            result = result.filter { $0.version > lower }
        }
        if let exact {
            guard let requested = CabinVersion(exact), versions.contains(where: { $0.version == requested }) else {
                throw RoomFailure("Unknown release")
            }
            result = result.filter { $0.version == requested }
        }
        return result
    }
}

enum CabinPercentage {
    static func parse(_ value: Any?) throws -> Int {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue,
              (0...100).contains(number.doubleValue) else { throw RoomFailure("Expected a whole percent from 0 to 100") }
        return number.intValue
    }
    static func level(_ percent: Int) -> Int { min(255, max(1, Int((Double(percent) * 2.55).rounded()))) }
}

enum ReleasePageState: Equatable {
    case idle, waiting, opening, opened, failed, cancelled

    var report: String {
        switch self {
        case .idle: return ""
        case .waiting: return " Waiting for a safe time to open the release page."
        case .opening: return " Requested the external release page."
        case .opened: return " The system accepted the release page handoff."
        case .failed: return " The release page could not be opened."
        case .cancelled: return " The release page handoff was cancelled."
        }
    }
}

/// Protected with the grant. Store the exact version at the writer boundary
/// even if its receipt is lost. A rollback cannot replay an older notice.
struct ReleaseConsent: Codable, Equatable {
    let owner: String
    var last: String
    var thread: UUID
    private(set) var deviceChatGeneration: UUID?
    private(set) var announced: Set<String>?
    private var announcedThrough: String?
    private(set) var retryAfter: Date?
    private(set) var serviceDelay: LinkCooldown?

    // A launch can observe an upgrade without a usable connection. Keep
    // that change separate from the durable submission and retry markers.
    private struct Change: Codable, Equatable {
        let previous: String
        let installed: String
    }
    private var pendingChange: Change?

    /// Only this part of the grant may survive switching sharing off.
    /// No authority, conversation, launch, delivery queue or deadline.
    struct Receipts: Codable, Equatable {
        static let capacity = 4_096
        let versions: Set<String>
        let through: String?

        var valid: Bool {
            guard !versions.isEmpty, versions.count + (through == nil ? 0 : 1) <= Self.capacity else { return false }
            let floor = through.flatMap(CabinVersion.init)
            guard floor?.text == through else { return false }
            return versions.allSatisfy { text in
                guard let version = CabinVersion(text), version.text == text else { return false }
                return floor.map { version > $0 } ?? true
            }
        }
    }

    var receipts: Receipts? {
        guard let announced, !announced.isEmpty else { return nil }
        return Receipts(versions: announced, through: announcedThrough)
    }

    func restored(at now: LinkInstant) -> Self? {
        guard receipts?.valid != false, announcedThrough == nil || receipts != nil,
              serviceDelay?.isValidRetry != false,
              retryAfter?.timeIntervalSinceReferenceDate.isFinite != false else { return nil }
        if let change = pendingChange {
            guard let from = CabinVersion(change.previous), let to = CabinVersion(change.installed),
                  from != to else { return nil }
        }
        var copy = self
        copy.serviceDelay = LinkCooldown.restoredRetry(serviceDelay, deadline: retryAfter, at: now)
        if copy.serviceDelay == nil { copy.retryAfter = nil }
        return copy
    }

    func retryWait(at now: LinkInstant) -> TimeInterval {
        LinkCooldown.restoredRetry(serviceDelay, deadline: retryAfter, at: now)?.remaining(at: now.elapsed) ?? 0
    }

    init(owner: String, last: String, thread: UUID, receipts: Receipts? = nil, deviceChatGeneration: UUID? = nil) {
        self.owner = owner
        self.last = last
        self.thread = thread
        self.deviceChatGeneration = deviceChatGeneration
        self.announced = receipts?.versions
        self.announcedThrough = receipts?.through
    }

    /// Missing on both sides denotes the original intact chat book. A
    /// confirmed new book has lost first-post history and needs a fresh ID.
    /// Losing a previously known generation is never proof of a repair.
    func destination(for generation: UUID?) -> Self? {
        if deviceChatGeneration == generation { return self }
        guard let generation else { return nil }
        var copy = self
        copy.deviceChatGeneration = generation
        copy.thread = UUID()
        return copy
    }

    private func alreadySubmitted(_ target: CabinVersion) -> Bool {
        if let floor = announcedThrough.flatMap(CabinVersion.init), target <= floor { return true }
        return announced?.contains(target.text) == true
    }

    /// Record the most recent version seen by this registration, including
    /// offline launches. A second launch of the same version keeps its source.
    func observing(_ current: String) -> Self {
        let source = pendingChange?.installed ?? last
        guard let installed = CabinVersion(current), let previous = CabinVersion(source),
              previous != installed else { return self }
        var copy = self
        if installed == CabinVersion(last) || alreadySubmitted(installed) {
            // A rollback to the stored baseline or an announced version
            // cannot earn another post, even for grants predating the ledger.
            copy.last = current
            copy.pendingChange = nil
        } else {
            copy.pendingChange = Change(previous: source, installed: current)
        }
        return copy
    }

    private func sourceVersion(for current: String) -> String {
        guard let change = pendingChange else { return last }
        return CabinVersion(change.installed) == CabinVersion(current) ? change.previous : change.installed
    }

    func needsNotice(for current: String) -> Bool {
        guard let installed = CabinVersion(current), let baseline = CabinVersion(last), installed != baseline,
              let previous = CabinVersion(sourceVersion(for: current)), installed != previous else { return false }
        return !alreadySubmitted(installed)
    }

    func submitted(_ current: String) -> Self? {
        guard needsNotice(for: current), let version = CabinVersion(current) else { return nil }
        var copy = self
        copy.last = current
        copy.pendingChange = nil
        copy.retryAfter = nil
        copy.serviceDelay = nil
        var versions = announced ?? []
        versions.insert(version.text)
        if versions.count + (announcedThrough == nil ? 0 : 1) > Receipts.capacity {
            // Even after thousands of distinct upgrades, never forget that
            // an old version may have received a post. Keep exact recent
            // versions and silence the range up through the displaced one.
            let sorted = versions.compactMap(CabinVersion.init).sorted()
            guard sorted.count == versions.count else { return nil }
            copy.announcedThrough = sorted[sorted.count - Receipts.capacity].text
            versions = Set(sorted.suffix(Receipts.capacity - 1).map { $0.text })
        }
        copy.announced = versions
        return copy
    }

    /// Restore only the exact grant the writer started from. A 503 can
    /// defer an unsent subscription, never revoke a POST receipt.
    func recovering(_ current: String, saved: Self, failure: Error, now: Date,
                    uptime: TimeInterval = LinkInstant.uptime) -> Self? {
        guard let sent = submitted(current), saved == self || saved == sent else { return nil }
        var retry = self
        let wait: TimeInterval?
        if let refusal = failure as? LinkDevicePost.Declined {
            guard saved == sent else { return nil }
            wait = refusal.retryAfter
        } else {
            guard case LinkFailure.http(let code, let delay) = failure,
                  LinkDevicePost.wasRejected(code) || (saved == self && code == 503) else { return nil }
            if code == 404 || code == 410 { retry.thread = UUID() }
            wait = code == 429 || code == 503 ? delay : nil
        }
        if let delay = wait, delay.isFinite {
            let seconds = min(3600, max(30, delay))
            retry.retryAfter = now.addingTimeInterval(seconds)
            retry.serviceDelay = LinkCooldown(start: uptime, duration: seconds)
        } else {
            retry.retryAfter = nil
            retry.serviceDelay = nil
        }
        return retry
    }

    func notice(_ current: String) -> String {
        // Both version strings have already passed the strict numeric parser.
        "MusePad " + current + " (previously " + sourceVersion(for: current) +
            "). Please check device.guide again for supported capabilities."
    }
}
