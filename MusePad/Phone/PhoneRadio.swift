import Foundation

/// The peer keeps a request until it sees an authenticated poll without one.
/// Never replace an outstanding request with a new owner's choice, and never
/// retain a phone number here. A cancelled transfer cannot be drained safely.
struct PhoneDialPolls {
    enum Retirement: Equatable { case idle, withdraw, disconnect }
    private(set) var current: (id: UUID, step: CompanionDialRequest.Step)?
    private(set) var picker: UUID?
    private(set) var withdrawing = false

    mutating func begin(_ request: CompanionDialRequest?) -> Bool {
        guard !withdrawing || request == nil else { return false }
        if request?.id != picker { picker = nil }
        if request?.step == .pick { picker = request?.id }
        current = request.map { ($0.id, $0.step) }
        return true
    }

    mutating func retire(_ id: UUID, transferring: Bool) -> Retirement {
        guard current?.id == id else { return .idle }
        withdrawing = true
        return transferring ? .disconnect : .withdraw
    }

    mutating func confirm(_ response: CompanionDialReply?) -> Bool {
        guard withdrawing else { return true }
        guard current == nil, response == .supported else { return false }
        withdrawing = false
        return true
    }

    /// A check may return the selected number even when the previous
    /// response did not. Recheck permission before decoding any such reply.
    func permitsReply(_ authorized: (UUID) -> Bool) -> Bool {
        if withdrawing && current != nil { return false }
        guard let current, current.id == picker, current.step == .check else { return true }
        return authorized(current.id)
    }
}

/// An RSSI callback identifies a peripheral but carries no request ID.
/// One unanswered read therefore reserves its original source until it
/// completes. A separate source can still serve the next measurement.
struct PhoneSignalReads {
    enum Source: Hashable { case primary, isolated(UUID) }

    private(set) var active: UUID?
    private(set) var samples: [Int] = []
    private var source: Source = .primary
    private var pending: [Source: UUID] = [:]

    mutating func begin(_ id: UUID) -> Source? {
        guard active == nil else { return nil }
        active = id
        source = pending[.primary] == nil ? .primary : .isolated(id)
        return source
    }

    mutating func request(_ id: UUID) -> Bool {
        guard active == id, pending[source] == nil, samples.count < 5 else { return false }
        pending[source] = id
        return true
    }

    mutating func receive(_ value: Int?, from source: Source) {
        guard let id = pending.removeValue(forKey: source), active == id, let value else { return }
        samples.append(value)
    }

    mutating func end(_ id: UUID) {
        guard active == id else { return }
        pending[.isolated(id)] = nil
        samples.removeAll()
        active = nil
    }
}

extension NearbyLease {
    /// State changes can precede the central's delegate notifications.
    /// Retire the old proof as soon as any live prerequisite disappears.
    /// Signal strength and support for measuring it play no role here.
    mutating func verifyPhone(active: Bool, authorized: Bool, powered: Bool, connected: Bool,
                              awaitingReplySince sent: ContinuousClock.Instant?,
                              at now: ContinuousClock.Instant) -> Bool {
        let timely = sent.map { now >= $0 && now < $0.advanced(by: NearbyWire.responseLimit) } ?? true
        guard active, authorized, powered, connected, timely, present(at: now) else {
            revoke()
            return false
        }
        return true
    }
}

/// The search deadline ends at verification. Expiry of a later live
/// connection always follows the ordinary loss-of-access path.
struct PhoneSearchWindow {
    let automatic: Bool
    let seconds: Int
    let deadline: ContinuousClock.Instant
    let displayDeadline: Date
    private var interrupted = false

    init(automatic: Bool, at now: ContinuousClock.Instant, date: Date = .now) {
        self.automatic = automatic
        seconds = automatic ? 15 : 120
        deadline = now.advanced(by: .seconds(seconds))
        displayDeadline = date.addingTimeInterval(Double(seconds))
    }

