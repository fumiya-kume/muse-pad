import Foundation
import CoreFoundation

/// Values leave this layer only through sanitized UI messages.
enum LinkFailure: Error, Equatable {
    case invalid, tooLarge, refused, closed, timeout, busy, locked, storage, unavailable
    case missing, invalidHost, authentication, rotateLater, uncertain, revoked, noSpace
    case http(Int, TimeInterval?)
    case retryAfter(TimeInterval)
}

typealias LinkObject = [String: Any]

enum LinkWire {
    static func object(_ data: Data) throws -> LinkObject {
        guard String(data: data, encoding: .utf8) != nil,
              let result = try JSONSerialization.jsonObject(with: data) as? LinkObject
        else { throw LinkFailure.invalid }
        return result
    }

    static func encode(_ object: LinkObject) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object) else { throw LinkFailure.invalid }
        return try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }

    static func line(_ object: LinkObject) throws -> Data {
        var result = try encode(object)
        result.append(10)
        return result
    }

    static func bool(_ value: Any?) -> Bool? {
        guard let box = value as? NSNumber, CFGetTypeID(box) == CFBooleanGetTypeID() else { return nil }
        return box.boolValue
    }

    static func integer(_ value: Any?) -> Int? {
        guard let box = value as? NSNumber, bool(box) == nil else { return nil }
        let candidate = box.intValue
        return NSNumber(value: candidate).compare(box) == .orderedSame ? candidate : nil
    }

    static func identifier(_ value: Any?, maximum: Int = 128) -> String? {
        guard let value = value as? String, !value.isEmpty, value.utf8.count <= maximum,
              !value.contains("\0") else { return nil }
        return value
    }

    static func validReply(_ object: LinkObject) -> Bool {
        if let error = object["error"], !(error is NSNull) { return false }
        if let ok = object["ok"], bool(ok) != true { return false }
        for key in ["backend_error_code", "error_title"] {
            if let value = object[key], !(value is NSNull), (value as? String) != "" { return false }
        }
        return true
    }

    static func escape(_ input: String, path: Bool = false) -> String {
        var bytes: [UInt8] = []
        let hex = Array("0123456789ABCDEF".utf8)
        for byte in input.utf8 {
            switch byte {
            case 65...90, 97...122, 48...57, 45, 46, 95, 126: bytes.append(byte)
            case 47 where path: bytes.append(byte)
            default:
                bytes.append(37)
                bytes.append(hex[Int(byte >> 4)])
                bytes.append(hex[Int(byte & 15)])
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func randomBytes(_ size: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<size).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    static func bigEndian(_ value: UInt64) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    static func url64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
    }

    static func binary(_ field: Any?, length: Int? = nil, limit: Int = 4096) throws -> Data {
        guard let text = field as? String, text.utf8.count <= limit, !text.isEmpty else {
            throw LinkFailure.invalid
        }
        var standard = text.replacingOccurrences(of: "_", with: "/")
            .replacingOccurrences(of: "-", with: "+")
        standard += String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: standard), url64(bytes) == text,
              length == nil || length == bytes.count else { throw LinkFailure.invalid }
        return bytes
    }
}

enum LinkRules {
    static let version = "1.0.0"
    static let primary = "https://api.muse.ai"
    static let alternate = "https://hatch-api.meta.ai"
    static let noiseHost = "hatch.metaaivm.com"

    static func acceptSDK(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("mgst_"), value.utf8.count == 48, (try? LinkWire.binary(String(value.dropFirst(5)), length: 32)) != nil else { return nil }
        return value
    }

    static func token(_ input: Any?) -> String? {
        guard let value = input as? String, !value.isEmpty, value.utf8.count <= 16384,
              value.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return value
    }

    static func vmID(_ field: Any?) -> String? {
        guard let text = token(field), text.utf8.count <= 64 else { return nil }
        return text
    }

    static func socketURL(vm: String, media: Bool) throws -> URL {
        guard vmID(vm) != nil, let url = URL(string: "wss://\(noiseHost)/v1/noise?vm_id="
            + LinkWire.escape(vm) + (media ? "&app_id=hatch-web" : "")) else {
            throw LinkFailure.invalid
        }
        return url
    }

