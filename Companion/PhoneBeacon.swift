#if os(iOS)
import CallKit
import CoreBluetooth
import Foundation
import SwiftUI
import UIKit

/// A foreground-only GATT peripheral. A visible, manually started session is
/// required even after pairing. A central must prove its key on every poll.
/// The peripheral manager delivers every delegate callback on its explicit
/// main queue. The conformance checks that isolation at runtime.
@MainActor final class PhoneBeacon: NSObject, ObservableObject, @preconcurrency CBPeripheralManagerDelegate {
    @Published private(set) var identity: NearbyIdentity?
    @Published private(set) var comparison: String?
    @Published private(set) var status = ""
    @Published private(set) var running = false
    @Published private(set) var live = false
    @Published private(set) var allowsNotes = false
    @Published private(set) var callConsent = CompanionCallConsent()
    private var observer: CXCallObserver?
    private var sealedCallScope: UUID?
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
    @Published private(set) var noteStatus = ""
    @Published private(set) var lastSeen: Date?
    @Published private(set) var deadline: Date?
    private let storage = NearbyStorage()
    private let channel = CBUUID(string: NearbyWire.exchange)
    private let serviceID = CBUUID(string: NearbyWire.service)
    private var foreground = false
    private var manager: CBPeripheralManager?
    private var centralID: UUID?
    private var session: NearbySession?
    private var inbox = NearbyWire.Inbox()
    private var answer: Data?
    private var lease = NearbyLease()
    private var lastSent: ContinuousClock.Instant?
    private var watch: Task<Void, Never>?
    private var withdrawal: UUID?
    private var permittedUntil: ContinuousClock.Instant?
    private var requestedRadio = false