    func expired(at now: ContinuousClock.Instant = .now, date: Date = .now) -> Bool {
        now >= deadline || date >= displayDeadline
    }

    mutating func interrupt() { interrupted = true }

    func expiredWithoutPeer(at now: ContinuousClock.Instant, candidate: Bool, live: Bool,
                            active: Bool, unlocked: Bool, authorized: Bool, powered: Bool, scanning: Bool) -> Bool {
        automatic && !interrupted && now >= deadline && !candidate && !live &&
            active && unlocked && authorized && powered && scanning
    }
}

#if os(iOS)
import CoreBluetooth
import SwiftUI
import UIKit

struct PhoneTrust: Codable, Equatable {
    let identity: NearbyIdentity
    let routingHint: UUID
    var lastProof: Date
}

enum MeasurementLink: Equatable {
    case unavailable, unknown, disconnected
    case connected(UUID)
}

/// Foreground central. Discovery names and identifiers help find a candidate,
/// but can never satisfy either the conversation gate or owner verification.
/// The central is initialized on the main queue. Its discovered peripherals
/// use the same delegate queue, including reads, writes and invalidations.
@MainActor final class PhoneRadio: NSObject, ObservableObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    struct Option: Identifiable, Equatable {
        let id: UUID
        let name: String
    }

    @Published private(set) var options: [Option] = []
    @Published private(set) var comparison: String?
    @Published private(set) var accepted = false
    @Published private(set) var status = ""
    @Published private(set) var live = false
    @Published private(set) var supportsDial = false
    @Published private(set) var supportsPicker = false
    @Published private(set) var lastSeen: Date?
    @Published private(set) var running = false
    @Published private(set) var deadline: Date?
    @Published private(set) var needsSettings = false

    var admit: (PhoneTrust) -> Bool = { _ in false }
    var mayReceive: () -> Bool = { false }
    var noteScope: () -> UUID? = { nil }
    var callQuestion: () -> CompanionCallQuestion? = { nil }
    var pauseRequest: () -> UUID? = { nil }
    var countRequest: (UUID) -> UUID? = { _ in nil }
    var pauseReply: (NearbyFrame, UUID) -> Void = { _, _ in }
    var nextDial: () -> CompanionDialRequest? = { nil }
    var dialProgress: (UUID, CompanionDialReply?) -> Void = { _, _ in }
    var dialSelection: (UUID, String) -> Void = { _, _ in }
    var allowPickerRead: (UUID) -> Bool = { _ in false }
    var allowDialWrite: (UUID) -> Bool = { _ in false }
    var authorizeDialRead: (UUID) -> Bool = { _ in false }
    var receive: (NearbyNote) -> Bool = { _ in false }
    var withdraw: (UUID) -> Void = { _ in }
    var stopped: () -> Void = {}
    var searchExpired: (PhoneTrust) -> Void = { _ in }

    private let serviceID = CBUUID(string: NearbyWire.service)
    private let channelID = CBUUID(string: NearbyWire.exchange)
    private var manager: CBCentralManager?
    private var nearby = [UUID: CBPeripheral]()
    private var candidate: CBPeripheral?
    private var channel: CBCharacteristic?
    private var saved: PhoneTrust?
    private(set) var search: PhoneSearchWindow?
    private var handshake: NearbyHandshake?
    private var session: NearbySession?
    private var chunks = [Data]()
    private var waitingRead = false
    private var sentAcceptance = false
    private var sent: ContinuousClock.Instant?
    private var lease = NearbyLease()
    private var watch: Task<Void, Never>?
    private var nextPoll: Task<Void, Never>?
    private var receipt: UUID?
    private var requestedScope: UUID?
    private var requestedPause: UUID?
    // One authenticated reply per poll. Never attribute a reply already
    // in flight to a count permission granted after its request was sent.
    private(set) var requestedCounts: UUID?
    private var dialPolls = PhoneDialPolls()
    private var requestedDial: (id: UUID, step: CompanionDialRequest.Step)? { dialPolls.current }
    private var noteInterval = NotePollInterval()
    private var rangeSession = UUID()
    private var signal = PhoneSignalReads()
    private var recoveryReader: PhoneSignalReader?
    private var rangeUnsupported = false

    var verified: Bool {
        guard live, running, accepted, sentAcceptance, let peer = candidate, let session,
              saved == nil || saved?.identity == session.identity else { return false }
        let app = UIApplication.shared
        return lease.verifyPhone(active: app.applicationState == .active && app.isProtectedDataAvailable,
                                 authorized: CBManager.authorization == .allowedAlways,
                                 powered: manager?.state == .poweredOn,
                                 connected: peer.state == .connected && peer.delegate === self,
                                 awaitingReplySince: sent, at: .now)
    }

    /// Initial pairing is admitted before a trust record exists. Later
    /// authorizations additionally require the owner's exact saved peer.
    func verifies(_ selected: PhoneTrust?) -> Bool {
        guard let selected, verified else { return false }
        return session?.identity == selected.identity && candidate?.identifier == selected.routingHint
    }

    /// Exclude this peer from unrelated meter reads even when another
    /// central sees a different peripheral object with the same identifier.
    /// Discovery only reserves a candidate. It grants no phone access.
    func reservedForPhone(_ id: UUID) -> Bool {
        if let candidate { return candidate.identifier == id }
        return running && (saved?.routingHint == id || nearby[id] != nil)
    }

    func link(for selected: PhoneTrust?) -> MeasurementLink {
        guard let selected, !rangeUnsupported, CBManager.authorization == .allowedAlways else {
            return .unavailable
        }
        guard running else { return .disconnected }
        guard verifies(selected), valid else { return .unknown }
        return .connected(rangeSession)
    }

    /// Read only an established, verified connection. Bluetooth discovery
    /// advertisements are never a measurement source.
    func readings(_ selected: PhoneTrust, session token: UUID,
                  allowed: @escaping @MainActor () -> Bool) async -> [Int] {
        let limit = ContinuousClock.now.advanced(by: .seconds(6))
        while signal.active != nil {
            guard !Task.isCancelled, allowed(), link(for: selected) == .connected(token),
                  ContinuousClock.now < limit else { return [] }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return [] }
        }
        let request = UUID()
        guard !Task.isCancelled, allowed(), link(for: selected) == .connected(token),
              let peer = candidate, let source = signal.begin(request) else { return [] }
        defer {
            if signal.active == request {
                recoveryReader?.close()
                recoveryReader = nil
                signal.end(request)
            }
        }
        let current: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return !Task.isCancelled && self.signal.active == request && allowed() &&
                self.link(for: selected) == .connected(token)
        }

        if case .isolated = source {
            let reader = PhoneSignalReader(primary: peer, service: serviceID, allowed: current) { [weak self] value in
                self?.signal.receive(value, from: source)
            }
            recoveryReader = reader
            reader.start()
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !reader.ready {
                guard current(), !reader.closed, ContinuousClock.now < deadline else { return [] }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return [] }
            }
        }
        let start = ContinuousClock.now
        for index in 1...5 {
            guard current() else { return [] }
            if signal.request(request) {
                switch source {
                case .primary: peer.readRSSI()
                case .isolated:
                    guard let recoveryReader, recoveryReader.ready else { return [] }
                    recoveryReader.read()
                }
            }
            do { try await Task.sleep(until: start.advanced(by: .seconds(index)), clock: .continuous) }
            catch { return [] }
        }
        guard current(), recoveryReader?.ready != false else { return [] }
        return signal.samples
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard peripheral === candidate else { return }
        let sample = error == nil && verified ? RSSI.intValue : nil
        signal.receive(sample, from: .primary)
    }

    private var valid: Bool {
        guard running, UIApplication.shared.isProtectedDataAvailable,
              UIApplication.shared.applicationState == .active else { return false }
        if search?.expired() == true { return false }
        if let sent, ContinuousClock.now >= sent.advanced(by: NearbyWire.responseLimit) { return false }
        return !live || verified
    }

    /// A permission sheet may have retired the original manager. A late
    /// answer must never interrupt another search or reopen the connection.
    func reportBluetoothRefusal(_ authorization: CBManagerAuthorization) {
        guard !running else { return }
        show(NearbyBluetoothIssue.refusal(authorization))
    }

    func reportBluetoothExpiry() {
        guard !running else { return }
        needsSettings = false
        status = NearbyBluetoothIssue.expired
    }

    private func show(_ issue: NearbyBluetoothIssue) {
        needsSettings = issue.offersSettings
        status = issue.explanation(on: .iPad)
    }

    func start(saved: PhoneTrust?, automatic: Bool, resuming: PhoneSearchWindow? = nil) {
        guard !running, !automatic || saved != nil, UIApplication.shared.isProtectedDataAvailable,
              UIApplication.shared.applicationState == .active else { return }
        if let resuming {
            guard !automatic, !resuming.automatic else { return }
            guard !resuming.expired() else { reportBluetoothExpiry(); return }
        }
        // An automatic retry may have been scheduled before access changed.
        if let issue = NearbyBluetoothIssue.beforeUse(CBManager.authorization, mayRequest: !automatic && resuming == nil) {
            show(issue)
            return
        }
        let window = resuming ?? PhoneSearchWindow(automatic: automatic, at: .now)
        guard reserveSearch(window, saved: saved) else { return }
        manager = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionShowPowerAlertKey: false])
        watch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.checkExpiry()
            }
        }
    }

    /// Record the attempt before creating the central. Selecting a saved
    /// target is not a proof. Only an accepted reply can make it live.
    func reserveSearch(_ window: PhoneSearchWindow, saved: PhoneTrust?) -> Bool {
        guard !running, !window.automatic || saved != nil else { return false }
        guard !window.expired() else { reportBluetoothExpiry(); return false }
        running = true
        self.saved = saved
        accepted = saved != nil
        needsSettings = false
        status = NearbyBluetoothIssue.waitingForState
        search = window
        deadline = window.displayDeadline
        return true
    }

    /// Turning off retries withdraws an unverified automatic attempt,
    /// including a pending handshake. No established phone access was
    /// lost, so leave unrelated iPad work and any call pause alone.
    func cancelAutomaticSearch() {
        guard running, !live, search?.automatic == true else { return }
        clearConnection(nil, forget: false, bluetooth: nil)
    }

    func stop(_ reason: String? = nil, forget: Bool = false) {
        stop(reason, forget: forget, expiredSearch: nil)
    }

    private func stop(_ reason: String?, forget: Bool, expiredSearch: PhoneTrust?,
                      bluetooth: NearbyBluetoothIssue? = nil) {
        let wasRunning = running
        clearConnection(reason, forget: forget, bluetooth: bluetooth)
        guard wasRunning else { return }
        if let expiredSearch { searchExpired(expiredSearch) }
        else { stopped() }
    }

    private func clearConnection(_ reason: String?, forget: Bool, bluetooth: NearbyBluetoothIssue?) {
        running = false
        live = false
        rangeSession = UUID()
        recoveryReader?.close()
        recoveryReader = nil
        signal = PhoneSignalReads()
        lease.revoke()
        if forget { lastSeen = nil }
        watch?.cancel()
        nextPoll?.cancel()
        watch = nil
        nextPoll = nil
        let radio = manager
        manager = nil
        candidate?.delegate = nil
        if radio?.state == .poweredOn {
            radio?.stopScan()
            if let candidate { radio?.cancelPeripheralConnection(candidate) }
        }
        radio?.delegate = nil
        nearby.removeAll()
        options.removeAll()
        candidate = nil
        channel = nil
        accepted = false
        saved = nil
        comparison = nil
        session = nil
        handshake = nil
        chunks.removeAll()
        waitingRead = false
        sentAcceptance = false
        sent = nil
        receipt = nil
        requestedScope = nil
        requestedPause = nil
        requestedCounts = nil
        dialPolls = PhoneDialPolls()
        supportsPicker = false
        supportsDial = false
        noteInterval = NotePollInterval()
        search = nil
        deadline = nil
        if let bluetooth {
            show(bluetooth)
        } else {
            needsSettings = false
            status = reason ?? cabinText("Disconnected", "未接続", "已断开连接", "已中斷連線")
        }
    }

    func select(_ id: UUID) {
        guard valid, let radio = manager, let peer = nearby[id], candidate == nil,
              radio.state == .poweredOn else { return }
        status = cabinText("Checking the iPhone…", "iPhoneを確認中…", "正在检查 iPhone…", "正在檢查 iPhone…")
        radio.stopScan()
        options.removeAll()
        candidate = peer
        peer.delegate = self
        radio.connect(peer, options: nil)
    }

    func confirm(_ code: String) {
        guard valid, saved == nil, comparison == code, session?.comparison == code else { return }
        accepted = true
        status = cabinText("Waiting for confirmation on iPhone…", "iPhoneの確認を待っています…",
                  "正在等待 iPhone 确认…", "正在等候 iPhone 確認…")
    }

    private func checkExpiry() {
        if running && !valid {
            if let search, !search.automatic, search.expired() {
                stop(NearbyBluetoothIssue.expired)
                return
            }
            let reason = cabinText("Verification expired. Open MusePad on iPhone and reconnect.",
                                   "確認期限が切れました。iPhoneのMusePadを開いて再接続してください。",
                                   "验证已过期。请在 iPhone 上打开 MusePad 并重新连接。", "驗證已過期。請在 iPhone 上開啟 MusePad 並重新連線。")
            // Only the deadline of an uninterrupted, empty automatic scan
            // can expire without losing a possible phone authorization.
            guard let saved, let search, search.expiredWithoutPeer(
                at: .now, candidate: candidate != nil || !nearby.isEmpty || session != nil || handshake != nil,
                live: live, active: UIApplication.shared.applicationState == .active,
                unlocked: UIApplication.shared.isProtectedDataAvailable, authorized: CBManager.authorization == .allowedAlways,
                powered: manager?.state == .poweredOn, scanning: manager?.isScanning == true
            ) else {
                stop(reason)
                return
            }
            stop(reason, forget: false, expiredSearch: saved)
        }
    }

    private func fail() {
        if requestedDial != nil || dialPolls.withdrawing { stopDialTransfer(); return }
        stop(cabinText("Couldn’t verify the selected iPhone. Check both devices and try again.",
                       "登録したiPhoneを確認できません。両方の端末を確認して再試行してください。",
                  "无法验证所选的 iPhone。请检查两台设备后重试。", "無法驗證所選的 iPhone。請檢查兩部裝置後再試一次。"))
    }

    /// The two directions alternate. Once a write has begun we cannot
    /// abandon part of it or skip its response and still verify the next
    /// poll. Never ask for a final read just to preserve the connection.
    func retireDial(_ id: UUID) {
        if dialPolls.retire(id, transferring: sent != nil) == .disconnect { stopDialTransfer() }
    }

    private func stopDialTransfer() {
        stop(cabinText(
            "A dialer request ended during transfer. Disconnected for privacy. Check the iPhone before trying again. Stop and restart presence there, then reconnect on this iPad.",
            "通信中に発信の確認が終了しました。プライバシー保護のため接続を切りました。再試行前にiPhoneを確認し、iPhoneで在席確認を停止して再開し、このiPadで再接続してください。",
            "拨号确认在传输中结束。为保护隐私已断开连接。重试前请先检查 iPhone，在该机上停止并重新允许确认在附近，然后在此 iPad 上重新连接。",
            "撥號確認在傳輸中結束。為保護隱私已中斷連線。重試前請先檢查 iPhone，在該機上停止並重新允許確認在附近，然後在這部 iPad 上重新連線。"))
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === manager, running else { return }
        guard search?.expired() != true else { checkExpiry(); return }
        switch central.state {
        case .poweredOn:
            rangeUnsupported = false
            if candidate == nil {
                status = cabinText("Looking for MusePad on iPhone…", "iPhoneのMusePadを探しています…",
                                   "正在查找 iPhone 上的 MusePad…", "正在尋找 iPhone 上的 MusePad…")
                central.scanForPeripherals(withServices: [serviceID], options: nil)
            }
        case .poweredOff:
            stop(nil, forget: false, expiredSearch: nil, bluetooth: .off)
        case .unauthorized:
            stop(nil, forget: false, expiredSearch: nil, bluetooth: .refusal(CBManager.authorization))
        case .unsupported:
            rangeUnsupported = true
            stop(cabinText("This device does not provide Bluetooth LE.", "この端末ではBluetooth LEを使えません。", "此设备不支持低功耗蓝牙。", "此裝置不支援低耗電藍牙。"))
        case .unknown, .resetting:
            search?.interrupt()
            if candidate != nil { stop(cabinText("Bluetooth interrupted.", "Bluetoothが中断されました。", "蓝牙已中断。", "藍牙已中斷。")) }
            else { status = NearbyBluetoothIssue.waitingForState }
        @unknown default: fail()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let id = peripheral.identifier
        guard central === manager, valid, let search, candidate == nil, nearby[id] == nil else { return }
        if search.automatic, id != saved?.routingHint { return }
        guard nearby.count < 20 else { return }
        nearby[id] = peripheral
        if search.automatic {
            select(id)
        } else {
            let hint = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            let name: String
            if let hint, hint.hasPrefix("MP-"), hint.count == 7,
               hint.dropFirst(3).allSatisfy({ $0.isHexDigit }) {
                name = hint
            } else {
                name = cabinText("Nearby session", "近くのセッション", "附近的配对会话", "附近的配對工作階段") + " " + String(id.uuidString.prefix(4))
            }
            options.append(Option(id: id, name: name))
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === manager, peripheral === candidate, valid else { return }
        peripheral.discoverServices([serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if central === manager && peripheral === candidate { fail() }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if central === manager && peripheral === candidate {
            stop(cabinText("iPhone disconnected. Keep both apps open.", "iPhoneとの接続が切れました。両方のアプリを開いてください。",
                      "iPhone 已断开连接，请保持两个应用打开。", "iPhone 已中斷連線，請保持兩個 App 開啟。"))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        if candidate === peripheral && invalidatedServices.contains(where: { $0.uuid == serviceID }) { fail() }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === candidate, valid else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == serviceID }) else {
            fail()
            return
        }
        peripheral.discoverCharacteristics([channelID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === candidate, valid, service.uuid == serviceID else { return }
        guard error == nil, channel == nil,
              let endpoint = service.characteristics?.first(where: { $0.uuid == channelID }),
              endpoint.properties.contains([.read, .write]) else { fail(); return }
        channel = endpoint
        let proposal = NearbyHandshake(role: .tablet, saved: saved?.identity)
        handshake = proposal
        do { try write(proposal.hello) } catch { fail() }
    }

    private func write(_ message: Data) throws {
        guard valid, let candidate, channel != nil, sent == nil, !waitingRead, chunks.isEmpty else {
            throw NearbyWire.Problem.unexpected
        }
        let capacity = min(candidate.maximumWriteValueLength(for: .withResponse),
                           candidate.maximumWriteValueLength(for: .withoutResponse))
        chunks = try NearbyWire.split(message, writeLimit: capacity)
        sent = .now
        writeNext()
    }

    private func writeNext() {
        guard let channel, let candidate, valid else { fail(); return }
        if let requestedDial, requestedDial.id == dialPolls.picker {
            guard supportsPicker, allowPickerRead(requestedDial.id) else { stopDialTransfer(); return }
        }
        if let requestedDial, requestedDial.step == .disclose || requestedDial.step == .release ||
            requestedDial.step == .approveSelection {
            // Recheck every fragment. A partially written sensitive request
            // must never be completed after cancellation or a change of owner.
            guard allowDialWrite(requestedDial.id) else { stopDialTransfer(); return }
            if chunks.isEmpty, requestedDial.step == .release {
                guard authorizeDialRead(requestedDial.id), valid else { stopDialTransfer(); return }
            }
        }
        if chunks.isEmpty {
            waitingRead = true
            candidate.readValue(for: channel)
        } else {
            candidate.writeValue(chunks.removeFirst(), for: channel, type: .withResponse)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === candidate, characteristic === channel, valid else { return }
        guard error == nil, sent != nil, !waitingRead else { fail(); return }
        writeNext()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === candidate, characteristic === channel, valid else { return }
        guard waitingRead, error == nil, let sent else { fail(); return }
        guard dialPolls.permitsReply(allowPickerRead) else { stopDialTransfer(); return }
        guard let body = characteristic.value else { fail(); return }
        waitingRead = false
        self.sent = nil
        do {
            if let handshake {
                let channel = try handshake.accept(body)
                session = channel
                self.handshake = nil
                if saved == nil {
                    comparison = channel.comparison
                    status = cabinText("Compare all five groups with the iPhone.", "iPhoneと5組すべてを照合してください。",
                              "请对照 iPhone 核对全部五组代码。", "請比對 iPhone 上的全部五組代碼。")
                }
                try poll()
                return
            }
            guard var link = session else { throw NearbyWire.Problem.unexpected }
            let frame = try link.open(body)
            try lease.prove(sent: sent, received: .now)
            session = link
            if live && !frame.accepted { throw NearbyWire.Problem.wrongPeer }
            let withdrew = dialPolls.withdrawing
            guard dialPolls.confirm(frame.dialReply) else { stopDialTransfer(); return }
            var wait = NearbyWire.interval
            if frame.accepted && sentAcceptance {
                let proof = PhoneTrust(identity: link.identity, routingHint: peripheral.identifier, lastProof: .now)
                let first = !live
                if first {
                    comparison = nil
                    deadline = nil
                    search = nil
                    status = cabinText("Verified iPhone nearby", "登録したiPhoneを確認済み",
                              "已确认 iPhone 在附近", "已確認 iPhone 在附近")
                }
                live = true
                lastSeen = proof.lastProof
                guard admit(proof), valid else { throw NearbyWire.Problem.wrongPeer }
                // Apply audio priority before the same response can display a note.
                if let requestedPause, pauseRequest() == requestedPause {
                    pauseReply(frame, requestedPause)
                    guard valid else { return }
                }
                requestedCounts = nil
                let supported = requestedDial == nil ? frame.dialReply == .supported : frame.dialReply != nil
                if supportsDial != supported { supportsDial = supported }
                let picker = supported && frame.pickerAvailable == true
                if supportsPicker != picker { supportsPicker = picker }
                if let requestedDial {
                    if let number = frame.selectedNumber, requestedDial.id == dialPolls.picker,
                       requestedDial.step == .check, picker {
                        dialSelection(requestedDial.id, number)
                    } else {
                        dialProgress(requestedDial.id, frame.dialReply)
                    }
                    guard valid else { return }
                }
                if let note = frame.note, mayReceive(), let requestedScope {
                    let outcome = NoteReceipt.review(note, requested: requestedScope, current: noteScope(), receive: receive)
                    guard valid else { return }
                    if case .confirmed(let id) = outcome { receipt = id }
                    if outcome != .unauthorized {
                        wait = noteInterval.next(after: note, requested: requestedScope, received: receipt != nil)
                    }
                }
                if let id = frame.withdrawn { withdraw(id) }
                if let requestedPause {
                    wait = CompanionCallPause.interval(for: frame, requested: requestedPause,
                                                        current: pauseRequest(), noteDelay: wait)
                }
                if requestedDial != nil || withdrew { wait = min(wait, .milliseconds(250)) }
            }
            nextPoll = Task { [weak self, wait] in
                do { try await Task.sleep(for: wait) } catch { return }
                guard !Task.isCancelled, let self, self.valid else { return }
                do { try self.poll() } catch { self.fail() }
            }
        } catch { fail() }
    }

    private func poll() throws {
        guard var link = session, valid else { throw NearbyWire.Problem.expired }
        sentAcceptance = accepted
        let enabled = live && mayReceive()
        requestedScope = enabled ? noteScope() : nil
        // nextDial advances a one-shot offer. Do not even ask for it until
        // the previous request has been cleared on the other device.
        let dial = live && supportsDial && !dialPolls.withdrawing ? nextDial() : nil
        guard dialPolls.begin(dial) else { throw NearbyWire.Problem.unexpected }
        var request = NearbyFrame(accepted: accepted, acceptsNotes: enabled, receipt: receipt,
                                  noteScope: requestedScope, dialRequest: dial)
        if live {
            // Capture the deadline before the two ID checks, which can
            // themselves retire the pending question during this poll.
            let pending = callQuestion()
            request.pauseScope = pauseRequest()
            request.countScope = request.pauseScope.flatMap(countRequest)
            pending?.apply(to: &request, previousReceipt: lease.confirmed, at: .now)
        }
        requestedPause = request.pauseScope
        requestedCounts = request.countScope
        let bytes = try link.seal(request)
        session = link
        receipt = nil
        try write(bytes)
    }
}

/// A short-lived CoreBluetooth client for an already connected device.
/// No scanning, selection or authentication takes place here. The original
/// verified session must remain valid through every callback.
@MainActor private final class PhoneSignalReader: NSObject, @preconcurrency CBCentralManagerDelegate,
                                                   @preconcurrency CBPeripheralDelegate {
    private let primary: CBPeripheral
    private let service: CBUUID
    private let allowed: @MainActor () -> Bool
    private let receive: @MainActor (Int?) -> Void
    private var manager: CBCentralManager?
    private var peer: CBPeripheral?
    private var connected = false

    init(primary: CBPeripheral, service: CBUUID, allowed: @escaping @MainActor () -> Bool,
         receive: @escaping @MainActor (Int?) -> Void) {
        self.primary = primary
        self.service = service
        self.allowed = allowed
        self.receive = receive
        super.init()
    }

    var closed: Bool { manager == nil }
    var ready: Bool { connected && peer?.state == .connected && manager?.state == .poweredOn }

    func start() {
        guard allowed() else { return }
        manager = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    func close() {
        connected = false
        manager?.delegate = nil
        peer?.delegate = nil
        if let peer, manager?.state == .poweredOn { manager?.cancelPeripheralConnection(peer) }
        manager = nil
        peer = nil
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === manager else { return }
        guard allowed() else { close(); return }
        if peer == nil, central.state == .unknown || central.state == .resetting { return }
        guard central.state == .poweredOn else { close(); return }
        guard peer == nil else { return }
        // Never replace the primary delegate. Only request local access to
        // the same phone already connected to the verified session.
        guard let found = central.retrieveConnectedPeripherals(withServices: [service])
            .first(where: { $0.identifier == primary.identifier }),
              found !== primary, found.delegate == nil, primary.state == .connected, allowed()
        else { close(); return }
        peer = found
        found.delegate = self
        central.connect(found, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === manager, peripheral === peer else { return }
        guard allowed() else { close(); return }
        connected = true
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if central === manager, peripheral === peer { close() }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if central === manager, peripheral === peer { close() }
    }

    func read() {
        guard ready, allowed() else { close(); return }
        peer?.readRSSI()
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard peripheral === peer else { return }
        guard ready, allowed() else { close(); return }
        receive(error == nil ? RSSI.intValue : nil)
    }
}
#endif
