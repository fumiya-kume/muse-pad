import Foundation

/// Only the companion's own explicitly sent notes enter the generic feed.
/// CallKit events have a disjoint representation without caller metadata.
struct PhoneNotice: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let time: Date
    let title: String
    let message: String
    let bundleID: String
    private var generatedTitle: Bool?

    private static func companionHeading(_ language: CabinLanguage) -> String {
        language.select("Note from iPhone", "iPhoneからのメモ", "来自 iPhone 的备忘录", "來自 iPhone 的備忘錄")
    }

    /// The companion supplies a body only. A switch of the app language
    /// changes the generated caption, never the text or the saved identity.
    init(companion note: NearbyNote, time: Date) {
        self.init(id: note.id, time: time, title: Self.companionHeading(.current),
                  message: note.text, bundleID: note.source)
        generatedTitle = true
    }

    func heading(in language: CabinLanguage = .current) -> String {
        // Prior companion notes carried a fixed local heading and no flag.
        let generated = generatedTitle ?? CabinLanguage.allCases.contains { Self.companionHeading($0) == title }
        return generated ? Self.companionHeading(language) : title
    }

    init(id: UUID, time: Date, title: String, message: String, bundleID: String) {
        generatedTitle = false
        self.id = id
        self.time = time
        self.title = PhoneText.capped(title, bytes: 160)
        self.message = PhoneText.capped(message)
        self.bundleID = PhoneText.capped(bundleID, bytes: 180)
    }
}

struct PhoneObservation: Identifiable, Equatable, Sendable {
    var id: UUID
    var outgoing: Bool
    var connected: Bool
    var held: Bool
    var ended: Bool

    var ringing: Bool { !ended && !connected && !outgoing && !held }
}

struct PhoneCallEntry: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case unknown, answered, missed, outgoing
    }
    var id: UUID
    var time: Date
    var outgoing: Bool
    var connected: Bool
    var ended: Bool

    var kind: Kind {
        if outgoing { return .outgoing }
        // An ended event alone is never proof of a missed or rejected call.
        return connected ? .answered : .unknown
    }
}

struct PhoneHistory: Codable, Equatable, Sendable {
    private(set) var notices: [PhoneNotice] = []
    private(set) var calls: [PhoneCallEntry] = []
    static let maximumAge: TimeInterval = 7 * 24 * 60 * 60
    static let maximumItems = 500

    mutating func record(_ note: PhoneNotice, now: Date) {
        notices.removeAll { $0.id == note.id }
        notices.insert(note, at: 0)
        purge(at: now)
    }

    mutating func record(_ call: PhoneObservation, now: Date) {
        if let index = calls.firstIndex(where: { $0.id == call.id }) {
            calls[index].outgoing = calls[index].outgoing || call.outgoing
            calls[index].connected = calls[index].connected || call.connected
            calls[index].ended = calls[index].ended || call.ended
        } else {
            calls.insert(PhoneCallEntry(id: call.id, time: now, outgoing: call.outgoing,
                                        connected: call.connected, ended: call.ended), at: 0)
        }
        purge(at: now)
    }

    mutating func purge(at now: Date) {
        let first = now.addingTimeInterval(-Self.maximumAge)
        notices.removeAll { $0.time <= first || $0.time > now }
        calls.removeAll { $0.time <= first || $0.time > now }
        while notices.count + calls.count > Self.maximumItems {
            if let last = calls.last, notices.last.map({ $0.time >= last.time }) ?? true {
                calls.removeLast()
            } else {
                notices.removeLast()
            }
        }
    }

    mutating func eraseCalls() { calls.removeAll() }
    mutating func eraseNotices() { notices.removeAll() }

    func selectedCalls(kind: PhoneCallEntry.Kind?, query: String?) -> [PhoneCallEntry] {
        // The current observation source supplies no names, numbers or app.
        // An identity search therefore matches nothing, even on the home iPad.
        guard query == nil || query?.isEmpty == true else { return [] }
        return calls.filter { kind == nil || $0.kind == kind }
    }
}

struct PhoneBannerStack: Equatable {
    private(set) var cards = [PhoneNotice]()
    private var quietUntil = Date.distantPast
    // The sender withdraws its last acknowledged ID. During recovery the
    // receipt may refer to a reissued ID for an already visible card.
    private var withdrawals = [UUID: UUID]()

    mutating func show(_ note: PhoneNotice, now: Date) {
        expire(now)
        guard now >= quietUntil, now >= note.time, now.timeIntervalSince(note.time) < 8 else { return }
        remove(note.id)
        cards.append(note)
        if cards.count > 2 { remove(cards[0].id) }
    }

    mutating func suppress(at now: Date) {
        clear()
        quietUntil = now.addingTimeInterval(4)
    }

