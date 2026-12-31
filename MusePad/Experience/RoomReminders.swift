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
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    }

    @Published private(set) var choices = RoomReminderChoices()
    @Published private(set) var access = RoomReminderAccess.undecided
    @Published private(set) var asking: RoomReminderKind?
    @Published private(set) var problem = false
    private let center: RoomReminderCenter?
    private let defaults: UserDefaults
    private let key = "room.reminders"
    private weak var room: RoomController?
    private var binding: Data?
    private var registration: String?
    private var observer: AnyCancellable?
    private var askID = UUID()
    private var revision = UUID()
    private var desired = [RoomReminder]()
    private var installed = [String: RoomReminder]()
    private var worker: Task<Void, Never>?
    private var tap: Tap?

    init(defaults: UserDefaults, center: RoomReminderCenter? = nil) {
        self.defaults = defaults
        self.center = center
    }

    func connect(_ room: RoomController) {
        guard let center else { return }
        self.room = room
        center.connect(self)
        // A replacement can be published between two SwiftUI frames.
        observer = room.bus.$link.sink { [weak self] incoming in
            guard let self, self.binding != nil, incoming.registrationVerified,
                  self.registration != incoming.owner else { return }
            self.reset()
        }
    }

    /// Reconcile after the actual registration has been restored. An OS
    /// lock is not an owner switch and must not erase the saved preferences.
    func synchronize(force: Bool = false) {
        guard center != nil, let room, room.displayWindow != nil, room.foreground else { return }
        guard room.registrationAvailable else {
            if binding != nil { suspend() }
            return
        }
        let owner = room.bus.link.owner
        let changed = binding == nil || registration != owner
        if changed {
            let digest = Data(SHA256.hash(data: Data((owner.map { "paired/" + $0 } ?? "local").utf8)))
            if let bytes = defaults.data(forKey: key), let saved = try? JSONDecoder().decode(Saved.self, from: bytes),
               saved.binding == digest, saved.choices.valid {
                choices = saved.choices
            } else {
                reset()
            }
            binding = digest
            registration = owner
        }
        if changed || force { rebuild(force: true) }
        if let tap, let center {
            self.tap = nil
            let session = room.accessSession
            Task { @MainActor [weak self, weak room] in
                let current = await center.access()
                guard let self, let room, current.permitted, room.accessSession == session else { return }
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
        tap = nil
        choices = RoomReminderChoices()
        center?.remove(RoomReminder.identifiers)
    }

    func reset() {
        guard center != nil else { return }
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

    private var editable: Bool {
        guard active, let room, let overlay = room.overlay, room.settingsAllowed, !room.deciding,
              room.resting == .awake, !room.bus.phoneBusy, !room.bus.phoneCardVisible else { return false }
        let route = room.destination(for: overlay)
        return route == .settings || route == .updates
    }

    func chooseHour(_ hour: Int) {
        guard editable, choices.hour != hour, (0...23).contains(hour) else { return }
        var next = choices
        next.chooseHour(hour)
        save(next)
        rebuild()
    }

    func cancelPrompt() {
        askID = UUID()
        if asking != nil { asking = nil }
    }

    func set(_ kind: RoomReminderKind, enabled: Bool) {
        guard editable, let center, let room, (choices[kind] != nil) != enabled else { return }
        if !enabled {
            cancelPrompt()
            var next = choices
            next.set(kind, enabled: false)
            save(next)
            rebuild(force: true)
            return
        }

        guard asking == nil, kind != .preparation || registration != nil else { return }
        let session = room.accessSession
        let token = UUID()
        askID = token
        asking = kind
        problem = false
        Task { @MainActor [weak self, weak room] in
            guard let self, let room else { return }
            defer { if self.askID == token { self.cancelPrompt() } }
            var access = await center.access()
            guard self.askID == token, room.accessSession == session, self.editable else { return }
            if access == .undecided {
                do { try await center.request() } catch {
                    if self.askID == token { self.problem = true }
                    return
                }
                access = await center.access()
                // The system dialog can briefly mark the scene inactive.
                // A true departure ends the settings session immediately.
                for _ in 0..<20 where !room.foreground && self.askID == token && room.accessSession == session {
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            guard self.askID == token, room.accessSession == session, self.editable else { return }
            self.access = access
            guard access.permitted else { self.revoked(); return }
            var next = self.choices
            next.set(kind, enabled: true)
            self.save(next)
            self.rebuild(force: true)
        }
    }

    private func revoked() {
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

    func receive(id: String, receipt: UUID, delivered: Date) {
        guard RoomReminder.identifiers.contains(id) else { return }
        tap = Tap(id: id, receipt: receipt, delivered: delivered)
        synchronize()
    }

    private func route(_ action: Tap, in room: RoomController) {
        guard action.deadline >= .now, active, !room.protecting, room.resting == .awake,
              room.currentConditions().allowsReleaseTransition(on: room.bus),
              let kind = RoomReminder.destination(id: action.id, receipt: action.receipt, delivered: action.delivered,
                                                  at: .now, choices: choices, end: room.timer.end) else { return }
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
                guard let room = self.room, self.active, room.resting == .awake, !room.protecting,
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