    static func sameOrigin(_ candidate: URL, _ reference: URL) -> Bool {
        guard let scheme = reference.scheme?.lowercased(), ["https", "wss"].contains(scheme),
              candidate.scheme?.lowercased() == scheme, candidate.user == nil, candidate.password == nil,
              let host = reference.host?.lowercased(), candidate.host?.lowercased() == host else { return false }
        return (candidate.port ?? 443) == (reference.port ?? 443)
    }
}

struct LinkIdentity: Codable, Equatable {
    let mac: String
    let installation: UUID
    init() {
        var bytes = LinkWire.randomBytes(6)
        bytes[0] = (bytes[0] & 0xfc) | 2
        mac = bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
        installation = UUID()
    }
    private var suffix: String { String(mac.replacingOccurrences(of: ":", with: "").suffix(6)) }
    var setupID: String { "hatch-link:" + mac }
    var node: String { "gadget-" + suffix }
    var name: String { "MuseGadget" + suffix.uppercased() }

    var fields: LinkObject {
        ["device_id": setupID, "node_id": node, "mac": mac, "model": "hatch_link",
         "firmware_version": LinkRules.version, "pairing_auth": "none",
         "pairing_auth_epoch": 0, "pairing_policy": "confirm_app"]
    }

    func discovery(online: Bool) -> LinkObject {
        fields.filter { $0.key != "firmware_version" }.merging(["type": "device_info", "version": LinkRules.version, "build_sha": "",
                        "network_ready": online, "pairing_protocol": 5]) { _, new in new }
    }
}

struct LinkAccount: Codable {
    let owner: UUID
    let node: String
    let api: String
    let host: String
    let preferred: String?
    var access: String
    var refresh: String
    private(set) var saved: Date
    private(set) var rotation: Date?
    private(set) var lastWake: Date?
    private var periodic: LinkCooldown?
    private var rotationHold: LinkCooldown?
    private var wakeHold: LinkCooldown?
    private struct WakeDelay: Codable {
        let until: Date
        let next: TimeInterval
        let timer: LinkCooldown?
    }
    private var wakeDelays: [String: WakeDelay]?
    var boundVM: String?
    /// A hostname fallback is adequate for routing, never for migrating data.
    var explicitVM: String?

    init(provision: LinkObject, node: String, now: Date = Date(), uptime: TimeInterval = LinkInstant.uptime) throws {
        guard provision["ssid"] is String, provision["password"] is String,
              provision["token_type"] as? String == "device",
              let access = LinkRules.token(provision["access_token"]),
              let refresh = LinkRules.token(provision["refresh_token"]),
              !refresh.hasSuffix(":") else { throw LinkFailure.missing }
        for field in ["api_url", "api_url_v2", "noise_host"] where provision[field] != nil {
            let allowed = field == "noise_host" ? [LinkRules.noiseHost] : [LinkRules.primary, LinkRules.alternate]
            guard let value = provision[field] as? String, value.isEmpty || allowed.contains(value) else {
                throw LinkFailure.invalidHost
            }
        }
        self.owner = UUID()
        self.node = node
        self.saved = now
        self.periodic = LinkCooldown(start: uptime, duration: 10_800)
        self.access = access
        self.refresh = refresh
        self.host = LinkRules.noiseHost
        self.api = (provision["api_url_v2"] as? String) == LinkRules.alternate ?
            LinkRules.alternate : LinkRules.primary
        self.preferred = LinkRules.vmID(provision["preferred_vm_id"])
    }

    /// Legacy records have only a civil date. Begin a bounded hold when
    /// no reliable elapsed-time marker exists. Never infer a completed
    /// cooldown from a user-adjustable clock.
    mutating func restoreTimers(at time: LinkInstant) {
        let elapsed = time.elapsed
        periodic = periodic?.restored(at: elapsed) ??
            LinkCooldown(start: elapsed, duration: min(10_800, max(0, 10_800 - time.wall.timeIntervalSince(saved))))
        if rotation != nil {
            rotationHold = rotationHold?.restored(at: elapsed) ?? LinkCooldown(start: elapsed, duration: 315)
        }
        if lastWake != nil {
            wakeHold = wakeHold?.restored(at: elapsed) ?? LinkCooldown(start: elapsed, duration: 30)
        }
        wakeDelays = wakeDelays?.mapValues { record in
            let timer = record.timer?.restored(at: elapsed) ?? LinkCooldown(start: elapsed, duration: 3_600)
            return WakeDelay(until: record.until, next: record.next, timer: timer)
        }
    }

