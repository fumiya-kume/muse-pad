#if os(iOS)
import SwiftUI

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
                    Label(cabinText("Enter your settings passcode", "設定のパスコードを入力してください"),
                          systemImage: "lock.shield")
                        .font(.headline)
                    SecureField(cabinText("Passcode", "パスコード"), text: $input)
                        .keyboardType(.numberPad)
                        .textContentType(.password)
                        .focused($focused)
                        .onSubmit { verify(target) }
                        .accessibilityIdentifier("access.input")
                    Button(cabinText("Unlock", "ロック解除")) { verify(target) }
                        .disabled(target == nil || !AttemptDelay.validPIN(input) || waiting || delay > 0)
                        .accessibilityIdentifier("access.verify")
                } footer: {
                    if delay > 0 {
                        Text(cabinText("Try again in \(delay) seconds.", "\(delay)秒後にもう一度お試しください。"))
                    } else if let warning {
                        Text(warning).foregroundStyle(.red)
                    }
                }
                if room.overlay != .consent && !bus.media.inCall {
                    Section {
                        Button(cabinText("Forgot passcode?", "パスコードを忘れた場合")) {
                            guard let target, target == room.unlockTarget, target.request == nil else { return }
                            waiting = true
                            focused = false
                            Task {
                                defer { waiting = false }
                                if await room.verifyDeviceOwner(), room.acceptUnlock(target) {
                                    focused = false
                                } else {
                                    warning = cabinText("iPad owner verification is unavailable or was canceled.",
                                                        "iPadの所有者確認ができないか、キャンセルされました。")
                                }
                            }
                        }
                        .disabled(waiting)
                    } footer: {
                        Text(cabinText("Verify with this iPad to open Settings and change your passcode.",
                                       "iPadで本人確認を行うと、設定を開いてパスコードを変更できます。"))
                    }
                }
            }
        }
        .navigationTitle(cabinText("Protected settings", "設定の保護"))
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
                warning = cabinText("Incorrect passcode.", "パスコードが違います。")
            case .unavailable:
                warning = cabinText("Unlock this iPad and retry.", "iPadのロックを解除して再試行してください。")
            }
        }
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
    @State private var removing = false
    @State private var pending: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                SecureField(cabinText("4–8 digits", "4〜8桁の数字"), text: $code)
                    .accessibilityIdentifier("access.new")
                SecureField(cabinText("Enter again", "もう一度入力"), text: $repeated)
                    .accessibilityIdentifier("access.repeat")
                Button(cabinText("Save passcode", "パスコードを保存")) {
                    guard AttemptDelay.validPIN(code), code == repeated else {
                        error = cabinText("Enter the same 4–8 digits twice.", "同じ4〜8桁の数字を2回入力してください。")
                        return
                    }
                    removing = false
                    if bus.passcodeSet { confirm = true }
                    else { commit() }
                }
                .accessibilityIdentifier("access.save")
                .disabled(working)
            } footer: {
                if let error { Text(error).foregroundStyle(.red) }
                else {
                    Text(cabinText("Five incorrect attempts lock Settings for 30 seconds. Each further failure extends the wait.",
                                   "5回間違えると設定を30秒間ロックし、以降は間違えるたびに待ち時間が延びます。"))
                }
            }
            .keyboardType(.numberPad)
            .textContentType(.newPassword)
            if bus.passcodeSet {
                Button(cabinText("Remove passcode", "パスコードを削除"), role: .destructive) {
                    removing = true
                    confirm = true
                }.disabled(working).accessibilityIdentifier("access.remove")
            }
        }
        .navigationTitle(cabinText("Settings passcode", "設定のパスコード"))
        .alert(removing ? cabinText("Allow anyone to change settings?", "誰でも設定を変更できるようにしますか？")
                        : cabinText("Change your passcode?", "パスコードを変更しますか？"), isPresented: $confirm) {
            Button(cabinText("Cancel", "キャンセル"), role: .cancel) {}
            Button(removing ? cabinText("Remove", "削除") : cabinText("Change", "変更"),
                   role: removing ? .destructive : nil) { commit() }
        }
        .onDisappear {
            pending?.cancel()
            code = ""
            repeated = ""
        }
    }

    private func commit() {
        guard !working, room.foreground, room.settingsAllowed else { return }
        working = true
        let session = room.accessSession
        pending = Task {
            defer { working = false }
            guard !Task.isCancelled, room.foreground, room.settingsAllowed, session == room.accessSession else { return }
            do {
                if removing { try room.protection.remove() }
                else { try await room.protection.set(code) }
                room.unlocked = true
                bus.passcodeSet = room.protection.configured
                room.sync()
                dismiss()
            } catch {
                self.error = cabinText("Couldn’t change this passcode. Check the device lock and retry.",
                                  "パスコードを変更できませんでした。端末のロック状態を確認してください。")
            }
        }
    }
}
#endif
