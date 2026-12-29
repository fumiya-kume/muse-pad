#if os(iOS)
import Foundation
import CoreBluetooth

/// CoreBluetooth can deliver a write before the phone enables notifications.
/// Keep its reply in a private queue for that central until delivery is possible.
struct LinkPeer {
    private(set) var id: UUID?
    private(set) var subscribed = false
    private var assembly = LinkFragments()
    private(set) var queue = [Data]()

    mutating func bind(_ claimant: UUID, subscription: Bool) -> Bool {
        guard id == nil || claimant == id else { return false }
        id = claimant
        if subscription { subscribed = true }
        return true
    }

    mutating func drop(_ claimant: UUID) -> Bool {
        guard claimant == id else { return false }
        self = Self()
        return true
    }

    mutating func add(_ packet: Data, from claimant: UUID) -> Data? {
        guard claimant == id else { return nil }
        return assembly.consume(packet)
    }

    mutating func enqueue(_ payload: Data, maximum: Int) throws {
        let packets = try LinkFragments.split(payload, maximum: maximum)
        guard queue.count + packets.count <= 512 else { throw LinkFailure.tooLarge }
        queue.append(contentsOf: packets)
    }

    mutating func delivered() { if !queue.isEmpty { queue.removeFirst() } }
}

@MainActor final class LinkPairing: NSObject, @preconcurrency CBPeripheralManagerDelegate {
    private let identity: LinkIdentity
    private let sdk: String
    private let api: LinkAPI
    private let connected: () -> Bool
    private let update: (Date, String) -> Void
    private let commit: (LinkAccount, LinkVM) throws -> Void
    private let ended: (String?) -> Void
    private var manager: CBPeripheralManager?
    private let serviceID = CBUUID(string: "7FDD3D1C-38EA-46CF-8B46-314ECF5F240C")
    private let incoming = CBMutableCharacteristic(
        type: CBUUID(string: "4D593029-28A2-4A6E-A1F0-3C2D5E8F9B01"),
        properties: [.write, .writeWithoutResponse], value: nil, permissions: [.writeable])
    private let outgoing = CBMutableCharacteristic(
        type: CBUUID(string: "D75DC4CA-7B2B-4E9C-8F0A-1D2E3F4A5B6C"),
        properties: [.read, .notify], value: nil, permissions: [.readable])
    private var added = false
    private var requestingAuthorization = false
    var permissionDeadline: Date? { requestingAuthorization && !added && !closing ? expires : nil }
    private var peer = LinkPeer()
    private var central: CBCentral?
    private var status = Data("idle".utf8)
    private var expires = Date.distantPast
    private var cutoff = Date.distantPast
    private var keys: LinkPairingKeys?
    private var confirmed = false
    private var closing = false
    private var delivery: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var verify: Task<Void, Never>?

    init(identity: LinkIdentity, sdk: String, api: LinkAPI = LinkAPI(),
         connected: @escaping () -> Bool, update: @escaping (Date, String) -> Void,
         commit: @escaping (LinkAccount, LinkVM) throws -> Void,
         ended: @escaping (String?) -> Void) {
        self.identity = identity
        self.sdk = sdk
        self.api = api
        self.connected = connected
        self.update = update
        self.commit = commit
        self.ended = ended
    }

    func start() {
        guard manager == nil else { return }
        requestingAuthorization = CBManager.authorization == .notDetermined
        cutoff = Date().addingTimeInterval(480)
        limit(180, cabinText("Checking Bluetooth…", "Bluetoothを確認中です…"))
        manager = CBPeripheralManager(delegate: self, queue: .main,
                                      options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
    }

    private func limit(_ seconds: Double, _ message: String) {
        expires = min(cutoff, Date().addingTimeInterval(seconds))
        update(expires, message)
        deadline?.cancel()
        let delay = max(0, expires.timeIntervalSinceNow)
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.stop(cabinText("Pairing timed out. Start again when the phone is ready.",
                                 "ペアリング時間が終了しました。スマホの準備ができたら再度開始してください。"))
        }
    }

    private func resetPeer() {
        keys = nil
        confirmed = false
        status = Data("idle".utf8)
        central = nil
        peer = LinkPeer()
        verify?.cancel()
        verify = nil
        delivery?.cancel()
        delivery = nil
    }

    func stop(_ message: String? = nil) {
        guard let radio = manager else { return }
        manager = nil
        radio.delegate = nil
        if radio.state == .poweredOn {
            radio.stopAdvertising()
            radio.removeAllServices()
        }
        resetPeer()
        deadline?.cancel()
        deadline = nil
        ended(message)
    }

