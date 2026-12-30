#if os(iOS)
import SwiftUI
import Combine

struct AccessGate: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    @State private var input = ""
    @State private var warning: String?
    @State private var waiting = false
    @FocusState private var focused: Bool

    var body: some View {
        let target = room.unlockTarget
        TimelineView(.periodic(from: .now, by: 1)) { clock in
            let delay = room.protection.remaining(at: clock.date)
            Form {
                Section {
                    Label(cabinText("Enter your settings passcode", "設定のパスコードを入力してください", "请输入设置密码", "請輸入設定密碼"),
                          systemImage: "lock.shield")
                        .font(.headline)
                    SecureField(cabinText("Passcode", "パスコード", "密码", "密碼"), text: $input)
                        .keyboardType(.numberPad)
                        .textContentType(.password)
                        .focused($focused)
                        .onSubmit { verify(target) }
                        .accessibilityIdentifier("access.input")
                    Button(cabinText("Unlock", "ロック解除", "解锁", "解鎖")) { verify(target) }
                        .disabled(target == nil || !AttemptDelay.validPIN(input) || waiting || delay > 0)
                        .accessibilityIdentifier("access.verify")
                } footer: {
                    if delay > 0 {
                        Text(cabinText("Try again in \(delay) seconds.", "\(delay)秒後にもう一度お試しください。",
                                "请在 \(delay) 秒后重试。", "請在 \(delay) 秒後重試。"))
                    } else if let warning {
                        Text(warning).foregroundStyle(.red)
                    }
                }
                if room.overlay != .consent && !bus.media.inCall {
                    Section {
                        Button(cabinText("Forgot passcode?", "パスコードを忘れた場合", "忘记密码？", "忘記密碼？")) {
                            guard let target, target == room.unlockTarget, target.request == nil else { return }
                            waiting = true
                            focused = false
                            Task {
                                defer { waiting = false }
                                if await room.verifyDeviceOwner(), room.acceptUnlock(target) {
                                    focused = false
                                } else {
                                    warning = cabinText("iPad owner verification is unavailable or was canceled.",
                                                        "iPadの所有者確認ができないか、キャンセルされました。",
                                                        "无法验证 iPad 所有者，或验证已取消。", "無法驗證 iPad 擁有者，或驗證已取消。")
                                }
                            }
                        }
                        .disabled(waiting)
                    } footer: {
                        Text(cabinText("Verify with this iPad to open Settings and change your passcode.",
                                       "iPadで本人確認を行うと、設定を開いてパスコードを変更できます。",
                                       "请使用这台 iPad 验证身份，以打开设置并更改密码。", "請使用這部 iPad 驗證身分，以開啟設定並更改密碼。"))
                    }
                }
            }
        }
        .navigationTitle(cabinText("Protected settings", "設定の保護", "受保护的设置", "受保護的設定"))
        .onAppear { focused = true }
        .onChange(of: room.foreground) { _, active in
            if !active { input = ""; focused = false }
        }
        .onDisappear { input = "" }
    }

    private func verify(_ target: RoomUnlockTarget?) {
        guard let target, target == room.unlockTarget, !waiting,
              AttemptDelay.validPIN(input), room.protection.remaining() == 0 else { return }
        let code = input
        input = ""
        waiting = true
        Task {
            defer { waiting = false }
            guard target == room.unlockTarget else { return }
            switch await room.protection.verify(code) {
            case .allowed:
                guard room.acceptUnlock(target) else { return }
                focused = false
            case .denied, .wait:
                warning = cabinText("Incorrect passcode.", "パスコードが違います。", "密码错误。", "密碼錯誤。")
            case .unavailable:
                warning = cabinText("Unlock this iPad and retry.", "iPadのロックを解除して再試行してください。", "请解锁这台 iPad 后重试。", "請解鎖這部 iPad 後重試。")
            }
        }
    }
}

/// Pin an edit to the same screen and the same source of authority, including
/// a phone that goes away and comes back before the next SwiftUI update.
struct RoomPasscodeAccess: Equatable {
    private enum Proof: Equatable {
        case unprotected, local, phone(UInt64, UInt64)
    }
    private let session: UUID
    private let destination: RoomOverlay
    private let revision: UUID
    private let owner: String?
    private let vault: LinkVaultAccess
    private let registered: Bool
    private let policy: UInt64
    private let proof: Proof

    @MainActor init?(_ room: RoomController) {
        let bus = room.bus
        guard room.foreground, room.resting == .awake, room.settingsAllowed, let route = room.overlay,
              !room.deciding, !bus.phoneBusy, !bus.phoneCardVisible, !bus.browserVisible,
              bus.link.removalTicket == nil else { return nil }
        destination = room.destination(for: route)
        guard destination == .settings || destination == .setup else { return nil }
        session = room.accessSession
        revision = room.protection.revision
        owner = bus.link.owner
        vault = bus.link.vaultAccess
        registered = room.registrationAvailable
        policy = bus.trainingPolicyRevision
        if !bus.passcodeSet { proof = .unprotected }
        else if room.unlocked { proof = .local }
        else { proof = .phone(bus.trainingPhoneRevision, bus.chatPermissionRevision) }
    }

    func sameRegistration(_ link: RoomLinkState) -> Bool {
        owner == link.owner && vault == link.vaultAccess && registered == link.registrationVerified &&
            link.removalTicket == nil
    }

    var keepsLocalUnlock: Bool {
        if case .phone = proof { return false }
        return true
    }
}

@MainActor final class RoomPasscodeEdit {
    enum Action { case save(String), remove }
    private let action: Action
    private let access: RoomPasscodeAccess
    private var used = false
    private var retired = false
    private var registration: AnyCancellable?

