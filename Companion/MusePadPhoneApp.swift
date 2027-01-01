#if os(iOS)
import CoreBluetooth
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

                if !beacon.dialStatus.isEmpty { Text(beacon.dialStatus) }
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
                    if beacon.needsSettings {
                        Button(cabinText("Open iPhone Settings", "iPhoneの設定を開く", "打开 iPhone 设置", "開啟 iPhone 設定")) {
                            guard phase == .active, beacon.needsSettings, CBManager.authorization == .denied,
                                  let url = URL(string: UIApplication.openSettingsURLString) else { return }
                            openURL(url)
                        }.frame(minHeight: 44)
                    }
                } footer: {
                    Text(cabinText(
                        "Pairing verifies proximity. It cannot tell who is holding this phone. Pairing alone shares no contacts, notifications, calls, audio or playback. To choose a number on this iPhone, start in the iPad’s Phone settings and confirm on both screens.",
                        "登録で確認するのは端末の近さです。持ち主の本人確認はできません。登録だけでは連絡先、通知、通話、音声、再生情報を共有しません。このiPhoneで番号を1件選ぶにはiPadの「スマートフォン」設定で開始し、両画面で確認します。",
                        "配对可确认设备是否在附近，无法确认谁拿着手机。仅配对不会共享联系人、通知、通话、音频或播放信息。要在这台 iPhone 上选择一个号码，请在 iPad 的“手机”设置中发起并在两端确认。",
                        "配對可確認裝置是否在附近，無法確認誰拿著手機。只配對不會分享聯絡人、通知、通話、音訊或播放資訊。若要在這部 iPhone 上選擇一個號碼，請在 iPad 的「手機」設定中發起並在兩端確認。"))
                }
                if beacon.live, let request = beacon.callConsent.respondingScope {
                    CallActivityChoice(beacon: beacon, request: request).id(request)
                    if beacon.callConsent.approved, let counts = beacon.callConsent.countScope,
                       beacon.callConsent.countsApproved || beacon.callConsent.countsWithdrawn ||
                       beacon.callConsent.question?.id == counts {
                        CallCountChoice(beacon: beacon, request: counts).id(counts)
                    }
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
                            PhoneNoteComposer(beacon: beacon, editor: beacon.input.id)
                                .id(beacon.input.id)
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
        .fullScreenCover(isPresented: Binding(get: {
            beacon.dial.id != nil && phase == .active
        }, set: { _ in })) {
            if let id = beacon.dial.id {
                PhoneDialConfirmation(beacon: beacon, request: id).id(id)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            beacon.resetDial()
        }
        .onChange(of: phase, initial: true) { _, current in
            if current != .active { removing = false }
            beacon.change(current)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            beacon.change(.background)
        }
    }
}

private struct CallPermissionProgress: View {
    var body: some View {
        ProgressView(cabinText("Checking that the iPad is still waiting…", "iPadで依頼が有効か確認中…",
                               "正在确认 iPad 上的请求是否仍有效…", "正在確認 iPad 上的要求是否仍有效…"))
            .accessibilityIdentifier("phone.permission.checking")
    }
}

private struct CallCountChoice: View {
    @ObservedObject var beacon: PhoneBeacon
    let request: UUID

