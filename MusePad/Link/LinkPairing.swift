import Foundation
#if os(iOS)
import CoreBluetooth
#endif

/// An owner action opens one ten-minute discovery window. The Bluetooth
/// permission dialog and peer changes never move its absolute deadline.
struct LinkPairingWindow {
    static let duration: TimeInterval = 600
    let cutoff: Date

    init(start: Date = Date(), previous: Date? = nil) {
        cutoff = min(start.addingTimeInterval(Self.duration), previous ?? .distantFuture)
    }

    func limit(_ seconds: TimeInterval, now: Date = Date()) -> Date {
        min(cutoff, now.addingTimeInterval(seconds))
    }
}

/// CoreBluetooth can deliver a write before the phone enables notifications.
/// Keep its reply in a private queue for that central until delivery is possible.
struct LinkPeer {
    enum Outcome {
        case success
        case rejected(String)
        case invalidRecord(String)

        var grace: Duration {
            switch self {
            case .success: return .milliseconds(1_500)
            case .rejected: return .milliseconds(500)
            case .invalidRecord: return .milliseconds(300)
            }
        }

        var failure: String? {
            switch self {
            case .success: return nil
            case let .rejected(message), let .invalidRecord(message): return message
            }
        }
    }

    static let spacing = Duration.milliseconds(50)
    private(set) var outcome: Outcome?
    private(set) var endsAt: ContinuousClock.Instant?

    private(set) var id: UUID?
    private(set) var subscribed = false
    private var assembly = LinkFragments()
    private(set) var queue = [Data]()

    mutating func bind(_ claimant: UUID, subscription: Bool) -> Bool {
        guard (id == nil || claimant == id), outcome == nil || subscription else { return false }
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
        guard claimant == id, outcome == nil else { return nil }
        return assembly.consume(packet)
    }

    mutating func enqueue(_ payload: Data, maximum: Int) throws {
        guard outcome == nil else { throw LinkFailure.closed }
        let packets = try LinkFragments.split(payload, maximum: maximum)
        guard queue.count + packets.count <= 512 else { throw LinkFailure.tooLarge }
        queue.append(contentsOf: packets)
    }

    mutating func discardPending() {
        assembly = LinkFragments()
        queue.removeAll()
    }

    /// A terminal reply may already have been accepted synchronously by enqueue.
    /// Otherwise bound the outstanding 50 ms intervals plus time for backpressure.
    /// Partial progress never renews this deadline.
    mutating func finish(_ result: Outcome, at now: ContinuousClock.Instant = ContinuousClock().now) {
        guard outcome == nil else { return }
        outcome = result
        let drain = Self.spacing * queue.count + Duration.seconds(5)
        endsAt = now.advanced(by: queue.isEmpty ? result.grace : drain)
    }

    @discardableResult
    mutating func offer(now: () -> ContinuousClock.Instant = { ContinuousClock().now },
                        send: (Data) -> Bool) -> Bool {
        guard subscribed, let packet = queue.first, send(packet) else { return false }
        queue.removeFirst()
        if queue.isEmpty, let outcome {
            endsAt = now().advanced(by: outcome.grace)
        }
        return true
    }
}

#if os(iOS)
/// Both the radio delegate and a return from the system prompt can
/// report a refusal. Only a user-denied permission is editable in Settings.
enum LinkBluetoothHelp {
    static func refusal(_ authorization: CBManagerAuthorization, in language: CabinLanguage = .current) -> String? {
        switch authorization {
        case .restricted:
            return language.select("This iPad restricts Bluetooth. Pairing is unavailable while the restriction is in place.",
                                   "このiPadではBluetoothの使用が制限されています。制限中はペアリングできません。",
                                   "这台 iPad 限制使用蓝牙。限制解除前无法配对。",
                                   "這部 iPad 限制使用藍牙。限制解除前無法配對。")
        case .denied:
            return language.select("Bluetooth access was denied. To pair later, allow Bluetooth for MusePad in iPad Settings and start again.",
                                   "Bluetoothの使用が許可されていません。後で接続するには、iPadの「設定」でMusePadのBluetooth使用を許可し、もう一度開始してください。",
                                   "未获准使用蓝牙。如要稍后配对，请在 iPad 的“设置”中允许 MusePad 使用蓝牙，然后重新开始。",
                                   "未獲准使用藍牙。若要稍後配對，請在 iPad 的「設定」中允許 MusePad 使用藍牙，然後重新開始。")
        default: return nil
        }
    }

