#if os(iOS)
import MediaPlayer
import SwiftUI

struct MusicSettings: View {
    @ObservedObject var media: MuseMedia
    @ObservedObject var deck: MusicDeck
    @EnvironmentObject private var room: RoomController
    @EnvironmentObject private var bus: RoomBus
    @State private var review: LocalMusicReview?
    @State private var picker = false
    @State private var selection: MPMediaItemCollection?
    @State private var replacing = false
    @State private var scope = UUID()
    @State private var session = UUID()
    @State private var inApp = false
    @Environment(\.openURL) private var openURL
    var body: some View {
        Form {
            MediaSaveNotice(media: media)
            Section {
                Text(cabinText("Connect the Music app on this iPad to see the current track and control playback here. Choose separately what Muse can read and change.",
                               "このiPadのミュージックと接続し、再生中の曲の表示や操作ができます。Museに許可する情報と操作は別々に選べます。",
                 "连接此 iPad 的“音乐”App 后，即可在这里查看当前曲目并控制播放。请分别选择允许 Muse 读取和更改的内容。", "連接此 iPad 的「音樂」App 後，即可在這裡查看目前的歌曲並控制播放。請分別選擇允許 Muse 讀取和更改的內容。"))
                if media.damaged {
                    Button(cabinText("Keep Music disconnected after recovery", "設定の復旧後もミュージックに接続しない",
                                     "设置恢复后仍断开音乐连接", "設定恢復後仍中斷音樂連線"), role: .destructive) {
                        deck.disconnect()
                    }
                } else if media.choices.musicConnected {
                    Toggle(cabinText("Share song and queue details with Muse", "曲と再生リストの情報をMuseに共有",
                 "与 Muse 共享歌曲和播放队列详情", "與 Muse 分享歌曲和播放佇列詳細資訊"),
                           isOn: Binding(get: { media.choices.shareMusic }, set: { value in media.edit { $0.shareMusic = value } }))
                    Toggle(cabinText("Allow Muse and voice shortcuts to control playback", "Museと音声ショートカットによる再生操作を許可",
                 "允许 Muse 和语音快捷操作控制播放", "允許 Muse 和語音快捷操作控制播放"),
                           isOn: Binding(get: { media.choices.controlMusic }, set: { value in media.edit { $0.controlMusic = value } }))
                    Button(cabinText("Choose tracks on this iPad", "このiPadの曲を選択",
                 "选择此 iPad 上的歌曲", "選擇此 iPad 上的歌曲")) {
                        choose(inApp: false)
                    }
                    .disabled(!deck.libraryPermitted || deck.preparingLocal)
                    Button(cabinText("Disconnect Music", "ミュージックの接続を解除",
                 "断开音乐连接", "中斷音樂連線"), role: .destructive) { deck.disconnect() }
                } else {
                    Button(cabinText("Connect Music", "ミュージックに接続",
                 "连接音乐", "連接音樂")) {
                        let session = room.accessSession
                        deck.connect { [weak room] in
                            guard let room, room.accessSession == session, room.foreground, room.settingsAllowed,
                                  let route = room.overlay else { return false }
                            return room.destination(for: route) == .settings
                        }
                    }.disabled(deck.ownerBusy || media.owner == nil || media.damaged)
                    if media.owner == nil { Text(cabinText("Pair Muse first.", "先にMuseを接続してください。",
                 "请先配对 Muse。", "請先配對 Muse。")) }
                }
                if let message = accessGuidance {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                }
                if deck.accessProblem != nil, !deck.libraryPermitted,
                   let url = URL(string: UIApplication.openSettingsURLString) {
                    Button(cabinText("Open iPad Settings", "iPadの設定を開く",
                                    "打开 iPad 设置", "開啟 iPad 設定")) { openURL(url) }
                }
            } header: {
                Label(cabinText("Music on iPad", "iPadのミュージック",
                 "iPad 上的音乐", "iPad 上的音樂"), systemImage: "music.note")
            } footer: {
                Text(cabinText("Connecting does not start music. MusePad can show the current song and a queue you choose here. It cannot inspect other apps’ queues or receive a phone’s Bluetooth audio. Disconnecting leaves Music playing.",
                               "接続しても再生は始まりません。現在の曲と、ここで選択した曲順を表示できます。他のアプリの再生リストの取得やスマートフォンからのBluetooth受信はできません。接続を解除してもミュージック側の再生は続きます。",
                 "连接不会开始播放。MusePad 可以显示当前歌曲和你在这里选择的队列，无法查看其他 App 的播放队列或接收手机的蓝牙音频。断开连接不会停止“音乐”App 的播放。", "連接不會開始播放。MusePad 可以顯示目前的歌曲和你在這裡選擇的佇列，無法查看其他 App 的播放佇列或接收手機的藍牙音訊。中斷連線不會停止「音樂」App 的播放。"))
            }
            if media.choices.musicConnected && !media.damaged { localSection }
            SystemVolumeControls()
        }
        .navigationTitle(cabinText("Music", "ミュージック",
                 "音乐", "音樂"))
        .sheet(isPresented: $picker, onDismiss: {
            guard !picker else { return }
            guard selection != nil, validSession else {
                cancelSelection(interrupted: !validSession)
                return
            }
            replacing = true
        }) {
            LibraryPicker { [ticket = review] picked in
                guard picker, ticket == review else { return }
                guard validSession else { cancelSelection(interrupted: true); return }
                selection = picked
                picker = false
            }
        }
        .alert(confirmationTitle, isPresented: $replacing) {
            Button(inApp ? cabinText("Play in MusePad", "MusePad内で再生", "在 MusePad 中播放", "在 MusePad 中播放")
                         : cabinText("Replace and play", "置き換えて再生", "替换并播放", "取代並播放")) { [ticket = review] in
                guard ticket == review else { return }
                confirmSelection()
            }
            Button(cabinText("Cancel", "キャンセル", "取消", "取消"), role: .cancel) { [ticket = review] in
                guard ticket == review else { return }
                cancelSelection(interrupted: false)
            }
        } message: {
            Text(confirmationMessage)
        }
        .onChange(of: media.owner) { _, _ in cancelSelection(interrupted: false) }
        .onChange(of: room.accessSession) { _, _ in cancelSelection(interrupted: true) }
        .onChange(of: media.choices.musicConnected) { _, connected in
            if !connected { cancelSelection(interrupted: false) }
        }
        .onChange(of: validSession) { _, valid in
            if review != nil && !valid { cancelSelection(interrupted: true) }
        }
        .onDisappear {
            deck.cancelConnection()
            if !picker { cancelSelection(interrupted: true) }
        }
    }