    func refreshIn(at time: LinkInstant) -> TimeInterval {
        if rotation != nil { return rotationHold?.remaining(at: time.elapsed) ?? 315 }
        return periodic?.remaining(at: time.elapsed) ??
            min(10_800, max(0, 10_800 - time.wall.timeIntervalSince(saved)))
    }

    mutating func markRotation(at time: LinkInstant, timeout: TimeInterval = 0) {
        rotation = time.wall.addingTimeInterval(timeout)
        rotationHold = LinkCooldown(start: time.elapsed, duration: 300 + timeout)
    }

    mutating func clearRotation() {
        rotation = nil
        rotationHold = nil
    }

    mutating func recordTokenTime(at time: LinkInstant) {
        saved = time.wall
        periodic = LinkCooldown(start: time.elapsed, duration: 10_800)
    }

    /// Store the attempt with the paired account so foreground restoration and
    /// access-token rotation cannot reset the account-wide wake interval.
    mutating func reserveWake(_ vm: String, at time: LinkInstant) -> Bool {
        guard boundVM == vm, (lastWake == nil || wakeHold?.remaining(at: time.elapsed) == 0) else { return false }
        if let delay = wakeDelays?[vm], delay.timer?.remaining(at: time.elapsed) != 0 { return false }
        lastWake = time.wall
        wakeHold = LinkCooldown(start: time.elapsed, duration: 30)
        return true
    }

    /// Only the response for the current reservation can affect this VM.
    /// Keep the unjittered interval so variation does not compound on each try.
    mutating func finishWake(_ vm: String, reserved: LinkInstant, status: Int?, retry: TimeInterval?, now: LinkInstant,
                             jitter: Double = .random(in: 1...1.25)) -> Bool {
        guard boundVM == vm, reserved.wall == lastWake, reserved.elapsed == wakeHold?.start else { return false }
        var records = wakeDelays ?? [:]
        let delay: TimeInterval
        let next: TimeInterval
        switch status {
        case 401, 403, 404:
            delay = 600
            next = 60
        case 429, 503:
            if let retry, retry.isFinite {
                delay = min(3600, max(30, retry))
                next = 60
            } else {
                let base = min(3600, max(60, records[vm]?.next ?? 60))
                delay = min(3600, base * min(1.25, max(1, jitter)))
                next = min(3600, base * 2)
            }
        default:
            guard records.removeValue(forKey: vm) != nil else { return false }
            wakeDelays = records.isEmpty ? nil : records
            return true
        }
        records[vm] = WakeDelay(until: now.wall.addingTimeInterval(delay), next: next,
                                timer: LinkCooldown(start: now.elapsed, duration: delay))
        wakeDelays = records
        return true
    }

    var refreshAuthorization: String {
        "Bearer hatch_refresh:" + (refresh.components(separatedBy: ":").last ?? "")
    }

    mutating func commitRefresh(_ object: LinkObject, now: Date, uptime: TimeInterval = LinkInstant.uptime) throws {
        let payload = object["payload"] as? LinkObject ?? object
        // An explicit failure at either level makes the entire pair
        // uncertain, even if the service also returned both strings.
        guard LinkWire.validReply(object), LinkWire.validReply(payload),
              LinkWire.bool(object["payload"]) != false,
              object["success"] == nil || LinkWire.bool(object["success"]) == true,
              payload["success"] == nil || LinkWire.bool(payload["success"]) == true,
              let newAccess = LinkRules.token(payload["access_token"]),
              let newRefresh = LinkRules.token(payload["refresh_token"]),
              !newRefresh.hasSuffix(":") else { throw LinkFailure.authentication }
        access = newAccess
        refresh = newRefresh
        recordTokenTime(at: LinkInstant(wall: now, elapsed: uptime))
        clearRotation()
    }
}

struct LinkVM {
    let id: String
    let auth: String
    let isDefault: Bool
    let explicitID: String?
    let suspended: Bool

