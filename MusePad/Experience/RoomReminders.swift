#if os(iOS)
import Combine
import CryptoKit
import UIKit
import UserNotifications

enum RoomReminderAccess: Equatable {
    case undecided, denied, quiet, alerts
    var permitted: Bool { self == .quiet || self == .alerts }
}

@MainActor protocol RoomReminderCenter: AnyObject {
    func connect(_ service: RoomReminders)
    func access() async -> RoomReminderAccess
    func request() async throws
    func pending() async -> Set<String>
    func add(_ reminder: RoomReminder) async throws
    func remove(_ ids: Set<String>)
}

@MainActor final class SystemRoomReminderCenter: RoomReminderCenter {
    private let center = UNUserNotificationCenter.current()

    func connect(_ service: RoomReminders) {
        if center.delegate == nil { center.delegate = service }
    }

    func access() async -> RoomReminderAccess {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .undecided
        case .provisional: return .quiet
        case .authorized, .ephemeral:
            if settings.alertSetting == .enabled { return .alerts }
            if settings.notificationCenterSetting == .enabled || settings.lockScreenSetting == .enabled { return .quiet }
            return .denied
        default: return .denied
        }
    }

    func request() async throws {
        _ = try await center.requestAuthorization(options: [.alert])
    }

    func pending() async -> Set<String> {
        let requests = await center.pendingNotificationRequests()
        return Set(requests.map(\.identifier))
    }

    static func request(for item: RoomReminder, at now: Date) -> UNNotificationRequest? {
        let trigger: UNNotificationTrigger
        switch item.trigger {
        case .daily(let hour):
            // Leave time zone unspecified so the hour follows local time.
            trigger = UNCalendarNotificationTrigger(dateMatching: DateComponents(hour: hour, minute: 0), repeats: true)
        case .once(let date):
            guard date > now else { return nil }
            trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSince(now)), repeats: false)
        }
        let content = UNMutableNotificationContent()
        content.title = "MusePad"
        content.body = item.kind.body
        content.userInfo = ["receipt": item.receipt.uuidString]
        return UNNotificationRequest(identifier: item.id, content: content, trigger: trigger)
    }

    func add(_ reminder: RoomReminder) async throws {
        guard let request = Self.request(for: reminder, at: .now) else { return }
        try await center.add(request)
    }

    func remove(_ ids: Set<String>) {
        let owned = Array(ids.intersection(RoomReminder.identifiers))
        guard !owned.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: owned)
        center.removeDeliveredNotifications(withIdentifiers: owned)
    }
}

/// Settings and schedules are separate. The durable record consists only of
/// per-feature grants, the local hour and a one-way registration binding.
/// The normal content service remains the sole owner of saved instructions.
@MainActor final class RoomReminders: NSObject, ObservableObject {
    private struct Saved: Codable {
        let binding: Data
        let choices: RoomReminderChoices
    }

    private struct Tap {
        let id: String
        let receipt: UUID
        let delivered: Date
        let session: UUID
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    }

    // A response can arrive on either side of activation. Preserve the
    // distinction between a new dim and a timer lifting an existing rest.
    enum RestChange { case dimmed, timerWake }

    private struct DailyReturn {
        let change: RestChange
        let receipt: UUID
        let session: UUID
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var rest: CabinRest { change == .dimmed ? .automatic : .awake }
    }

    // A permission request that threw is neither a denial nor a scheduled
    // reminder. Only a fresh tap on this exact offer can try enabling it.
    struct PermissionRetry: Equatable, Identifiable {
        let id: UUID
        let kind: RoomReminderKind
        fileprivate let session: UUID
    }

