#if os(iOS)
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
    @Published private(set) var sessionName = ""
    @Published private(set) var accepted = false
    @Published private(set) var storageLocked = false
    @Published private(set) var pending: NearbyNote?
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
                               "ロックを解除して再試行してください。登録情報が壊れている場合は両方の端末で解除してください。")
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
        status = cabinText("Starting Bluetooth…", "Bluetoothを準備中…")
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
            noteStatus = cabinText("No receipt. Check the iPad before resending.", "受領を確認できません。再送前にiPadで確認してください。")
        }
        pending = nil
        lastReceipt = nil
        withdrawal = nil
        status = reason ?? cabinText("Stopped", "停止中")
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
                               "登録を解除しました。iPad側の登録も解除してください。")
        } catch {
            storageLocked = true
            status = cabinText("Unable to remove the key. Unlock and retry.", "鍵を削除できません。ロックを解除して再試行してください。")
        }
    }

    func confirm(_ code: String) {
        guard running, foreground, identity == nil, comparison == code,
              session?.comparison == code, withinWindow else { return }
        accepted = true
        status = cabinText("Waiting for the iPad to confirm…", "iPadの確認を待っています…")
    }

    var maySend: Bool { live && allowsNotes && pending == nil && withdrawal == nil }

    func draft(_ text: String) -> NearbyNote? {
        guard let identifier = Bundle.main.bundleIdentifier else { return nil }
        let message = NearbyNote(id: UUID(), text: text.trimmingCharacters(in: .whitespacesAndNewlines), source: identifier)
        return message.valid ? message : nil
    }

    func send(_ text: String) -> Bool {
        guard foreground, maySend, lease.present(at: .now), let note = draft(text) else { return false }
        pending = note
        lastReceipt = nil
        noteStatus = cabinText("Waiting for a receipt…", "受領を確認中…")
        return true
    }

    func withdrawCard() {
        guard live, let lastReceipt, lease.present(at: .now) else { return }
        withdrawal = lastReceipt
        self.lastReceipt = nil
        noteStatus = cabinText("Requested that the card be hidden. History can remain.",
                              "カードの非表示を依頼しました。履歴は残ることがあります。")
    }

    private var withinWindow: Bool {
        if let permittedUntil, ContinuousClock.now >= permittedUntil { return false }
        if let lastSent, ContinuousClock.now >= lastSent.advanced(by: NearbyWire.responseLimit) { return false }
        return !live || lease.present(at: .now)
    }

    private func checkExpiry() {
        if !withinWindow || !UIApplication.shared.isProtectedDataAvailable {
            stop(cabinText("Verification expired. Start again on both devices.", "確認期限が切れました。両方の端末でやり直してください。"))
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
            stop(cabinText("Allow Bluetooth in iPhone Settings.", "iPhoneの設定でBluetoothを許可してください。"))
        case .poweredOff:
            stop(cabinText("Turn on Bluetooth, then retry.", "Bluetoothをオンにして再試行してください。"))
        case .unsupported:
            stop(cabinText("Bluetooth LE is unavailable on this device.", "この端末ではBluetooth LEを使用できません。"))
        case .unknown, .resetting:
            if centralID != nil { stop(cabinText("Bluetooth interrupted.", "Bluetoothが中断されました。")) }
        @unknown default: stop(cabinText("Bluetooth unavailable.", "Bluetoothを使用できません。"))
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard peripheral === manager, foreground, running else { return }
        guard error == nil, service.uuid == serviceID else {
            stop(cabinText("Unable to start. Retry on this iPhone.", "開始できません。このiPhoneでやり直してください。"))
            return
        }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [serviceID],
                                     CBAdvertisementDataLocalNameKey: sessionName])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        guard peripheral === manager, running, foreground else { return }
        if error != nil { stop(cabinText("Discovery unavailable.", "検出機能を利用できません。")); return }
        status = cabinText("Choose this session on the iPad.", "iPadでこのセッションを選んでください。")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard peripheral === manager, foreground, running, withinWindow,
              UIApplication.shared.isProtectedDataAvailable, request.central.identifier == centralID,
              request.characteristic.uuid == channel, let answer else {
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
                           "確認に失敗しました。両方の端末を確認して再試行してください。"))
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
                status = cabinText("Compare all five groups with the iPad.", "iPadと5組すべてを照合してください。")
            } else {
                status = cabinText("Checking the saved iPad…", "登録したiPadを確認中…")
            }
            return
        }
        let frame = try link.open(message)
        guard let sent = lastSent else { throw NearbyWire.Problem.unexpected }
        try lease.prove(sent: sent, received: now)
        if live && !frame.accepted { throw NearbyWire.Problem.wrongPeer }
        if frame.accepted && accepted {
            if identity == nil {
                try storage.save(link.identity)
                identity = link.identity
                comparison = nil
            }
            live = true
            lastSeen = .now
            permittedUntil = nil
            deadline = nil
            status = cabinText("Verified iPad nearby", "登録したiPadを確認済み")
            allowsNotes = frame.acceptsNotes
            if let receipt = frame.receipt, pending?.id == receipt {
                pending = nil
                lastReceipt = receipt
                noteStatus = cabinText("Received on the iPad.", "iPadが受領しました。")
            }
            if !allowsNotes && pending != nil {
                pending = nil
                noteStatus = cabinText("Notes paused. Check the iPad before resending.", "メモは停止中です。再送前にiPadで確認してください。")
            }
        }
        let reply = NearbyFrame(accepted: accepted, note: mayDeliver ? pending : nil, withdrawn: withdrawal)
        answer = try link.seal(reply)
        withdrawal = nil
        session = link
        lastSent = .now
    }

    private var mayDeliver: Bool { live && allowsNotes }
}
#endif
