import Foundation

/// Each meter operation owns a separate Core Bluetooth manager. Even if
/// two managers return different objects for one identifier, the second
/// operation must never borrow the first one's connection or sample.
struct MeterReservations {
    struct Read: Equatable {
        let device: UUID
        fileprivate let token = UUID()
    }

    private var active: [UUID: Read] = [:]

    mutating func begin(_ device: UUID, disconnected: Bool, hasDelegate: Bool) -> Read? {
        guard disconnected, !hasDelegate, active[device] == nil else { return nil }
        let read = Read(device: device)
        active[device] = read
        return read
    }

    func owns(_ read: Read, delegateMatches: Bool) -> Bool {
        delegateMatches && active[read.device] == read
    }

    /// Relinquish our slot even after a takeover. Only the current delegate
    /// may detach or disconnect, and a late close cannot retire a newer read.
    mutating func end(_ read: Read, delegateMatches: Bool) -> Bool {
        guard active[read.device] == read else { return false }
        active[read.device] = nil
        return delegateMatches
    }
}

#if os(iOS)
import CoreBluetooth
import UIKit

enum MeterIssue: Error, Equatable {
    case bluetooth(NearbyBluetoothIssue)
    case unsupported, missing, timeout, ambiguous, invalid, disconnected, expired, busy

    static func beforeUse(_ authorization: CBManagerAuthorization, searching: Bool) -> Self? {
        NearbyBluetoothIssue.beforeUse(authorization, mayRequest: searching).map(Self.bluetooth)
    }

    var offersSettings: Bool {
        if case .bluetooth(let issue) = self { return issue.offersSettings }
        return false
    }
}

struct MeterOption: Identifiable, Equatable {
    let id: UUID
    let name: String

    init(id: UUID, advertised: String?) {
        self.id = id
        // Advertising names are untrusted, local, short-lived picker labels.
        let scalars = (advertised ?? "").unicodeScalars.prefix(80).filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) &&
                $0.properties.generalCategory != .format
        }
        let clean = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        name = String(clean.prefix(40))
    }

    var label: String {
        let base = name.isEmpty ? cabinText("Unnamed device", "名前のない機器", "未命名设备", "未命名裝置") : name
        return base + " · " + String(id.uuidString.suffix(6))
    }
}

/// Valid only while the independent GATT read is fresh and the selected
/// peripheral is still connected. No scan result or prior sample is reused.
@MainActor struct MeterReading {
    let amount: Illuminance
    let valid: @MainActor () -> Bool
    let close: @MainActor () -> Void
}