    @Published private var failedPermission: PermissionRetry?
    @Published private(set) var choices = RoomReminderChoices()
    @Published private(set) var access = RoomReminderAccess.undecided
    @Published private(set) var asking: RoomReminderKind?
    @Published private(set) var problem = false
    private let center: RoomReminderCenter?
    private let defaults: UserDefaults
    private let key = "room.reminders"
    private static let withdrawn = "withdrawn"
    private weak var room: RoomController?
    private var binding: Data?
    private var registration: String?
    private var awaitingRecovery = false
    private var observer: AnyCancellable?
    private var phoneObserver: AnyCancellable?
    private var askID = UUID()
    private var revision = UUID()
    private var desired = [RoomReminder]()
    private var installed = [String: RoomReminder]()
    private var worker: Task<Void, Never>?
    private var tap: Tap?
    private var routing: Task<Void, Never>?
    private var dailyReturn: DailyReturn?
    var hasPendingResponse: Bool { tap != nil || routing != nil }

    init(defaults: UserDefaults, center: RoomReminderCenter? = nil) {
        self.defaults = defaults
        self.center = center
    }

    func connect(_ room: RoomController) {
        guard let center else { return }
        self.room = room
        center.connect(self)
        // A call can arrive and end between two screen updates.
        phoneObserver = room.bus.$phoneBusy.merge(with: room.bus.$phoneCardVisible)
            .sink { [weak self] busy in if busy { self?.retireTap() } }
        // A replacement can be published between two SwiftUI frames.
        observer = room.bus.$link.sink { [weak self] incoming in
            guard let self else { return }
            if incoming.removalTicket != nil || incoming.vaultAccess == .corrupt || incoming.vaultAccess == .locked {
                self.withdrawForRecovery()
            } else if self.binding != nil, incoming.registrationVerified, self.registration != incoming.owner {
                self.reset()
            }
        }
    }

    /// System requests outlive the process. A failed cold restore has no
    /// in-memory binding yet, but still owns the same notification slots.
    /// Keep the saved settings opaque until the owner can be checked.
    private func withdrawForRecovery() {
        retireTap()
        guard let room, room.foreground, room.displayWindow != nil else { return }
        guard !awaitingRecovery else { return }
        awaitingRecovery = true
        // The next launch may be the first one able to read the registration.
        // Replace the live record before cancelling notifications. Using one
        // defaults value keeps the withdrawal and its settings together, even
        // across repeated failures. A record already wrapped stays withdrawn.
        if let saved = defaults.data(forKey: key) {
            defaults.set([Self.withdrawn: saved], forKey: key)
        }
        suspend()
    }

    /// Reconcile after the actual registration has been restored. An OS
    /// lock is not an owner switch and must not erase the saved preferences.
    func synchronize(force: Bool = false) {
        guard center != nil, let room else { return }
        if let dailyReturn, !active || room.resting != dailyReturn.rest || room.protecting ||
            dailyReturn.session != room.accessSession || dailyReturn.deadline < .now {
            self.dailyReturn = nil
        }
        // A tap may arrive before the window, or during the inactive step
        // of foreground restoration. Never rebind it to a later session.
        if let tap, tap.session != room.accessSession || (routing != nil && !canNavigate(tap, in: room)) {
            retireTap()
        }
        guard room.displayWindow != nil, room.foreground else { return }
        guard room.registrationAvailable else {
            // Checking is a normal launch state. Do not cancel a working
            // timer or a pending reminder while the vault is being read.
            if room.bus.link.vaultAccess != .checking || room.bus.link.removalTicket != nil {
                withdrawForRecovery()
            }
            return
        }
        let owner = room.bus.link.owner
        let changed = binding == nil || registration != owner
        if changed {
            let digest = Data(SHA256.hash(data: Data((owner.map { "paired/" + $0 } ?? "local").utf8)))
            let withdrawn = defaults.dictionary(forKey: key)?[Self.withdrawn] as? Data
            let data = withdrawn ?? defaults.data(forKey: key)
            let saved = data.flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
            let restored = saved.flatMap { $0.binding == digest && $0.choices.valid ? $0.choices : nil }
            if restored == nil { reset() }
            binding = digest
            registration = owner
            if let restored, awaitingRecovery || withdrawn != nil {
                // Retain the choices, but an old tap or delayed add must not
                // acquire authority from a newly recovered registration.
                var renewed = RoomReminderChoices()
                renewed.chooseHour(restored.hour)
                for kind in RoomReminderKind.allCases where restored[kind] != nil {
                    renewed.set(kind, enabled: true)
                }
                save(renewed)
            } else if let restored { choices = restored }
            awaitingRecovery = false
        }
        if changed || force { rebuild(force: true) }
        if let tap, routing == nil, let center, !room.ownerRestPending {
            guard canNavigate(tap, in: room) else { retireTap(); return }
            // Keep the tap through the read. A synchronous idle transition
            // may resolve to automatic rest before this task even starts.
            routing = Task { @MainActor [weak self, weak room] in
                guard !Task.isCancelled else { return }
                let current = await center.access()
                // A late response must not consume a newer tap.
                guard !Task.isCancelled, let self else { return }
                self.routing = nil
                self.tap = nil
                guard let room, current.permitted else { self.dailyReturn = nil; return }
                self.route(tap, in: room)
            }
        }
    }