    /// A change in iPad Settings ends a previous refusal. It does not
    /// authorize discovery or prove that the radio is switched on.
    static func afterRefusal(_ authorization: CBManagerAuthorization, in language: CabinLanguage = .current) -> String {
        if let explanation = refusal(authorization, in: language) { return explanation }
        switch authorization {
        case .allowedAlways:
            return language.select(
                "Bluetooth access is allowed. Choose Start pairing when you’re ready.",
                "Bluetoothの使用が許可されました。準備ができたら「ペアリングを開始」を選んでください。",
                "已允许使用蓝牙。准备好后，请选择“开始配对”。",
                "已允許使用藍牙。準備好後，請選擇「開始配對」。")
        case .notDetermined:
            return language.select(
                "Bluetooth permission is undecided. Choose Start pairing to request access.",
                "Bluetoothの使用許可は未選択です。「ペアリングを開始」を選び、許可を求められたら回答してください。",
                "尚未选择是否允许使用蓝牙。请选择“开始配对”以请求权限。",
                "尚未選擇是否允許使用藍牙。請選擇「開始配對」以要求權限。")
        default:
            return language.select("Bluetooth access is unavailable. Try pairing again later.",
                                   "Bluetoothを利用できません。後でペアリングをやり直してください。",
                                   "蓝牙不可用。请稍后重新配对。", "藍牙無法使用。請稍後重新配對。")
        }
    }
}

enum LinkPairingDetail {
    case message(String?)
    case bluetooth(CBManagerAuthorization)
}

@MainActor final class LinkPairing: NSObject, @preconcurrency CBPeripheralManagerDelegate {
    private let identity: LinkIdentity
    private let sdk: String
    private let api: LinkAPI
    private let connected: () -> Bool
    private let update: (Date, String) -> Void
    private let commit: (LinkAccount, LinkVM) throws -> Void
    private let ended: (LinkPairingDetail) -> Void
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
    private var window = LinkPairingWindow()
    private var keys: LinkPairingKeys?
    private var confirmed = false
    private var closing: Bool { peer.outcome != nil }
    private var delivery: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var verify: Task<Void, Never>?

    init(identity: LinkIdentity, sdk: String, api: LinkAPI = LinkAPI(),
         connected: @escaping () -> Bool, update: @escaping (Date, String) -> Void,
         commit: @escaping (LinkAccount, LinkVM) throws -> Void,
         ended: @escaping (LinkPairingDetail) -> Void) {
        self.identity = identity
        self.sdk = sdk
        self.api = api
        self.connected = connected
        self.update = update
        self.commit = commit
        self.ended = ended
    }