    mutating func expire(_ now: Date) {
        cards.removeAll { now.timeIntervalSince($0.time) >= 8 || $0.time > now }
        let remaining = Set(cards.map(\.id))
        withdrawals = withdrawals.filter { remaining.contains($0.value) }
    }

    mutating func acknowledge(_ receipt: UUID, for original: UUID) {
        guard original != receipt, withdrawals.count < 40,
              cards.contains(where: { $0.id == original }),
              !cards.contains(where: { $0.id == receipt }) else { return }
        withdrawals[receipt] = original
    }

    mutating func remove(_ id: UUID) {
        let original = withdrawals[id] ?? id
        cards.removeAll { $0.id == original }
        withdrawals = withdrawals.filter { $0.value != original }
    }

    mutating func clear() {
        cards.removeAll()
        withdrawals.removeAll()
    }
}

struct ObservedCalls: Equatable {
    struct Active: Identifiable, Equatable {
        var event: PhoneObservation
        var connectedSince: Date?
        var id: UUID { event.id }
    }

    private(set) var active = [Active]()
    private var hidden = Set<UUID>()
    private var selected: UUID?
    private var ended = [UUID]()
    // An empty observer snapshot does not establish an end. Keep the
    // original display time and dismissal across a longer route change,
    // but never restore on a delayed callback alone.
    private var absent = [Active]()
    var trackedIDs: Set<UUID> { Set(active.map(\.id)).union(absent.map(\.id)) }
    func needsConfirmation(_ id: UUID) -> Bool { absent.contains { $0.id == id } }

    // Never make a saved call active. Only a matching, live observation
    // can inherit the start time or the owner's decision to hide its card.
    func awaitingConfirmation(in snapshot: [PhoneObservation]) -> Self {
        var result = Self()
        result.absent = (active + absent).filter { prior in
            snapshot.contains { current in
                !current.ended && current.id == prior.id && current.outgoing == prior.event.outgoing &&
                    (!prior.event.connected || current.connected)
            }
        }
        result.hidden = hidden.intersection(result.trackedIDs)
        return result
    }

    var busy: Bool { !active.isEmpty }
    private var visible: [Active] { active.filter { !hidden.contains($0.id) } }
    var card: Active? {
        let choices = visible
        if let selected, let current = choices.first(where: { $0.id == selected }) { return current }
        return choices.first { $0.event.ringing } ?? choices.first
    }
    var otherCards: [Active] {
        let main = card?.id
        return visible.filter { $0.id != main }
    }

    private mutating func selectConnected() {
        let speaking = active.filter { $0.event.connected && !$0.event.held }
        if !speaking.contains(where: { $0.id == selected }) { selected = speaking.first?.id }
    }

    mutating func dismiss(_ id: UUID) {
        if active.contains(where: { $0.id == id }) { hidden.insert(id) }
    }

    /// Returns false for duplicate or out-of-order terminal callbacks.
    @discardableResult
    mutating func receive(_ event: PhoneObservation, now: Date, confirmedActive: Bool = false) -> Bool {
        guard !ended.contains(event.id) else { return false }
        let missing = absent.first(where: { $0.id == event.id })
        guard missing == nil || event.ended || confirmedActive else { return false }
        let previous = active.first(where: { $0.id == event.id })
        guard previous?.event != event else { return false }
        absent.removeAll { $0.id == event.id }
        active.removeAll { $0.id == event.id }
        if event.ended {
            hidden.remove(event.id)
            ended.append(event.id)
            if ended.count > 128 { ended.removeFirst() }
        } else {
            // Do not invent a start time if observation began during a call.
            let transition = previous?.event.connected == false && event.connected
            let since = previous?.connectedSince ?? missing?.connectedSince ?? (transition ? now : nil)
            active.insert(Active(event: event, connectedSince: since), at: 0)
        }
        selectConnected()
        return true
    }

    /// A call can disappear during suspension with no terminal callback.
    /// Remove its card silently, leaving the historical outcome unchanged.
    mutating func retain(_ live: Set<UUID>) {
        absent.append(contentsOf: active.filter { !live.contains($0.id) })
        if absent.count > 128 { absent.removeFirst(absent.count - 128) }
        active.removeAll { !live.contains($0.id) }
        hidden.formIntersection(trackedIDs)
        selectConnected()
    }
}

/// Observation can briefly lose the system identifier when an audio route
/// changes. Only that identifier can resume its card. No terminal call or
/// historical outcome is inferred from a missed callback.
struct ObservationWindow {
    private struct Entry {
        let started: ContinuousClock.Instant
        let connected: Bool
        var missing: ContinuousClock.Instant?
        var expiry: ContinuousClock.Instant { started.advanced(by: .seconds(connected ? 4 * 3600 : 180)) }
    }
    private var entries: [UUID: Entry] = [:]
    var monitoring: Bool { !entries.isEmpty }