    private func finish(after seconds: Double, _ failure: String?) {
        guard !closing, manager != nil else { return }
        closing = true
        keys = nil
        verify?.cancel()
        verify = nil
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.stop(failure)
        }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral === manager else { return }
        switch peripheral.state {
        case .unknown: break
        case .unauthorized:
            if CBManager.authorization == .restricted {
                stop(cabinText("Bluetooth use is restricted on this iPad.", "このiPadではBluetoothの使用が制限されています。"))
            } else {
                stop(cabinText("Allow Bluetooth for MusePad in Settings.", "設定でMusePadのBluetooth使用を許可してください。"))
            }
        case .poweredOff:
            stop(cabinText("Turn on Bluetooth before pairing.", "Bluetoothをオンにしてからペアリングしてください。"))
        case .resetting:
            stop(cabinText("Bluetooth restarted. Start pairing again.", "Bluetoothが再起動しました。再度ペアリングしてください。"))
        case .unsupported:
            stop(cabinText("Bluetooth pairing is unavailable on this device.", "この端末ではBluetoothでペアリングできません。"))
        case .poweredOn:
            guard !added else { return }
            added = true
            let service = CBMutableService(type: serviceID, primary: true)
            service.characteristics = [incoming, outgoing]
            peripheral.add(service)
        @unknown default:
            stop(cabinText("Bluetooth is unavailable.", "Bluetoothを利用できません。"))
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard manager === peripheral, service.uuid == serviceID else { return }
        guard error == nil else {
            stop(cabinText("Bluetooth setup failed.", "Bluetoothを準備できませんでした。"))
            return
        }
        peripheral.startAdvertising([CBAdvertisementDataLocalNameKey: identity.name,
                                     CBAdvertisementDataServiceUUIDsKey: [serviceID]])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        guard manager === peripheral else { return }
        guard error == nil else {
            stop(cabinText("The iPad could not advertise. Try pairing again.", "端末を公開できませんでした。再度お試しください。"))
            return
        }
        update(expires, cabinText("Choose this device on the phone.", "スマホでこの端末を選択してください。"))
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        guard manager === peripheral, characteristic.uuid == outgoing.uuid,
              peer.bind(central.identifier, subscription: true) else { return }
        self.central = central
        flush()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard manager === peripheral, characteristic.uuid == outgoing.uuid,
              peer.drop(central.identifier) else { return }
        resetPeer()
        if !closing {
            limit(120, cabinText("Phone disconnected. Select this device again.", "スマホが切断されました。端末を選択し直してください。"))
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard manager === peripheral, request.characteristic.uuid == outgoing.uuid,
              peer.id == nil || peer.id == request.central.identifier else {
            peripheral.respond(to: request, withResult: .readNotPermitted)
            return
        }
        guard request.offset >= 0, request.offset <= status.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = Data(status.dropFirst(request.offset))
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        let phone = first.central
        guard manager === peripheral, !closing, Date() <= expires, requests.allSatisfy({
            $0.central.identifier == phone.identifier && $0.characteristic.uuid == incoming.uuid &&
            $0.offset == 0 && $0.value?.isEmpty == false
        }), peer.bind(phone.identifier, subscription: false) else {
            peripheral.respond(to: first, withResult: .writeNotPermitted)
            return
        }
        central = phone
        peripheral.respond(to: first, withResult: .success)
        for request in requests where !closing {
            if let raw = request.value, let message = peer.add(raw, from: phone.identifier) {
                receive(message)
            }
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        if manager === peripheral { flush() }
    }

    private func flush() {
        guard delivery == nil, peer.subscribed, let central, let manager,
              let next = peer.queue.first else { return }
        guard manager.updateValue(next, for: outgoing, onSubscribedCentrals: [central]) else { return }
        peer.delivered()
        delivery = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            self?.delivery = nil
            self?.flush()
        }
    }

    private func enqueue(_ data: Data) {
        guard let central else { return }
        do {
            try peer.enqueue(data, maximum: central.maximumUpdateValueLength)
            flush()
        } catch {
            stop(cabinText("The phone could not receive setup messages.", "スマホが設定データを受信できませんでした。"))
        }
    }

    private func clearStatus(_ text: String) {
        status = Data(text.utf8)
        enqueue(status)
    }

    private func reply(_ object: LinkObject) throws {
        guard let data = try keys?.seal(object) else { throw LinkFailure.authentication }
        enqueue(data)
    }

    private func protectedStatus(_ name: String) throws {
        try reply(["type": "status", "status": name])
    }

    private func receive(_ data: Data) {
        guard let fields = try? LinkWire.object(data), let operation = fields["action"] as? String else { return }
        switch operation {
        case "get_device_info":
            if let packet = try? LinkWire.encode(identity.discovery(online: connected())) { enqueue(packet) }
        case "get_version" where keys == nil:
            clearStatus("version:" + LinkRules.version)
        case "pairing_client_hello":
            guard verify == nil, !confirmed else { return }
            do {
                keys = nil
                let newKeys = try LinkPairingKeys(hello: fields, identity: identity)
                keys = newKeys
                limit(60, cabinText("Confirm on the phone.", "スマホで確認してください。"))
                enqueue(try LinkWire.encode(newKeys.ready))
            } catch { clearStatus("error_pairing_invalid_hello") }
        case "pairing_encrypted":
            guard keys != nil else { clearStatus("error_encryption_required"); return }
            do {
                guard Date() <= expires, let object = try keys?.open(fields) else { throw LinkFailure.authentication }
                try accept(object)
            } catch {
                keys = nil
                clearStatus("error_pairing_decrypt")
                finish(after: 0.3, cabinText("Pairing verification failed.", "ペアリングを検証できませんでした。"))
            }
        default:
            if keys == nil { clearStatus("error_encryption_required") }
        }
    }

    private func accept(_ object: LinkObject) throws {
        guard let action = object["action"] as? String else { return try protectedStatus("error_invalid_command") }
        if !confirmed {
            guard action == "pairing_client_finished", object.count == 1 else {
                return try protectedStatus("error_pairing_confirm_required")
            }
            confirmed = true
            limit(120, cabinText("Waiting for the phone to finish.", "スマホでの設定完了を待っています。"))
            try reply(["type": "status", "status": "pairing_confirmed", "sdk_token": sdk])
            return
        }
        switch action {
        case "wifi_scan":
            let option: LinkObject = ["ssid": "Use current connection", "rssi": -40, "secure": false]
            try reply(["type": "wifi_scan_result", "networks": [option]])
        case "provision_v2":
            guard verify == nil, let id = keys?.session else { return try protectedStatus("error_operation_in_progress") }
            let account: LinkAccount
            do { account = try LinkAccount(provision: object, node: identity.node) }
            catch LinkFailure.invalidHost { return try protectedStatus("error_invalid_host") }
            catch { return try protectedStatus("error_missing_credentials") }
            limit(120, cabinText("Verifying the connection…", "接続を確認中です…"))
            try protectedStatus("wifi_connecting")
            guard connected() else {
                return try reply(["type": "status", "status": "wifi_failed", "reason": "no_ip"])
            }
            try protectedStatus("wifi_connected")
            verify = Task { [weak self] in await self?.provision(account, session: id) }
        case "pairing_client_finished": try protectedStatus("error_invalid_command")
        default: try protectedStatus("error_unknown_action")
        }
    }

    private func provision(_ account: LinkAccount, session: String) async {
        let result: Result<LinkVM, Error>
        do { result = .success(try await api.machine(account)) }
        catch { result = .failure(error) }
        guard !Task.isCancelled, manager != nil, central != nil, keys?.session == session,
              !closing, Date() <= expires else { return }
        verify = nil
        switch result {
        case .success(let vm):
            var verified = account
            verified.boundVM = vm.id
            verified.saved = Date()
            do { try commit(verified, vm) }
            catch {
                try? protectedStatus("error_storage")
                finish(after: 0.5, cabinText("Unlock this iPad to save the account.", "保存するにはiPadのロックを解除してください。"))
                return
            }
            try? protectedStatus("auth_ok")
            finish(after: 1.5, nil)
        case .failure(let problem):
            if let network = problem as? URLError {
                let reason = network.code == .timedOut ? "timeout" : "muse_unreachable"
                try? reply(["type": "status", "status": "wifi_failed", "reason": reason])
                update(expires, cabinText("Check the internet connection, then retry on the phone.",
                                          "ネット接続を確認し、スマホでもう一度お試しください。"))
            } else {
                try? protectedStatus("auth_failed")
                finish(after: 0.5, cabinText("Muse could not confirm this account.", "アカウントを確認できませんでした。"))
            }
        }
    }
}
#endif
