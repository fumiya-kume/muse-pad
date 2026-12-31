#if os(iOS)
import CallKit
import CoreBluetooth
import Foundation
import SwiftUI
import UIKit

/// Outcomes outlive the queue. Waiting hints describe only the work still
/// present on this phone, never a promise to retry a submitted note.
enum PhoneNoteFeedback {
    case activity, interrupted, outcome(String)
    case receipts(confirmed: Int, unconfirmed: Int)

    static func recovered(_ outbox: NoteOutbox) -> Self {
        .receipts(confirmed: outbox.confirmed, unconfirmed: outbox.unconfirmed)
    }

    mutating func enqueued() {
        // Retire the initial reconnect hint, preserving any warning about
        // an earlier transfer even if the new note is subsequently deleted.
        if case .interrupted = self { self = .activity }
    }

    func text(outbox: NoteOutbox, pending: NearbyNote?, live: Bool, at now: ContinuousClock.Instant,
              language: CabinLanguage = .current) -> String {
        let current = progress(outbox: outbox, pending: pending, live: live, at: now, language: language)
        let result: String
        switch self {
        case .activity, .interrupted: return current
        case .outcome(let message): result = message
        case .receipts(let received, let missing):
            if missing > 0 {
                result = language.select(
                    "\(received) received, \(missing) unconfirmed. Check the iPad before resending.",
                    "受領済み\(received)件、受領未確認\(missing)件。再送前にiPadで確認してください。",
                    "已接收 \(received) 条，未确认 \(missing) 条。重发前请先检查 iPad。",
                    "已接收 \(received) 則，未確認 \(missing) 則。重傳前請先檢查 iPad。")
            } else if received == 1 && current.isEmpty {
                result = language.select("Received on the iPad.", "iPadが受領しました。", "iPad 已接收。", "iPad 已接收。")
            } else {
                result = language.select("\(received) received on the iPad.", "iPadが\(received)件受領しました。",
                                         "iPad 已接收 \(received) 条。", "iPad 已接收 \(received) 則。")
            }
        }
        guard !current.isEmpty else { return result }
        return language.select("Current · \(current)\nEarlier · \(result)",
                               "現在のメモ　\(current)\n先のメモ　\(result)",
                               "当前备忘录　\(current)\n先前的备忘录　\(result)",
                               "目前的備忘錄　\(current)\n先前的備忘錄　\(result)")
    }

    private func progress(outbox: NoteOutbox, pending: NearbyNote?, live: Bool, at now: ContinuousClock.Instant,
                          language: CabinLanguage) -> String {
        if live {
            if pending != nil {
                if outbox.notes.count > 1 {
                    return language.select("Waiting for a receipt for the first note listed. The others are queued.",
                                           "一覧の先頭のメモは受領を確認中です。残りは保留中です。",
                                           "正在等待列表中第一条备忘录的回执，其余备忘录待发送。",
                                           "正在等候列表中第一則備忘錄的回條，其餘備忘錄待傳送。")
                }
                return language.select("Waiting for a receipt…", "受領を確認中…", "正在等待回执…", "正在等候回條…")
            }
            guard !outbox.notes.isEmpty, outbox.waiting(at: now) || outbox.delivering(at: now) else { return "" }
            return language.select("Queued for sending.", "送信を保留中です。", "待发送。", "待傳送。")
        }
        guard outbox.waiting(at: now) else { return "" }
        if !outbox.notes.isEmpty {
            return language.select("Waiting for this iPad to reconnect and confirm permission.",
                                   "同じiPadへの再接続と受信許可の確認を待っています。",
                                   "正在等待这台 iPad 重新连接并确认接收权限。", "正在等待這部 iPad 重新連線並確認接收權限。")
        }
        guard case .interrupted = self else { return "" }
        return language.select("Connection interrupted. Reconnect this iPad within two minutes.",
                               "接続が途切れました。2分以内に同じiPadへ再接続してください。",
                               "连接已中断。请在两分钟内重新连接这台 iPad。", "連線已中斷。請在兩分鐘內重新連接這部 iPad。")
    }
}

/// The permission sheet may temporarily retire the peripheral. It cannot
/// create a new two-minute window or authorize another manual attempt.
struct PhoneBeaconPrompt {
    struct Window: Equatable {
        let limit: ContinuousClock.Instant
        let deadline: Date
        init(at now: ContinuousClock.Instant = .now, date: Date = .now) {
            limit = now.advanced(by: .seconds(120))
            deadline = date.addingTimeInterval(120)
        }
        func expired(at now: ContinuousClock.Instant = .now, date: Date = .now) -> Bool {
            now >= limit || date >= deadline
        }
    }

    enum Answer: Equatable {
        case resume(Window), blocked(NearbyBluetoothIssue), expired
    }

    private var pending: Window?

    mutating func begin(_ authorization: CBManagerAuthorization, window: Window) {
        pending = authorization == .notDetermined ? window : nil
    }

    func holding(during phase: ScenePhase, unlocked: Bool) -> Self {
        phase == .inactive && unlocked ? self : Self()
    }

    mutating func cancel() { pending = nil }

