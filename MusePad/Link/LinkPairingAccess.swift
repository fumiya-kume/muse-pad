#if os(iOS)
import Foundation
import CryptoKit
import CoreBluetooth

/// An approval belongs to one presentation of the setup screen. Restarting
/// after a Bluetooth permission prompt must use a new radio and VM callback.
@MainActor final class LinkPairingAccess {
    struct Approval {
        let revision: UUID
        let contents: OfflineRoomContents
    }

    struct Binding: Equatable {
        private let installation: UUID
        private let fingerprint: Data
        init(identity: LinkIdentity, sdk: String) {
            installation = identity.installation
            fingerprint = Data(SHA256.hash(data: Data(sdk.utf8)))
        }
    }

    private struct Attempt {
        let id = UUID()
        let binding: Binding
        let contents: OfflineRoomContents
    }

    private(set) var revision = UUID()
    private var page: UUID?
    private var visible: () -> Bool = { false }
    private var active: Attempt?
    private var permission: (attempt: Attempt, deadline: Date)?
    private var bluetoothDetail: String?
    var onStop: (UUID, String?) -> Void = { _, _ in }
    var waitingPermission: Bool { permission != nil }
    var permissionDeadline: Date? { permission?.deadline }

    /// Keep the source of the displayed message separate from the lifetime
    /// of a radio or approval. Only a Bluetooth refusal starts this tracking.
    func display(_ detail: LinkPairingDetail, in bus: RoomBus, language: CabinLanguage = .current) {
        switch detail {
        case .message(let message):
            bluetoothDetail = nil
            bus.link.pairingDetail = message
        case .bluetooth(let authorization):
            let message = LinkBluetoothHelp.afterRefusal(authorization, in: language)
            guard bluetoothDetail != message || bus.link.pairingDetail != message else { return }
            bluetoothDetail = message
            bus.link.pairingDetail = message
        }
    }

    func showingBluetoothDetail(in bus: RoomBus) -> Bool {
        bluetoothDetail != nil && bluetoothDetail == bus.link.pairingDetail
    }

    /// Re-read only after restoring an unpaired installation. A later
    /// diagnostic, even while the same screen is open, takes precedence.
    func refreshBluetoothDetail(in bus: RoomBus, authorization: @autoclosure () -> CBManagerAuthorization,
                                language: CabinLanguage = .current) {
        guard showingBluetoothDetail(in: bus), bus.link.registrationVerified,
              bus.link.status == .unpaired, bus.link.tokenSuffix != nil else {
            bluetoothDetail = nil
            return
        }
        guard active == nil, permission == nil else { return }
        display(.bluetooth(authorization()), in: bus, language: language)
    }

    func present(_ id: UUID, visible: @escaping () -> Bool) {
        guard page != id else { return }
        dismiss()
        page = id
        self.visible = visible
    }

    func dismiss(_ id: UUID? = nil) {
        guard id == nil || id == page else { return }
        page = nil
        visible = { false }
        cancel()
    }

    static var stopped: String {
        cabinText("Pairing stopped. Start again to connect. Your offline room is unchanged.",
                  "ペアリングを中止しました。接続するには、もう一度開始してください。オフラインの内容は残っています。",
                  "配对已停止。请重新开始连接。离线房间保持不变。", "配對已停止。請重新開始連線。離線房間維持不變。")
    }

    func cancel(_ reason: String? = nil) {
        let attempt = active ?? permission?.attempt
        revision = UUID()
        active = nil
        permission = nil
        if let attempt { onStop(attempt.id, reason ?? Self.stopped) }
    }

    /// A real background transition, lock or dismissal cancels even this hold.
    func interrupt(permissionUntil deadline: Date?, now: Date = Date()) {
        guard let active, let deadline, deadline > now, page != nil else {
            cancel(cabinText("Pairing was interrupted. Return to setup and start again.",
                             "ペアリングが中断されました。接続画面でもう一度開始してください。",
                      "配对已中断，请返回设置步骤重新开始。", "配對已中斷，請返回設定步驟重新開始。"))
            return
        }
        revision = UUID()
        permission = (active, deadline)
        self.active = nil
        onStop(active.id, nil)
    }

    private func allowed(_ bus: RoomBus, status: LinkStatus, contents: OfflineRoomContents) -> Bool {
        page != nil && visible() && bus.conditions.foreground && bus.conditions.modal &&
        bus.conditions.authorized && !bus.conditions.pendingDecision && !bus.conditions.phoneBusy &&
        !bus.phoneBusy && !bus.phonePromptVisible && !bus.phoneCardVisible && !bus.browserVisible &&
        bus.link.status == status && bus.link.owner == nil && bus.link.vaultAccess == .ready &&
        bus.link.tokenSuffix != nil && bus.offlineContents() == contents
    }

    func start(_ approval: Approval, binding: Binding, bus: RoomBus) throws -> UUID {
        guard approval.revision == revision, active == nil, permission == nil else { throw CancellationError() }
        revision = UUID()
        guard allowed(bus, status: .unpaired, contents: approval.contents) else { throw LinkFailure.refused }
        let next = Attempt(binding: binding, contents: approval.contents)
        bluetoothDetail = nil
        active = next
        return next.id
    }

    func resume(binding: Binding, bus: RoomBus, permitted: Bool, now: Date = Date()) throws -> UUID {
        guard let held = permission else { throw CancellationError() }
        permission = nil
        guard permitted, held.deadline > now, held.attempt.binding == binding else { throw LinkFailure.refused }
        return try start(Approval(revision: revision, contents: held.attempt.contents), binding: binding, bus: bus)
    }

    /// Consume the admission on the main actor in the same synchronous turn
    /// as the credential write. Stale callbacks cannot cancel a new try.
    func commit(_ id: UUID, binding: Binding, bus: RoomBus, write: () throws -> Void) throws {
        guard let attempt = active, attempt.id == id else { throw CancellationError() }
        guard !Task.isCancelled, attempt.binding == binding,
              allowed(bus, status: .enrolling, contents: attempt.contents) else {
            cancel()
            throw CancellationError()
        }
        active = nil
        revision = UUID()
        try write()
    }

    func ended(_ id: UUID) {
        if active?.id == id { active = nil }
    }
}
#endif
