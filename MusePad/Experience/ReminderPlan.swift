import Foundation

enum RoomReminderKind: String, CaseIterable, Codable, Hashable {
    case timer, release, preparation

    var label: String {
        switch self {
        case .timer:
            return cabinText("Timer finished", "タイマー終了", "计时结束", "計時結束")
        case .release:
            return cabinText("Daily update reminder", "毎日の更新確認通知", "每日更新检查提醒", "每日更新檢查提醒")
        case .preparation:
            return cabinText("Widget preparation", "ウィジェットの準備", "小组件准备", "小工具準備")
        }
    }

    var body: String {
        switch self {
        case .timer:
            return cabinText("The timer has ended.", "タイマーが終了しました。", "计时已结束。", "計時已結束。")
        case .release:
            return cabinText("Open MusePad to check for updates.", "MusePadで更新の有無を確認できます。",
                             "打开 MusePad 检查更新。", "開啟 MusePad 檢查更新。")
        case .preparation:
            return cabinText("Open MusePad and stay connected to prepare your widgets.",
                             "ウィジェットの準備のため、MusePadを開いて接続を維持してください。",
                             "打开 MusePad 并保持连接，准备小组件。", "開啟 MusePad 並保持連線，準備小工具。")
        }
    }
}

/// One opaque receipt per choice, so a withdrawn grant cannot make an old
/// notification actionable again. No account, card, chat or release data.
struct RoomReminderChoices: Codable, Equatable {
    private(set) var hour = 3
    private var grants = [RoomReminderKind: UUID]()

    var valid: Bool { (0...23).contains(hour) }
    var enabled: Bool { !grants.isEmpty }

    subscript(_ kind: RoomReminderKind) -> UUID? { grants[kind] }

    mutating func set(_ kind: RoomReminderKind, enabled: Bool) {
        if !enabled { grants[kind] = nil }
        else if grants[kind] == nil { grants[kind] = UUID() }
    }

    mutating func renewTimer() {
        if grants[.timer] != nil { grants[.timer] = UUID() }
    }

    mutating func chooseHour(_ value: Int) {
        guard (0...23).contains(value), value != hour else { return }
        hour = value
        if grants[.release] != nil { grants[.release] = UUID() }
    }

    mutating func revokeAll() { grants.removeAll() }
}

struct RoomReminder: Equatable {
    enum Trigger: Equatable {
        case once(Date)
        case daily(Int)
    }

    let kind: RoomReminderKind
    let receipt: UUID
    let trigger: Trigger
    private let index: Int

    // Fixed identifiers let cancellation retire requests already held by the
    // system after a crash. Never touch notifications owned by another feature.
    private static let prefix = "musepad.room.reminder."
    private static let preparationLimit = 56
    static let identifiers: Set<String> = {
        let slots = (0..<preparationLimit).map { identifier(.preparation, index: $0) }
        return Set(slots + [identifier(.timer), identifier(.release)])
    }()

    private static func identifier(_ kind: RoomReminderKind, index: Int = 0) -> String {
        prefix + kind.rawValue + "." + String(index)
    }

    var id: String { Self.identifier(kind, index: index) }

    static func plan(_ choices: RoomReminderChoices, end: Date?, preparations: [Date], now: Date) -> [Self] {
        guard choices.valid else { return [] }
        var result = [Self]()
        if let receipt = choices[.timer], let end, end > now, end.timeIntervalSinceReferenceDate.isFinite {
            result.append(Self(kind: .timer, receipt: receipt, trigger: .once(end), index: 0))
        }
        if let receipt = choices[.release] {
            result.append(Self(kind: .release, receipt: receipt, trigger: .daily(choices.hour), index: 0))
        }
        if let receipt = choices[.preparation] {
            let times = Set(preparations.filter { $0 > now && $0.timeIntervalSinceReferenceDate.isFinite })
            for (index, date) in times.sorted().prefix(preparationLimit).enumerated() {
                result.append(Self(kind: .preparation, receipt: receipt, trigger: .once(date), index: index))
            }
        }
        return result
    }

    /// A tap does not carry navigation instructions. It may only request
    /// the existing timer or protected release page for the current grant.
    static func destination(id: String, receipt: UUID, delivered: Date, at now: Date,
                            choices: RoomReminderChoices, end: Date?) -> RoomReminderKind? {
        guard (0...3600).contains(now.timeIntervalSince(delivered)) else { return nil }
        if id == identifier(.release), choices[.release] == receipt { return .release }
        if id == identifier(.timer), choices[.timer] == receipt, let end, end <= now,
           (-1...3600).contains(delivered.timeIntervalSince(end)) { return .timer }
        return nil
    }
}
