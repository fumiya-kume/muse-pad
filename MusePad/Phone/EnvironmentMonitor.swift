#if os(iOS)
import Foundation
import UIKit

@MainActor struct EnvironmentSource {
    var now: () -> Date = { .now }
    var instant: () -> ContinuousClock.Instant = { .now }
    var brightness: @MainActor () -> Int? = {
        // UIScreen exposes screen brightness only. There is no supported
        // general-purpose ambient light reading here.
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.windows.contains(where: \.isKeyWindow) }
        guard let value = scene?.screen.brightness, (0...1).contains(value) else { return nil }
        return Int((value * 100).rounded())
    }
    var connection: @MainActor (PhoneTrust?) -> MeasurementLink
    var sample: @MainActor (PhoneTrust, UUID, @escaping @MainActor () -> Bool) async -> [Int]

    init(_ radio: PhoneRadio) {
        connection = { [weak radio] in radio?.link(for: $0) ?? .unavailable }
        sample = { [weak radio] selected, token, allowed in
            await radio?.readings(selected, session: token, allowed: allowed) ?? []
        }
    }
}

@MainActor final class EnvironmentMonitor {
    private struct Recent {
        let identity: NearbyIdentity
        let band: PhoneRange.Band
        let instant: ContinuousClock.Instant
        let date: Date
    }

    var source: EnvironmentSource
    private(set) var revision = UUID()
    private var recent: Recent?
    private var worker: Task<Void, Never>?
    private var clock: (Date, ContinuousClock.Instant)?

    init(_ radio: PhoneRadio) { source = EnvironmentSource(radio) }
    deinit { worker?.cancel() }

    func stop() {
        revision = UUID()
        worker?.cancel()
        worker = nil
        recent = nil
        clock = nil
    }

    func start(_ phone: MusePhone) {
        stop()
        guard phone.usable, phone.archive.preferences.logging else { return }
        let expected = revision
        clock = (source.now(), source.instant())
        worker = Task { [weak phone, weak self] in
            var next = ContinuousClock.now.advanced(by: .seconds(60))
            while !Task.isCancelled {
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                guard let self, let phone, self.revision == expected else { return }
                await self.record(phone)
                next = next.advanced(by: .seconds(600))
                if next <= ContinuousClock.now { next = ContinuousClock.now.advanced(by: .seconds(600)) }
            }
        }
    }

    /// The samples must come from this measurement and this verified peer.
    /// A prior classification can only move a threshold, never supply RSSI.
    func range(_ selected: PhoneTrust?, allowed: @escaping @MainActor () -> Bool) async -> PhoneRange? {
        guard allowed(), !Task.isCancelled else { return nil }
        guard let selected else { return .unavailable }
        let state = source.connection(selected)
        switch state {
        case .unavailable: return .unavailable
        case .unknown: return .unknown
        case .disconnected: return .away
        case .connected(let session):
            let expected = revision
            let current: @MainActor () -> Bool = { [weak self] in
                guard let self else { return false }
                return !Task.isCancelled && self.revision == expected && allowed() &&
                    self.source.connection(selected) == state
            }
            let readings = await source.sample(selected, session, current)
            guard current() else { return nil }
            let now = source.now()
            let instant = source.instant()
            var previous: PhoneRange.Band?
            if let recent, recent.identity == selected.identity,
               (0..<600).contains(now.timeIntervalSince(recent.date)),
               instant >= recent.instant, instant < recent.instant.advanced(by: .seconds(600)) {
                previous = recent.band
            }
            let value = PhoneRange.measure(readings, previous: previous)
            if value.signal != nil {
                recent = Recent(identity: selected.identity, band: value.owner, instant: instant, date: now)
            }
            return value
        }
    }

    /// A large forward or backward jump cannot evict an intact saved day.
    /// Compare consecutive wall and elapsed readings before opening a
    /// separate window after a gap. No missing interval gets a sample.
    func record(_ phone: MusePhone) async {
        let expected = revision
        let session = phone.sessionRevision
        let owner = phone.archive.owner
        let selected = phone.archive.trust
        let allowed: @MainActor () -> Bool = { [weak self, weak phone] in
            guard let self, let phone, self.revision == expected, phone.sessionRevision == session,
                  phone.usable, phone.device.foreground(), phone.archive.preferences.logging,
                  phone.archive.owner == owner, phone.archive.trust?.identity == selected?.identity,
                  phone.bus?.conditions.manualRest == false, phone.bus?.conditions.autoRest == false else { return false }
            return !Task.isCancelled
        }
        guard allowed() else { return }
        let start = source.now()
        let instant = source.instant()
        guard EnvironmentHistory.plausible(start) else { clock = nil; return }
        let previous = clock
        clock = (start, instant)
        var observed: TimeInterval = 0
        if let (wall, priorInstant) = previous {
            let change = start.timeIntervalSince(wall)
            observed = Double(priorInstant.duration(to: instant).components.seconds)
            guard observed >= 0, change >= 0, abs(change - observed) < 10 else { return }
        }
        let screen = source.brightness()
        let value = await range(selected, allowed: allowed)
        guard allowed(), let value else { return }
        let entry = EnvironmentEntry(time: start, screen: screen, range: value)
        phone.storeEnvironment(entry, at: source.now(), elapsed: observed)
    }
}
#endif
