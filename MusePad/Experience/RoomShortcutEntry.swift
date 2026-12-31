#if os(iOS)
import Combine
import SwiftUI
import UIKit

/// Only the main application installs the shared entry. Nothing is
/// serialized or sent back to the caller, even if the room is unavailable.
@MainActor final class RoomShortcutEntry: ObservableObject {
    static let shared = RoomShortcutEntry()

    enum Target { case timer, updates }

    struct Offer: Identifiable {
        let id: UUID
        let target: Target
    }

    // A verified local room has no owner. Keep that distinct from a cold
    // launch which has yet to mount its first verified registration.
    private struct Registration: Equatable { let owner: String? }

    private struct Visit: Equatable {
        let window: UUID
        let session: UUID
        let card: UUID
        let passcode: UInt64
        let phone: UInt64
        let presence: UInt64

        @MainActor init?(_ room: RoomController) {
            guard let window = room.displayWindow else { return nil }
            self.window = window
            session = room.accessSession
            card = room.cardVisit
            passcode = room.bus.trainingPolicyRevision
            phone = room.bus.trainingPhoneRevision
            presence = room.bus.chatPermissionRevision
        }
    }

    private weak var room: RoomController?
    private let now: @MainActor () -> ContinuousClock.Instant
    private let protectedData: @MainActor () -> Bool
    private let active: @MainActor () -> Bool
    private var pending: Offer?
    private var deadline: ContinuousClock.Instant = .now
    private var registration: Registration?
    private var visit: Visit?
    private var expiry: Task<Void, Never>?
    private var observers = Set<AnyCancellable>()
    @Published private(set) var offer: Offer?