    // The last connection error can outlive a permission change in Settings.
    // Reading the status never asks for access or opens the library.
    private var accessGuidance: String? {
        let reason: String
        switch MPMediaLibrary.authorizationStatus() {
        case .notDetermined: return nil
        case .authorized: return media.choices.musicConnected ? deck.accessProblem : nil
        case .denied:
            reason = cabinText(
                "Music access is off. To connect, allow Media & Apple Music for MusePad in iPad Settings.",
                "ミュージックへのアクセスはオフです。接続するには、iPadの設定でMusePadに「メディアとApple Music」を許可してください。",
                "音乐访问权限已关闭。如需连接，请在 iPad 设置中允许 MusePad 访问“媒体与 Apple Music”。",
                "音樂取用權限已關閉。如需連接，請在 iPad 設定中允許 MusePad 取用「媒體與 Apple Music」。")
        case .restricted:
            reason = cabinText(
                "This iPad restricts Music access. Check Screen Time or ask the administrator.",
                "このiPadではミュージックへのアクセスが制限されています。スクリーンタイムの設定を確認するか、管理者にご相談ください。",
                "此 iPad 限制了音乐访问。请检查“屏幕使用时间”设置或联系管理员。",
                "此 iPad 限制了音樂取用權限。請檢查「螢幕使用時間」設定或聯絡管理員。")
        @unknown default:
            reason = cabinText("Music access is unavailable.", "ミュージックにアクセスできません。",
                               "无法访问音乐。", "無法取用音樂。")
        }
        return reason + "\n" + cabinText(
            "If available, play songs in Music and choose an output in Control Center. MusePad can’t show track details, control playback or adjust music volume separately.",
            "ミュージックが使える場合は、そちらで再生し、コントロールセンターで出力先を選べます。MusePadでは曲情報の表示、再生操作、音楽だけの音量調整はできません。",
            "如果可以使用“音乐”App，请在其中播放歌曲，并在控制中心选择输出设备。MusePad 无法显示歌曲信息、控制播放或单独调节音乐音量。",
            "若可使用「音樂」App，請在其中播放歌曲，並在控制中心選擇輸出裝置。MusePad 無法顯示歌曲資訊、控制播放或單獨調整音樂音量。")
    }

