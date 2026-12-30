#if os(iOS)
import SwiftUI

/// Keep the action with the notice that was rendered. A tap arriving during
/// a change of owner or status cannot invoke the next notice's action.
struct RoomAttention: Equatable {
    enum Kind: Equatable {
        case offline, service, suspended, registration, wake, ending
        case preparing(UUID)
    }
    let owner: String?
    let kind: Kind
    let alsoEnding: Bool
    let since: Date?

    var caption: String {
        switch kind {
        case .offline: return cabinText("Offline · Retry", "回線不通・再接続")
        case .service: return cabinText("Muse unavailable · Retry", "Museに届きません・再接続")
        case .suspended: return cabinText("Muse asleep · Help", "接続先が休止中・復帰方法")
        case .registration: return cabinText("Check pairing", "登録を確認")
        case .wake: return cabinText("Can’t listen · Choose phrase", "待受不可・合言葉を選択")
        case .ending: return cabinText("Call end pending · Listening paused", "終話確認中・待受停止")
        case .preparing: return cabinText("Connecting · Cancel", "接続中・取り消す")
        }
    }

    var symbol: String {
        switch kind {
        case .offline: return "wifi.slash"
        case .service: return "arrow.clockwise"
        case .suspended: return "moon.zzz.fill"
        case .registration: return "link.badge.plus"
        case .wake: return "waveform.badge.exclamationmark"
        case .ending: return "phone.down.fill"
        case .preparing: return "xmark.circle.fill"
        }
    }
}

extension RoomController {
    var attention: RoomAttention? { attention(at: Date.now) }

    func attention(at time: Date) -> RoomAttention? {
        guard registrationAvailable, overlay == nil, resting == .awake, !deciding, !bus.browserVisible,
              !bus.phoneBusy, !bus.phoneCardVisible, bus.media.invitation == nil else { return nil }
        let link = bus.link
        let kind: RoomAttention.Kind
        let began = link.unavailableSince ?? outageSince
        if let preparingConversation { kind = .preparing(preparingConversation.id) }
        else if link.status == .damaged { kind = .registration }
        else if link.suspended && link.verifiedMediaOwner != nil { kind = .suspended }
        else if link.waitingForService, let began, time.timeIntervalSince(began) >= 120 {
            kind = link.status == .offline ? .offline : .service
        } else if bus.media.wakeUnavailable { kind = .wake }
        else if link.awaitingCallEnd { kind = .ending }
        else { return nil }
        return RoomAttention(owner: link.owner, kind: kind,
                             alsoEnding: link.awaitingCallEnd && kind != .ending, since: began)
    }

    func performAttention(_ shown: RoomAttention) {
        guard foreground, shown == attention else { return }
        switch shown.kind {
        case .offline, .service:
            bus.reconnect()
            show(cabinText("Reconnecting. Check Wi-Fi in iPad Settings if needed.",
                           "再接続しています。必要に応じて、iPadの設定でWi-Fiを確認してください。"))
        case .suspended:
            show(cabinText("Open Muse on your other device to wake the service.",
                           "別の端末でMuseを開いて、接続先の復帰をお試しください。"))
        case .registration: present(.setup)
        case .wake: present(.wakeSettings)
        case .ending:
            show(cabinText("Automatic listening is paused while MusePad checks whether the call ended.",
                           "終話の確認が済むまで自動待受を停止しています。"))
        case .preparing:
            cancelPreparedConversation()
            sync()
        }
    }

    func cancelPreparedConversation() {
        pendingConversation?.cancel()
        pendingConversation = nil
        preparingConversation = nil
    }
}

struct RoomAttentionStrip: View {
    @EnvironmentObject private var room: RoomController
    @EnvironmentObject private var bus: RoomBus

    var body: some View {
        if let item = room.attention {
            Button { room.performAttention(item) } label: {
                HStack(spacing: 7) {
                    Image(systemName: item.symbol).font(.headline)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(item.caption).font(.subheadline.weight(.semibold))
                            .lineLimit(item.alsoEnding ? 1 : 2)
                        if item.alsoEnding {
                            Text(cabinText("Call end pending · Listening paused", "終話確認中・待受停止"))
                                .font(.caption.weight(.medium)).lineLimit(1)
                        }
                    }
                    .minimumScaleFactor(0.65)
                    .multilineTextAlignment(.leading)
                    .dynamicTypeSize(...DynamicTypeSize.large)
                }
                .padding(.horizontal, 10)
                .frame(minWidth: 140, maxWidth: 320, minHeight: 44, maxHeight: 44)
                .foregroundStyle(.black)
                .background(CabinPaint.honey, in: RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("room.attention")
        }
    }
}
#endif

#if os(iOS)
/// Only an explicit Talk press can create a pending call. Reconnect, settings
/// recovery and background retries are independent of this intent.
struct RoomCallRequest {
    let id = UUID()
    private let owner: String
    private let thread: UUID?
    private let name: String
    private let generation: UInt64
    private let presence: UInt64
    private let window: UUID

    @MainActor init?(_ room: RoomController) {
        let bus = room.bus
        guard let verified = bus.link.verifiedMediaOwner else { return nil }
        owner = verified
        thread = bus.link.selectionID
        name = bus.link.selection
        generation = bus.link.chatGeneration
        presence = bus.chatPermissionRevision
        window = room.accessSession
    }

    @MainActor func current(in room: RoomController) -> Bool {
        let bus = room.bus
        return room.foreground && room.resting == .awake && !room.muted && !room.deciding &&
            room.overlay == nil && room.accessSession == window && !room.inConversation &&
            !room.editingDraft && !bus.browserVisible && !bus.phoneBusy && !bus.phoneCardVisible &&
            !bus.media.noteRecording && !bus.link.sending && bus.link.status != .offline &&
            bus.link.verifiedMediaOwner == owner && bus.link.selectionID == thread &&
            bus.link.selection == name && bus.link.chatGeneration == generation &&
            bus.link.chatStorage == .ready && !bus.link.chatCreating && bus.link.activeChat == nil &&
            bus.chatPermissionRevision == presence && bus.presenceAllowed
    }
}

extension RoomController {
    func prepareCall(using connect: @escaping () async throws -> Void) {
        guard preparingConversation == nil, let request = RoomCallRequest(self),
              request.current(in: self), bus.startCall != nil else { return }
        preparingConversation = request
        sync()
        guard preparingConversation?.id == request.id else { return }
        pendingConversation = Task { @MainActor [weak self] in
            guard !Task.isCancelled, self?.preparingConversation?.id == request.id else { return }
            var connected = false
            do { try await connect(); connected = true } catch {}
            guard let self, !Task.isCancelled, self.preparingConversation?.id == request.id else { return }
            self.pendingConversation = nil
            self.preparingConversation = nil
            self.sync()
            guard request.current(in: self) else { return }
            guard connected, self.bus.link.status == .ready, !self.bus.link.suspended,
                  self.currentConditions().permitsConversation(existing: false) else {
                self.show(cabinText("Couldn't connect. Check Muse and tap Talk again.",
                                    "接続できません。Museを確認し、もう一度「話しかける」を押してください。"))
                return
            }
            self.bus.startCall?()
        }
    }
}
#endif
