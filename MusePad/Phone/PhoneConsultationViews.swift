#if os(iOS)
import SwiftUI
import UIKit

// The room's privacy cover also shields inactive app-switcher snapshots.
// Blank this separate review during screen sharing or recording.
@MainActor private enum ConsultationDisplay {
    static var captured: Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .contains { $0.screen.isCaptured }
    }
}

/// Deliberately no chat, speech, clipboard reader or permission prompt here.
/// The ordinary conversation's editor and draft never enter this view.
struct PhoneCallNoteComposer: View {
    @ObservedObject var phone: MusePhone
    let call: UUID
    @State private var captured = false
    @State private var rejected = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 10) {
            Text(cabinText("Private voice advice is unavailable. MusePad cannot isolate call audio.",
                "通話音声を隔離できないため、声での内密の相談はできません。",
                "无法隔离通话音频，不能私下进行语音咨询。", "無法隔離通話音訊，不能私下進行語音諮詢。"))
                .font(.callout)
            if !captured, !ConsultationDisplay.captured, phone.writableCall == call {
                if let token = phone.consultation.input, token.call == call {
                    SecureField(cabinText("Type a private note", "通話メモを手入力", "手动输入私密备忘", "手動輸入私人備忘"),
                                text: binding(token))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.done)
                        .privacySensitive()
                        .padding(12)
                        .background(.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 12))
                        .focused($focused)
                        .onSubmit { close(token) }
                        .accessibilityIdentifier("phone.consultation.masked")
                    if rejected { ConsultationTextWarning() }
                    Button(cabinText("Hide keyboard and keep note", "入力を閉じてメモを残す",
                                     "收起键盘并保留备忘", "收起鍵盤並保留備忘")) { close(token) }
                        .buttonStyle(.bordered)
                } else {
                    Button {
                        guard !ConsultationDisplay.captured, phone.writableCall == call,
                              let owner = phone.consultationOwner,
                              phone.consultation.begin(call, owner: owner) != nil else { return }
                        rejected = false
                        focused = true
                    } label: {
                        Label(cabinText("Write a masked note for later", "あとで相談するメモを伏せ字で入力",
                                        "输入隐藏文字备忘，稍后咨询", "輸入隱藏文字備忘，稍後諮詢"),
                              systemImage: "square.and.pencil")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("phone.consultation.begin")
                }
                Text(cabinText("Nothing is sent during the call. Afterward, open Settings → Phone → Call notes to verify and review. Notes are temporary.",
                    "通話中は送信しません。終話後に「設定 → スマートフォン → 通話メモ」で本人確認して見直せます。メモは一時保存です。",
                    "通话中不会发送。结束后，打开“设置 → 手机 → 通话备忘”验证身份并查看。备忘仅临时保留。",
                    "通話中不會傳送。結束後，打開「設定 → 手機 → 通話備忘」驗證身分並查看。備忘僅暫時保留。"))
                    .font(.footnote)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in
            captured = ConsultationDisplay.captured
            if captured { finish() }
        }
        .onDisappear { finish() }
    }

    private func binding(_ token: PhoneConsultation.Input) -> Binding<String> {
        Binding(get: {
            guard !ConsultationDisplay.captured, phone.writableCall == call else { return "" }
            return phone.consultation.maskedInput(token)
        }, set: { value in
            guard !ConsultationDisplay.captured, phone.writableCall == call else { return }
            rejected = !phone.consultation.type(value, for: token)
        })
    }

    private func finish() {
        if let input = phone.consultation.input, input.call == call { close(input) }
    }

    private func close(_ token: PhoneConsultation.Input) {
        focused = false
        phone.consultation.closeInput(token)
    }
}

private struct ConsultationTextWarning: View {
    var body: some View {
        Text(cabinText("Use shorter text without hidden control characters. The last edit was not saved.",
                       "文字数を減らし、制御文字を除いてください。直前の変更は保存されていません。",
                       "请缩短内容并移除隐藏控制字符。上次修改未保存。",
                       "請縮短內容並移除隱藏控制字元。上次修改未儲存。"))
            .foregroundStyle(.red)
    }
}