    func start(previousDeadline: Date? = nil) {
        guard manager == nil else { return }
        window = LinkPairingWindow(previous: previousDeadline)
        guard window.cutoff > Date() else { ended(.message(LinkPairingAccess.stopped)); return }
        let authorization = CBManager.authorization
        if authorization == .denied || authorization == .restricted { ended(.bluetooth(authorization)); return }
        requestingAuthorization = authorization == .notDetermined
        limit(LinkPairingWindow.duration, cabinText("Checking Bluetooth…", "Bluetoothを確認中です…", "正在检查蓝牙…", "正在檢查藍牙…"))
        manager = CBPeripheralManager(delegate: self, queue: .main,
                                      options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
    }

    private func limit(_ seconds: Double, _ message: String) {
        expires = window.limit(seconds)
        update(expires, message)
        deadline?.cancel()
        let delay = max(0, expires.timeIntervalSinceNow)
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.stop(cabinText("Pairing timed out. Start again when the phone is ready.",
                                 "ペアリング時間が終了しました。スマホの準備ができたら再度開始してください。",
                      "配对超时，请在手机准备好后重新开始。", "配對逾時，請在手機準備好後重新開始。"))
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
        retireRadio(.message(message))
    }

    private func retireRadio(_ detail: LinkPairingDetail) {
        guard let radio = manager else { return }
        manager = nil
        added = false
        requestingAuthorization = false
        radio.delegate = nil
        if radio.state == .poweredOn {
            radio.stopAdvertising()
            radio.removeAllServices()
        }
        resetPeer()
        deadline?.cancel()
        deadline = nil
        ended(detail)
    }

    private func finish(_ outcome: LinkPeer.Outcome) {
        guard !closing, manager != nil else { return }
        keys = nil
        verify?.cancel()
        verify = nil
        // Finish the already authorized central’s final notification only.
        manager?.stopAdvertising()
        peer.finish(outcome)
        scheduleStop()
    }

    private func scheduleStop() {
        guard let end = peer.endsAt else { return }
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled, self.peer.endsAt == end else { return }
            self.stop(self.peer.outcome?.failure)
        }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral === manager else { return }
        switch peripheral.state {
        case .unknown: break
        case .unauthorized:
            let authorization = CBManager.authorization
            if authorization == .denied || authorization == .restricted {
                retireRadio(.bluetooth(authorization))
            } else {
                stop(cabinText("Bluetooth access is unavailable. Try pairing again later.",
                               "Bluetoothを利用できません。後でペアリングをやり直してください。",
                               "蓝牙不可用。请稍后重新配对。", "藍牙無法使用。請稍後重新配對。"))
            }
        case .poweredOff:
            stop(cabinText("Turn on Bluetooth before pairing.", "Bluetoothをオンにしてからペアリングしてください。", "请先打开蓝牙再配对。", "請先開啟藍牙再配對。"))
        case .resetting:
            stop(cabinText("Bluetooth restarted. Start pairing again.", "Bluetoothが再起動しました。再度ペアリングしてください。",
                      "蓝牙已重新启动，请重新开始配对。", "藍牙已重新啟動，請重新開始配對。"))
        case .unsupported:
            stop(cabinText("Bluetooth pairing is unavailable on this device.", "この端末ではBluetoothでペアリングできません。", "此设备无法通过蓝牙配对。", "此裝置無法透過藍牙配對。"))
        case .poweredOn:
            guard !added else { return }
            added = true
            let service = CBMutableService(type: serviceID, primary: true)
            service.characteristics = [incoming, outgoing]
            peripheral.add(service)
        @unknown default:
            stop(cabinText("Bluetooth is unavailable.", "Bluetoothを利用できません。", "蓝牙不可用。", "藍牙無法使用。"))
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard manager === peripheral, !closing, Date() < expires, service.uuid == serviceID else { return }
        guard error == nil else {
            stop(cabinText("Bluetooth setup failed.", "Bluetoothを準備できませんでした。", "蓝牙设置失败。", "藍牙設定失敗。"))
            return
        }
        peripheral.startAdvertising([CBAdvertisementDataLocalNameKey: identity.name,
                                     CBAdvertisementDataServiceUUIDsKey: [serviceID]])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        guard manager === peripheral, !closing, Date() < expires else { return }
        guard error == nil else {
            stop(cabinText("The iPad could not advertise. Try pairing again.", "端末を公開できませんでした。再度お試しください。",
                      "手机无法发现这台 iPad，请重新配对。", "手機無法找到這部 iPad，請重新配對。"))
            return
        }
        update(expires, cabinText("Choose this device on the phone.", "スマホでこの端末を選択してください。", "请在手机上选择此设备。", "請在手機上選擇此裝置。"))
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
              peer.id == central.identifier else { return }
        if let outcome = peer.outcome {
            stop(outcome.failure)
            return
        }
        resetPeer()
        limit(LinkPairingWindow.duration, cabinText("Phone disconnected. Select this device again.", "スマホが切断されました。端末を選択し直してください。",
                  "手机已断开连接，请重新选择此设备。", "手機已中斷連線，請重新選擇此裝置。"))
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
        guard manager === peripheral, !closing, Date() < expires, requests.allSatisfy({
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
        guard delivery == nil, let central, central.identifier == peer.id, let manager else { return }
        if let end = peer.endsAt, ContinuousClock().now >= end {
            stop(peer.outcome?.failure)
            return
        }
        let characteristic = outgoing
        guard peer.offer(send: { packet in
            manager.updateValue(packet, for: characteristic, onSubscribedCentrals: [central])
        }) else { return }
        if closing && peer.queue.isEmpty {
            scheduleStop()
            return
        }
        delivery = Task { [weak self] in
            do { try await Task.sleep(for: LinkPeer.spacing) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.delivery = nil
            self.flush()
        }
    }

    private func enqueue(_ data: Data) {
        guard let central else { return }
        do {
            try peer.enqueue(data, maximum: central.maximumUpdateValueLength)
            flush()
        } catch {
            stop(cabinText("The phone could not receive setup messages.", "スマホが設定データを受信できませんでした。", "手机无法接收设置消息。", "手機無法接收設定訊息。"))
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
            guard verify == nil, !confirmed, keys == nil else { return }
            do {
                keys = nil
                let newKeys = try LinkPairingKeys(hello: fields, identity: identity)
                keys = newKeys
                limit(60, cabinText("Confirm on the phone.", "スマホで確認してください。", "请在手机上确认。", "請在手機上確認。"))
                enqueue(try LinkWire.encode(newKeys.ready))
            } catch { clearStatus("error_pairing_invalid_hello") }
        case "pairing_encrypted":
            guard keys != nil else { clearStatus("error_encryption_required"); return }
            do {
                guard Date() < expires, let object = try keys?.open(fields) else { throw LinkFailure.authentication }
                try accept(object)
            } catch {
                keys = nil
                peer.discardPending()
                clearStatus("error_pairing_decrypt")
                finish(.invalidRecord(cabinText("Pairing verification failed.", "ペアリングを検証できませんでした。", "配对验证失败。", "配對驗證失敗。")))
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
            limit(120, cabinText("Waiting for the phone to finish.", "スマホでの設定完了を待っています。", "正在等待手机完成操作。", "正在等候手機完成操作。"))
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
            limit(120, cabinText("Verifying the connection…", "接続を確認中です…", "正在验证连接…", "正在驗證連線…"))
            try protectedStatus("wifi_connecting")
            guard connected() else {
                return try reply(["type": "status", "status": "wifi_failed", "reason": "no_ip"])
            }
            try protectedStatus("wifi_connected")
            guard manager != nil, keys?.session == id else { return }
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
              !closing, Date() < expires else { return }
        verify = nil
        switch result {
        case .success(let vm):
            var verified = account
            verified.boundVM = vm.id
            verified.explicitVM = vm.explicitID
            verified.recordTokenTime(at: LinkInstant(wall: Date(), elapsed: LinkInstant.uptime))
            do { try commit(verified, vm) }
            catch {
                try? protectedStatus("error_storage")
                finish(.rejected(cabinText("Unlock this iPad to save the account.", "保存するにはiPadのロックを解除してください。",
                          "请解锁这台 iPad 以保存账户。", "請解鎖這部 iPad 以儲存帳號。")))
                return
            }
            try? protectedStatus("auth_ok")
            finish(.success)
        case .failure(let problem):
            if let network = problem as? URLError {
                let reason = network.code == .timedOut ? "timeout" : "muse_unreachable"
                try? reply(["type": "status", "status": "wifi_failed", "reason": reason])
                update(expires, cabinText("Check the internet connection, then retry on the phone.",
                                          "ネット接続を確認し、スマホでもう一度お試しください。",
                          "请检查网络连接，然后在手机上重试。", "請檢查網路連線，然後在手機上再試一次。"))
            } else {
                try? protectedStatus("auth_failed")
                finish(.rejected(cabinText("Muse could not confirm this account.", "アカウントを確認できませんでした。",
                          "Muse 无法确认此账户。", "Muse 無法確認此帳號。")))
            }
        }
    }
}
#endif