    mutating func consume(_ authorization: @autoclosure () -> CBManagerAuthorization,
                          at now: ContinuousClock.Instant = .now, date: Date = .now) -> Answer? {
        guard let window = pending else { return nil }
        pending = nil
        guard !window.expired(at: now, date: date) else { return .expired }
        if let issue = NearbyBluetoothIssue.beforeUse(authorization(), mayRequest: false) { return .blocked(issue) }
        return .resume(window)
    }
}

/// A foreground-only GATT peripheral. A visible, manually started session is
/// required even after pairing. A central must prove its key on every poll.
/// The peripheral manager delivers every delegate callback on its explicit
/// main queue. The conformance checks that isolation at runtime.
@MainActor final class PhoneBeacon: NSObject, ObservableObject, @preconcurrency CBPeripheralManagerDelegate,
                                             @preconcurrency CXCallObserverDelegate {
    @Published private(set) var identity: NearbyIdentity?
    @Published private(set) var comparison: String?
    @Published private(set) var status = ""
    @Published private(set) var needsSettings = false
    @Published private(set) var running = false
    @Published private(set) var live = false
    @Published private(set) var allowsNotes = false
    @Published private(set) var callConsent = CompanionCallConsent()
    private var observer: CXCallObserver?
    @Published private(set) var dial = CompanionDialInbox()
    @Published private(set) var dialStatus = ""
    private var dialObserver: CXCallObserver?
    @Published private(set) var selectedKind: PhonePerson.Label?
    private var dialTimer: Task<Void, Never>?
    @Published private(set) var sessionName = ""
    @Published private(set) var accepted = false
    @Published private(set) var storageLocked = false
    @Published private(set) var pending: NearbyNote?
    @Published private(set) var outbox = NoteOutbox()
    @Published private(set) var input = CompanionNoteInput()
    private var imageRead: Task<Void, Never>?
    private var noteScope: UUID?
    private var queuedAt: Date?
    @Published private(set) var lastReceipt: UUID?
    @Published private var noteFeedback = PhoneNoteFeedback.activity
    var noteStatus: String { noteFeedback.text(outbox: outbox, pending: pending, live: live, at: .now) }
    @Published private(set) var lastSeen: Date?
    @Published private var window: PhoneBeaconPrompt.Window?
    var deadline: Date? { window?.deadline }
    private let storage = NearbyStorage()
    private let channel = CBUUID(string: NearbyWire.exchange)
    private let serviceID = CBUUID(string: NearbyWire.service)
    private var foreground = false
    private var manager: CBPeripheralManager?
    private var centralID: UUID?
    private var session: NearbySession?
    private var inbox = NearbyWire.Inbox()
    private var answer: PhoneReadReply?
    private var lease = NearbyLease()
    private var lastSent: ContinuousClock.Instant?
    private var watch: Task<Void, Never>?
    private var withdrawal: UUID?
    private var prompt = PhoneBeaconPrompt()

    func change(_ phase: ScenePhase) {
        let unlocked = UIApplication.shared.isProtectedDataAvailable
        foreground = phase == .active && unlocked
        if !foreground {
            // Preserve only an outstanding first-use question. An explicit
            // stop, a lock or a trip to Settings requires a new manual start.
            let waiting = prompt.holding(during: phase, unlocked: unlocked)
            stop()
            prompt = waiting
            identity = nil
            return
        }
        do {
            let record = try storage.load(NearbyIdentity.self)
            guard record == nil || record?.key.count == 32 else { throw NearbyWire.Problem.storage }
            identity = record
            storageLocked = false
        } catch {
            identity = nil
            storageLocked = true
            status = cabinText("Unlock and retry. If the saved pairing is damaged, remove it on both devices.",
                               "ロックを解除して再試行してください。登録情報が壊れている場合は両方の端末で解除してください。",
                      "请解锁后重试。如果保存的配对信息已损坏，请在两台设备上移除配对。", "請解鎖後再試一次。若已儲存的配對資訊損毀，請在兩部裝置上移除配對。")
        }
        guard !storageLocked else { prompt.cancel(); return }
        if !running, let answer = prompt.consume(CBManager.authorization) {
            switch answer {
            case .resume(let original): begin(mayRequest: false, resuming: original)
            case .blocked(let issue): reportBluetoothIssue(issue)
            case .expired: status = NearbyBluetoothIssue.expired
            }
        }
    }

    func start() { begin(mayRequest: true) }

    /// A stale authorization callback cannot displace a new session.
    func reportBluetoothIssue(_ issue: NearbyBluetoothIssue) {
        guard !running, !storageLocked else { return }
        needsSettings = issue.offersSettings
        status = issue.explanation(on: .iPhone)
    }

    private func begin(mayRequest: Bool, resuming: PhoneBeaconPrompt.Window? = nil) {
        guard foreground, !running, !storageLocked, UIApplication.shared.isProtectedDataAvailable else { return }
        guard resuming?.expired() != true else { status = NearbyBluetoothIssue.expired; return }
        let authorization = CBManager.authorization
        if let issue = NearbyBluetoothIssue.beforeUse(authorization, mayRequest: mayRequest) {
            reportBluetoothIssue(issue)
            return
        }
        needsSettings = false
        running = true
        accepted = identity != nil
        sessionName = "MP-" + String(UUID().uuidString.prefix(4))
        status = cabinText("Starting Bluetooth…", "Bluetoothを準備中…", "正在启动蓝牙…", "正在啟動藍牙…")
        noteFeedback = .activity
        let original = resuming ?? PhoneBeaconPrompt.Window()
        window = original
        prompt.begin(authorization, window: original)
        let options = [CBPeripheralManagerOptionShowPowerAlertKey: false]
        manager = CBPeripheralManager(delegate: self, queue: .main, options: options)
        watch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.checkExpiry()
            }
        }
    }

    func stop(_ reason: String? = nil) {
        prompt.cancel()
        needsSettings = false
        discardInput()
        resetDial()
        callConsent = CompanionCallConsent()
        observer = nil
        watch?.cancel()
        watch = nil
        let radio = manager
        manager = nil
        if radio?.state == .poweredOn {
            radio?.stopAdvertising()
            radio?.removeAllServices()
        }
        radio?.delegate = nil
        centralID = nil
        session = nil
        inbox = NearbyWire.Inbox()
        answer = nil
        accepted = false
        comparison = nil
        running = false
        live = false
        allowsNotes = false
        sessionName = ""
        lastSent = nil
        lease.revoke()
        window = nil
        if pending != nil {
            noteFeedback = .outcome(cabinText("No receipt. Check the iPad before resending.", "受領を確認できません。再送前にiPadで確認してください。",
                      "未收到回执，请在重新发送前检查 iPad。", "未收到回條，請在重新傳送前查看 iPad。"))
        }
        pending = nil
        queuedAt = nil
        outbox = NoteOutbox()
        noteScope = nil
        lastReceipt = nil
        withdrawal = nil
        status = reason ?? cabinText("Stopped", "停止中", "已停止", "已停止")
    }

    func forget() {
        stop()
        identity = nil
        lastSeen = nil
        noteFeedback = .activity
        do {
            try storage.erase()
            storageLocked = false
            status = cabinText("Pairing removed here. Remove this phone from the iPad too.",
                               "登録を解除しました。iPad側の登録も解除してください。",
                      "已在这里移除配对。请同时在 iPad 上移除此手机。", "已在此移除配對。請同時在 iPad 上移除此手機。")
        } catch {
            storageLocked = true
            status = cabinText("Unable to remove the key. Unlock and retry.", "鍵を削除できません。ロックを解除して再試行してください。",
                      "无法移除密钥。请解锁后重试。", "無法移除密鑰。請解鎖後再試一次。")
        }
    }

    func confirm(_ code: String) {
        guard running, foreground, identity == nil, comparison == code,
              session?.comparison == code, withinWindow else { return }
        accepted = true
        status = cabinText("Waiting for the iPad to confirm…", "iPadの確認を待っています…",
                  "正在等待 iPad 确认…", "正在等候 iPad 確認…")
    }

    private var verifiedInForeground: Bool {
        running && foreground && live && accepted && withinWindow &&
            identity != nil && session?.identity == identity &&
            UIApplication.shared.applicationState == .active &&
            UIApplication.shared.isProtectedDataAvailable && CBManager.authorization == .allowedAlways
    }

    func allowCallActivity(_ scope: UUID) {
        guard verifiedInForeground, callConsent.scope == scope, !callConsent.approved, !callConsent.withdrawn else { return }
        callConsent.confirm(scope, at: .now)
    }

    func stopCallActivity(_ scope: UUID) {
        guard callConsent.scope == scope else { return }
        callConsent.stop(scope)
        observer = nil
        // A dynamic read (including a later offset of a long read) must
        // never complete an earlier sealed reply after permission is lost.
        if answer?.includesActivity == true { answer = nil }
    }

    func allowCallCounts(_ request: UUID) {
        guard verifiedInForeground, observer != nil, callConsent.approved,
              callConsent.countScope == request, !callConsent.countsWithdrawn else { return }
        callConsent.confirm(request, at: .now)
    }

    func stopCallCounts(_ request: UUID) {
        guard callConsent.countScope == request else { return }
        callConsent.stopCounts(request)
        // Keep the separately authorized activity observer. Never finish
        // a read containing a count after that additional grant was revoked.
        if answer?.includesCounts == true { answer = nil }
    }

    var canQueue: Bool { running && !live && outbox.waiting(at: .now) }
    var maySend: Bool {
        if canQueue { return outbox.notes.count < 40 }
        return live && allowsNotes && pending == nil && withdrawal == nil && outbox.notes.isEmpty
    }

    // Also gate delayed PhotosPicker, PasteButton and keyboard callbacks.
    // A short interruption gives the queue its own fresh editor.
    func canEdit(_ editor: UUID) -> Bool {
        editor == input.id && running && foreground && withinWindow &&
            UIApplication.shared.applicationState == .active &&
            UIApplication.shared.isProtectedDataAvailable && CBManager.authorization == .allowedAlways &&
            identity != nil && (canQueue || (live && allowsNotes))
    }

    func edit(_ editor: UUID, _ change: (inout CompanionNoteInput) -> Void) {
        guard canEdit(editor) else { return }
        change(&input)
    }

    func readImage(_ editor: UUID, load: @escaping () async throws -> [String]) {
        guard canEdit(editor), let ticket = input.beginPhoto() else { return }
        imageRead = Task { [weak self] in
            let result: Result<[String], CompanionNoteInput.Problem>
            do {
                try Task.checkCancellation()
                result = .success(try await load())
            } catch {
                result = .failure(error as? CompanionNoteInput.Problem ?? .unreadableImage)
            }
            guard !Task.isCancelled, let self, self.canEdit(editor), self.input.reading == ticket else { return }
            self.imageRead = nil
            self.input.finishPhoto(result, ticket: ticket)
        }
    }

    func cancelImage(_ editor: UUID) {
        guard input.id == editor else { return }
        imageRead?.cancel()
        imageRead = nil
        input.cancelPhoto()
    }

    func clearDraft(_ editor: UUID) {
        guard canEdit(editor), input.editing else { return }
        discardInput()
    }

    private func discardInput() {
        imageRead?.cancel()
        imageRead = nil
        input = CompanionNoteInput()
    }

    var draft: NearbyNote? {
        guard let source = Bundle.main.bundleIdentifier else { return nil }
        return input.candidate(source: source, queue: canQueue ? outbox : nil, date: .now, at: .now)
    }

    func send(_ editor: UUID, queue: Bool) {
        guard canEdit(editor), maySend, queue == canQueue, let note = draft else { return }
        if queue {
            guard outbox.queue(note, date: .now, at: .now) else { return }
            discardInput()
            noteFeedback.enqueued()
            return
        }
        guard lease.present(at: .now) else { return }
        pending = note
        discardInput()
        queuedAt = .now
        lastReceipt = nil
        noteFeedback = .activity
    }

    func removeQueued(_ id: UUID) {
        guard pending?.id != id else { return }
        outbox.remove(id)
    }

    private func interrupted() {
        guard live, foreground, allowsNotes, identity != nil, let scope = noteScope,
              UIApplication.shared.isProtectedDataAvailable, UIApplication.shared.applicationState == .active,
              CBManager.authorization == .allowedAlways else {
            stop(cabinText("Verification expired. Start again on both devices.", "確認期限が切れました。両方の端末でやり直してください。",
                      "验证已过期，请在两台设备上重新开始。", "驗證已過期，請在兩部裝置上重新開始。"))
            return
        }
        let item = pending
        let created = queuedAt
        let unfinished = !outbox.notes.isEmpty || outbox.unconfirmed > 0
        stop()
        // Continue the visible foreground session only. A manual stop, app
        // suspension or permission loss clears the queue immediately.
        begin(mayRequest: false)
        guard running else { return }
        outbox.interrupted(scope: scope, at: .now)
        if let item, item.recovery == nil, let created, let lastSeen, created >= lastSeen {
            _ = outbox.queue(item, date: created, at: .now)
        }
        if unfinished || (item != nil && outbox.notes.isEmpty) {
            noteFeedback = .outcome(recoveryStopped)
            return
        }
        noteFeedback = outbox.notes.isEmpty ? .interrupted : .activity
    }

    func withdrawCard() {
        guard live, let lastReceipt, lease.present(at: .now) else { return }
        withdrawal = lastReceipt
        self.lastReceipt = nil
        noteFeedback = .outcome(cabinText("Requested that the card be hidden. History can remain.",
                              "カードの非表示を依頼しました。履歴は残ることがあります。",
                  "已请求隐藏卡片。历史记录可能保留。", "已要求隱藏卡片。歷史記錄可能保留。"))
    }

    private var withinWindow: Bool {
        if window?.expired() == true { return false }
        if let lastSent, ContinuousClock.now >= lastSent.advanced(by: NearbyWire.responseLimit) { return false }
        return !live || lease.present(at: .now)
    }

    /// The first radio callback may arrive before the next watchdog tick.
    private func expireSearchIfNeeded() -> Bool {
        guard window?.expired() == true else { return false }
        stop(NearbyBluetoothIssue.expired)
        return true
    }

    private func checkExpiry() {
        guard !expireSearchIfNeeded() else { return }
        if let question = callConsent.question, ContinuousClock.now >= question.deadline {
            callConsent.expire(at: .now)
        }
        if !withinWindow || !UIApplication.shared.isProtectedDataAvailable {
            interrupted()
        } else if !outbox.notes.isEmpty && !outbox.waiting(at: .now) && !outbox.delivering(at: .now) {
            if pending?.recovery != nil { pending = nil }
            outbox = NoteOutbox()
            noteFeedback = .outcome(recoveryStopped)
        }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral === manager, running, foreground, !expireSearchIfNeeded() else { return }
        switch peripheral.state {
        case .poweredOn:
            prompt.cancel()
            let endpoint = CBMutableCharacteristic(type: channel, properties: [.read, .write],
                                                   value: nil, permissions: [.readable, .writeable])
            let service = CBMutableService(type: serviceID, primary: true)
            service.characteristics = [endpoint]
            peripheral.add(service)
        case .unauthorized:
            stop()
            reportBluetoothIssue(.refusal(CBManager.authorization))
        case .poweredOff:
            stop(NearbyBluetoothIssue.off.explanation(on: .iPhone))
        case .unsupported:
            stop(cabinText("Bluetooth LE is unavailable on this device.", "この端末ではBluetooth LEを使用できません。",
                      "此设备无法使用低功耗蓝牙。", "此裝置無法使用低耗電藍牙。"))
        case .unknown, .resetting:
            if centralID != nil { stop(cabinText("Bluetooth interrupted.", "Bluetoothが中断されました。", "蓝牙已中断。", "藍牙已中斷。")) }
            else { status = NearbyBluetoothIssue.waitingForState }
        @unknown default: stop(NearbyBluetoothIssue.unavailable.explanation(on: .iPhone))
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard peripheral === manager, foreground, running, !expireSearchIfNeeded() else { return }
        guard error == nil, service.uuid == serviceID else {
            stop(cabinText("Unable to start. Retry on this iPhone.", "開始できません。このiPhoneでやり直してください。",
                      "无法启动。请在这台 iPhone 上重试。", "無法啟動。請在這部 iPhone 上再試一次。"))
            return
        }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [serviceID],
                                     CBAdvertisementDataLocalNameKey: sessionName])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        guard peripheral === manager, running, foreground, !expireSearchIfNeeded() else { return }
        if error != nil { stop(cabinText("Discovery unavailable.", "検出機能を利用できません。", "无法被发现。", "無法被找到。")); return }
        status = cabinText("Choose this session on the iPad.", "iPadでこのセッションを選んでください。",
                  "请在 iPad 上选择此次配对会话。", "請在 iPad 上選擇此配對工作階段。")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard peripheral === manager, foreground, running, withinWindow,
              UIApplication.shared.isProtectedDataAvailable, request.characteristic.uuid == channel,
              let answer else {
            peripheral.respond(to: request, withResult: .readNotPermitted)
            return
        }
        let scope = callConsent.approved && verifiedInForeground ? callConsent.scope : nil
        let counts = scope != nil && callConsent.countsApproved ? callConsent.countScope : nil
        let token = answer.respond(to: request.central.identifier, selected: centralID, offset: request.offset,
                                   approvedScope: scope, approvedCountScope: counts,
                                   validateDial: { self.validateDial($0) }) { status, value in
            if let value { request.value = value }
            peripheral.respond(to: request, withResult: status)
        }
        if let token, dial.id == token, dial.state == .accepted { openDialer(token) }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        let peer = first.central.identifier
        guard peripheral === manager, running, foreground, withinWindow,
              UIApplication.shared.isProtectedDataAvailable, centralID == nil || centralID == peer,
              requests.allSatisfy({ $0.central.identifier == peer && $0.offset == 0 &&
                  $0.characteristic.uuid == channel && $0.value != nil }) else {
            peripheral.respond(to: first, withResult: .writeNotPermitted)
            return
        }
        centralID = peer
        do {
            for request in requests {
                if let value = request.value, let message = try inbox.receive(value) {
                    try process(message)
                }
            }
            peripheral.respond(to: first, withResult: .success)
        } catch {
            peripheral.respond(to: first, withResult: .unlikelyError)
            stop(cabinText("Verification failed. Check both devices and try again.",
                           "確認に失敗しました。両方の端末を確認して再試行してください。",
                      "验证失败。请检查两台设备后重试。", "驗證失敗。請檢查兩部裝置後再試一次。"))
        }
    }

    private func process(_ message: Data) throws {
        let now = ContinuousClock.now
        guard var link = session else {
            let setup = NearbyHandshake(role: .phone, saved: identity)
            let proposed = try setup.accept(message)
            session = proposed
            answer = PhoneReadReply(bytes: setup.hello, frame: nil, dialID: nil)
            lastSent = now
            manager?.stopAdvertising()
            if identity == nil {
                comparison = proposed.comparison
                status = cabinText("Compare all five groups with the iPad.", "iPadと5組すべてを照合してください。",
                          "请对照 iPad 核对全部五组代码。", "請對照 iPad 核對全部五組代碼。")
            } else {
                status = cabinText("Checking the saved iPad…", "登録したiPadを確認中…",
                          "正在检查已配对的 iPad…", "正在檢查已配對的 iPad…")
            }
            return
        }
        let frame = try link.open(message)
        guard let sent = lastSent else { throw NearbyWire.Problem.unexpected }
        try lease.prove(sent: sent, received: now)
        if live && !frame.accepted { throw NearbyWire.Problem.wrongPeer }
        var dialReply: CompanionDialReply?
        var selectedNumber: String?
        let wasLive = live
        // Retire a withdrawn permission before considering a dial offer.
        // A new grant must still be timely when opening the observer and
        // when sampling it. This same sample can gate the current offer.
        let allowRequests = wasLive && frame.accepted && verifiedInForeground
        var consent = callConsent
        let first = consent.poll(activity: allowRequests ? frame.pauseScope : nil,
                                 counts: allowRequests ? frame.countScope : nil,
                                 questionMilliseconds: allowRequests ? frame.callQuestionMilliseconds : nil,
                                 previousReply: sent, at: .now)
        consent.checkFirstObservation(first, at: .now)
        if consent.approved && observer == nil { observer = CXCallObserver() }
        let verified = verifiedInForeground
        if !verified { consent.update(nil) }
        // Sample only the current aggregate. No identifiers, timestamps,
        // addresses or history cross the wire, even during note recovery.
        let sample = consent.observe(frame, verified: verified, firstGrant: first, calls: observer?.calls)
        if !consent.approved { observer = nil }
        if consent != callConsent { callConsent = consent }
        if frame.accepted && accepted {
            if identity == nil {
                try storage.save(link.identity)
                identity = link.identity
                comparison = nil
            }
            live = true
            lastSeen = .now
            window = nil
            status = cabinText("Verified iPad nearby", "登録したiPadを確認済み", "已确认 iPad 在附近", "已確認 iPad 在附近")
            if verifiedInForeground {
                dialReply = receiveDial(wasLive ? frame.dialRequest : nil, shared: sample.activity,
                                        anchor: sent, at: now)
                if wasLive, dial.picking == .permitted, let request = frame.dialRequest, request.step == .check {
                    selectedNumber = dial.takeSelection(request.id, at: .now)
                    if selectedNumber == nil {
                        dial.cancel(request.id)
                        finishDial()
                        dialReply = .unavailable
                    } else {
                        dialReply = .selected
                    }
                }
            } else { resetDial() }
            if wasLive { settleNote(frame, at: now) }
            let changed = allowsNotes && frame.noteScope != noteScope
            if !wasLive || changed || allowsNotes != frame.acceptsNotes {
                discardInput()
                withdrawal = nil
                lastReceipt = nil
            }
            allowsNotes = frame.acceptsNotes
            if wasLive && (changed || !allowsNotes) && (pending != nil || !outbox.notes.isEmpty) {
                pending = nil
                queuedAt = nil
                outbox = NoteOutbox()
                noteFeedback = .outcome(permissionStopped)
            }
            noteScope = allowsNotes ? frame.noteScope : nil
            if allowsNotes, pending == nil, !outbox.notes.isEmpty, withdrawal == nil {
                let inTime = outbox.waiting(at: now) || outbox.delivering(at: now)
                pending = outbox.next(scope: frame.noteScope, at: now)
                if pending == nil { noteFeedback = .outcome(inTime ? permissionStopped : recoveryStopped) }
            }
        }
        let reply = NearbyFrame(accepted: accepted, note: mayDeliver && withdrawal == nil ? pending : nil,
                                withdrawn: withdrawal, pauseScope: callConsent.respondingScope,
                                callActivity: sample.activity, dialReply: dialReply,
                                pickerAvailable: dialReply == nil ? nil : true, selectedNumber: selectedNumber,
                                callCounts: sample.counts)
        answer = PhoneReadReply(bytes: try link.seal(reply), frame: reply, dialID: dial.id,
                                countScope: frame.countScope)
        withdrawal = nil
        session = link
        lastSent = .now
    }

    private func receiveDial(_ request: CompanionDialRequest?, shared: Bool?, anchor: ContinuousClock.Instant,
                             at now: ContinuousClock.Instant) -> CompanionDialReply {
        let prior = dial.id
        let response = dial.receive(request, anchor: anchor, at: now)
        if let id = dial.id {
            if prior == nil {
                dialStatus = ""
                dialTimer = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                        guard self?.validateDial(id) == true else { return }
                    }
                }
            }
            _ = validateDial(id, shared: shared)
            return dial.state
        }
        if prior != nil { finishDial() }
        return response
    }

    // This separate, strictly local observer exists only after the iPhone
    // user requests a number. Sharing activity has its own independent grant.
    private func beginDialObservation() {
        let local = CXCallObserver()
        dialObserver = local
        local.setDelegate(self, queue: .main)
    }

    func startNumberPicker(_ id: UUID) {
        guard dial.id == id, dial.picking == .offered, validateDial(id) else { return }
        beginDialObservation()
        dial.beginPicking(id, at: .now)
        if dial.id == nil { finishDial() } else { _ = validateDial(id) }
    }

    func pickedNumber(_ result: PhoneNumberPicker.Result, for id: UUID) {
        guard dial.id == id, dial.picking == .choosing, validateDial(id) else { return }
        switch result {
        case .cancelled: declineDial(id)
        case .invalid: invalidNumber(id)
        case .chosen(let raw, let kind):
            dial.pick(id, number: raw, at: .now)
            guard dial.picking == .preview else { invalidNumber(id); return }
            selectedKind = kind
            _ = validateDial(id)
        }
    }

    private func invalidNumber(_ id: UUID) {
        dial.cancel(id)
        finishDial()
        dialStatus = cabinText(
            "This number cannot be shared. Emergency and short codes are blocked. Check the number and try again.",
            "この番号は共有できません。緊急通報や短縮番号は扱えません。番号を確認してください。",
            "无法共享此号码。紧急号码和短号码不可用。请检查号码。",
            "無法分享此號碼。緊急號碼和短碼無法使用。請檢查號碼。")
    }

    func cancelPickerIfChanged(_ id: UUID) {
        guard dial.id == id, dial.picking != nil else { return }
        dial.cancel(id)
        finishDial()
    }

    func shareNumber(_ number: String, for id: UUID) {
        guard dial.id == id, dial.picking == .preview, dial.number == number, validateDial(id) else { return }
        dial.share(id, number: number, at: .now)
        if dial.id == nil { finishDial() }
    }

    func revealNumber(_ id: UUID) {
        guard dial.id == id, dial.state == .waiting, dial.picking == nil, validateDial(id) else { return }
        beginDialObservation()
        dial.show(id, at: .now)
        if dial.id == nil { finishDial() } else { _ = validateDial(id) }
    }

    func requestDialer(_ id: UUID, number: String) {
        guard dial.id == id, dial.state == .reviewing, dial.number == number, validateDial(id) else { return }
        dial.open(id, at: .now)
        if dial.id == nil { finishDial() } else { _ = validateDial(id) }
    }

    func declineDial(_ id: UUID) {
        guard dial.id == id else { return }
        dial.cancel(id, declined: true)
        finishDial()
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        if dial.cancelForCallChange(from: callObserver, observing: dialObserver) { finishDial() }
    }

    private func validateDial(_ id: UUID) -> Bool {
        validateDial(id, shared: callConsent.activity { observer?.calls.contains(where: { !$0.hasEnded }) })
    }

    private func validateDial(_ id: UUID, shared: @autoclosure () -> Bool?) -> Bool {
        guard dial.id == id else { return false }
        guard verifiedInForeground, manager?.state == .poweredOn, centralID != nil,
              dial.callsPermitDial(shared: shared(), local: dialObserver?.calls.contains(where: { !$0.hasEnded })),
              dial.current(id, at: .now) else {
            dial.cancel(id)
            finishDial()
            return false
        }
        if let number = dial.number {
            guard let url = PhoneDestination.forCompanion(number)?.url, UIApplication.shared.canOpenURL(url) else {
                dial.cancel(id)
                finishDial()
                return false
            }
        }
        return true
    }

    private func openDialer(_ id: UUID) {
        guard validateDial(id), let url = dial.consume(id, at: .now)?.url else {
            finishDial()
            return
        }
        finishDial()
        dialStatus = cabinText("Asked iOS to open the dialer. No call is confirmed. Check before trying again.",
                               "iOSに発信画面を依頼しました。発信したかは確認できません。再試行前に確認してください。",
                               "已请求 iOS 打开拨号界面，无法确认是否已拨出。重试前请先检查。",
                               "已要求 iOS 開啟撥號畫面，無法確認是否已撥出。再試前請先檢查。")
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    private func finishDial() {
        dialTimer?.cancel()
        dialTimer = nil
        dialObserver?.setDelegate(nil, queue: .main)
        dialObserver = nil
        selectedKind = nil
        if answer?.requiresDial == true { answer = nil }
        switch dial.state {
        case .declined:
            dialStatus = cabinText("Request cancelled on this iPhone.", "このiPhoneで依頼を取り消しました。",
                                   "已在此 iPhone 上取消请求。", "已在這部 iPhone 上取消要求。")
        case .expired:
            dialStatus = cabinText("The request expired. The dialer was not opened.",
                                   "確認期限が切れました。発信画面は開いていません。",
                                   "请求已过期。未打开拨号界面。", "要求已過期。未開啟撥號畫面。")
        default:
            dialStatus = cabinText("The request ended. Check both devices before trying again.",
                                   "確認を終了しました。再試行前に両方の端末を確認してください。",
                                   "确认已结束。重试前请检查两台设备。", "確認已結束。再試前請檢查兩部裝置。")
        }
    }

    func resetDial() {
        if dial.id != nil { finishDial() }
        dial = CompanionDialInbox()
        if answer?.requiresDial == true { answer = nil }
        dialStatus = ""
    }

    private var permissionStopped: String {
        cabinText("Note permission changed. Check the iPad before resending.",
                  "メモの受信許可が変わりました。再送前にiPadで確認してください。",
                  "接收备忘录的权限已更改。重发前请先检查 iPad。",
                  "接收備忘錄的權限已變更。重傳前請先檢查 iPad。")
    }

    private var recoveryStopped: String {
        cabinText("Recovery stopped. Check which notes arrived on the iPad before resending.",
                  "復元を終了しました。再送前にiPadに届いたメモを確認してください。",
                  "恢复已停止。重发前请先查看 iPad 已收到哪些备忘录。",
                  "恢復已停止。重傳前請先查看 iPad 已收到哪些備忘錄。")
    }

    private func settleNote(_ frame: NearbyFrame, at now: ContinuousClock.Instant) {
        guard let previous = pending else { return }
        let recovering = previous.recovery != nil
        let result: NoteOutbox.Progress
        if recovering {
            result = outbox.settle(frame, at: now)
        } else if frame.receipt == previous.id {
            result = .received(previous.id)
        } else {
            // A fresh note may still be waiting for its first poll.
            return
        }

        switch result {
        case .waiting: return
        case .received(let receipt):
            lastReceipt = receipt
            noteFeedback = recovering ? .recovered(outbox) : .receipts(confirmed: 1, unconfirmed: 0)
        case .noReceipt:
            lastReceipt = nil
            noteFeedback = .recovered(outbox)
        case .stopped: noteFeedback = .outcome(permissionStopped)
        case .expired: noteFeedback = .outcome(recoveryStopped)
        }
        pending = nil
        queuedAt = nil
    }

    private var mayDeliver: Bool { live && allowsNotes }
}

