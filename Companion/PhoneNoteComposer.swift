#if os(iOS)
import PhotosUI
import SwiftUI

/// Photo and paste actions only open a local review. The existing send
/// action below is the only way to submit or queue the edited draft.
struct PhoneNoteComposer: View {
    @ObservedObject var beacon: PhoneBeacon
    let editor: UUID
    @State private var photo: PhotosPickerItem?

    private var text: Binding<String> {
        Binding(get: { beacon.input.id == editor ? beacon.input.draft : "" },
                set: { newText in beacon.edit(editor) { $0.edit(newText) } })
    }

    var body: some View {
        let input = beacon.input
        let queued = beacon.canQueue
        let reviewID = input.review?.id
        if input.id == editor {
            VStack(alignment: .leading, spacing: 12) {
                if input.reading != nil {
                    ProgressView(cabinText("Reading text on this iPhone…", "このiPhoneで文字を認識中…",
                                           "正在这台 iPhone 上识别文字…", "正在這部 iPhone 上辨識文字…"))
                    Button(cabinText("Cancel", "キャンセル", "取消", "取消")) {
                        beacon.cancelImage(editor)
                    }.frame(minHeight: 44)
                } else {
                    imports
                }
                TextField(cabinText("Short note", "短いメモ", "简短备忘录", "簡短備忘錄"),
                          text: text, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...6)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .disabled(!input.editing)
                    .accessibilityIdentifier("phone.note.draft")
                if let problem = input.problem {
                    Text(problem.explanation).font(.callout)
                    Button(cabinText("Continue editing", "編集に戻る", "继续编辑", "繼續編輯")) {
                        beacon.edit(editor) { $0.dismissProblem() }
                    }.frame(minHeight: 44)
                }
                if input.editing && !input.draft.isEmpty {
                    if input.multiline {
                        Button(cabinText("Choose lines from this draft", "下書きから使う行を選ぶ",
                                         "从草稿中选择行", "從草稿中選擇行")) {
                            beacon.edit(editor) { $0.reviewDraft() }
                        }.frame(minHeight: 44)
                    } else if input.problem == nil && beacon.draft == nil {
                        Text(cabinText("Use a shorter line of plain text. Some symbols take extra space.",
                                       "記号によっては容量を多く使います。短い1行の文章にしてください。",
                                       "请改用较短的单行纯文本。部分符号会占用更多空间。",
                                       "請改用較短的單行純文字。部分符號會佔用更多空間。")).font(.callout)
                    }
                    Button(cabinText("Clear draft", "下書きを消去", "清除草稿", "清除草稿"), role: .destructive) {
                        beacon.clearDraft(editor)
                    }.frame(minHeight: 44)
                }
                Button {
                    beacon.send(editor, queue: queued)
                } label: {
                    Text(queued
                         ? cabinText("Queue for reconnection", "再接続したら送る", "重新连接后发送", "重新連線後傳送")
                         : cabinText("Send this note to the iPad", "このメモをiPadに送信",
                                     "将此备忘录发送到 iPad", "將此備忘錄傳送至 iPad"))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!beacon.maySend || beacon.draft == nil)
                .accessibilityIdentifier("phone.note.send")
            }
            .buttonStyle(.borderless)
            .privacySensitive()
            .sheet(isPresented: Binding(
                get: { beacon.input.id == editor && beacon.input.review != nil },
                set: { open in
                    if !open, let reviewID { beacon.edit(editor) { $0.dismiss(reviewID) } }
                }
            )) {
                NoteLineReview(beacon: beacon, editor: editor)
            }
        }
    }

    private var imports: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(cabinText(
                "Choose one photo or paste text, then select the lines to use. MusePad reads the image on this iPhone and never saves or sends it. Check the draft for mistakes and private details.",
                "写真1枚または貼り付けた文章から、使う行を選べます。MusePadはこのiPhoneで文字を認識し、画像を保存・送信しません。下書きに誤りや個人情報がないか確認してください。",
                "选择一张照片或粘贴文字，再选择要使用的行。MusePad 在这台 iPhone 上识别文字，不会保存或发送图片。请检查草稿是否有错误或隐私信息。",
                "選擇一張照片或貼上文字，再選取要使用的行。MusePad 在這部 iPhone 上辨識文字，不會儲存或傳送圖片。請檢查草稿有無錯誤或私人資訊。"))
                .font(.footnote).foregroundStyle(.secondary)
            PhotosPicker(selection: $photo, matching: .images, preferredItemEncoding: .current) {
                Label(cabinText("Choose a photo", "写真を選ぶ", "选择照片", "選擇照片"), systemImage: "photo")
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("phone.note.photo")
            .onChange(of: photo, initial: false) {
                guard let selected = photo else { return }
                photo = nil
                beacon.readImage(editor) { try await NoteImage.read(selected) }
            }
            PasteButton(payloadType: String.self) { items in
                beacon.edit(editor) { $0.paste(items) }
            }
            .frame(minHeight: 44)
            .accessibilityLabel(cabinText("Paste text to choose lines", "文章を貼り付けて行を選ぶ",
                                          "粘贴文字并选择行", "貼上文字並選取行"))
            .accessibilityIdentifier("phone.note.paste")
        }
    }
}