    init(now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
         protectedData: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable },
         active: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }) {
        self.now = now
        self.protectedData = protectedData
        self.active = active
    }

    /// Catch a brief lock, call or change of owner even when it is reversed
    /// before SwiftUI redraws. Publishers deliver on the room's main actor.
    func connect(_ room: RoomController) {
        if self.room === room { return }
        if !observers.isEmpty { retire(); observers.removeAll() }
        self.room = room
        let bus = room.bus
        watch(bus.$link) { [weak self] state in self?.accepts(state) != true }
        watch(bus.$media) {
            $0.inCall || $0.capturing || $0.announcement || $0.noteRecording ||
            $0.invitation != nil || $0.phase == .incoming
        }
        watch(bus.$phoneBusy) { $0 }
        watch(bus.$phoneCardVisible) { $0 }
        watch(bus.$phonePromptVisible) { $0 }
        watch(bus.$phoneNoticeIDs) { !$0.isEmpty }
        watch(bus.$browserVisible) { $0 }
        watch(bus.$browserDecisionVisible) { $0 }
        watch(bus.$spokenPromptID) { $0 != nil }
        watch(bus.$trainingVisible) { $0 }
        watch(room.$overlay) { $0 != nil }
        watch(room.$resting) { $0 != .awake }
        watch(room.$preparingConversation) { $0 != nil }
        watch(room.$drafts) { $0.editor != nil }
        watch(room.$tour) { $0 != .off }
        refresh()
    }

    private func watch<Value>(_ source: Published<Value>.Publisher, blocked: @escaping @MainActor (Value) -> Bool) {
        source.dropFirst().sink { [weak self] value in
            guard let self, self.pending != nil, blocked(value) else { return }
            self.retire()
        }.store(in: &observers)
    }

    private func accepts(_ state: RoomLinkState) -> Bool {
        guard state.removalTicket == nil, state.status != .enrolling, state.status != .damaged,
              !state.sending, !state.chatCreating, state.activeChat == nil, !state.closingCall,
              !state.awaitingCallEnd else { return false }
        guard state.registrationVerified else { return registration == nil && state.vaultAccess == .checking }
        let incoming = Registration(owner: state.owner)
        if let registration { return registration == incoming }
        registration = incoming
        return true
    }

    /// Keep one destination per visit. A second invocation cannot replace
    /// the action beneath a finger, extend a timeout or stack another offer.
    func request(_ target: Target) {
        refresh()
        guard pending == nil, !Task.isCancelled, protectedData() else { return }
        let item = Offer(id: UUID(), target: target)
        pending = item
        deadline = now().advanced(by: .seconds(5))
        refresh()
        guard pending?.id == item.id else { return }
        expiry = Task { @MainActor [weak self] in
            while let self, self.pending?.id == item.id {
                // Siri can finish its transition after scene activation.
                // Wait only for the foreground, never for a decision to end.
                let delay: Duration = self.offer == nil ? .milliseconds(100) : self.now().duration(to: self.deadline)
                do { try await Task.sleep(for: delay) } catch { return }
                self.refresh()
            }
        }
    }

    func refresh() {
        guard let pending else { return }
        guard protectedData(), now() < deadline else { retire(); return }
        guard let room else { return }
        guard accepts(room.bus.link), room.resting == .awake, !room.protecting,
              room.preparingConversation == nil, room.tour == .off else { retire(); return }
        if offer != nil {
            if visible(in: room) == nil { retire() }
            return
        }
        // Link and phone policies can finish mounting one update after
        // the scene. Never show anything until both describe this room.
        guard room.displayWindow != nil, room.foreground, active(), room.registrationAvailable,
              room.bus.conditions.foreground, room.bus.conditions.owner == room.bus.link.owner,
              !room.bus.noticePermissionPending else { return }
        guard room.acceptsShortcut, let visit = Visit(room) else { retire(); return }
        self.visit = visit
        deadline = now().advanced(by: .seconds(20))
        offer = pending
    }

    func visible(in room: RoomController) -> Offer? {
        guard let offer, self.room === room, pending?.id == offer.id, now() < deadline,
              protectedData(), active(), let visit, visit == Visit(room),
              registration == Registration(owner: room.bus.link.owner), room.acceptsShortcut else { return nil }
        return offer
    }

    func dismiss(_ id: UUID) {
        if offer?.id == id { retire() }
    }

    func retire() {
        expiry?.cancel()
        expiry = nil
        pending = nil
        visit = nil
        registration = nil
        if offer != nil { offer = nil }
    }

    /// Only the on-screen button has this one-shot action. Delegate the
    /// actual navigation and any required unlock to the existing room.
    func accept(_ id: UUID, in room: RoomController) {
        guard offer?.id == id, self.room === room else { return }
        guard let valid = visible(in: room), let visit, let registration else { retire(); return }
        let end = deadline
        retire()
        // Publishing dismissal can synchronously change the room.
        guard !Task.isCancelled, pending == nil, self.room === room, now() < end,
              active(), protectedData(), visit == Visit(room), registration.owner == room.bus.link.owner,
              room.acceptsShortcut else { return }
        switch valid.target {
        case .timer: room.open(NativeCard.timer)
        case .updates: room.present(.updates)
        }
    }
}

struct RoomShortcutBar: View {
    @ObservedObject var entry: RoomShortcutEntry
    @EnvironmentObject private var room: RoomController
    @EnvironmentObject private var bus: RoomBus

    var body: some View {
        if let shown = entry.visible(in: room), !bus.phoneBusy {
            let timer = shown.target == .timer
            HStack(spacing: 12) {
                Button {
                    entry.accept(shown.id, in: room)
                } label: {
                    Label(timer ? cabinText("Show timer", "タイマーを表示", "显示计时器", "顯示計時器") :
                                  cabinText("Show versions and updates", "バージョンと更新を表示", "显示版本和更新", "顯示版本與更新"),
                          systemImage: timer ? "timer" : "arrow.triangle.2.circlepath")
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier(timer ? "shortcut.timer" : "shortcut.updates")
                Button { entry.dismiss(shown.id) } label: {
                    Image(systemName: "xmark")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(cabinText("Dismiss shortcut", "ショートカットを閉じる", "关闭快捷指令", "關閉捷徑"))
                .accessibilityIdentifier("shortcut.dismiss")
            }
            .padding(10)
            .frame(maxWidth: 520)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .id(shown.id)
        }
    }
}
#endif