private struct ConsultationProof {
    let reader: UUID
    let owner: PhoneConsultation.Owner
    let settings: UUID
    let protection: UUID
    let usedPIN: Bool

    @MainActor func valid(_ phone: MusePhone, _ room: RoomController) -> Bool {
        guard !ConsultationDisplay.captured, room.foreground, room.settingsAllowed,
              room.accessSession == settings, room.protection.revision == protection,
              usedPIN == room.protection.configured, usedPIN == room.bus.passcodeSet,
              let route = room.overlay, room.destination(for: route) == .settings else { return false }
        return phone.canReadConsultation && phone.consultationOwner == owner &&
            phone.consultation.unlocked(reader, for: owner)
    }
}

struct PhoneConsultationScreen: View {
    @ObservedObject var phone: MusePhone
    let leave: () -> Void
    @EnvironmentObject private var room: RoomController
    @EnvironmentObject private var bus: RoomBus
    @State private var proof: ConsultationProof?
    @State private var pin = ""
    @State private var failed = false
    @State private var captured = false
    @State private var verifying: Task<Void, Never>?
    @State private var rejected = false
    @State private var deleting: UUID?

    var body: some View {
        Form {
            Section {
                Button {
                    lock()
                    leave()
                } label: {
                    Label(cabinText("Close call notes", "通話メモを閉じる", "关闭通话备忘", "關閉通話備忘"),
                          systemImage: "lock.fill")
                }
                .accessibilityIdentifier("phone.consultation.close")
            }
            if captured || ConsultationDisplay.captured {
                Text(cabinText("Stop screen sharing or recording to open call notes.",
                               "画面共有または画面収録を停止すると通話メモを開けます。",
                               "请先停止屏幕共享或录制，再打开通话备忘。", "請先停止螢幕分享或錄製，再打開通話備忘。"))
            } else if let proof, proof.valid(phone, room) {
                contents(proof)
            } else if phone.canReadConsultation {
                authentication
            } else {
                Text(cabinText("Finish all calls, then reopen Phone settings.",
                               "すべての通話を終了してから「スマートフォン」設定を開き直してください。",
                               "请结束所有通话，然后重新打开“手机”设置。", "請結束所有通話，然後重新打開「手機」設定。"))
            }
        }
        .privacySensitive()
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: room.accessSession) { _, _ in lock() }
        .onChange(of: room.foreground) { _, active in
            if !active && !room.protection.authenticatingDeviceOwner { lock() }
        }
        .onChange(of: bus.phoneBusy) { _, busy in if busy { lock() } }
        .onChange(of: phone.consultationContext) { old, next in
            if old != next && phone.consultation.sending != nil { lock() }
            else if old != next && phone.consultation.recipient != nil { phone.consultation.invalidateRecipient() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in
            captured = ConsultationDisplay.captured
            if captured { lock() }
        }
        .onDisappear { lock() }
        .alert(cabinText("Delete this note from MusePad?", "この通話メモをMusePadから削除しますか？",
                         "从 MusePad 删除此备忘？", "要從 MusePad 刪除此備忘嗎？"),
               isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { id in
            Button(cabinText("Delete", "削除", "删除", "刪除"), role: .destructive) {
                guard let proof, proof.valid(phone, room) else { return }
                phone.consultation.discard(id, reader: proof.reader)
            }
            Button(cabinText("Cancel", "キャンセル", "取消", "取消"), role: .cancel) {}
        } message: { _ in
            Text(cabinText("This cannot remove copies already sent to Muse.",
                           "Museへ送った内容は削除されません。",
                           "已发送给 Muse 的内容不会被删除。", "已傳送給 Muse 的內容不會被刪除。"))
        }
    }

    private var authentication: some View {
        Section {
            TimelineView(.periodic(from: .now, by: 1)) { clock in
                let delay = room.protection.remaining(at: clock.date)
                VStack(alignment: .leading, spacing: 12) {
                    if bus.passcodeSet {
                        SecureField(cabinText("Settings passcode", "設定用パスコード", "设置密码", "設定密碼"), text: $pin)
                            .keyboardType(.numberPad).textContentType(.password)
                            .accessibilityIdentifier("phone.consultation.pin")
                    }
                    Button(cabinText("Verify and open notes", "本人確認してメモを開く",
                                     "验证身份并打开备忘", "驗證身分並打開備忘")) { verify() }
                        .disabled(verifying != nil || (bus.passcodeSet && (!AttemptDelay.validPIN(pin) || delay > 0)))
                        .accessibilityIdentifier("phone.consultation.unlock")
                    if delay > 0 {
                        Text(cabinText("Try again in \(delay) seconds.", "\(delay)秒後にもう一度お試しください。",
                                       "请在 \(delay) 秒后重试。", "請在 \(delay) 秒後重試。"))
                    } else if failed {
                        Text(cabinText("Verification failed or was canceled. Check the passcode or iPad security settings.",
                            "本人確認が完了しませんでした。パスコードまたはiPadのセキュリティ設定を確認してください。",
                            "未完成身份验证。请检查密码或 iPad 安全设置。",
                            "未完成身分驗證。請檢查密碼或 iPad 安全設定。")).foregroundStyle(.red)
                    }
                }
            }
        } header: {
            Text(cabinText("Call notes", "通話メモ", "通话备忘", "通話備忘"))
        } footer: {
            Text(cabinText("Review in private. Notes stay in memory on this iPad and may be lost when locked or when the app closes. No voice advice or call recording.",
                "周囲に人がいない場所で確認してください。メモはこのiPadのメモリ内だけにあり、ロック時やアプリ終了時に消える場合があります。音声相談や通話録音はできません。",
                "请在私密环境中查看。备忘仅保留在此 iPad 内存中，锁定或退出 App 时可能丢失。不提供语音咨询或通话录音。",
                "請在私密環境中查看。備忘僅保留在此 iPad 記憶體中，鎖定或退出 App 時可能遺失。不提供語音諮詢或通話錄音。"))
        }
    }

    private func verify() {
        guard verifying == nil, phone.canReadConsultation, !ConsultationDisplay.captured,
              let owner = phone.consultationOwner, room.foreground, room.settingsAllowed,
              bus.passcodeSet == room.protection.configured else { return }
        let session = room.accessSession
        let usePIN = bus.passcodeSet
        let code = pin
        pin = ""
        failed = false
        verifying = Task { @MainActor in
            defer { if !Task.isCancelled { verifying = nil } }
            let verified: Bool
            if usePIN { verified = await room.protection.verify(code) == .allowed }
            else { verified = await room.verifyDeviceOwner() }
            guard !Task.isCancelled else { return }
            guard verified, !ConsultationDisplay.captured, room.accessSession == session, room.settingsAllowed,
                  usePIN == bus.passcodeSet, usePIN == room.protection.configured,
                  room.foreground, let route = room.overlay,
                  room.destination(for: route) == .settings, phone.canReadConsultation,
                  owner == phone.consultationOwner, let reader = phone.consultation.unlock(for: owner) else {
                failed = true
                return
            }
            proof = ConsultationProof(reader: reader, owner: owner, settings: session,
                                      protection: room.protection.revision, usedPIN: usePIN)
        }
    }

    private func lock() {
        verifying?.cancel()
        verifying = nil
        proof = nil
        pin = ""
        failed = false
        deleting = nil
        phone.closeConsultation()
    }

    @ViewBuilder private func contents(_ access: ConsultationProof) -> some View {
        if let pending = phone.consultation.sending {
            ProgressView(cabinText("Waiting for Muse…", "Museの応答を待っています…", "正在等待 Muse…", "正在等候 Muse…"))
            Text(verbatim: pending.recipient.label)
            Text(cabinText("Closing stops waiting. A message already sent cannot be recalled.",
                           "閉じると確認を中断します。送信済みのメッセージは取り消せません。",
                           "关闭将停止等待。已发送的消息无法撤回。", "關閉將停止等候。已傳送的訊息無法收回。"))
                .font(.footnote)
        } else if let review = phone.consultation.review {
            finalCheck(review, access: access)
        } else if let note = phone.consultation.current(access.reader) {
            Section {
                Button(cabinText("Back to notes", "メモ一覧に戻る", "返回备忘列表", "返回備忘列表")) {
                    phone.consultation.select(nil, reader: access.reader)
                }
                if note.editable {
                    TextField(cabinText("Your question", "相談したいこと", "你的问题", "你的問題"), text: Binding(
                        get: { phone.consultation.current(access.reader)?.text ?? "" },
                        set: { value in
                            guard access.valid(phone, room) else { return }
                            rejected = !phone.consultation.edit(value, note: note.id, reader: access.reader)
                        }), axis: .vertical)
                        .lineLimit(3...12)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("phone.consultation.text")
                    if rejected { ConsultationTextWarning() }
                } else {
                    Text(verbatim: note.text)
                }
            } header: {
                Text(note.created.formatted(date: .abbreviated, time: .standard))
            }
            if let result = note.result { delivery(result, recipient: note.recipient) }
            if note.editable { recipient(for: note, access: access) }
            Button(cabinText("Delete this note", "このメモを削除", "删除此备忘", "刪除此備忘"),
                   role: .destructive) { deleting = note.id }
        } else {
            let entries = phone.consultation.entries(access.reader)
            Section {
                ForEach(entries) { note in
                    Button {
                        rejected = false
                        phone.consultation.select(note.id, reader: access.reader)
                    } label: {
                        HStack {
                            Text(note.created.formatted(date: .abbreviated, time: .standard))
                            Spacer()
                            Text(note.editable ? cabinText("Draft", "下書き", "草稿", "草稿")
                                               : cabinText("Check result", "結果を確認", "查看结果", "查看結果"))
                        }
                        .frame(minHeight: 44)
                    }
                }
                Button {
                    rejected = false
                    phone.consultation.create(reader: access.reader)
                } label: {
                    Label(cabinText("Write a new question", "新たに相談を書く", "新建咨询", "新增諮詢"),
                          systemImage: "square.and.pencil")
                }
                .accessibilityIdentifier("phone.consultation.new")
            } header: {
                Text(cabinText("Choose a note", "メモを選択", "选择备忘", "選擇備忘"))
            } footer: {
                Text(cabinText("These notes are separate from your usual chat drafts.",
                               "通常のチャットの下書きとは別に扱います。",
                               "这些备忘与普通对话草稿分开保存。", "這些備忘與一般對話草稿分開儲存。"))
            }
        }
    }

    @ViewBuilder private func recipient(for note: PhoneConsultation.Note, access: ConsultationProof) -> some View {
        if phone.consultation.needsEndCheck(access.reader) {
            Section {
                Text(cabinText("MusePad cannot confirm that all calls have ended. Check your calling devices.",
                               "すべての終話を確認できません。通話に使った端末の状態をご確認ください。",
                               "无法确认所有通话均已结束。请检查通话设备。", "無法確認所有通話均已結束。請檢查通話裝置。"))
                Button(cabinText("I’ve checked that all calls have ended", "すべての通話の終了を確認しました",
                                 "我已确认所有通话均已结束", "我已確認所有通話均已結束")) {
                    guard access.valid(phone, room) else { return }
                    phone.consultation.confirmEnd(note.id, reader: access.reader)
                }
                .accessibilityIdentifier("phone.consultation.endCheck")
            }
        } else if let context = phone.consultationContext, !bus.link.sending {
            Section {
                Menu {
                    ForEach(context.destinations, id: \.id) { destination in
                        Button(destination.label) {
                            guard access.valid(phone, room), context == phone.consultationContext else { return }
                            phone.consultation.choose(destination, reader: access.reader)
                        }
                    }
                } label: {
                    Label(phone.consultation.recipient?.label ??
                            cabinText("Choose a saved chat", "保存済みの宛先を選択", "选择已有对话", "選擇已有對話"),
                          systemImage: "bubble.left.and.bubble.right")
                }
                .accessibilityIdentifier("phone.consultation.recipient")
                Button(cabinText("Review message and destination", "本文と宛先を確認", "核对正文与目标", "核對內文與目的地")) {
                    guard access.valid(phone, room), context == phone.consultationContext else { return }
                    phone.consultation.prepare(access.reader, context: context)
                }
                .disabled(rejected || phone.consultation.recipient == nil ||
                    note.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("phone.consultation.review")
            } header: {
                Text(cabinText("Send once to Muse", "Museへ今回のみ送信", "仅向 Muse 发送一次", "僅向 Muse 傳送一次"))
            }
        } else {
            Text(cabinText("The draft stays on this iPad. Check the connection, required iPhone and chat settings before sending.",
                           "メモはこのiPadに残ります。送信前に接続状態、必須のiPhone、チャット設定をご確認ください。",
                           "备忘仍在此 iPad 上。发送前请检查网络、所需 iPhone 及对话设置。",
                           "備忘仍在此 iPad 上。傳送前請檢查連線、必要的 iPhone 及對話設定。"))
        }
    }

    private func finalCheck(_ review: PhoneConsultation.Review, access: ConsultationProof) -> some View {
        Section {
            Text(verbatim: review.recipient.label).font(.headline)
            Text(verbatim: review.text).fixedSize(horizontal: false, vertical: true)
            Text(cabinText("Only this text goes to the chosen chat. Muse may keep it in server history and use it in future replies. Deleting this note cannot remove remote copies.",
                "上の本文だけを選んだチャットに送ります。Museのサーバーに履歴が残り、以後の返答に使われる場合があります。メモを削除しても送信先のコピーは消えません。",
                "仅将以上文字发送到所选对话。Muse 可能在服务器历史中保留内容并用于后续回复。删除备忘无法移除远端副本。",
                "僅將上方文字傳送至所選對話。Muse 可能在伺服器記錄中保留內容並用於日後回覆。刪除備忘無法移除遠端副本。"))
                .font(.callout)
            Button(cabinText("Send this text once", "この本文を今回のみ送信", "仅发送此文字一次", "只傳送此文字一次")) {
                phone.sendConsultation(review) { [weak phone, weak room] in
                    guard let phone, let room else { return false }
                    return access.valid(phone, room)
                }
            }
            .disabled(review.context != phone.consultationContext || bus.link.sending)
            .accessibilityIdentifier("phone.consultation.send")
            Button(cabinText("Back without sending", "送信せずに戻る", "返回，不发送", "返回，不傳送"), role: .cancel) {
                phone.consultation.cancelReview()
            }
        } header: {
            Text(cabinText("Review destination and full text", "宛先と全文を確認", "核对目标与全文", "核對目的地與全文"))
        }
    }

    private func delivery(_ result: LinkConsultationOutcome, recipient: LinkDestination?) -> some View {
        Section {
            if let recipient { Text(verbatim: recipient.label).font(.headline) }
            switch result {
            case .notSent:
                Text(cabinText("Not sent. Check access and review the message again.",
                    "未送信です。許可を確認し、本文を再確認してください。",
                    "未发送。请检查权限后重新核对。", "未傳送。請檢查權限後重新核對。"))
            case .unconfirmed:
                Text(cabinText("Delivery unconfirmed. Check the chosen chat. This note will not be resent.",
                    "送達を確認できません。宛先のチャットを確認してください。このメモは再送しません。",
                    "未能确认送达。请查看所选对话。此备忘不会重发。",
                    "無法確認送達。請查看所選對話。此備忘不會重傳。"))
            case .accepted(let reply):
                if let reply {
                    Text(cabinText("Sent · Reply from Muse", "送信済み・Museからの返信",
                                   "已发送 · Muse 的回复", "已傳送 · Muse 的回覆")).font(.headline)
                    Text(verbatim: reply)
                } else {
                    Text(cabinText("Sent. Check the chosen chat for a reply.",
                                   "送信済みです。返信は宛先のチャットで確認してください。",
                                   "已发送。请在所选对话中查看回复。", "已傳送。請在所選對話中查看回覆。"))
                }
            }
        }
    }
}
#endif