/// The display only needs these four flags. The existing pause decision
/// still depends solely on whether a call has not ended.
protocol PhoneCallStatus {
    var hasEnded: Bool { get }
    var isOutgoing: Bool { get }
    var hasConnected: Bool { get }
    var isOnHold: Bool { get }
}

extension CXCall: PhoneCallStatus {}

extension CompanionCallConsent {
    @MainActor mutating func observe<Call: PhoneCallStatus>(
        _ frame: NearbyFrame, verified: Bool, firstGrant: CompanionCallQuestion? = nil,
        clock: () -> ContinuousClock.Instant = { .now }, calls: @autoclosure () -> [Call]?
    ) -> (activity: Bool?, counts: CompanionCallCounts?) {
        if let firstGrant { checkFirstObservation(firstGrant, at: clock()) }
        guard verified, frame.accepted, allowsActivity, frame.pauseScope == scope, let list = calls() else {
            return (nil, nil)
        }
        // Reading the current list may itself take time. A count approval
        // expiring in the meantime must not expose the extra properties.
        if let firstGrant { checkFirstObservation(firstGrant, at: clock()) }
        guard allowsActivity else { return (nil, nil) }
        if let request = frame.countScope, request == countScope {
            var busy: Bool?
            let detail = counts {
                var result = CompanionCallCounts()
                var found = false
                for call in list where !call.hasEnded {
                    found = true
                    result.observe(outgoing: call.isOutgoing, connected: call.hasConnected,
                                   held: call.isOnHold, ended: false)
                    if !result.sampled { break }
                }
                busy = found
                return result
            }
            return (busy ?? list.contains { !$0.hasEnded }, detail)
        }
        return (list.contains { !$0.hasEnded }, nil)
    }
}