    func change(_ phase: ScenePhase) {
        foreground = phase == .active && UIApplication.shared.isProtectedDataAvailable
        if !foreground {
            if phase == .background { requestedRadio = false }
            stop()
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
        if requestedRadio {
            requestedRadio = false
            if CBManager.authorization == .allowedAlways { start() }
        }
    }

    func start() {
        guard foreground, !running, !storageLocked, UIApplication.shared.isProtectedDataAvailable else { return }
        running = true
        accepted = identity != nil
        sessionName = "MP-" + String(UUID().uuidString.prefix(4))
        status = cabinText("Starting Bluetooth…", "Bluetoothを準備中…", "正在启动蓝牙…", "正在啟動藍牙…")
        noteStatus = ""
        requestedRadio = CBManager.authorization == .notDetermined
        permittedUntil = ContinuousClock.now.advanced(by: .seconds(120))
        deadline = Date.now.addingTimeInterval(120)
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
        discardInput()
        callConsent = CompanionCallConsent()
        observer = nil
        sealedCallScope = nil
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
        permittedUntil = nil
        deadline = nil
        if pending != nil {
            noteStatus = cabinText("No receipt. Check the iPad before resending.", "受領を確認できません。再送前にiPadで確認してください。",
                      "未收到回执，请在重新发送前检查 iPad。", "未收到回條，請在重新傳送前查看 iPad。")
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
        requestedRadio = false
        stop()
        identity = nil
        lastSeen = nil
        noteStatus = ""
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

    private var canReportCalls: Bool {
        running && foreground && live && accepted && withinWindow &&
            identity != nil && session?.identity == identity &&
            UIApplication.shared.applicationState == .active &&
            UIApplication.shared.isProtectedDataAvailable && CBManager.authorization == .allowedAlways
    }

    func allowCallActivity(_ scope: UUID) {
        guard canReportCalls, callConsent.scope == scope, !callConsent.approved, !callConsent.withdrawn else { return }
        callConsent.allow(scope)
        observer = CXCallObserver()
    }

    func stopCallActivity(_ scope: UUID) {
        guard callConsent.scope == scope, callConsent.approved else { return }
        callConsent.stop(scope)
        observer = nil
        // A dynamic read (including a later offset of a long read) must
        // never complete an earlier sealed reply after permission is lost.
        if sealedCallScope != nil {
            answer = nil
            sealedCallScope = nil
        }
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
            noteStatus = cabinText("Waiting for this iPad to reconnect and confirm permission.",
                                   "同じiPadへの再接続と受信許可の確認を待っています。",
                                   "正在等待这台 iPad 重新连接并确认接收权限。", "正在等待這部 iPad 重新連線並確認接收權限。")
            return
        }
        guard lease.present(at: .now) else { return }
        pending = note
        discardInput()
        queuedAt = .now
        lastReceipt = nil
        noteStatus = cabinText("Waiting for a receipt…", "受領を確認中…", "正在等待回执…", "正在等候回條…")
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
        start()
        guard running else { return }
        outbox.interrupted(scope: scope, at: .now)
        if let item, item.recovery == nil, let created, let lastSeen, created >= lastSeen {
            _ = outbox.queue(item, date: created, at: .now)
        }
        if unfinished || (item != nil && outbox.notes.isEmpty) {
            noteStatus = recoveryStopped
            return
        }
        noteStatus = cabinText("Connection interrupted. Reconnect this iPad within two minutes.",
                               "接続が途切れました。2分以内に同じiPadへ再接続してください。",
                               "连接已中断。请在两分钟内重新连接这台 iPad。", "連線已中斷。請在兩分鐘內重新連接這部 iPad。")
    }

    func withdrawCard() {
        guard live, let lastReceipt, lease.present(at: .now) else { return }
        withdrawal = lastReceipt
        self.lastReceipt = nil
        noteStatus = cabinText("Requested that the card be hidden. History can remain.",
                              "カードの非表示を依頼しました。履歴は残ることがあります。",
                  "已请求隐藏卡片。历史记录可能保留。", "已要求隱藏卡片。歷史記錄可能保留。")
    }

    private var withinWindow: Bool {
        if let permittedUntil, ContinuousClock.now >= permittedUntil { return false }
        if let lastSent, ContinuousClock.now >= lastSent.advanced(by: NearbyWire.responseLimit) { return false }
        return !live || lease.present(at: .now)
    }

    private func checkExpiry() {
        if !withinWindow || !UIApplication.shared.isProtectedDataAvailable {
            interrupted()
        } else if !outbox.notes.isEmpty && !outbox.waiting(at: .now) && !outbox.delivering(at: .now) {
            if pending?.recovery != nil { pending = nil }
            outbox = NoteOutbox()
            noteStatus = recoveryStopped
        }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral === manager, running, foreground else { return }
        switch peripheral.state {
        case .poweredOn:
            requestedRadio = false
            let endpoint = CBMutableCharacteristic(type: channel, properties: [.read, .write],
                                                   value: nil, permissions: [.readable, .writeable])
            let service = CBMutableService(type: serviceID, primary: true)
            service.characteristics = [endpoint]
            peripheral.add(service)
        case .unauthorized:
            requestedRadio = false
            stop(cabinText("Allow Bluetooth in iPhone Settings.", "iPhoneの設定でBluetoothを許可してください。",
                      "请在 iPhone 设置中允许使用蓝牙。", "請在 iPhone 設定中允許使用藍牙。"))
        case .poweredOff:
            stop(cabinText("Turn on Bluetooth, then retry.", "Bluetoothをオンにして再試行してください。", "请打开蓝牙后重试。", "請開啟藍牙後再試一次。"))
        case .unsupported:
            stop(cabinText("Bluetooth LE is unavailable on this device.", "この端末ではBluetooth LEを使用できません。",
                      "此设备无法使用低功耗蓝牙。", "此裝置無法使用低耗電藍牙。"))
        case .unknown, .resetting:
            if centralID != nil { stop(cabinText("Bluetooth interrupted.", "Bluetoothが中断されました。", "蓝牙已中断。", "藍牙已中斷。")) }
        @unknown default: stop(cabinText("Bluetooth unavailable.", "Bluetoothを使用できません。", "蓝牙不可用。", "藍牙無法使用。"))
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard peripheral === manager, foreground, running else { return }
        guard error == nil, service.uuid == serviceID else {
            stop(cabinText("Unable to start. Retry on this iPhone.", "開始できません。このiPhoneでやり直してください。",
                      "无法启动。请在这台 iPhone 上重试。", "無法啟動。請在這部 iPhone 上再試一次。"))
            return
        }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [serviceID],
                                     CBAdvertisementDataLocalNameKey: sessionName])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        guard peripheral === manager, running, foreground else { return }
        if error != nil { stop(cabinText("Discovery unavailable.", "検出機能を利用できません。", "无法被发现。", "無法被找到。")); return }
        status = cabinText("Choose this session on the iPad.", "iPadでこのセッションを選んでください。",
                  "请在 iPad 上选择此次配对会话。", "請在 iPad 上選擇此配對工作階段。")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard peripheral === manager, foreground, running, withinWindow,
              UIApplication.shared.isProtectedDataAvailable, request.central.identifier == centralID,
              request.characteristic.uuid == channel,
              sealedCallScope == nil || (canReportCalls && callConsent.approved && sealedCallScope == callConsent.scope),
              let answer else {
            peripheral.respond(to: request, withResult: .readNotPermitted)
            return
        }
        guard (0...answer.count).contains(request.offset) else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = Data(answer.dropFirst(request.offset))
        peripheral.respond(to: request, withResult: .success)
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
            answer = setup.hello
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
        if frame.accepted && accepted {
            let wasLive = live
            if identity == nil {
                try storage.save(link.identity)
                identity = link.identity
                comparison = nil
            }
            live = true
            lastSeen = .now
            permittedUntil = nil
            deadline = nil
            status = cabinText("Verified iPad nearby", "登録したiPadを確認済み", "已确认 iPad 在附近", "已確認 iPad 在附近")
            let requestedCalls = wasLive && canReportCalls ? frame.pauseScope : nil
            if requestedCalls != callConsent.scope {
                observer = nil
                callConsent.update(requestedCalls)
            }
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
                noteStatus = permissionStopped
            }
            noteScope = allowsNotes ? frame.noteScope : nil
            if allowsNotes, pending == nil, !outbox.notes.isEmpty, withdrawal == nil {
                let inTime = outbox.waiting(at: now) || outbox.delivering(at: now)
                pending = outbox.next(scope: frame.noteScope, at: now)
                if pending == nil { noteStatus = inTime ? permissionStopped : recoveryStopped }
            }
        }
        // Sample only the current aggregate. No identifiers, timestamps,
        // addresses or history cross the wire, even during note recovery.
        let activity = callConsent.activity { [self] in
            guard canReportCalls, callConsent.scope == frame.pauseScope else { return nil }
            return observer?.calls.contains(where: { !$0.hasEnded })
        }
        let reply = NearbyFrame(accepted: accepted, note: mayDeliver && withdrawal == nil ? pending : nil,
                                withdrawn: withdrawal, pauseScope: callConsent.withdrawn ? nil : callConsent.scope,
                                callActivity: activity)
        answer = try link.seal(reply)
        sealedCallScope = activity == nil ? nil : callConsent.scope
        withdrawal = nil
        session = link
        lastSent = .now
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
            noteStatus = cabinText("Received on the iPad.", "iPadが受領しました。", "iPad 已接收。", "iPad 已接收。")
        case .noReceipt: lastReceipt = nil
        case .stopped: noteStatus = permissionStopped
        case .expired: noteStatus = recoveryStopped
        }
        pending = nil
        queuedAt = nil
        if recovering && outbox.unconfirmed > 0 {
            let received = outbox.confirmed, missing = outbox.unconfirmed
            noteStatus = cabinText(
                "Received: \(received). Unconfirmed: \(missing). Check the iPad before resending.",
                "受領済み\(received)件、受領未確認\(missing)件。再送前にiPadで確認してください。",
                "已接收 \(received) 条，未确认 \(missing) 条。重发前请先检查 iPad。",
                "已接收 \(received) 則，未確認 \(missing) 則。重傳前請先檢查 iPad。")
        }
    }

    private var mayDeliver: Bool { live && allowsNotes }
}
#endif