    private func suspend() {
        binding = nil
        registration = nil
        revision = UUID()
        cancelPrompt()
        desired.removeAll()
        installed.removeAll()
        retireTap()
        choices = RoomReminderChoices()
        center?.remove(RoomReminder.identifiers)
    }

    func reset() {
        guard center != nil else { return }
        awaitingRecovery = false
        suspend()
        defaults.removeObject(forKey: key)
        problem = false
    }

    private func save(_ next: RoomReminderChoices) {
        guard let binding, next.valid else { return }
        guard let data = try? JSONEncoder().encode(Saved(binding: binding, choices: next)) else {
            reset()
            problem = true
            return
        }
        defaults.set(data, forKey: key)
        choices = next
    }

    private var active: Bool {
        guard let room, binding != nil else { return false }
        return room.foreground && room.displayWindow != nil && room.registrationAvailable &&
            room.bus.link.owner == registration
    }

    // The owner may reopen Settings after hiding a call card. Keep the
    // schedule readable, but use the same live checks at display and commit.
    var editable: Bool {
        guard active, let room, let overlay = room.overlay, room.settingsAllowed,
              room.resting == .awake, !room.bus.browserVisible,
              room.currentConditions().allowsReleaseTransition(on: room.bus) else { return false }
        let route = room.destination(for: overlay)
        return route == .settings || route == .updates
    }

    var readyForAction: Bool { editable && asking == nil }

    func canSet(_ kind: RoomReminderKind, enabled: Bool) -> Bool {
        guard editable, (choices[kind] != nil) != enabled else { return false }
        if !enabled { return true }
        return asking == nil && access != .denied && (kind != .preparation || registration != nil)
    }

    var permissionRetry: PermissionRetry? {
        guard let failedPermission, active, room?.accessSession == failedPermission.session,
              access != .denied, choices[failedPermission.kind] == nil else { return nil }
        return failedPermission
    }

    func retryPermission(_ offer: PermissionRetry) {
        guard permissionRetry == offer else { return }
        set(offer.kind, enabled: true)
    }

    func retry() {
        guard readyForAction, problem else { return }
        synchronize(force: true)
    }

    @discardableResult
    func chooseHour(_ hour: Int) -> Bool {
        guard readyForAction, (0...23).contains(hour) else { return false }
        if choices.hour == hour { return true }
        var next = choices
        next.chooseHour(hour)
        save(next)
        guard choices == next else { return false }
        rebuild()
        return true
    }

    func cancelPrompt() {
        askID = UUID()
        if asking != nil { asking = nil }
        if failedPermission != nil { failedPermission = nil }
    }