    init?(_ action: Action, shown: RoomPasscodeAccess?, in room: RoomController) {
        guard let shown, shown == RoomPasscodeAccess(room) else { return nil }
        if case .remove = action, !room.bus.passcodeSet { return nil }
        self.action = action
        access = shown
        // A lock or owner replacement can be followed by recovery within
        // a single view update. The old confirmation still has to expire.
        registration = room.bus.$link.sink { [weak self] state in
            if !shown.sameRegistration(state) { self?.retired = true }
        }
    }

    var removing: Bool {
        if case .remove = action { return true }
        return false
    }

    func commit(in room: RoomController) async throws {
        guard !used else { throw CancellationError() }
        used = true
        defer { registration = nil }
        let protection = room.protection
        let allowed: @MainActor () -> Bool = { [self] in !retired && access == RoomPasscodeAccess(room) }
        guard room.bus.passcodeSet == protection.configured, allowed() else { throw CancellationError() }
        switch action {
        case .save(let code): try await protection.set(code, whileAllowed: allowed)
        case .remove: try protection.remove(whileAllowed: allowed)
        }
        // Never unlock a new session. A completed first save still needs to
        // restrict Settings even if this screen timed out during the write.
        guard !Task.isCancelled, allowed() else {
            if protection.configured { room.bus.passcodeSet = true }
            throw CancellationError()
        }
        // A replacement leaves passcodeSet true. Retire confirmations that
        // still refer to the previous credential in this same settings sheet.
        protection.cancel()
        room.unlocked = protection.configured && access.keepsLocalUnlock
        room.bus.passcodeSet = protection.configured
    }
}

struct PasscodeEditor: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var repeated = ""
    @State private var error: String?
    @State private var working = false
    @State private var confirm = false
    @State private var review: RoomPasscodeEdit?
    @State private var pending: Task<Void, Never>?

    var body: some View {
        let shown = RoomPasscodeAccess(room)
        let removing = review?.removing == true
        Form {
            Section {
                SecureField(cabinText("4–8 digits", "4〜8桁の数字", "4 至 8 位数字", "4 至 8 位數字"), text: $code)
                    .accessibilityIdentifier("access.new")
                SecureField(cabinText("Enter again", "もう一度入力", "再次输入", "再次輸入"), text: $repeated)
                    .accessibilityIdentifier("access.repeat")
                Button(cabinText("Save passcode", "パスコードを保存", "保存密码", "儲存密碼")) {
                    guard AttemptDelay.validPIN(code), code == repeated else {
                        error = cabinText("Enter the same 4–8 digits twice.", "同じ4〜8桁の数字を2回入力してください。",
                                "请两次输入相同的 4 至 8 位数字。", "請兩次輸入相同的 4 至 8 位數字。")
                        return
                    }
                    propose(.save(code), shown: shown)
                }
                .accessibilityIdentifier("access.save")
                .disabled(working)
            } footer: {
                if let error { Text(error).foregroundStyle(.red) }
                else {
                    Text(cabinText("Five incorrect attempts lock Settings for 30 seconds. Each further failure extends the wait.",
                                   "5回間違えると設定を30秒間ロックし、以降は間違えるたびに待ち時間が延びます。",
                                   "输错五次会将设置锁定 30 秒。之后每次输入错误都会延长等待时间。", "輸錯五次會將設定鎖定 30 秒。之後每次輸入錯誤都會延長等候時間。"))
                }
            }
            .keyboardType(.numberPad)
            .textContentType(.newPassword)
            if bus.passcodeSet {
                Button(cabinText("Remove passcode", "パスコードを削除", "移除密码", "移除密碼"), role: .destructive) {
                    propose(.remove, shown: shown)
                }.disabled(working).accessibilityIdentifier("access.remove")
            }
        }
        .navigationTitle(cabinText("Settings passcode", "設定のパスコード", "设置密码", "設定密碼"))
        .alert(removing ? cabinText("Allow anyone to change settings?", "誰でも設定を変更できるようにしますか？", "允许任何人更改设置吗？", "允許任何人更改設定嗎？")
                        : cabinText("Change your passcode?", "パスコードを変更しますか？", "要更改密码吗？", "要更改密碼嗎？"), isPresented: $confirm, presenting: review) { edit in
            Button(cabinText("Cancel", "キャンセル", "取消", "取消"), role: .cancel) { review = nil }
            Button(removing ? cabinText("Remove", "削除", "移除", "移除") : cabinText("Change", "変更", "更改", "更改"),
                   role: removing ? .destructive : nil) { review = nil; commit(edit) }
        }
        .onChange(of: shown) { _, _ in clearEdit() }
        .onDisappear { clearEdit() }
    }

    private func clearEdit() {
        pending?.cancel()
        review = nil
        confirm = false
        code = ""
        repeated = ""
        error = nil
    }

    private func propose(_ action: RoomPasscodeEdit.Action, shown: RoomPasscodeAccess?) {
        guard !working, let edit = RoomPasscodeEdit(action, shown: shown, in: room) else { return }
        if bus.passcodeSet {
            review = edit
            confirm = true
        } else { commit(edit) }
    }

    private func commit(_ edit: RoomPasscodeEdit) {
        guard !working else { return }
        working = true
        pending = Task {
            defer { working = false }
            do {
                try await edit.commit(in: room)
                room.sync()
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                self.error = cabinText("Couldn’t change this passcode. Check the device lock and retry.",
                                  "パスコードを変更できませんでした。端末のロック状態を確認してください。", "无法更改密码。请检查设备锁定状态后重试。", "無法更改密碼。請檢查裝置鎖定狀態後重試。")
            }
        }
    }
}
#endif