@MainActor final class IlluminanceRadio: NSObject, @preconcurrency CBCentralManagerDelegate,
                                        @preconcurrency CBPeripheralDelegate {
    private static var reservations = MeterReservations()
    private var reservation: MeterReservations.Read?
    private enum Phase { case opening, scanning, connecting, services, characteristics, reading, complete, closed }
    private var phase = Phase.opening
    private let characteristicID = CBUUID(string: Illuminance.characteristic)
    private let selected: UUID?
    private let allowed: @MainActor () -> Bool
    private var manager: CBCentralManager?
    private var peer: CBPeripheral?
    private var services: [CBService] = []
    private var field: CBCharacteristic?
    private var result: Illuminance?
    private var issue: MeterIssue?
    private var discovered: (@MainActor (MeterOption) -> Void)?
    private var lifetime: Task<Void, Never>?
    private var deadline: ContinuousClock.Instant = .now

    init(selected: UUID?, allowed: @escaping @MainActor () -> Bool) {
        self.selected = selected
        self.allowed = allowed
    }

    private var foreground: Bool {
        UIApplication.shared.applicationState == .active && UIApplication.shared.isProtectedDataAvailable
    }

    private var current: Bool {
        guard phase != .closed, issue == nil, foreground, allowed(), ContinuousClock.now < deadline else {
            return false
        }
        guard let reservation else { return peer == nil }
        return peer?.identifier == reservation.device &&
            Self.reservations.owns(reservation, delegateMatches: peer?.delegate === self)
    }

    private var connected: Bool {
        current && manager?.state == .poweredOn && CBManager.authorization == .allowedAlways &&
            peer?.state == .connected && peer?.identifier == selected
    }

    private func begin(seconds: Int) throws {
        guard foreground, allowed(), !Task.isCancelled, manager == nil, phase == .opening else { throw CancellationError() }
        // Only pressing the search button may ask for Bluetooth permission.
        if let issue = MeterIssue.beforeUse(CBManager.authorization, searching: selected == nil) { throw issue }
        deadline = .now.advanced(by: .seconds(seconds))
        manager = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    func scan(_ found: @escaping @MainActor (MeterOption) -> Void) async throws {
        guard selected == nil else { throw MeterIssue.unsupported }
        discovered = found
        defer { close() }
        try begin(seconds: 12)
        while current {
            try await Task.sleep(for: .milliseconds(100))
        }
        if let issue { throw issue }
        guard foreground, allowed(), !Task.isCancelled else { throw CancellationError() }
        if phase == .opening { throw MeterIssue.bluetooth(.refusal(CBManager.authorization)) }
        guard phase == .scanning else { throw CancellationError() }
    }

    func read(holdingFor seconds: Int) async throws -> MeterReading {
        guard selected != nil else { throw MeterIssue.missing }
        var handedOff = false
        defer { if !handedOff { close() } }
        try begin(seconds: 6)
        while current, phase != .complete {
            try await Task.sleep(for: .milliseconds(50))
        }
        if let issue { throw issue }
        guard allowed(), foreground, !Task.isCancelled else { throw CancellationError() }
        if phase == .opening { throw MeterIssue.bluetooth(.refusal(CBManager.authorization)) }
        guard phase == .complete, let result, connected else { throw MeterIssue.timeout }
        deadline = .now.advanced(by: .seconds(seconds))
        // Keep the confirmation live until the protected reply is released,
        // a link/permission changes or its short validity interval ends.
        lifetime = Task { @MainActor [self] in
            while connected {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            close()
        }
        handedOff = true
        return MeterReading(amount: result, valid: { [self] in phase == .complete && connected },
                            close: { [self] in close() })
    }

    func close() {
        guard phase != .closed else { return }
        let connecting = phase == .connecting
        phase = .closed
        lifetime?.cancel()
        lifetime = nil
        discovered = nil
        manager?.delegate = nil
        if manager?.isScanning == true { manager?.stopScan() }
        if let reservation,
           Self.reservations.end(reservation, delegateMatches: peer?.delegate === self),
           let peer, peer.identifier == reservation.device {
            peer.delegate = nil
            if manager?.state == .poweredOn, connecting || peer.state == .connected || peer.state == .connecting {
                manager?.cancelPeripheralConnection(peer)
            }
        }
        reservation = nil
        services.removeAll()
        peer = nil
        field = nil
        manager = nil
        result = nil
    }

    private func fail(_ reason: MeterIssue) {
        if issue == nil { issue = reason }
        close()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === manager, current else { return }
        switch central.state {
        case .unauthorized: fail(.bluetooth(.refusal(CBManager.authorization)))
        case .unsupported: fail(.unsupported)
        case .poweredOff: fail(.bluetooth(.off))
        case .poweredOn:
            guard phase == .opening else { return }
            if let selected {
                guard let device = central.retrievePeripherals(withIdentifiers: [selected])
                    .first(where: { $0.identifier == selected }) else { fail(.missing); return }
                guard let read = Self.reservations.begin(selected, disconnected: device.state == .disconnected,
                                                         hasDelegate: device.delegate != nil) else {
                    fail(.busy)
                    return
                }
                reservation = read
                peer = device
                device.delegate = self
                phase = .connecting
                central.connect(device, options: nil)
            } else {
                // 0x2AFB may appear under different services. Only a local
                // selection can initiate service discovery on a single peer.
                phase = .scanning
                central.scanForPeripherals(withServices: nil,
                                           options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            }
        default:
            if phase != .opening { fail(.disconnected) }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === manager, phase == .scanning, current,
              (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue != false else { return }
        discovered?(MeterOption(id: peripheral.identifier,
                                advertised: advertisementData[CBAdvertisementDataLocalNameKey] as? String))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === manager, peripheral === peer, phase == .connecting, connected else { return }
        phase = .services
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if central === manager, peripheral === peer { fail(.disconnected) }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if central === manager, peripheral === peer { fail(.disconnected) }
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        if peripheral === peer { fail(.disconnected) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === peer, phase == .services, connected else { return }
        guard error == nil, let list = peripheral.services, !list.isEmpty else { fail(.unsupported); return }
        services = list
        phase = .characteristics
        inspectNext(peripheral)
    }

    private func inspectNext(_ peripheral: CBPeripheral) {
        if let service = services.last {
            // Discover metadata only. A service without the field is
            // normal, and must not prevent inspection of a later service.
            peripheral.discoverCharacteristics(nil, for: service)
        } else if let field {
            phase = .reading
            peripheral.readValue(for: field)
        } else { fail(.unsupported) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === peer, phase == .characteristics, service === services.last, connected else { return }
        guard error == nil else { fail(.unsupported); return }
        services.removeLast()
        for item in service.characteristics ?? [] where item.uuid == characteristicID && item.properties.contains(.read) {
            guard field == nil else { fail(.ambiguous); return }
            field = item
        }
        inspectNext(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === peer, phase == .reading, characteristic === field, connected else { return }
        guard error == nil, let bytes = characteristic.value, let value = Illuminance(bytes: bytes) else {
            fail(.invalid)
            return
        }
        result = value
        phase = .complete
    }
}
#endif