    init?(_ entry: LinkObject) {
        guard let token = LinkRules.token(entry["vm_auth_token"]) else { return nil }
        let metadata = [entry["vm_ws_url"], entry["vm_url"]].compactMap { raw -> URL? in
            guard let value = raw as? String, let url = URL(string: value), url.host?.isEmpty == false
            else { return nil }
            return url
        }
        guard let url = metadata.first,
              let id = LinkRules.vmID(entry["vm_id"]) ?? LinkRules.vmID(url.host?.components(separatedBy: ".").first)
        else { return nil }
        self.id = id
        explicitID = LinkRules.vmID(entry["vm_id"])
        suspended = explicitID != nil && entry["vm_state"] as? String == "SUSPENDED"
        auth = token
        isDefault = LinkWire.bool(entry["default"]) ?? LinkWire.bool(entry["is_default"]) ?? false
    }

    static func select(_ response: LinkObject, preferred: String?, bound: String?) throws -> LinkVM {
        guard LinkWire.validReply(response), let list = response["vm_list"] as? [Any] else {
            throw LinkFailure.refused
        }
        let machines = list.compactMap { ($0 as? LinkObject).flatMap(LinkVM.init) }
        if let bound {
            // A suspended VM may have no usable socket parameters. Its
            // exact authenticated identifier still proves its status, never
            // the right to substitute a different machine or to send data.
            if let row = list.compactMap({ $0 as? LinkObject }).first(where: {
                LinkRules.vmID($0["vm_id"]) == bound && $0["vm_state"] as? String == "SUSPENDED"
            }) {
                guard let machine = LinkVM(row) else { throw LinkSuspension(vm: bound) }
                return machine
            }
            guard let match = machines.first(where: { $0.id == bound }) else { throw LinkFailure.unavailable }
            return match
        }
        guard let found = machines.first(where: { $0.id == preferred }) ??
                machines.first(where: { $0.isDefault }) ?? machines.first else {
            throw LinkFailure.unavailable
        }
        return found
    }
}

struct LinkBackoff {
    private var attempts = 0
    private var strikes = [String: Int]()

    mutating func delay(for status: Int?, vm: String?, retry: TimeInterval?, uptime: TimeInterval,
                        jitter: Double = Double.random(in: 0.85...1.15)) -> TimeInterval {
        if uptime >= 30 { attempts = 0; strikes.removeAll() }
        var wait = uptime >= 30 ? 1 : min(60, pow(2, Double(min(6, attempts + 1))) * jitter)
        attempts = min(6, attempts + 1)
        if let status, [429, 503].contains(status), let retry { wait = max(wait, min(3600, max(30, retry))) }
        if let vm, let status, [401, 403, 404].contains(status) {
            strikes[vm] = min(8, (strikes[vm] ?? 0) + 1)
            if let times = strikes[vm], times >= 2 { wait = max(wait, min(600, 30 * pow(2, Double(times - 2)))) }
        }
        return wait
    }
}

/// A new index zero always replaces a partial BLE message.
struct LinkFragments {
    private var bytes = Data()
    private var next = 0
    private var total = 0

    mutating func consume(_ packet: Data) -> Data? {
        guard packet.first == 0xfe else {
            self = Self()
            return !packet.isEmpty && packet.count <= 8192 ? packet : nil
        }
        guard packet.count > 3 else { self = Self(); return nil }
        let index = Int(packet[packet.startIndex + 1])
        let count = Int(packet[packet.startIndex + 2])
        if index == 0 { self = Self(); total = count }
        guard count == total, next == index, index < count,
              bytes.count + packet.count - 3 <= 8192 else { self = Self(); return nil }
        bytes.append(packet.dropFirst(3))
        next += 1
        if next != count { return nil }
        let complete = bytes
        self = Self()
        return complete
    }

    static func split(_ message: Data, maximum: Int) throws -> [Data] {
        let available = min(160, maximum)
        guard available > 3, !message.isEmpty, message.count <= 8192 else { throw LinkFailure.tooLarge }
        if message.count <= available && message.first != 0xfe { return [message] }
        let payload = available - 3
        let count = (message.count + payload - 1) / payload
        guard count <= 255 else { throw LinkFailure.tooLarge }
        return (0..<count).map { index in
            Data([0xfe, UInt8(index), UInt8(count)]) + message.dropFirst(index * payload).prefix(payload)
        }
    }
}