    private var validSession: Bool {
        guard room.accessSession == session, media.generation == scope, room.foreground,
              room.settingsAllowed, deck.authorized else { return false }
        guard inApp else { return true }
        guard let review, bus.chatPermissionRevision == review.presence else { return false }
        return deck.reviewing(review)
    }

    private func choose(inApp: Bool) {
        guard deck.authorized, room.settingsAllowed, !deck.preparingLocal,
              !picker, !replacing, selection == nil else { return }
        if inApp {
            guard let ticket = deck.beginLocalReview() else { return }
            review = ticket
        }
        self.inApp = inApp
        selection = nil
        scope = media.generation
        session = room.accessSession
        picker = true
    }

    private func cancelSelection(interrupted: Bool) {
        if let review { deck.finishReview(review, interrupted: interrupted) }
        review = nil
        selection = nil
        replacing = false
        picker = false
        if deck.preparingLocal && media.generation == scope {
            deck.cancelPreparation(interrupted: interrupted)
        }
    }

    private func confirmSelection() {
        guard let selection, validSession else { cancelSelection(interrupted: true); return }
        defer { self.selection = nil; self.review = nil }
        if inApp {
            guard let review else { return }
            let id = session
            deck.chooseLocal(selection, review: review) { [weak room] in
                guard let room, room.accessSession == id, room.foreground, room.settingsAllowed,
                      let route = room.overlay else { return false }
                return room.destination(for: route) == .settings
            }
        } else {
            deck.replace(with: selection, owner: scope)
        }
    }

    private var confirmationTitle: String {
        inApp ? cabinText("Play these songs in MusePad?", "選んだ曲をMusePad内で再生しますか？",
                          "在 MusePad 中播放这些歌曲？", "要在 MusePad 中播放這些歌曲嗎？")
              : cabinText("Replace the Music queue?", "再生リストを置き換えますか？",
                          "替换音乐播放队列？", "要取代音樂播放佇列嗎？")
    }

    private var confirmationMessage: String {
        let count = selection?.count ?? 0
        if inApp {
            return cabinText("Play the \(count) selected songs using MusePad volume and the sharing and control permissions above. The Music queue stays unchanged.",
                "選択した\(count)曲をMusePadの音量で再生します。上の情報共有・操作許可が適用されます。ミュージック側の再生リストは変わりません。",
                "按 MusePad 音量播放选中的 \(count) 首歌曲，沿用上方的共享和控制权限。“音乐”的队列保持不变。",
                "按 MusePad 音量播放所選的 \(count) 首歌曲，沿用上方的分享和控制權限。「音樂」的佇列保持不變。")
        }
        return cabinText("Play the \(count) selected songs in the Music app.",
                         "選択した\(count)曲をミュージックで再生します。",
                         "在“音乐”App 中播放选中的 \(count) 首歌曲。", "在「音樂」App 中播放所選的 \(count) 首歌曲。")
    }