private struct NoteLineReview: View {
    @Environment(\.scenePhase) private var phase
    @ObservedObject var beacon: PhoneBeacon
    let editor: UUID

    var body: some View {
        NavigationStack {
            if phase == .active, beacon.input.id == editor, let review = beacon.input.review {
                List {
                    Text(cabinText(
                        "Selected lines are joined in the order shown, separated by spaces. You can edit the draft before sending.",
                        "選んだ行を表示順に空白でつなぎます。送信前に下書きを編集できます。",
                        "所选行会按显示顺序用空格连接。发送前可以修改草稿。",
                        "所選的行會依顯示順序以空格連接。傳送前可編輯草稿。"))
                        .font(.callout).foregroundStyle(.secondary)
                    ForEach(review.rows.indices, id: \.self) { index in
                        Toggle(isOn: Binding(get: { review.selected.contains(index) }, set: { selected in
                            beacon.edit(editor) { $0.select(index, in: review.id, enabled: selected) }
                        })) {
                            Text(verbatim: review.rows[index]).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("phone.note.line.\(index)")
                    }
                }
                .privacySensitive()
                .navigationTitle(cabinText("Choose lines", "行を選択", "选择行", "選取行"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(cabinText("Cancel", "キャンセル", "取消", "取消")) {
                            beacon.edit(editor) { $0.dismiss(review.id) }
                        }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    Button {
                        beacon.edit(editor) { $0.apply(review.id) }
                    } label: {
                        let count = review.selected.count.formatted()
                        Text(review.source == .draft
                             ? cabinText("Keep selected lines (\(count))", "選んだ行だけ残す（\(count)行）",
                                         "仅保留所选的 \(count) 行", "只保留選取的 \(count) 行")
                             : cabinText("Add to draft (\(count))", "下書きに追加（\(count)行）",
                                         "添加到草稿（\(count) 行）", "加入草稿（\(count) 行）"))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(review.selected.isEmpty)
                    .accessibilityIdentifier("phone.note.apply")
                    .padding().background(.bar)
                }
            } else {
                Image(systemName: "lock.fill").font(.largeTitle)
            }
        }
    }
}

private extension CompanionNoteInput.Problem {
    var explanation: String {
        switch self {
        case .noText:
            return cabinText("No text found. Try another image or type a note.",
                             "文字が見つかりません。別の画像か手入力をお試しください。",
                             "未找到文字。请换一张图片或手动输入。", "找不到文字。請換一張圖片或手動輸入。")
        case .tooMuchText:
            return cabinText("Too much text. Choose a smaller section or a cropped image.",
                             "文字が多すぎます。短い範囲を選ぶか、画像を切り抜いてください。",
                             "文字过多。请选择较短的片段或裁剪图片。", "文字過多。請選取較短的片段或裁切圖片。")
        case .invalidText:
            return cabinText("The text contains unsupported characters. Type the line you want to share.",
                             "使えない文字が含まれています。共有したい行を手入力してください。",
                             "文字中有不支持的字符。请手动输入要分享的行。", "文字中有不支援的字元。請手動輸入要分享的行。")
        case .unreadableImage:
            return cabinText("Couldn’t read the image. Check that it’s available or type a note.",
                             "画像を読み取れません。画像を開けるか確認するか、手入力してください。",
                             "无法读取图片。请检查图片是否可用或手动输入。", "無法讀取圖片。請確認圖片能否開啟或手動輸入。")
        case .largeImage:
            return cabinText("Choose a smaller image or crop it first.",
                             "小さい画像を選ぶか、先に切り抜いてください。",
                             "请选择较小的图片或先裁剪。", "請選擇較小的圖片或先裁切。")
        }
    }
}
#endif
