#if os(iOS)
import Foundation

/// Only changes that narrow access or remove data can be retried. No
/// history contents, contact names, numbers or pairing keys are copied.
struct PhoneRestriction: Codable, Equatable {
    private enum Rule: Codable, Equatable {
        case block(PhoneScope), askAgain(PhoneScope)
        case clearContacts, removeContact(String), mute(String)
        case clearCalls, clearNotes, forget, requirePhone
        case stopSaving, stopNotes, stopReconnecting, stopOwnerAccess, stopVoice
        case stopEnvironment, retireMeter(UUID), requireNearPhone, stopDialing
    }

    let owner: String?
    private let rules: [Rule]
    var clearsCalls: Bool { rules.contains(.clearCalls) }

    init?(from prior: PhoneArchive, to next: PhoneArchive) {
        let old = prior.preferences
        let new = next.preferences
        var changes = [Rule]()
        for scope in PhoneScope.allCases where old.reads[scope] != new.reads[scope] {
            if new.reads[scope] == .blocked { changes.append(.block(scope)) }
            if old.reads[scope] == .ongoing && new.reads[scope] == .ask { changes.append(.askAgain(scope)) }
        }
        if !old.selectedContacts.isEmpty && new.selectedContacts.isEmpty {
            changes.append(.clearContacts)
        } else {
            for id in old.selectedContacts.subtracting(new.selectedContacts).sorted() {
                changes.append(.removeContact(id))
            }
        }
        for id in new.mutedSources.subtracting(old.mutedSources).sorted() { changes.append(.mute(id)) }
        if !prior.history.calls.isEmpty && next.history.calls.isEmpty { changes.append(.clearCalls) }
        if !prior.history.notices.isEmpty && next.history.notices.isEmpty { changes.append(.clearNotes) }
        if prior.trust != nil && next.trust == nil { changes.append(.forget) }
        if !old.requiresPhone && new.requiresPhone { changes.append(.requirePhone) }
        if old.savesCalls && !new.savesCalls { changes.append(.stopSaving) }
        if old.receivesNotes && !new.receivesNotes { changes.append(.stopNotes) }
        if old.autoConnect && !new.autoConnect { changes.append(.stopReconnecting) }
        if old.allowOwnerAccess && !new.allowOwnerAccess { changes.append(.stopOwnerAccess) }
        if old.spokenDecisions == true && new.spokenDecisions != true { changes.append(.stopVoice) }
        if old.logging && !new.logging { changes.append(.stopEnvironment) }
        if let removed = prior.lightSensor, removed != next.lightSensor { changes.append(.retireMeter(removed)) }
        if old.systemDialing != false && new.systemDialing == false { changes.append(.stopDialing) }
        if old.announcementsNearOnly != true && new.announcementsNearOnly == true {
            changes.append(.requireNearPhone)
        }
        guard !changes.isEmpty else { return nil }
        owner = prior.owner
        rules = changes
    }

    func apply(to archive: inout PhoneArchive) throws {
        guard owner == archive.owner, !rules.isEmpty else { throw NearbyWire.Problem.storage }
        for rule in rules {
            switch rule {
            case .block(let scope): archive.preferences.reads[scope] = .blocked
            case .askAgain(let scope):
                if archive.preferences.reads[scope] == .ongoing { archive.preferences.reads[scope] = .ask }
            case .clearContacts: archive.preferences.clearContacts()
            case .removeContact(let id): archive.preferences.removeContact(id)
            case .mute(let id): archive.preferences.mutedSources.insert(id)
            case .clearCalls: archive.history.eraseCalls()
            case .clearNotes: archive.history.eraseNotices()
            case .forget: archive.forgetPhone()
            case .requirePhone: archive.preferences.requiresPhone = true
            case .stopSaving: archive.preferences.savesCalls = false
            case .stopNotes: archive.preferences.receivesNotes = false
            case .stopReconnecting: archive.preferences.autoConnect = false
            case .stopOwnerAccess: archive.preferences.allowOwnerAccess = false
            case .stopVoice: archive.preferences.spokenDecisions = false
            case .stopEnvironment:
                archive.preferences.recordsEnvironment = false
                archive.environment = nil
            case .retireMeter(let retired):
                // A successful replacement can outlive cleanup of this marker.
                // Never discard the new selection or re-enable the old one.
                if archive.lightSensor == retired {
                    archive.lightSensor = nil
                    archive.discardMeterReadings()
                }
            case .requireNearPhone: archive.preferences.announcementsNearOnly = true
            case .stopDialing: archive.preferences.systemDialing = false
            }
        }
    }
}

extension PhoneArchive {
    mutating func discardMeterReadings() {
        environment?.removeIlluminance()
        if preferences.reads[.light] == .ongoing { preferences.reads[.light] = .ask }
    }

    mutating func forgetPhone() {
        trust = nil
        environment = nil
        preferences.autoConnect = false
        preferences.allowOwnerAccess = false
        preferences.receivesNotes = false
        preferences.savesCalls = false
        preferences.knownSources.removeAll()
        preferences.mutedSources.removeAll()
        history.eraseNotices()
        history.eraseCalls()
        for scope in PhoneScope.allCases where preferences.reads[scope] == .ongoing {
            preferences.reads[scope] = .ask
        }
    }
}

/// A single writer, with all observation and disclosure stopped on error.
/// The next verified mount must replay the restriction before publishing any
/// part of the snapshot. Keep a volatile copy even if all stores refuse I/O.
@MainActor final class PhoneArchiveStore {
    private let device: PhoneDevice
    private var pending: PhoneRestriction?
    private(set) var recorded = false
    var needsRetry: Bool { pending != nil }

    init(_ device: PhoneDevice) { self.device = device }

    func recordIfNeeded() {
        guard let pending, !recorded else { return }
        do {
            try device.recordRestriction(pending)
            recorded = true
        } catch {
            // An independent snapshot write may still succeed. Otherwise
            // keep the phone suspended and retry on the same registration.
        }
    }

    func save(_ next: PhoneArchive, replacing prior: PhoneArchive) throws {
        guard pending == nil, next.owner == prior.owner else { throw NearbyWire.Problem.storage }
        pending = PhoneRestriction(from: prior, to: next)
        try write(next)
    }

    private func write(_ next: PhoneArchive) throws {
        recordIfNeeded()
        do {
            try device.save(next)
            if needsRetry {
                guard try device.load() == next else { throw NearbyWire.Problem.storage }
                try finishRestriction()
            }
        } catch {
            recordIfNeeded()
            throw error
        }
    }

    private func finishRestriction() throws {
        try device.clearRestriction()
        pending = nil
        recorded = false
    }

    func load(owner: String?) throws -> (archive: PhoneArchive, clearedCalls: Bool) {
        let saved = try device.load()
        if let saved, saved.owner != owner {
            try erase()
            return (PhoneArchive(owner: owner), false)
        }
        if let pending, pending.owner != owner {
            self.pending = nil
            recorded = false
        }
        if let record = try device.readRestriction() {
            if record.owner == owner {
                guard pending == nil || pending == record else { throw NearbyWire.Problem.storage }
                pending = record
                recorded = true
            } else {
                // A stale receipt must never edit the new owner's archive.
                try device.clearRestriction()
            }
        }
        var next = saved ?? PhoneArchive(owner: owner)
        guard let pending else { return (next, false) }
        try pending.apply(to: &next)
        if next != saved { try write(next) }
        else { try finishRestriction() }
        return (next, pending.clearsCalls)
    }

    func erase() throws {
        try device.erase()
        pending = nil
        recorded = false
    }
}
#endif