extension CompanionDialInbox {
    // Before the owner opts in, only an already permitted sample can
    // block the offer. From selection onward require the local observer.
    func callsPermitDial(shared: @autoclosure () -> Bool?, local: @autoclosure () -> Bool?) -> Bool {
        if state == .waiting && (picking == nil || picking == .offered) { return shared() != true }
        return local() == false
    }

    // A brief call can begin and end between samples. Only a callback
    // from this request's observer retires its pending confirmation.
    mutating func cancelForCallChange(from source: AnyObject, observing current: AnyObject?) -> Bool {
        guard source === current, let id else { return false }
        cancel(id)
        return true
    }
}

/// Bind the opaque bytes to their permissions for the lifetime of one
/// Core Bluetooth read. Never retain the plaintext frame or the number.
@MainActor final class PhoneReadReply {
    private let bytes: Data
    private let callScope: UUID?
    private let countScope: UUID?
    private var dialID: UUID?
    private let includesNumber: Bool
    private var permission: CompanionDialReply?
    let includesActivity: Bool
    let includesCounts: Bool
    var requiresDial: Bool { permission != nil || includesNumber }

    init(bytes: Data, frame: NearbyFrame?, dialID: UUID?, countScope: UUID? = nil) {
        self.bytes = bytes
        includesActivity = frame?.callActivity != nil
        callScope = frame?.callActivity == nil ? nil : frame?.pauseScope
        includesCounts = frame?.callCounts?.sampled == true
        self.countScope = includesCounts ? countScope : nil
        includesNumber = frame?.selectedNumber != nil
        switch frame?.dialReply {
        case .reveal, .open, .accepted: permission = frame?.dialReply
        default: permission = nil
        }
        self.dialID = requiresDial ? dialID : nil
    }

    func respond(to peer: UUID, selected: UUID?, offset: Int, approvedScope: UUID?,
                 approvedCountScope: UUID? = nil,
                 validateDial: (UUID) -> Bool, send: (CBATTError.Code, Data?) -> Void) -> UUID? {
        guard peer == selected, !includesActivity || (callScope != nil && callScope == approvedScope),
              !includesCounts || (includesActivity && countScope != nil && countScope == approvedCountScope) else {
            send(.readNotPermitted, nil)
            return nil
        }
        guard (0...bytes.count).contains(offset) else {
            send(.invalidOffset, nil)
            return nil
        }
        if requiresDial {
            guard let dialID, validateDial(dialID) else {
                send(.readNotPermitted, nil)
                return nil
            }
        }
        // Recheck a selected number on every fragment. A launch request
        // can leave here only once, after a successful read at offset zero.
        let launch = offset == 0 && permission == .accepted ? dialID : nil
        if offset == 0 {
            permission = nil
            if !includesNumber { dialID = nil }
        }
        send(.success, Data(bytes.dropFirst(offset)))
        return launch
    }
}
#endif