    func set(_ kind: RoomReminderKind, enabled: Bool) {
        guard canSet(kind, enabled: enabled), let center, let room else { return }
        if !enabled {
            cancelPrompt()
            var next = choices
            next.set(kind, enabled: false)
            save(next)
            rebuild(force: true)
            return
        }

        let session = room.accessSession
        let token = UUID()
        askID = token
        failedPermission = nil
        asking = kind
        problem = false
        Task { @MainActor [weak self, weak room] in
            guard let self, let room else { return }
            defer { if self.askID == token { self.asking = nil } }
            var access = await center.access()
            guard self.askID == token, room.accessSession == session, self.editable else { return }
            var requestFailed = false
            if access == .undecided {
                do { try await center.request() } catch { requestFailed = true }
                access = await center.access()
                // The system dialog can briefly mark the scene inactive.
                // A true departure ends the settings session immediately.
                for _ in 0..<20 where !room.foreground && self.askID == token && room.accessSession == session {
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            guard self.askID == token, room.accessSession == session, self.editable else { return }
            self.access = access
            if !access.permitted { self.revoked() }
            guard access != .denied else { return }
            // A late system grant after an error still needs an explicit
            // decision for this feature. Polling cannot complete the action.
            if requestFailed || !access.permitted {
                self.failedPermission = PermissionRetry(id: token, kind: kind, session: session)
                return
            }
            var next = self.choices
            next.set(kind, enabled: true)
            self.save(next)
            self.rebuild(force: true)
        }
    }

    private func revoked() {
        retireTap()
        if access == .denied, failedPermission != nil { failedPermission = nil }
        problem = false
        if choices.enabled {
            var next = choices
            next.revokeAll()
            save(next)
        }
        revision = UUID()
        installed.removeAll()
        desired.removeAll()
        center?.remove(RoomReminder.identifiers)
    }

    func timerChanged() {
        guard active, choices[.timer] != nil else { return }
        var next = choices
        next.renewTimer()
        save(next)
        rebuild()
    }

    func clockChanged() {
        installed.removeAll()
        synchronize(force: true)
    }

    func preparationsChanged() {
        if choices[.preparation] != nil { rebuild() }
    }

    func rebuild(force: Bool = false) {
        guard active, let room, let center else { return }
        let now = Date()
        let dates = choices[.preparation] != nil && registration != nil ? room.bus.preparationTimes(now) : []
        let next = RoomReminder.plan(choices, end: room.timer.end, preparations: dates, now: now)
        guard force || next != desired else { return }
        let obsolete = Set(desired.filter { !next.contains($0) }.map(\.id))
        let canceled = obsolete.union(RoomReminder.identifiers.subtracting(next.map(\.id)))
        center.remove(canceled)
        for id in canceled { installed[id] = nil }
        desired = next
        revision = UUID()
        if worker == nil {
            worker = Task { @MainActor [weak self] in await self?.apply(center) }
        }
    }

    /// A single writer serializes replacements. Cancellation is immediate;
    /// a late add for a retired item is removed again before any replacement.
    private func apply(_ center: RoomReminderCenter) async {
        defer { worker = nil }
        while binding != nil {
            let token = revision
            let granted = await center.access()
            guard revision == token else { continue }
            access = granted
            guard granted.permitted else { revoked(); return }
            if desired.isEmpty { problem = false; return }
            var failed = false
            let pending = await center.pending()
            guard revision == token else { continue }
            let free = max(0, 64 - pending.subtracting(RoomReminder.identifiers).count)
            let targets = desired.prefix(free)
            if targets.count < desired.count {
                let overflow = Set(desired.dropFirst(free).map(\.id))
                center.remove(overflow)
                for id in overflow { installed[id] = nil }
                failed = true
            }
            for item in targets {
                if installed[item.id] == item, pending.contains(item.id) { continue }
                do {
                    try await center.add(item)
                    if desired.contains(item) { installed[item.id] = item }
                    else { center.remove([item.id]) }
                } catch {
                    installed[item.id] = nil
                    center.remove([item.id])
                    failed = true
                }
                if revision != token { break }
            }
            guard revision == token else { continue }
            problem = failed
            return
        }
    }

    func recordReturn(_ change: RestChange) {
        guard active, let room, !room.ownerRestPending, !room.protecting,
              room.currentConditions().allowsReleaseTransition(on: room.bus),
              let receipt = choices[.release] else { return }
        dailyReturn = DailyReturn(change: change, receipt: receipt, session: room.accessSession)
    }

    private func cancelRouting() {
        tap = nil
        routing?.cancel()
        routing = nil
    }

    func retireTap() {
        dailyReturn = nil
        cancelRouting()
    }

    func receive(id: String, receipt: UUID, delivered: Date) {
        guard RoomReminder.identifiers.contains(id) else { return }
        guard let room, !room.protecting, room.resting != .manual else { retireTap(); return }
        cancelRouting()
        tap = Tap(id: id, receipt: receipt, delivered: delivered, session: room.accessSession)
        synchronize()
    }

    private func canNavigate(_ tap: Tap, in room: RoomController) -> Bool {
        guard active, !room.ownerRestPending, tap.session == room.accessSession, !room.protecting,
              room.currentConditions().allowsReleaseTransition(on: room.bus) else { return false }
        switch room.underlyingRest {
        case .awake:
            // An elapsed timer can wake a previously sleeping room. A
            // late daily response must not take over that same return.
            if dailyReturn?.change == .timerWake { return destination(tap, in: room) == .timer }
            return true
        case .automatic:
            let kind = destination(tap, in: room)
            if kind == .timer { return true }
            guard kind == .release, room.resting == .automatic, let dailyReturn,
                  dailyReturn.change == .dimmed else { return false }
            return dailyReturn.session == tap.session && dailyReturn.receipt == tap.receipt &&
                dailyReturn.deadline >= .now
        case .manual: return false
        }
    }

    private func destination(_ action: Tap, in room: RoomController) -> RoomReminderKind? {
        guard action.deadline >= .now else { return nil }
        return RoomReminder.destination(id: action.id, receipt: action.receipt, delivered: action.delivered,
                                        at: .now, choices: choices, end: room.timer.end)
    }

    private func route(_ action: Tap, in room: RoomController) {
        guard canNavigate(action, in: room), let kind = destination(action, in: room) else { return }
        // Permission, the owner, the receipt and the cause of rest have all
        // been checked. Waking synchronizes the room, so recheck afterwards.
        if room.resting == .automatic {
            room.wake()
            guard room.resting == .awake, canNavigate(action, in: room),
                  destination(action, in: room) == kind else { return }
        }
        switch kind {
        case .timer: room.open(NativeCard.timer)
        case .release: room.present(.updates)
        case .preparation: break
        }
    }
}

extension RoomReminders: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // Timer feedback and widget updates already happen in the room.
        // A daily reminder gets one quiet hint, never an automatic transition.
        let id = notification.request.identifier
        if RoomReminder.identifiers.contains(id),
           let raw = notification.request.content.userInfo["receipt"] as? String, let receipt = UUID(uuidString: raw) {
            let date = notification.date
            await MainActor.run {
                guard let room = self.room, self.active, !room.ownerRestPending,
                      room.resting == .awake, !room.protecting,
                      room.currentConditions().allowsReleaseTransition(on: room.bus),
                      RoomReminder.destination(id: id, receipt: receipt, delivered: date, at: .now,
                                               choices: self.choices, end: nil) == .release else { return }
                guard room.toast == nil, room.attention == nil else { return }
                room.show(cabinText("Check for updates in Settings → Versions and updates.",
                                    "「設定」→「バージョンと更新」で更新を確認できます。",
                                    "前往“设置”→“版本和更新”检查更新。", "前往「設定」→「版本與更新」檢查更新。"))
            }
        }
        return []
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let notification = response.notification
        let id = notification.request.identifier
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              RoomReminder.identifiers.contains(id),
              let raw = notification.request.content.userInfo["receipt"] as? String,
              let receipt = UUID(uuidString: raw) else { return }
        let delivered = notification.date
        await MainActor.run {
            self.receive(id: id, receipt: receipt, delivered: delivered)
        }
    }
}
#endif
