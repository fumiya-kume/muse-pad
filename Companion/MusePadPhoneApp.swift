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
                    Label(beacon.status.isEmpty ? cabinText("Ready to start", "開始できます", "可以开始", "可以開始") : beacon.status,
                          systemImage: beacon.live ? "checkmark.shield.fill" : "ipad.and.iphone")
                        .font(.headline)
                    if let saved = beacon.identity {
                        LabeledContent(cabinText("Pair ID", "登録ID", "配对 ID", "配對 ID"), value: saved.label)
                    }
                    if let seen = beacon.lastSeen {
                        LabeledContent(cabinText("Last confirmed", "最終確認", "上次确认", "上次確認")) {
                            Text(seen, format: .dateTime.month().day().hour().minute().second())
                        }
                    }
                    if beacon.running && !beacon.live {
                        LabeledContent(cabinText("Session", "セッション", "配对会话", "配對工作階段"), value: beacon.sessionName)
                        if let deadline = beacon.deadline {
                            LabeledContent(cabinText("Time left", "残り時間", "剩余时间", "剩餘時間")) {
                                Text(timerInterval: deadline.addingTimeInterval(-120)...deadline, countsDown: true).monospacedDigit()
                            }
                        }
                    }
                } header: {
                    Text(cabinText("Nearby iPad", "近くのiPad", "附近的 iPad", "附近的 iPad"))
                } footer: {
                    Text(cabinText("Open MusePad on your iPad, then Settings → Phone. Use this helper over Bluetooth only in a private place. Both apps must remain open and unlocked. Stopping can end a Muse conversation that requires this iPhone.",
                                   "iPadのMusePadで「設定」→「スマートフォン」を開きます。周囲に人がいない場所でBluetoothを使ってください。両端末のアプリを開き、ロックしないでください。停止すると、このiPhoneが必要なMuseとの会話が終了する場合があります。",
                              "打开 iPad 上的 MusePad，前往“设置” → “手机”。请仅在私密场所通过蓝牙使用本助手。两台设备均须保持解锁，两个应用均须保持打开。停止后，要求此 iPhone 在附近的 Muse 对话可能会结束。", "開啟 iPad 上的 MusePad，前往「設定」 → 「手機」。請僅在私人場所透過藍牙使用本助手。兩部裝置都必須保持解鎖，兩個 App 都必須保持開啟。停止後，要求此 iPhone 在附近的 Muse 對話可能會結束。"))
                }

                if let code = beacon.comparison {
                    Section {
                        Text(code).font(.title3.monospaced().bold()).textSelection(.disabled)
                        if !beacon.accepted {
                            Button(cabinText("Codes match · trust this iPad", "一致を確認してこのiPadを登録",
                                   "代码一致，信任这台 iPad", "代碼相符，信任這部 iPad")) {
                                beacon.confirm(code)
                            }.frame(minHeight: 44)
                        }
                        Button(cabinText("Mismatch · stop", "一致しない・停止", "代码不符，停止", "代碼不符，停止"), role: .destructive) {
                            beacon.stop()
                        }.frame(minHeight: 44)
                    } header: { Text(cabinText("Compare on both displays", "両方の画面で照合", "请对照两个屏幕", "請比對兩個螢幕")) }
                }

                Section {
                    if beacon.running {
                        Button(cabinText("Disconnect and stop", "接続を切って停止", "断开连接并停止", "中斷連線並停止"), role: .destructive) {
                            beacon.stop()
                            text = ""
                        }.frame(minHeight: 44)
                    } else if !beacon.storageLocked {
                        Button(beacon.identity == nil ? cabinText("Start pairing", "登録を開始", "开始配对", "開始配對") :
                                   cabinText("Allow presence now", "今だけ在席確認を許可", "现在允许确认在附近", "現在允許確認在附近")) { beacon.start() }
                            .frame(minHeight: 44)
                    }
                    if beacon.identity != nil || beacon.storageLocked {
                        Button(cabinText("Remove iPad", "iPadの登録を解除", "移除 iPad", "移除 iPad"), role: .destructive) {
                            removing = true
                        }.frame(minHeight: 44)
                    }
                    Button(cabinText("Open iPhone Settings", "iPhoneの設定を開く", "打开 iPhone 设置", "開啟 iPhone 設定")) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }.frame(minHeight: 44)
                } footer: {
                    Text(cabinText("Pairing allows the two devices to verify proximity. It does not share contacts, notifications, calls, audio or playback. It cannot verify who is holding the phone.",
                                   "登録した端末同士が近くにあるかを確認します。連絡先、通知、通話、音声、再生情報は共有されません。端末を持つ人の本人確認はできません。",
                              "配对后，两台设备可以确认彼此在附近。配对不会分享联系人、通知、通话、音频或播放内容，也无法确认谁拿着手机。", "配對後，兩部裝置可以確認彼此在附近。配對不會分享聯絡人、通知、通話、音訊或播放內容，也無法確認誰拿著手機。"))
                }
                if beacon.live || beacon.canQueue {
                    Section {
                        if beacon.canQueue {
                            Text(cabinText("Queued notes stay in memory. They are sent only after the same iPad reconnects and confirms permission. Stopping or leaving this app clears them.",
                                           "保留中のメモはメモリ内だけに置きます。同じiPadへ再接続して受信許可を確認してから送ります。停止するか、このアプリを離れると消えます。",
                                           "待发送的备忘只保存在内存中。同一台 iPad 重新连接并确认接收权限后才会发送。停止或离开应用会清空队列。",
                                           "待傳送的備忘只保存在記憶體中。同一部 iPad 重新連線並確認接收權限後才會傳送。停止或離開 App 會清空佇列。"))
                        }
                        if beacon.allowsNotes || beacon.canQueue {
                            TextField(cabinText("Short note", "短いメモ", "简短备忘录", "簡短備忘錄"), text: $text, axis: .vertical)
                                .lineLimit(1...5).privacySensitive()
                            if !text.isEmpty && beacon.draft(text) == nil {
                                Text(cabinText("Use a shorter, single-line note.", "1行の短いメモにしてください。",
                                   "请缩短备忘录，并只用一行。", "請縮短備忘錄，並只用一行。"))
                            }
                            Button(beacon.canQueue
                                   ? cabinText("Queue for reconnection", "再接続したら送る", "重新连接后发送", "重新連線後傳送")
                                   : cabinText("Send this note to the iPad", "このメモをiPadに送信",
                                   "将此备忘录发送到 iPad", "將此備忘錄傳送至 iPad")) {
                                if beacon.send(text) { text = "" }
                            }
                            .frame(minHeight: 44)
                            .disabled(!beacon.maySend || beacon.draft(text) == nil)
                        } else {
                            Text(cabinText("To receive notes, enable notes from this iPhone on the iPad.",
                                           "メモを送るには、iPadでこのiPhoneのメモの受信を許可してください。",
                                   "要接收备忘录，请在 iPad 上允许接收这台 iPhone 的备忘录。", "如要接收備忘錄，請在 iPad 上允許接收這部 iPhone 的備忘錄。"))
                        }
                        ForEach(beacon.outbox.notes) { note in
                            HStack {
                                Text(verbatim: note.text).lineLimit(2).privacySensitive()
                                Spacer()
                                Button(cabinText("Remove", "削除", "删除", "刪除"), role: .destructive) {
                                    beacon.removeQueued(note.id)
                                }
                                .buttonStyle(.borderless)
                                .frame(minHeight: 44)
                                .disabled(beacon.pending?.id == note.id)
                            }
                        }
                        if beacon.lastReceipt != nil {
                            Button(cabinText("Hide last card", "最後のカードを隠す", "隐藏上一张卡片", "隱藏上一張卡片")) { beacon.withdrawCard() }
                                .frame(minHeight: 44)
                        }
                    } header: {
                        Text(cabinText("Optional note", "メモの共有・任意", "备忘录（可选）", "備忘錄（選填）"))
                    } footer: {
                        Text(cabinText("Anyone in the room may see this note. The iPad can keep it for seven days and share it with Muse if the owner permits. Avoid private details and security codes.",
                                       "メモは部屋にいる人に見えることがあります。iPadが最大7日間保存し、所有者の許可でMuseと共有できます。個人情報や認証コードは含めないでください。",
                                  "房间内的任何人都可能看到此备忘录。iPad 可保存最多 7 天，经所有者允许后可分享给 Muse。请勿包含隐私信息和安全码。", "房間內的任何人都可能看到此備忘錄。iPad 可保留最多 7 天，經擁有者允許後可與 Muse 分享。請勿包含私人資訊和安全碼。"))
                    }
                }
                if !beacon.noteStatus.isEmpty { Text(beacon.noteStatus) }
            }
            .navigationTitle("MusePad")
            .scrollDismissesKeyboard(.interactively)
            .alert(cabinText("Remove this iPad?", "このiPadの登録を解除しますか？",
                      "要移除这台 iPad 吗？", "要移除這部 iPad 嗎？"), isPresented: $removing) {
                Button(cabinText("Cancel", "キャンセル", "取消", "取消"), role: .cancel) {}
                Button(cabinText("Remove", "解除", "移除", "移除"), role: .destructive) {
                    text = ""
                    beacon.forget()
                }
            } message: {
                Text(cabinText("The iPad must pair again. Notes already delivered may remain there.",
                               "再度使うには登録が必要です。送信済みのメモはiPadに残る場合があります。",
                          "iPad 需要重新配对。已送达的备忘录可能仍会保存在那里。", "iPad 需要重新配對。已送達的備忘錄可能仍會儲存在該裝置。"))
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