    func retaining(_ ids: Set<UUID>) -> Self {
        var result = self
        result.entries = entries.filter { ids.contains($0.key) }
        return result
    }

    func expired(_ id: UUID, at now: ContinuousClock.Instant) -> Bool {
        guard let entry = entries[id] else { return false }
        return now >= entry.expiry
    }

    mutating func observe(_ event: PhoneObservation, at now: ContinuousClock.Instant) {
        if event.ended { entries[event.id] = nil; return }
        let connected = event.connected || event.held
        if entries[event.id]?.connected != connected {
            entries[event.id] = Entry(started: now, connected: connected)
        }
        entries[event.id]?.missing = nil
    }

    mutating func refresh(_ current: Set<UUID>, at now: ContinuousClock.Instant,
                          calls: inout ObservedCalls) {
        var keep = Set(calls.active.map(\.id))
        for observed in calls.active {
            let id = observed.id
            guard var entry = entries[id] else { continue }
            if current.contains(id) {
                entry.missing = nil
            } else if let since = entry.missing {
                if now >= since.advanced(by: .seconds(8)) { keep.remove(id) }
            } else { entry.missing = now }
            entries[id] = entry
            if now >= entry.expiry {
                // Never reopen the microphone while the system still reports a call.
                calls.dismiss(id)
            }
        }
        calls.retain(keep)
        // Watch for a returning snapshot even when no callback arrives.
        // Stop polling an absent call at its original observation expiry.
        let tracked = calls.trackedIDs
        entries = entries.filter { id, entry in
            keep.contains(id) || (tracked.contains(id) && now < entry.expiry)
        }
    }
}

enum PhoneScope: String, CaseIterable, Codable, Sendable {
    case notifications, calls, contacts, light, proximity
}

enum PhoneAccess: String, Codable, Sendable {
    case ask, ongoing, blocked
}

/// Bind repeated sharing to the Contacts access the owner reviewed. Under
/// limited access only identifiers already selected on this iPad are kept.
/// Neither names nor numbers are copied into the permission.
enum PhoneContactGrant: Codable, Equatable, Sendable {
    case full
    case limited(Set<String>)

    var isLimited: Bool {
        if case .limited = self { return true }
        return false
    }
}

struct PhonePermissions: Codable, Equatable, Sendable {
    var notifications = PhoneAccess.ask
    var calls = PhoneAccess.ask
    var contacts = PhoneAccess.ask {
        didSet { if contacts != .ongoing { contactGrant = nil } }
    }
    // An older archive cannot prove which system access was reviewed.
    var contactGrant: PhoneContactGrant?
    var light: PhoneAccess?
    var proximity: PhoneAccess?

    subscript(scope: PhoneScope) -> PhoneAccess {
        get {
            switch scope {
            case .notifications: return notifications
            case .calls: return calls
            case .contacts: return contacts
            case .light: return light ?? .ask
            case .proximity: return proximity ?? .ask
            }
        }
        set {
            switch scope {
            case .notifications: notifications = newValue
            case .calls: calls = newValue
            case .contacts: contacts = newValue
            case .light: light = newValue == .ask ? nil : newValue
            case .proximity: proximity = newValue == .ask ? nil : newValue
            }
        }
    }
}

struct PhonePreferences: Codable, Equatable, Sendable {
    var reads = PhonePermissions()
    // Absent in older archives means disabled. A Speech grant alone is never consent.
    var spokenDecisions: Bool?
    var recordsEnvironment: Bool?
    var announcementsNearOnly: Bool?
    var systemDialing: Bool?
    var logging: Bool { recordsEnvironment != false }
    var selectedContacts = Set<String>()
    var savesCalls = false
    var receivesNotes = false
    var knownSources = Set<String>()
    var mutedSources = Set<String>()
    var autoConnect = false
    var requiresPhone = false
    var allowOwnerAccess = false

    // Losing or replacing contact access can invalidate an earlier grant.
    // It cannot lift a refusal. Only the owner can resume blocked requests.
    mutating func clearContacts() {
        selectedContacts.removeAll()
        expireContactGrant()
    }

    mutating func expireContactGrant() {
        if reads.contacts == .ongoing { reads.contacts = .ask }
    }

    mutating func selectContact(_ id: String) {
        guard !id.isEmpty, selectedContacts.count < 32 else { return }
        if selectedContacts.insert(id).inserted { expireContactGrant() }
    }

    mutating func removeContact(_ id: String) {
        selectedContacts.remove(id)
        if selectedContacts.isEmpty { expireContactGrant() }
        else if case .limited(let visible)? = reads.contactGrant {
            reads.contactGrant = .limited(visible.intersection(selectedContacts))
        }
    }

    func accepts(_ source: String) -> Bool {
        receivesNotes && !mutedSources.contains(source)
    }
}
