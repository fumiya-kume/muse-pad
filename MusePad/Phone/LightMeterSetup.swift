#if os(iOS)
import Combine
import CoreBluetooth
import Foundation

private extension MeterOption {
    // The suffix is visible in the picker. The full local identifier
    // breaks ties without trusting a name or the order of advertisements.
    var searchOrder: String { String(id.uuidString.suffix(6)) + id.uuidString }
}

/// One visible selection at a time. Names never leave this visit to settings.
/// A successful test is a local preview, not approval to use the accessory.
@MainActor final class LightMeterSetup: ObservableObject {
    struct Review: Identifiable {
        let id: UUID
        let option: MeterOption
        let amount: Illuminance
        let deadline: ContinuousClock.Instant
    }

    @Published private(set) var options = [MeterOption]()
    @Published private(set) var filter = ""
    @Published private(set) var hasMore = false
    @Published private(set) var scanning = false
    @Published private(set) var testing = false
    @Published private(set) var review: Review?
    @Published private(set) var failure: MeterIssue?

    var discover: @MainActor (@escaping @MainActor () -> Bool, @escaping @MainActor (MeterOption) -> Void) async throws -> Void = {
        current, found in
        try await IlluminanceRadio(selected: nil, allowed: current).scan(found)
    }

    private var visit = UUID()
    private var task: Task<Void, Never>?
    private var reading: MeterReading?
    private var canUse: (@MainActor () -> Bool)?

    /// The system permission sheet can interrupt a scan. Its old results
    /// must stay discarded, but a refusal still needs an explanation.
    func visibleFailure(for authorization: CBManagerAuthorization) -> MeterIssue? {
        guard !scanning, !testing else { return nil }
        if let blocked = MeterIssue.beforeUse(authorization, searching: true) { return blocked }
        guard let failure else { return nil }
        switch failure {
        case .bluetooth(.denied), .bluetooth(.restricted), .bluetooth(.undecided):
            return MeterIssue.beforeUse(authorization, searching: false)
        default: return failure
        }
    }

    func canOpenSettings(for authorization: CBManagerAuthorization, in phone: MusePhone) -> Bool {
        phone.canConfigure && authorization == .denied && visibleFailure(for: authorization)?.offersSettings == true
    }

    func dismiss() {
        visit = UUID()
        task?.cancel()
        task = nil
        reading?.close()
        reading = nil
        canUse = nil
        scanning = false
        testing = false
        options = []
        filter = ""
        hasMore = false
        review = nil
        failure = nil
    }

    private func permission(_ phone: MusePhone) -> @MainActor () -> Bool {
        let token = visit
        let session = phone.sessionRevision
        let epoch = phone.epoch
        let sensor = phone.archive.lightSensor
        let owner = phone.archive.owner
        return { [weak self, weak phone] in
            guard let self, let phone, self.visit == token, phone.sessionRevision == session,
                  phone.epoch == epoch, phone.canConfigure, phone.device.foreground(),
                  phone.archive.owner == owner, phone.archive.lightSensor == sensor else { return false }
            return !Task.isCancelled
        }
    }

    func setFilter(_ text: String, in phone: MusePhone) {
        guard phone.canConfigure, phone.device.foreground(), !scanning, !testing, review == nil else { return }
        let scalars = text.unicodeScalars.prefix(80).filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) &&
                $0.properties.generalCategory != .format
        }
        let value = String(String.UnicodeScalarView(scalars))
        guard value != filter else { return }
        if !options.isEmpty || failure != nil { dismiss() }
        filter = value
    }

    // Each page is a new, owner-initiated scan. Retain at most 32 names,
    // even when the next scan reports the same devices in reverse order.
    private func consider(_ option: MeterOption, after cursor: String?) {
        if let cursor, option.searchOrder <= cursor { return }
        guard filter.isEmpty || option.name.localizedCaseInsensitiveContains(filter) ||
                String(option.id.uuidString.suffix(6)).caseInsensitiveCompare(filter) == .orderedSame,
              !options.contains(where: { $0.id == option.id }) else { return }
        if options.count < 32 {
            options.append(option)
            return
        }
        if !hasMore { hasMore = true }
        guard let last = options.indices.max(by: { options[$0].searchOrder < options[$1].searchOrder }),
              option.searchOrder < options[last].searchOrder else { return }
        options[last] = option
    }

    func scan(_ phone: MusePhone, nextPage: Bool = false) {
        guard phone.canConfigure, phone.device.foreground(), !scanning, !testing else { return }
        let cursor = nextPage ? options.last?.searchOrder : nil
        guard !nextPage || (hasMore && cursor != nil) else { return }
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        dismiss()
        filter = query
        let token = visit
        let current = permission(phone)
        scanning = true
        task = Task { @MainActor [weak self] in
            guard let self, self.visit == token else { return }
            guard current() else { self.dismiss(); return }
            do {
                try await self.discover(current) { [weak self] option in
                    guard let self, current(), self.scanning else { return }
                    self.consider(option, after: cursor)
                }
                guard current() else {
                    if self.visit == token { self.dismiss() }
                    return
                }
                if self.hasMore || nextPage { self.options.sort { $0.searchOrder < $1.searchOrder } }
                self.scanning = false
                if self.options.isEmpty { self.failure = .missing }
            } catch {
                guard self.visit == token else { return }
                self.dismiss()
                if let issue = error as? MeterIssue { self.failure = issue }
            }
        }
    }

    func test(_ option: MeterOption, in phone: MusePhone) {
        guard phone.canConfigure, phone.device.foreground(), !testing,
              options.contains(option) || phone.archive.lightSensor == option.id else { return }
        dismiss()
        guard phone.environment.source.meterAllowed() else {
            failure = .bluetooth(.refusal(CBManager.authorization))
            return
        }
        let token = visit
        let allowed = permission(phone)
        let current: @MainActor () -> Bool = { [weak phone] in
            allowed() && phone?.environment.source.meterAllowed() == true
        }
        testing = true
        task = Task { @MainActor [weak self, weak phone] in
            guard let self, self.visit == token else { return }
            guard let phone, current() else { self.dismiss(); return }
            do {
                let value = try await phone.environment.source.measure(option.id, 40, current)
                guard current(), value.valid() else {
                    value.close()
                    if self.visit == token { self.dismiss(); self.failure = .expired }
                    return
                }
                self.testing = false
                self.canUse = current
                self.reading = value
                let end = ContinuousClock.now.advanced(by: .seconds(40))
                self.review = Review(id: token, option: option, amount: value.amount, deadline: end)
                while current(), value.valid(), ContinuousClock.now < end {
                    try await Task.sleep(for: .milliseconds(200))
                }
                guard self.visit == token else { return }
                self.dismiss()
                self.failure = .expired
            } catch {
                guard self.visit == token else { return }
                self.dismiss()
                self.failure = error as? MeterIssue ?? .expired
            }
        }
    }

    func use(_ id: UUID, in phone: MusePhone) {
        guard let review, review.id == id, visit == id else { return }
        guard ContinuousClock.now < review.deadline, canUse?() == true, reading?.valid() == true,
              phone.canConfigure, phone.environment.meter === self else {
            dismiss()
            failure = .expired
            return
        }
        let sensor = review.option.id
        dismiss()
        if sensor != phone.archive.lightSensor { _ = phone.commit { $0.lightSensor = sensor } }
    }

    func forget(_ id: UUID, in phone: MusePhone) {
        guard phone.canReduceAccess, phone.device.foreground(), phone.environment.meter === self,
              phone.archive.lightSensor == id else { return }
        dismiss()
        _ = phone.commit { $0.lightSensor = nil }
    }
}
#endif
