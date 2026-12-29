#if os(iOS)
import SwiftUI
import UIKit

@main struct MusePadPhoneApp: App {
    var body: some Scene {
        WindowGroup { HelperPanel() }
    }
}

private struct HelperPanel: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @StateObject private var beacon = PhoneBeacon()
    @State private var removing = false
    @State private var text = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(beacon.status.isEmpty ? cabinText("Ready to start", "開始できます") : beacon.status,
                          systemImage: beacon.live ? "checkmark.shield.fill" : "ipad.and.iphone")
                        .font(.headline)
                    if let saved = beacon.identity {
                        LabeledContent(cabinText("Pair ID", "登録ID"), value: saved.label)
                    }
                    if let seen = beacon.lastSeen {
                        LabeledContent(cabinText("Last confirmed", "最終確認")) {
                            Text(seen, format: .dateTime.month().day().hour().minute().second())
                        }
                    }
                    if beacon.running && !beacon.live {
                        LabeledContent(cabinText("Session", "セッション"), value: beacon.sessionName)
                        if let deadline = beacon.deadline {
                            LabeledContent(cabinText("Time left", "残り時間")) {
                                Text(timerInterval: deadline.addingTimeInterval(-120)...deadline, countsDown: true).monospacedDigit()
                            }
                        }
                    }
                } header: {
                    Text(cabinText("Nearby iPad", "近くのiPad"))
                } footer: {
                    Text(cabinText("Open MusePad on your iPad, then Settings → Phone. Use this helper over Bluetooth only in a private place. Both apps must remain open and unlocked. Stopping can end a Muse conversation that requires this iPhone.",
                                   "iPadのMusePadで「設定」→「スマートフォン」を開きます。周囲に人がいない場所でBluetoothを使ってください。両端末のアプリを開き、ロックしないでください。停止すると、このiPhoneが必要なMuseとの会話が終了する場合があります。"))
                }

                if let code = beacon.comparison {
                    Section {
                        Text(code).font(.title3.monospaced().bold()).textSelection(.disabled)
                        if !beacon.accepted {
                            Button(cabinText("Codes match · trust this iPad", "一致を確認してこのiPadを登録")) {
                                beacon.confirm(code)
                            }.frame(minHeight: 44)
                        }
                        Button(cabinText("Mismatch · stop", "一致しない・停止"), role: .destructive) {
                            beacon.stop()
                        }.frame(minHeight: 44)
                    } header: { Text(cabinText("Compare on both displays", "両方の画面で照合")) }
                }

                Section {
                    if beacon.running {
                        Button(cabinText("Disconnect and stop", "接続を切って停止"), role: .destructive) {
                            beacon.stop()
                            text = ""
                        }.frame(minHeight: 44)
                    } else if !beacon.storageLocked {
                        Button(beacon.identity == nil ? cabinText("Start pairing", "登録を開始") :
                                   cabinText("Allow presence now", "今だけ在席確認を許可")) { beacon.start() }
                            .frame(minHeight: 44)
                    }
                    if beacon.identity != nil || beacon.storageLocked {
                        Button(cabinText("Remove iPad", "iPadの登録を解除"), role: .destructive) {
                            removing = true
                        }.frame(minHeight: 44)
                    }
                    Button(cabinText("Open iPhone Settings", "iPhoneの設定を開く")) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }.frame(minHeight: 44)
                } footer: {
                    Text(cabinText("Pairing allows the two devices to verify proximity. It does not share contacts, notifications, calls, audio or playback. It cannot verify who is holding the phone.",
                                   "登録した端末同士が近くにあるかを確認します。連絡先、通知、通話、音声、再生情報は共有されません。端末を持つ人の本人確認はできません。"))
                }
                if beacon.live {
                    Section {
                        if beacon.allowsNotes {
                            TextField(cabinText("Short note", "短いメモ"), text: $text, axis: .vertical)
                                .lineLimit(1...5).privacySensitive()
                            if !text.isEmpty && beacon.draft(text) == nil {
                                Text(cabinText("Use a shorter, single-line note.", "1行の短いメモにしてください。"))
                            }
                            Button(cabinText("Send this note to the iPad", "このメモをiPadに送信")) {
                                if beacon.send(text) { text = "" }
                            }
                            .frame(minHeight: 44)
                            .disabled(!beacon.maySend || beacon.draft(text) == nil)
                        } else {
                            Text(cabinText("To receive notes, enable notes from this iPhone on the iPad.",
                                           "メモを送るには、iPadでこのiPhoneのメモの受信を許可してください。"))
                        }
                        if beacon.lastReceipt != nil {
                            Button(cabinText("Hide last card", "最後のカードを隠す")) { beacon.withdrawCard() }
                                .frame(minHeight: 44)
                        }
                    } header: {
                        Text(cabinText("Optional note", "メモの共有・任意"))
                    } footer: {
                        Text(cabinText("Anyone in the room may see this note. The iPad can keep it for seven days and share it with Muse if the owner permits. Avoid private details and security codes.",
                                       "メモは部屋にいる人に見えることがあります。iPadが最大7日間保存し、所有者の許可でMuseと共有できます。個人情報や認証コードは含めないでください。"))
                    }
                }
                if !beacon.noteStatus.isEmpty { Text(beacon.noteStatus) }
            }
            .navigationTitle("MusePad")
            .scrollDismissesKeyboard(.interactively)
            .alert(cabinText("Remove this iPad?", "このiPadの登録を解除しますか？"), isPresented: $removing) {
                Button(cabinText("Cancel", "キャンセル"), role: .cancel) {}
                Button(cabinText("Remove", "解除"), role: .destructive) {
                    text = ""
                    beacon.forget()
                }
            } message: {
                Text(cabinText("The iPad must pair again. Notes already delivered may remain there.",
                               "再度使うには登録が必要です。送信済みのメモはiPadに残る場合があります。"))
            }
        }
        .tint(Color(red: 0.05, green: 0.50, blue: 0.45))
        .overlay {
            if phase != .active {
                Color(red: 0.04, green: 0.19, blue: 0.18).ignoresSafeArea()
                    .overlay { Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(.white) }
            }
        }
        .onChange(of: phase, initial: true) { _, current in
            if current != .active { text = ""; removing = false }
            beacon.change(current)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            text = ""
            beacon.change(.background)
        }
    }
}
#endif