    private var localSection: some View {
        Section {
            let restriction = deck.localChoiceRestriction
            if let restriction, deck.libraryPermitted {
                Text(restriction.message()).fixedSize(horizontal: false, vertical: true)
            }
            if deck.selectionInterrupted {
                Text(LocalMusicRestriction.interruptedSelection()).fixedSize(horizontal: false, vertical: true)
            }
            if deck.preparingLocal {
                ProgressView(cabinText("Checking selected songs…", "選んだ曲を確認中…", "正在检查所选歌曲…", "正在檢查所選歌曲…"))
                Button(cabinText("Cancel", "キャンセル", "取消", "取消"), role: .cancel) {
                    deck.cancelPreparation(interrupted: false)
                }
            } else {
                Button(cabinText("Choose songs to play in MusePad", "MusePad内で再生する曲を選択",
                                 "选择在 MusePad 中播放的歌曲", "選擇在 MusePad 中播放的歌曲")) {
                    choose(inApp: true)
                }
                .disabled(restriction != nil)
                .accessibilityIdentifier("music.chooseLocal")
            }
            if deck.usesLocal {
                Text(cabinText("Current player · MusePad", "現在の再生元・MusePad",
                               "当前播放器 · MusePad", "目前的播放器 · MusePad"))
                if deck.needsLocalTouch {
                    Text(LocalMusicRestriction.manualResume()).fixedSize(horizontal: false, vertical: true)
                }
                Button(cabinText("Stop in MusePad and show Music", "MusePad内の再生を終了し、ミュージックを表示",
                                 "停止 MusePad 播放并显示“音乐”", "停止 MusePad 播放並顯示「音樂」")) {
                    deck.showMusicApp(owner: media.generation)
                }
                .disabled(deck.localReturnRestriction != nil)
                .accessibilityIdentifier("music.returnToSystem")
                Text(cabinText("When you return to Music, MusePad can see only the current song. Choose a list again to use numbered tracks.",
                               "ミュージックに戻ると、MusePadで確認できるのは現在の曲のみです。曲番号を使うにはリストを選び直してください。",
                               "切回“音乐”后，MusePad 只能看到当前歌曲。若要按编号选曲，请重新选择播放列表。",
                               "切回「音樂」後，MusePad 只能看到目前的歌曲。若要按編號選曲，請重新選擇播放清單。"))
                    .font(.footnote)
            }
        } header: {
            Label(cabinText("Play in MusePad", "MusePad内で再生", "在 MusePad 中播放", "在 MusePad 中播放"),
                  systemImage: "music.note.list")
        } footer: {
            Text(cabinText("Pause Music first. Choose only your own unprotected songs stored on this iPad. MusePad lowers them by about 20 dB during conversations. Leaving the app pauses playback. Disconnecting clears the selection. iPadOS controls other apps’ volume.",
                "先にミュージックを一時停止してください。このiPadにある、ご自身の保護されていない曲が対象です。会話中だけ約20 dB音量を下げます。アプリを離れると一時停止し、接続解除で選曲を消去します。他のアプリの音量はiPadOSが調整します。",
                "请先暂停“音乐”。仅选择保存在此 iPad 上、属于你且未受保护的歌曲。对话期间音量降低约 20 dB。离开 App 会暂停播放，断开连接会清空所选歌曲。其他 App 的音量由 iPadOS 控制。",
                "請先暫停「音樂」。僅選擇儲存在此 iPad 上、屬於你且未受保護的歌曲。對話期間音量降低約 20 dB。離開 App 會暫停播放，中斷連線會清空所選歌曲。其他 App 的音量由 iPadOS 控制。"))
        }
    }
}

/// Expose Apple's own accessible control. There is no slider binding and
/// no programmatic path from a Muse command to the system level.
private struct SystemVolumeControls: View {
    var body: some View {
        Section {
            OwnerVolumeView().frame(minHeight: 44)
                .accessibilityIdentifier("music.systemVolume")
        } header: {
            Text(cabinText("iPad system volume", "iPadのシステム音量", "iPad 系统音量", "iPad 系統音量"))
        } footer: {
            Text(cabinText("Adjust it here or with the volume buttons. Muse and shortcuts can only adjust MusePad volume.",
                "ここまたは音量ボタンで手動調整できます。Museとショートカットが調整できるのはMusePad内の音量だけです。",
                "请在此处或使用音量按钮手动调整。Muse 和快捷操作只能调整 MusePad 音量。",
                "請在此處或使用音量按鈕手動調整。Muse 和快捷操作只能調整 MusePad 音量。"))
        }
    }
}