    var body: some View {
        Section {
            if beacon.callConsent.countsApproved {
                Label(cabinText("Sharing counts for this connection", "この接続中だけ件数を共有中",
                                "仅此次连接共享数量", "只在本次連線分享數量"), systemImage: "number")
                Text(cabinText(
                    "Stopping here while the iPad reads counts may disconnect MusePad. If audio stays paused, check that all calls have ended, then release the pause on the iPad. Sharing after reconnection needs approval on both devices.",
                    "iPadが件数を読み取る途中で共有を止めると、接続が切れることがあります。音声が一時停止したままなら、すべての通話の終了を確認し、iPadで一時停止を解除してください。再接続後の共有には両端末で再度許可が必要です。",
                    "iPad 读取通话数量时，若在此停止共享，连接可能会断开。若音频仍暂停，请确认所有通话已结束，再在 iPad 上解除暂停。重新连接后，需在两台设备上重新授权才能共享。",
                    "iPad 讀取通話數量時，若在此停止分享，連線可能會中斷。若音訊仍暫停，請確認所有通話已結束，再於 iPad 上解除暫停。重新連線後，需在兩部裝置上重新授權才能分享。"))
                    .font(.callout)
                Button(cabinText("Stop sharing counts", "件数の共有を停止",
                                 "停止共享数量", "停止分享數量"), role: .destructive) {
                    beacon.stopCallCounts(request)
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("phone.counts.stop")
            } else if beacon.callConsent.countsWithdrawn {
                Text(cabinText("Counts are off.", "件数は共有していません。", "未共享数量。", "未分享數量。"))
            } else {
                Text(cabinText(
                    "The paired iPad requests counts of incoming, connected, held and outgoing calls detected on this iPhone, including zero. Anyone nearby may see them on the iPad.",
                    "登録したiPadが、このiPhoneで検知した着信中・通話中・保留中・発信中の件数を求めています。0件も伝えます。iPadの周囲の人にも表示が見えます。",
                    "配对的 iPad 请求获取此 iPhone 检测到的来电、通话中、保留中和拨号中的数量，包括零。iPad 旁的人也可能看到。",
                    "配對的 iPad 要求取得此 iPhone 偵測到的來電、通話中、保留中和撥號中的數量，包括零。iPad 旁的人也可能看見。"))
                Text(CompanionCallQuestion.guidance()).font(.callout)
                if beacon.callConsent.checking {
                    CallPermissionProgress()
                } else {
                    Button(cabinText("Share counts for this connection only", "この接続中だけ件数を共有",
                                     "仅此次连接共享数量", "只在本次連線分享數量")) {
                        beacon.allowCallCounts(request)
                    }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("phone.counts.allow")
                }
                Button(cabinText("Don’t share counts", "件数を共有しない",
                                 "不共享数量", "不分享數量")) {
                    beacon.stopCallCounts(request)
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("phone.counts.decline")
            }
        } header: {
            Text(cabinText("Call counts", "通話の件数", "通话数量", "通話數量"))
        } footer: {
            Text(cabinText(
                "Counts are for temporary display only. They never control calls or audio. They contain no names, phone numbers, call IDs, times, audio or history. You can stop sharing counts on either device.",
                "件数は一時表示専用で、通話や音声の操作には使いません。名前・電話番号・通話ID・時刻・音声・履歴は含みません。どちらの端末からでも件数の共有を停止できます。",
                "数量仅供临时显示，不控制通话或音频。不会共享姓名、电话号码、通话标识、时间、音频或历史记录。可在任一设备上停止共享数量。",
                "數量僅供暫時顯示，不控制通話或音訊。不會分享姓名、電話號碼、通話識別碼、時間、音訊或歷史記錄。可在任一裝置上停止分享數量。"))
        }
    }
}

private struct CallActivityChoice: View {
    @ObservedObject var beacon: PhoneBeacon
    let request: UUID

    var body: some View {
        Section {
            Text(cabinText(
                "This permission shares only whether this iPhone detects a call so the paired iPad can pause MusePad audio. Anyone nearby may see the pause. Call counts require separate permission on both devices. No caller details, history or audio are sent. If a call interrupts an invitation, Muse is told why.",
                "通話中にMusePadの音声を止めるため、この許可では通話の有無だけを登録したiPadに伝えます。iPadの周囲からも停止表示が見えます。件数の共有には両端末で別の許可が必要です。相手の情報、履歴、音声は送りません。招待が中断された場合は、通話による中断とMuseに伝えます。",
                "此权限仅分享这台 iPhone 当前是否检测到通话，以便配对的 iPad 暂停 MusePad 音频。旁人也能看到暂停提示。共享数量需要在两端另行允许。不会发送对方信息、通话记录或音频。如果通话打断了邀请，Muse 会收到中断原因。",
                "此權限只分享這部 iPhone 目前有無偵測到通話，讓配對的 iPad 暫停 MusePad 音訊。旁人也能看見暫停提示。分享數量需要在兩端另行允許。不會傳送對方資訊、通話記錄或音訊。若通話中斷邀請，Muse 會收到中斷原因。"))
            if beacon.callConsent.approved {
                Label(cabinText("Sharing for this connection", "この接続中だけ共有中",
                                "正在为本次连接共享", "正在為本次連線分享"), systemImage: "phone.fill")
                Button(cabinText("Stop sharing call activity", "通話状況の共有を停止",
                                 "停止共享通话状态", "停止分享通話狀態"), role: .destructive) {
                    beacon.stopCallActivity(request)
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("phone.activity.stop")
            } else if beacon.callConsent.question?.id == request {
                Text(CompanionCallQuestion.guidance()).font(.callout)
                if beacon.callConsent.checking {
                    CallPermissionProgress()
                } else {
                    Button(cabinText("Allow for this connection only", "この接続中だけ許可",
                                     "仅允许本次连接", "只允許本次連線")) {
                        beacon.allowCallActivity(request)
                    }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("phone.activity.allow")
                }
                Button(cabinText("Don’t share call activity", "通話状況を共有しない",
                                 "不共享通话状态", "不分享通話狀態")) {
                    beacon.stopCallActivity(request)
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("phone.activity.decline")
            }
        } header: {
            Text(cabinText("Pause iPad audio for calls", "通話中にiPadの音声を停止",
                           "通话时暂停 iPad 音频", "通話時暫停 iPad 音訊"))
        } footer: {
            Text(cabinText(
                "Both apps must stay open. Some calls may go undetected. If sharing stops during a pause, check the call and resume on the iPad.",
                "両方のアプリを開いてください。検知できない通話もあります。音声の停止中に共有が途切れたら、通話を確認してiPadで一時停止を解除してください。",
                "两端应用都须保持打开。部分通话可能无法检测到。若暂停期间共享中断，请检查通话后在 iPad 上解除暂停。",
                "兩端 App 都須保持開啟。部分通話可能無法偵測。若暫停期間分享中斷，請檢查通話後在 iPad 上解除暫停。"))
        }
    }
}
#endif