private struct OwnerVolumeView: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView { MPVolumeView(frame: .zero) }
    func updateUIView(_ view: MPVolumeView, context: Context) {}
}

private struct LibraryPicker: UIViewControllerRepresentable {
    let finish: (MPMediaItemCollection?) -> Void
    func makeCoordinator() -> Delegate { Delegate(finish) }
    func makeUIViewController(context: Context) -> MPMediaPickerController {
        let picker = MPMediaPickerController(mediaTypes: .music)
        picker.allowsPickingMultipleItems = true
        picker.showsCloudItems = false
        picker.delegate = context.coordinator
        picker.prompt = cabinText("Choose music available on this iPad", "このiPadにある曲を選んでください",
                 "选择此 iPad 上可用的音乐", "選擇此 iPad 上可用的音樂")
        return picker
    }
    func updateUIViewController(_ controller: MPMediaPickerController, context: Context) {}
    final class Delegate: NSObject, MPMediaPickerControllerDelegate {
        private let finish: (MPMediaItemCollection?) -> Void
        init(_ finish: @escaping (MPMediaItemCollection?) -> Void) { self.finish = finish }
        func mediaPicker(_ mediaPicker: MPMediaPickerController, didPickMediaItems collection: MPMediaItemCollection) {
            finish(collection)
        }
        func mediaPickerDidCancel(_ mediaPicker: MPMediaPickerController) { finish(nil) }
    }
}

/// Keep the selection bound to the list the owner actually touched, even
/// if another queue with the same number of rows takes its place.
struct MusicQueueChoice: Equatable {
    let number: Int
    let revision: UUID

    func available(in current: UUID, count: Int, showing: Bool) -> Bool {
        showing && revision == current && number > 0 && number <= count
    }
}

/// The in-call panel can have space for only one row. In that case give
/// the list and its back button the full row, without covering the call.
struct MusicCardLayout {
    enum QueuePlacement: Equatable { case hidden, inline, stacked, regular }
    let size: CGSize
    let canList: Bool
    let queue: QueuePlacement

    init(size: CGSize, canList: Bool, showingQueue: Bool) {
        self.size = size
        self.canList = canList
        if !canList || !showingQueue { queue = .hidden }
        else if size.height < 94 { queue = .inline }
        else if size.height < 164 { queue = .stacked }
        else { queue = .regular }
    }
    var compact: Bool { size.height < 164 }
    var needsToggle: Bool { compact && canList }
    var inlinePause: Bool { queue == .inline && size.width >= 192 }
    var separateSkips: Bool { size.width >= (needsToggle ? 176 : 132) }
    var controlCount: Int { (needsToggle ? 2 : 1) + (separateSkips ? 2 : 1) }
    var playSize: CGFloat { compact || size.width < 152 ? 44 : 54 }
    var spacing: CGFloat {
        let gaps = CGFloat(controlCount - 1)
        return min(10, max(0, (size.width - playSize) / gaps - 44))
    }
}

struct MusicCard: View {
    @ObservedObject var deck: MusicDeck
    @ObservedObject var media: MuseMedia
    @EnvironmentObject private var bus: RoomBus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        GeometryReader { box in
            let layout = MusicCardLayout(size: box.size, canList: deck.canList, showingQueue: deck.showingQueue)
            if !deck.hasSelection {
                Image(systemName: "music.note")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel(cabinText("No song selected", "曲が選択されていません", "尚未选曲", "尚未選曲"))
            } else if deck.usesLocal, !deck.offersPause, let restriction = deck.localPlaybackRestriction,
                      restriction != .call, restriction != .audio {
                // During a call or audio interruption a deliberate card touch
                // can still cancel a pending resume, so keep those controls.
                ScrollView {
                    Text(restriction.message()).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else if layout.queue == .inline {
                HStack(spacing: 4) {
                    queue(compact: true)
                    if layout.inlinePause { playPause(size: 44) }
                    queueToggle
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            } else {
                VStack(spacing: 6) {
                    if layout.queue == .stacked {
                        queue(compact: true).transition(.opacity)
                    } else if !layout.compact {
                        HStack {
                            Label(deck.usesLocal ? "MusePad" : cabinText("iPad Music", "ミュージック",
                 "iPad 音乐", "iPad 音樂"), systemImage: "music.note")
                                .lineLimit(1).foregroundStyle(.secondary)
                            Spacer()
                            if deck.canList { queueToggle }
                        }.font(.subheadline.weight(.semibold))
                        if layout.queue == .regular { queue(compact: box.size.height < 235).transition(.opacity) }
                        else if box.size.height > 235 { details.transition(.opacity) }
                        else { shortTitle }
                    } else if box.size.height >= 86 {
                        shortTitle
                    }
                    transport(layout)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: deck.showingQueue)
        .foregroundStyle(.white).padding(.horizontal, 8)
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture().onEnded { deck.spotlight(touch: true) })
    }
    private var shortTitle: some View {
        ScrollingSongText(text: deck.displayTitle)
            .font(.headline)
    }
    private var queueToggle: some View {
        Button { deck.toggleQueue() } label: {
            Image(systemName: deck.showingQueue ? "rectangle.stack" : "list.bullet")
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(deck.showingQueue
                            ? cabinText("Show song", "曲を表示", "显示歌曲", "顯示歌曲")
                            : cabinText("Show queue", "再生リストを表示", "显示播放队列", "顯示播放佇列"))
        .accessibilityIdentifier("player.toggleQueue")
    }
    private func playPause(size: CGFloat) -> some View {
        Button { deck.touch(deck.offersPause ? "media.pause" : "media.play") } label: {
            Image(systemName: deck.offersPause ? "pause.fill" : "play.fill")
                .font(.title2.bold()).foregroundStyle(.black.opacity(0.82)).frame(width: size, height: size)
                .background(.white, in: Circle())
                .contentShape(Rectangle())
        }
        .accessibilityLabel(deck.offersPause ? cabinText("Pause", "一時停止", "暂停", "暫停")
                            : cabinText("Play", "再生", "播放", "播放"))
        .accessibilityIdentifier("player.playPause")
    }
    private func transport(_ layout: MusicCardLayout) -> some View {
        let previous = cabinText("Previous song", "前の曲", "上一首", "上一首")
        let next = cabinText("Next song", "次の曲", "下一首", "下一首")
        return HStack(spacing: layout.spacing) {
            if layout.separateSkips {
                control("backward.fill", previous, "media.previous")
            } else {
                Menu {
                    Button(previous) { deck.touch("media.previous") }
                    Button(next) { deck.touch("media.next") }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel(previous + ", " + next)
            }
            playPause(size: layout.playSize)
            if layout.separateSkips { control("forward.fill", next, "media.next") }
            if layout.needsToggle { queueToggle }
        }.fixedSize()
    }
    private func control(_ icon: String, _ caption: String, _ command: String) -> some View {
        Button { deck.touch(command) } label: {
            Image(systemName: icon).font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
        }.accessibilityLabel(caption)
    }
    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let artwork = deck.artwork {
                Image(uiImage: artwork).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 205).clipShape(RoundedRectangle(cornerRadius: 14))
                    .accessibilityHidden(true)
            }
            ScrollingSongText(text: deck.displayTitle)
                .font(.title2.bold())
            if let artist = deck.labels.artist {
                ScrollingSongText(text: artist).font(.body).foregroundStyle(.secondary)
            }
            if let duration = deck.duration, deck.position != nil {
                TimelineView(.animation(minimumInterval: 0.2, paused: !deck.playing)) { _ in
                    if let position = deck.clockPosition {
                        VStack(spacing: 5) {
                            ProgressView(value: min(1, max(0, position / duration))).tint(.white)
                                .accessibilityLabel(cabinText("Playback", "再生位置", "播放进度", "播放進度"))
                            HStack {
                                Text(clock(position))
                                Spacer()
                                Text(clock(duration))
                            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
    private func clock(_ value: Double) -> String {
        let seconds = Int(min(3_600_000, max(0, value)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
    private func queue(compact: Bool) -> some View {
        let selection = deck.selection
        let revision = deck.queueRevision
        return MusicQueueList(count: selection.count, current: deck.current, compact: compact, revision: revision,
                              metadata: { index in
                                  let song = selection[index]
                                  return (song.title, song.artist)
                              },
                              play: { deck.touch("media.play_item", choice: $0) },
                              renew: { deck.spotlight(touch: true) })
            .id(revision)
    }
}

struct MusicQueueList: View {
    let count: Int
    let current: Int?
    let compact: Bool
    let revision: UUID
    let metadata: (Int) -> (title: String?, artist: String?)
    let play: (MusicQueueChoice) -> Void
    let renew: () -> Void

    func choose(_ index: Int) {
        guard index >= 0, index < count else { return }
        play(MusicQueueChoice(number: index + 1, revision: revision))
    }

    private func row(_ index: Int) -> some View {
        let song = metadata(index)
        let number = index + 1
        let selected = current == number
        let title = song.title.flatMap { $0.isEmpty ? nil : $0 }
            ?? cabinText("Unknown title", "曲名なし", "未知曲名", "未知曲名")
        return Button { choose(index) } label: {
            HStack(spacing: compact ? 4 : 10) {
                if selected { Image(systemName: "speaker.wave.2.fill").font(.caption) }
                else { Text("\(number)").font(.caption.monospacedDigit()) }
                VStack(alignment: .leading) {
                    Text(verbatim: title).font(compact ? .subheadline : .body).lineLimit(1)
                    if !compact, let artist = song.artist, !artist.isEmpty {
                        Text(artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: compact ? 44 : 46).padding(.horizontal, compact ? 4 : 10)
            .background(.white.opacity(selected ? 0.18 : 0), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .accessibilityLabel([String(number), title, song.artist ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityIdentifier("player.item.\(number)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: compact ? 0 : 3) {
                    ForEach(0..<count, id: \.self) { index in
                        row(index).id(index)
                    }
                }
            }
            .frame(minHeight: 44, idealHeight: 270, maxHeight: 375)
            .background(CardScrollRegionReader())
            .onChange(of: current, initial: true) { _, value in
                if let value { reader.scrollTo(value - 1, anchor: .top) }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 8).onEnded { _ in renew() })
        }
    }
}

private struct ScrollingSongText: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var width = 0.0
    @State private var travel = false
    @State private var faded = false
    var body: some View {
        Text(text).lineLimit(1).hidden().frame(maxWidth: .infinity, alignment: .leading)
            .overlay {
                GeometryReader { box in
                    let excess = max(0, width - box.size.width)
                    Text(text).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        .background(GeometryReader { measure in
                            Color.clear.onChange(of: measure.size.width, initial: true) { _, w in width = w }
                        })
                        .offset(x: travel && !reduce ? -excess : 0)
                        .opacity(faded ? 0 : 1)
                        .task(id: "\(text)-\(excess)-\(reduce)") {
                            travel = false
                            faded = false
                            guard excess > 2, !reduce else { return }
                            do {
                                while !Task.isCancelled {
                                    try await Task.sleep(for: .seconds(3))
                                    let duration = min(14.0, max(2.0, Double(excess) / 34))
                                    withAnimation(.linear(duration: duration)) { travel = true }
                                    try await Task.sleep(for: .seconds(duration + 1.4))
                                    withAnimation(.easeOut(duration: 0.35)) { faded = true }
                                    try await Task.sleep(for: .milliseconds(400))
                                    travel = false
                                    withAnimation(.easeIn(duration: 0.35)) { faded = false }
                                }
                            } catch { return }
                        }
                }.clipped()
            }
            .accessibilityElement(children: .ignore).accessibilityLabel(text)
    }
}
#endif
