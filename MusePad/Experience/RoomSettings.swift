#if os(iOS)
import SwiftUI
import UIKit

struct RoomSheet: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    let route: RoomOverlay
    var destination: RoomOverlay { room.destination(for: route) }
    var body: some View {
        let screen = RoomReviewTimer.Screen.sheet(room.accessSession)
        NavigationStack {
            Group {
                switch destination {
                case .settings: RoomSettings()
                case .wakeSettings:
                    if let choose = bus.wakeChoiceSettings { choose() }
                    else { RoomSettings() }
                case .memo: MemoEditor()
                case .nextChat: ChatSelection()
                case .updates: VersionPage(releases: room.releases)
                case .setup: PairingSteps(page: room.accessSession)
                case .unlock: AccessGate()
                case .consent:
                    if let request = room.approval {
                        Form {
                            Text(request.message)
                            Text(timerInterval: Date.now...max(Date.now, request.deadline), countsDown: true)
                            Button(request.action) { room.resolveApproval(true, id: request.id) }
                            Button(cabinText("Deny", "拒否"), role: .destructive) {
                                room.resolveApproval(false, id: request.id)
                            }
                        }.navigationTitle(request.title)
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if bus.media.inCall {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(role: .destructive, action: bus.endCall) {
                            Image(systemName: "phone.down.fill").foregroundStyle(.red)
                        }.accessibilityLabel(cabinText("End conversation", "会話を終了"))
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button(destination == .settings ? cabinText("Done", "完了") : cabinText("Cancel", "キャンセル")) {
                        room.closeOverlay()
                    }
                    .accessibilityIdentifier("sheet.close")
                    .keyboardShortcut(.cancelAction)
                }
            }
        }
        .id(destination == .unlock)
        .id(room.registrationAvailable)
        .id(room.accessSession)
        .simultaneousGesture(TapGesture().onEnded { room.reviewInput(on: screen) })
        .simultaneousGesture(DragGesture().onEnded { _ in room.reviewInput(on: screen) })
        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidChangeNotification)) { notice in
            if (notice.object as? UITextField)?.isFirstResponder == true { room.reviewInput(on: screen) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidChangeNotification)) { notice in
            if (notice.object as? UITextView)?.isFirstResponder == true { room.reviewInput(on: screen) }
        }
        .onKeyPress(phases: .down) { _ in
            room.reviewInput(on: screen)
            return .ignored
        }
    }
}

struct RoomSettings: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    @Environment(\.openURL) private var openURL
    @State private var verificationFailed = false
    @State private var pairingPage: UUID?

    private var pairingDestination: Binding<UUID?> {
        let shown = pairingPage
        return Binding(get: { pairingPage }, set: { next in
            guard next != shown, shown == pairingPage else { return }
            if let shown { room.leavePairingPage(shown) }
            pairingPage = next
        })
    }

    private func pairingLink(_ title: String) -> some View {
        Button { pairingPage = UUID() } label: {
            HStack {
                Label(title, systemImage: "link")
                Spacer()
                Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }


    var body: some View {
        Form {
            Section {
                if !room.registrationAvailable {
                    RegistrationHelp()
                } else {
                    HStack(spacing: 12) {
                        Image(systemName: room.local ? "ipad.landscape" : "checkmark.circle.fill")
                            .font(.title2).foregroundStyle(CabinPaint.action)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(room.local ? "MusePad" : bus.link.name).font(.headline)
                            Text(bus.link.status.caption).foregroundStyle(.secondary).font(.subheadline)
                        }
                    }
                    if room.local {
                        pairingLink(cabinText("Pair Muse", "Museと接続"))
                            .accessibilityIdentifier("settings.pair")
                    } else {
                        Button(cabinText("Reconnect", "再接続"), action: bus.reconnect)
                        if let upload = bus.fileTransfer { upload() }
                        pairingLink(cabinText("Manage pairing", "ペアリングを管理"))
                        RegistrationRemoval(recovery: false, repeatPairing: true)
                        RegistrationRemoval(recovery: false)
                    }
                    if bus.link.tokenSuffix != nil {
                        Label(cabinText("SDK token saved", "SDKトークンは保存済みです"), systemImage: "checkmark.shield")
                    }
                }
            } header: {
                Text(cabinText("Muse connection", "Museとの接続"))
            }
            if room.registrationAvailable {
                Section {
                    if bus.link.owner != nil, bus.switchChat != nil {
                        NavigationLink { ChatSelection() } label: {
                            Label(cabinText("Chat destination", "会話の保存先"), systemImage: "bubble.left.and.bubble.right")
                        }
                    }
                    setting(cabinText("Conversation", "会話"), "waveform", bus.mediaSettings)
                    setting(cabinText("Voice shortcuts", "音声操作"), "mic", bus.shortcutSettings)
                    setting(cabinText("Music", "ミュージック"), "music.note", bus.musicSettings)
                    setting(cabinText("Phone", "スマートフォン"), "iphone", bus.phoneSettings)
                    setting(cabinText("Shared browser", "共有ブラウザ"), "safari", bus.browserSettings)
                    Toggle(cabinText("Lock microphone", "マイクをロック"), isOn: $room.muted)
                        .accessibilityIdentifier("settings.mute")
                } header: {
                    Text(cabinText("Conversation and access", "会話とアクセス"))
                } footer: {
                    Text(cabinText("The lock stops microphone capture until you turn it off.",
                                   "ロックを解除するまでマイクの使用を停止します。"))
                }
                Section {
                    RoomLightPicker()
                    setting(cabinText("Backdrops and widgets", "背景とウィジェット"), "photo.on.rectangle", bus.contentSettings)
                    Toggle(cabinText("Allow Muse and shortcuts to adjust brightness", "Museと音声操作による明るさの変更を許可"),
                           isOn: Binding(get: { room.brightnessAllowed }, set: { value in
                        if !value {
                            room.brightnessAllowed = false
                            room.restoreBrightness()
                        } else {
                            let session = room.accessSession
                            Task {
                                let confirmed = await bus.authorizeOwner?() ?? false
                                guard confirmed, room.foreground, room.registrationAvailable,
                                      room.settingsAllowed, room.accessSession == session, room.overlay != nil else {
                                    verificationFailed = true
                                    return
                                }
                                room.brightnessAllowed = true
                            }
                        }
                    }))
                    if verificationFailed {
                        Text(cabinText("Verify with your iPad or set a settings passcode first.",
                                       "iPadで本人確認を行うか、先に設定用パスコードを作成してください。"))
                            .foregroundStyle(.secondary)
                    }
                    if room.showRestore {
                        Button(cabinText("Restore brightness", "明るさを元に戻す"), action: room.restoreBrightness)
                    }
                    Picker(cabinText("Rest after", "自動休止"), selection: $room.sleepMinutes) {
                        Text(cabinText("Never", "なし")).tag(0)
                        ForEach([5, 10, 30, 60], id: \.self) { minutes in
                            Text(cabinText("\(minutes) min", "\(minutes)分")).tag(minutes)
                        }
                    }
                    Toggle(cabinText("Keep room awake", "部屋の表示を維持"), isOn: $room.keepAwake)
                    Button { room.sleep(manual: true) } label: {
                        Label(cabinText("Rest now", "今すぐ休止"), systemImage: "moon")
                    }
                    .accessibilityIdentifier("settings.rest")
                } header: {
                    Text(cabinText("Display", "表示"))
                } footer: {
                    let limit = RoomReviewTimer.minutes(for: room.sleepMinutes)
                    Text(cabinText("Settings close after \(limit) minutes of inactivity.",
                                   "操作がないと、\(limit)分後に設定を閉じます。"))
                    Text(cabinText("Automatic light changes at 6 AM and 6 PM. To keep this iPad in one app, turn on Guided Access in Settings → Accessibility.",
                                   "自動の場合は6時と18時に切り替わります。アプリを固定するには「設定」→「アクセシビリティ」でアクセスガイドを有効にします。"))
                }
            }
            Section {
                NavigationLink { PasscodeEditor() } label: {
                    Label(bus.passcodeSet ? cabinText("Change passcode", "パスコードを変更") :
                            cabinText("Set a passcode", "パスコードを設定"), systemImage: "lock.shield")
                }.accessibilityIdentifier("settings.passcode")
                if !bus.passcodeSet {
                    Text(cabinText("Anyone with access to this iPad can change these settings.",
                                   "現在、このiPadを操作する人は誰でも設定を変更できます。"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                NavigationLink { VersionPage(releases: room.releases) } label: {
                    LabeledContent(cabinText("Versions and updates", "バージョンと更新"), value: room.releases.current)
                }.accessibilityIdentifier("settings.releases")
                Button(cabinText("Open iPad Settings", "iPadの設定を開く")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            } header: { Text(cabinText("System", "システム")) }
        }
        .navigationDestination(item: pairingDestination) { page in PairingSteps(page: page) }
        .navigationTitle(cabinText("Settings", "設定"))
    }

    @ViewBuilder private func setting(_ label: String, _ symbol: String, _ page: (() -> AnyView)?) -> some View {
        if let page {
            NavigationLink { page().navigationTitle(label) } label: { Label(label, systemImage: symbol) }
        }
    }
}

struct RoomLightPicker: View {
    @EnvironmentObject var room: RoomController
    @Environment(\.dynamicTypeSize) private var typography
    @Environment(\.horizontalSizeClass) private var widthClass

    var body: some View {
        let title = cabinText("Lighting", "部屋の明るさ")
        let picker = Picker(title, selection: $room.light) {
            Text(cabinText("Auto", "自動")).tag(CabinLight.automatic)
            Text(cabinText("Day", "昼")).tag(CabinLight.day)
            Text(cabinText("Night", "夜")).tag(CabinLight.night)
        }
        .accessibilityIdentifier("settings.light")
        if typography.isAccessibilitySize || widthClass == .compact {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).accessibilityHidden(true)
                picker.labelsHidden().pickerStyle(.menu).frame(minHeight: 44)
            }
        } else {
            picker.pickerStyle(.segmented)
        }
    }
}

private var eraseWarning: String {
    cabinText("This removes the pairing, token, chats, room media, memo, widgets, phone data and browsing sessions from this iPad. Remote copies may remain.",
              "ペアリング、トークン、会話、部屋の画像と動画、メモ、ウィジェット、電話情報、閲覧セッションをこのiPadから消去します。接続先のデータは残る場合があります。")
}

private var verificationHelp: String {
    cabinText("Verify access with your iPad or set a settings passcode, then try again.",
              "iPadで本人確認するか、設定用パスコードを作成してから再度お試しください。")
}

private var registrationBusy: String {
    cabinText("Wait for the conversation or recording to finish, then review the change again.",
              "通話の終了処理や録音が終わってから、もう一度変更を確認してください。")
}

private struct RegistrationHelp: View {
    @EnvironmentObject var bus: RoomBus

    var body: some View {
        if let ticket = bus.link.removalTicket {
            Label(cabinText("Removal of the registration and local data is incomplete. Unlock this iPad, free up storage and retry.",
                            "登録と端末内データの消去が完了していません。iPadのロックを解除し、空き容量を確保して再試行してください。"),
                  systemImage: "lock.shield")
            Button(cabinText("Retry removal", "消去を再試行")) { bus.retryRemoval(ticket) }
                .disabled(!bus.canRetryRemoval(ticket))
                .accessibilityIdentifier("setup.retryRemoval")
        } else {
            let corrupt = bus.link.vaultAccess == .corrupt
            Label(corrupt
                  ? cabinText("The saved registration is damaged. Check again before you decide to reset it.",
                              "登録情報が破損しています。初期化を決める前に、もう一度読み込みをお試しください。")
                  : cabinText("Saved settings are unavailable. Unlock this iPad and check again before making changes.",
                              "登録情報を読み込めません。変更する前に、iPadのロックを解除して再読み込みしてください。"),
                  systemImage: "lock.shield")
            Button(cabinText("Check registration again", "登録情報を再読み込み"), action: bus.reconnect)
                .accessibilityIdentifier("setup.retryRegistration")
            if corrupt { RegistrationRemoval(recovery: true) }
        }
    }
}

private struct RegistrationRemoval: View {
    @EnvironmentObject var bus: RoomBus
    let recovery: Bool
    var repeatPairing = false
    private var request: LinkRegistrationRequest {
        if repeatPairing { return .pairAgain }
        return recovery ? .recover : .remove
    }
    private var buttonName: String {
        if repeatPairing { return cabinText("Pair again with the same account", "同じ本人で再登録") }
        if bus.link.status == .damaged { return cabinText("Erase all saved data", "保存データをすべて消去") }
        return recovery ? cabinText("Review registration reset", "登録情報の初期化を確認")
                        : cabinText("Remove account", "アカウントを解除")
    }
    private var question: String {
        if repeatPairing { return cabinText("Reset this pairing?", "現在の登録をやり直しますか？") }
        return recovery ? cabinText("Erase and set up again?", "消去して設定をやり直しますか？")
                        : cabinText("Remove this account?", "このアカウントを解除しますか？")
    }
    private var warning: String {
        guard repeatPairing else { return eraseWarning }
        return cabinText(
            "This removes the current pairing and its local data now. Only the chat list and selection can return after pairing with the same personal token and verified destination. Enter your token again and start pairing when ready.",
            "今の登録とこの端末の個人データを消去します。会話の一覧と選択だけは、同じ本人のトークンと接続先を再確認できた場合に戻ります。トークンを再入力し、準備ができたらペアリングを開始してください。")
    }
    @State private var checking: UUID?
    @State private var review: LinkRegistrationReview?
    @State private var confirming = false
    @State private var error: String?

    var body: some View {
        Button(role: .destructive) {
            guard let prepare = bus.reviewRegistration else { return }
            let attempt = UUID()
            checking = attempt
            error = nil
            Task {
                defer { if checking == attempt { checking = nil } }
                do {
                    let choice = try await prepare(request)
                    guard checking == attempt, !Task.isCancelled else { bus.cancelRegistration(choice); return }
                    review = choice
                    confirming = true
                } catch LinkFailure.busy { if checking == attempt { self.error = registrationBusy } }
                catch { if checking == attempt { self.error = verificationHelp } }
            }
        } label: {
            Text(buttonName)
        }
        .disabled(checking != nil || bus.reviewRegistration == nil)
        .accessibilityIdentifier(repeatPairing ? "settings.pairAgain" : recovery ? "setup.reviewRecovery" : "settings.reviewRemoval")
        .alert(question, isPresented: $confirming) {
            Button(cabinText("Cancel", "キャンセル"), role: .cancel) { dismiss() }
            Button(repeatPairing ? cabinText("Reset pairing", "再登録の準備をする") :
                   recovery ? cabinText("Erase registration and data", "登録とデータを消去") :
                              cabinText("Remove", "解除"), role: .destructive) {
                guard let choice = review, let erase = bus.unpair else { dismiss(); return }
                review = nil
                do { try erase(choice, true) }
                catch LinkFailure.busy { self.error = registrationBusy }
                catch {
                    self.error = cabinText("Couldn’t complete removal. Check your registration again.",
                                           "消去を完了できませんでした。登録情報を再読み込みしてください。")
                }
            }.accessibilityIdentifier(repeatPairing ? "setup.confirmPairAgain" : "setup.confirmRemoval")
        } message: {
            Text(warning)
        }
        .onChange(of: bus.conditions.foreground) { _, active in
            if !active { dismiss() }
        }
        .onDisappear { checking = nil; dismiss() }
        if let error { Text(error).foregroundStyle(.red) }
    }

    private func dismiss() {
        if let review { bus.cancelRegistration(review) }
        review = nil
        confirming = false
    }
}

private var registrationTiming: String {
    cabinText("The room changes owners when this iPad saves your Muse registration. That can happen before your phone confirms pairing or Muse reconnects. Only a cancellation or failure before that save leaves the data intact.",
              "このiPadにMuseの登録を保存すると、部屋の所有者が切り替わります。スマートフォンの完了表示や通信の復旧より前の場合もあります。中止や失敗でデータが残るのは、登録を保存する前だけです。")
}

/// The confirmation is single-use, including failed starts. No local media is
/// removed here. Content replaces its private archive only on owner admission.
@MainActor final class PairingReview {
    private(set) var id: UUID?
    private(set) var contents = OfflineRoomContents.unknown
    private var revision: UUID?
    var needsConfirmation: Bool { contents != .empty }

    var warning: String {
        let scope: String
        switch contents {
        case .memo:
            scope = cabinText("Switching owners erases this room’s offline memo.",
                              "所有者が切り替わると、オフラインのメモを消去します。")
        case .media:
            scope = cabinText("Switching owners erases this room’s copies of imported photos and videos. Original files stay where you saved them.",
                              "所有者が切り替わると、この部屋に取り込んだ写真・動画のコピーを消去します。元のファイルは残ります。")
        case .memoAndMedia:
            scope = cabinText("Switching owners erases this room’s offline memo and copies of imported photos and videos. Original files stay where you saved them.",
                              "所有者が切り替わると、オフラインのメモと、この部屋に取り込んだ写真・動画のコピーを消去します。元のファイルは残ります。")
        case .unknown:
            scope = cabinText("We couldn’t verify this room’s contents. Switching owners erases any offline room data, including the memo and copies of imported photos and videos. Original files stay where you saved them.",
                              "部屋の保存内容を確認できません。所有者が切り替わると、メモや写真・動画のコピーを含むオフラインのデータを消去します。元のファイルは残ります。")
        case .empty: return ""
        }
        var paragraphs = [scope, registrationTiming]
        if contents != .media {
            paragraphs.append(cabinText("To copy the memo first, cancel, close setup and open Widgets → Memo → Edit.",
                                        "メモを控えるには、キャンセルして設定を閉じ、ウィジェットの「メモ」から「編集」を開いてください。"))
        }
        return paragraphs.joined(separator: "\n\n")
    }

    private func available(_ bus: RoomBus) -> Bool {
        bus.conditions.foreground && bus.conditions.modal && bus.conditions.authorized &&
            bus.link.vaultAccess == .ready && bus.link.owner == nil && bus.link.status == .unpaired &&
            bus.link.tokenSuffix != nil && bus.startPairing != nil
    }

    func request(in bus: RoomBus) -> Bool {
        id = available(bus) ? UUID() : nil
        revision = bus.pairingAccess.revision
        contents = id == nil ? .unknown : bus.offlineContents()
        return id != nil
    }

    func cancel() { id = nil }

    func confirm(_ decision: UUID, in bus: RoomBus, eraseApproved: Bool) async throws {
        guard id == decision else { throw CancellationError() }
        id = nil
        guard !Task.isCancelled, let revision, revision == bus.pairingAccess.revision,
              available(bus), let start = bus.startPairing,
              bus.offlineContents() == contents, !needsConfirmation || eraseApproved else {
            throw CancellationError()
        }
        try start(.init(revision: revision, contents: contents))
    }
}

/// Options and completion are for one verified registration. Resolve the page
/// before drawing it, since a reset can finish between two SwiftUI updates.
enum PairingStep: Equatable {
    case token, bluetooth, controls(String), complete(String)

    var number: Int {
        switch self {
        case .token: return 1
        case .bluetooth: return 2
        case .controls: return 3
        case .complete: return 4
        }
    }

    func resolved(in link: RoomLinkState) -> Self {
        guard link.registrationVerified else { return .token }
        switch self {
        case .token: return .token
        case .bluetooth:
            if let owner = link.verifiedMediaOwner { return .controls(owner) }
            guard link.owner == nil, link.tokenSuffix != nil,
                  link.status == .unpaired || link.status == .enrolling else { return .token }
            return .bluetooth
        case .controls(let owner), .complete(let owner):
            return link.verifiedMediaOwner == owner ? self : .token
        }
    }

    @MainActor func accepts(_ action: Self, in room: RoomController, session: UUID) -> Bool {
        guard room.foreground, room.registrationAvailable, room.settingsAllowed,
              session == room.accessSession, let route = room.overlay else { return false }
        let sheet = room.destination(for: route)
        return (sheet == .settings || sheet == .setup) && resolved(in: room.bus.link) == action
    }

    func continued(in link: RoomLinkState) -> Self {
        switch self {
        case .token:
            guard link.tokenSuffix != nil else { return .token }
            return Self.bluetooth.resolved(in: link)
        case .controls(let owner): return Self.complete(owner).resolved(in: link)
        default: return resolved(in: link)
        }
    }

    // Phone and browser state are separate from the offline memo and media.
    // Even an empty room needs this notice before each new attempt.
    func startNotice(in link: RoomLinkState, waiting: Bool) -> String? {
        guard !waiting, link.status == .unpaired, resolved(in: link) == .bluetooth else { return nil }
        let transfer = cabinText("Your existing iPhone link, phone data in MusePad and Shared browser sign-ins won’t carry over. Set up the optional MusePad iPhone helper after pairing with Muse.",
                                 "未接続時のiPhone連携、MusePad内の電話データ、共有ブラウザのログイン状態は引き継がれません。補助アプリのiPhone版MusePadは、Museとのペアリング後に登録することをおすすめします。")
        return transfer + "\n\n" + registrationTiming
    }
}

/// SwiftUI's disappearance callback can follow the animation. Revoke at
/// UIKit's transition start as well, including a sheet drag or edge swipe.
/// A canceled gesture may show the page again, but requires a fresh start.
@MainActor struct PairingTransition: UIViewControllerRepresentable {
    let room: RoomController
    let page: UUID
    let session: UUID

    final class Observer: UIViewController {
        var entered: () -> Void = {}
        var leaving: () -> Void = {}

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            entered()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            var container: UIViewController? = self
            while let current = container {
                if current.isMovingFromParent || current.isBeingDismissed ||
                    current.transitionCoordinator?.isInteractive == true {
                    leaving()
                    return
                }
                container = current.parent
            }
            if UIApplication.shared.applicationState == .active { leaving() }
        }
    }

    func makeUIViewController(context: Context) -> Observer { observer() }

    func observer() -> Observer {
        let observer = Observer()
        observer.entered = { [weak room, page, session] in room?.showPairingPage(page, session: session) }
        observer.leaving = { [weak room, page] in room?.leavePairingPage(page) }
        return observer
    }

    func updateUIViewController(_ observer: Observer, context: Context) {}
}

struct PairingSteps: View {
    let page: UUID
    @Environment(\.scenePhase) private var phase
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    @State private var selection = PairingStep.token
    private var step: PairingStep { selection.resolved(in: bus.link) }
    @State private var value = EnrollmentInput.prefix
    private var hasInput: Bool {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text != EnrollmentInput.prefix
    }
    private var tokenEditor: Binding<String> {
        Binding(get: { value }, set: { raw in
            let next = EnrollmentInput.editing(raw)
            guard next != value else { return }
            value = next
            error = nil
            cancelTokenReview()
        })
    }
    @State private var error: String?
    @State private var waiting = false
    @State private var replacing = false
    @State private var checking: UUID?
    @State private var tokenReview: LinkRegistrationReview?
    @State private var review = PairingReview()
    @State private var confirmingPairing = false
    @FocusState private var editing: Bool
    private var saved: Bool { bus.link.tokenSuffix != nil }

    var body: some View {
        ScrollViewReader { scroll in
            setupForm
                .scrollDismissesKeyboard(.interactively)
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                    if step == .token, editing {
                        scroll.scrollTo("setup.tokenStatus", anchor: .center)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                    if error != nil { scroll.scrollTo("setup.error", anchor: .center) }
                }
                .task(id: error) {
                    // Wait for the inserted Form row to acquire its frame.
                    // Also covers a hardware keyboard with no hide event.
                    guard error != nil else { return }
                    await Task.yield()
                    guard !Task.isCancelled, error != nil else { return }
                    scroll.scrollTo("setup.error", anchor: .center)
                }
        }
    }

    private var setupForm: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Text("\(step.number)")
                        .font(.title2.bold().monospacedDigit()).foregroundStyle(CabinPaint.cream)
                        .frame(width: 43, height: 43)
                        .background(Circle().fill(CabinPaint.pine))
                    Text(heading).font(.title2.bold())
                }
                ProgressView(value: Double(step.number), total: 4).accessibilityLabel(cabinText("Setup", "初期設定"))
            }
            if bus.link.vaultAccess != .ready {
                Section { RegistrationHelp() }
            } else {
                switch step {
                case .token: token
                case .bluetooth: bluetooth
                case .controls(let owner): options(for: owner)
                case .complete(let owner): finish(for: owner)
                }
            }
            if let error {
                Section {
                    Text(verbatim: error)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("setup.error")
                        .id("setup.error")
                }
            }
        }
        .background {
            PairingTransition(room: room, page: page, session: room.accessSession)
                .frame(width: 0, height: 0).allowsHitTesting(false)
        }
        .onAppear { room.showPairingPage(page, session: room.accessSession) }
        .navigationTitle(cabinText("Pair Muse", "Museと接続"))
        .alert(cabinText("Replace your token?", "トークンを差し替えますか？"), isPresented: $replacing) {
            Button(cabinText("Cancel", "キャンセル"), role: .cancel) { cancelTokenReview() }
            Button(cabinText("Replace", "差し替える"), role: .destructive) {
                if let choice = tokenReview { save(choice, approved: true) }
            }.accessibilityIdentifier("setup.confirmReplacement")
        } message: {
            Text(tokenReview?.effect.erasesData == false
                 ? cabinText("This replaces only the saved token. Your offline memo and backdrops stay on this iPad until it saves a new Muse registration.",
                             "保存したトークンだけを差し替えます。このiPadに新しいMuseの登録を保存するまで、オフラインのメモと背景は残ります。")
                 : eraseWarning)
        }
        .alert(cabinText("Erase offline room data on registration?", "登録時にオフラインの部屋のデータを消去しますか？"),
               isPresented: $confirmingPairing) {
            Button(cabinText("Cancel", "キャンセル"), role: .cancel) { review.cancel() }
            Button(cabinText("Pair and erase on registration", "登録時の消去を許可して開始"), role: .destructive) {
                beginPairing(eraseApproved: true)
            }.accessibilityIdentifier("setup.confirmPairing")
        } message: {
            Text(review.warning)
        }
        .onChange(of: bus.conditions.foreground) { _, active in
            if !active { review.cancel(); confirmingPairing = false; cancelTokenReview() }
        }
        .onChange(of: phase) { _, next in
            guard next == .background else { return }
            review.cancel()
            checking = nil
            confirmingPairing = false
            cancelTokenReview()
            value = EnrollmentInput.prefix
            editing = false
        }
        .onChange(of: step) { _, current in
            guard current != selection else { return }
            review.cancel()
            confirmingPairing = false
            cancelTokenReview()
            checking = nil
            waiting = false
            error = nil
            value = EnrollmentInput.prefix
            selection = current
        }
        .onDisappear {
            review.cancel()
            checking = nil
            cancelTokenReview()
            value = EnrollmentInput.prefix
            room.leavePairingPage(page)
        }
    }

    private var heading: String {
        switch step {
        case .token: return cabinText("Prepare your phone", "スマートフォンを準備")
        case .bluetooth: return cabinText("Find this iPad", "このiPadを見つける")
        case .controls: return cabinText("Choose your controls", "操作方法を選ぶ")
        case .complete: return cabinText("Your room is ready", "部屋の準備ができました")
        }
    }

    @ViewBuilder private var token: some View {
        if bus.link.status == .damaged {
            Section {
                Label(cabinText("This pairing is no longer valid. Save your token and pair this iPad again.",
                                "ペアリングが無効になりました。トークンを保存して、このiPadをもう一度接続してください。"),
                      systemImage: "exclamationmark.triangle")
                RegistrationRemoval(recovery: false)
            }
        }
        Section {
            Text(cabinText("Sign in to Muse on a separate phone. Both devices need internet access. Bluetooth lets the phone find this iPad during setup.",
                           "別のスマートフォンでMuseにサインインします。両方の端末をインターネットに接続してください。設定中はBluetoothでこのiPadを見つけます。"))
            Link(cabinText("Review SDK terms", "SDK利用規約を確認"), destination: URL(string: "https://gadgets.muse.ai/sdk-terms")!)
            Link(cabinText("Get your personal SDK token", "自分のSDKトークンを取得"), destination: URL(string: "https://gadgets.muse.ai/settings/sdk-tokens")!)
        }
        Section {
            if saved {
                Label(cabinText("Token saved", "トークンは保存済みです"), systemImage: "checkmark.shield")
            }
            SecureField(cabinText("Paste or type your token", "トークンを入力またはペースト"), text: tokenEditor)
                .lineLimit(1).privacySensitive()
                .focused($editing).textInputAutocapitalization(.never).autocorrectionDisabled()
                .keyboardType(.asciiCapable)
                .submitLabel(.done)
                .onSubmit { submitToken() }
                .accessibilityIdentifier("setup.token")
            HStack {
                Text("\(EnrollmentInput.count(value)) / 48")
                    .monospacedDigit().accessibilityIdentifier("setup.tokenCount")
                if EnrollmentInput.token(value) != nil {
                    Label(cabinText("Valid format", "形式は正しいです"), systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                } else if EnrollmentInput.count(value) >= 48 {
                    Label(cabinText("Invalid format", "形式が正しくありません"), systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                } else {
                    Text(cabinText("Incomplete", "入力途中です")).foregroundStyle(.secondary)
                }
            }
            .id("setup.tokenStatus")
            Button(cabinText("Save token", "トークンを保存"), action: submitToken)
                .disabled(!hasInput || waiting).accessibilityIdentifier("setup.save")
            if hasInput {
                Button(cabinText("Cancel editing", "編集を取り消す"), role: .cancel) {
                    editing = false
                    checking = nil
                    waiting = false
                    cancelTokenReview()
                    value = EnrollmentInput.prefix
                    error = nil
                }
            }
        } header: {
            Text(cabinText("Personal SDK token", "個人用SDKトークン"))
        } footer: {
            Text(cabinText("The first 5 characters are filled in. Type the remaining 43 or paste all 48. Keep your token private.",
                           "先頭の5文字は入力済みです。残りの43文字を入力するか、48文字すべてを貼り付けてください。ほかの人に見せないでください。"))
        }
        Section {
            Button(cabinText("Continue", "続ける")) {
                error = nil
                selection = PairingStep.token.continued(in: bus.link)
            }
            .disabled(!saved || hasInput || waiting || PairingStep.token.continued(in: bus.link) == .token)
            .accessibilityIdentifier("setup.continue")
            Button(room.local ? cabinText("Use the room without pairing", "接続せずに部屋を使う") :
                   cabinText("Return to the room", "部屋に戻る")) { room.closeOverlay() }
                .accessibilityIdentifier("setup.defer")
        }
    }

    private func submitToken() {
        editing = false
        guard hasInput, !waiting, step == .token else { return }
        guard let token = EnrollmentInput.token(value) else {
            error = cabinText("Check all 48 characters, starting with mgst_.", "mgst_で始まる48文字すべてを確認してください。")
            return
        }
        reviewToken(token)
    }

    private func reviewToken(_ token: String) {
        guard let prepare = bus.reviewRegistration else { error = verificationHelp; return }
        cancelTokenReview()
        let attempt = UUID()
        checking = attempt
        waiting = true
        error = nil
        Task {
            defer {
                if checking == attempt { checking = nil; waiting = false }
            }
            do {
                let choice = try await prepare(.token(token))
                guard checking == attempt, !Task.isCancelled, EnrollmentInput.token(value) == token else {
                    bus.cancelRegistration(choice)
                    return
                }
                if choice.effect.requiresConfirmation {
                    tokenReview = choice
                    replacing = true
                } else { save(choice, approved: false) }
            } catch LinkFailure.busy { if checking == attempt { self.error = registrationBusy } }
            catch { if checking == attempt { self.error = verificationHelp } }
        }
    }

    private func cancelTokenReview() {
        if let tokenReview { bus.cancelRegistration(tokenReview) }
        tokenReview = nil
        replacing = false
    }

    private func save(_ choice: LinkRegistrationReview, approved: Bool) {
        tokenReview = nil
        guard let token = EnrollmentInput.token(value), let save = bus.saveToken else {
            bus.cancelRegistration(choice)
            return
        }
        do {
            try save(token, choice, approved)
            value = EnrollmentInput.prefix
            error = nil
        } catch LinkFailure.busy {
            self.error = registrationBusy
        } catch {
            self.error = cabinText("Couldn’t save the token. Check your registration and try again.",
                                   "保存できませんでした。登録情報を確認してやり直してください。")
        }
    }

    private func beginPairing(eraseApproved: Bool) {
        guard let decision = review.id, step == .bluetooth else { return }
        waiting = true
        Task {
            defer { waiting = false }
            do { try await review.confirm(decision, in: bus, eraseApproved: eraseApproved) }
            catch is CancellationError { return }
            catch {
                self.error = bus.link.pairingDetail ?? cabinText("Pairing stopped. Check Bluetooth and retry.",
                                                                 "接続を停止しました。Bluetoothを確認してやり直してください。")
            }
        }
    }

    @ViewBuilder private var bluetooth: some View {
        Section {
            Text(cabinText("In Muse on your phone, open Settings → Devices. In developer options, allow community devices. Pair in a private place.",
                           "スマートフォンのMuseで「設定」→「デバイス」を開き、開発者向けオプションでコミュニティデバイスを許可します。周囲に人がいない場所で接続してください。"))
            if let name = bus.link.deviceName { Text(name).font(.title3.monospaced().bold()) }
            Text(cabinText("Start below, then add the matching name in Muse and finish on the phone.",
                           "下のボタンで開始し、Museで同じ名前を追加して、スマートフォンで設定を完了します。"))
            if let detail = bus.link.pairingDetail { Text(detail) }
            if let end = bus.link.pairingEnds, bus.link.status == .enrolling, end > Date.now {
                LabeledContent(cabinText("Time remaining", "残り時間")) {
                    Text(timerInterval: Date.now...max(Date.now, end), countsDown: true, showsHours: false)
                        .font(.title.monospacedDigit())
                        .accessibilityIdentifier("setup.timeRemaining")
                }
            }
            if let notice = step.startNotice(in: bus.link, waiting: waiting) {
                VStack(alignment: .leading, spacing: 8) {
                    Label(cabinText("Before you start", "開始前にご確認ください"), systemImage: "info.circle")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Text(notice)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("setup.beforePairing")
                }
                .accessibilityElement(children: .contain)
                Button(cabinText("Start pairing", "ペアリングを開始")) {
                    error = nil
                    guard review.request(in: bus) else {
                        error = cabinText("Check the saved token and try again.", "保存済みトークンを確認してもう一度お試しください。")
                        return
                    }
                    if review.needsConfirmation { confirmingPairing = true }
                    else { beginPairing(eraseApproved: false) }
                }
                .disabled(bus.startPairing == nil)
                .accessibilityIdentifier("setup.startPairing")
            } else {
                Button(cabinText("Stop pairing", "ペアリングを停止"), role: .destructive) {
                    review.cancel()
                    waiting = false
                    bus.stopPairing()
                }
            }
            Button(cabinText("Edit token", "トークンを編集")) { review.cancel(); bus.stopPairing(); selection = .token; error = nil }
        }
    }

    @ViewBuilder private func options(for owner: String) -> some View {
        let session = room.accessSession
        Section {
            Text(cabinText("When connected, tap Muse to talk. Wake listening stays local until a conversation begins. Speech in a conversation goes to Muse.",
                           "接続中はMuseをタップすると話しかけられます。呼びかけの検出はiPad内で行い、会話が始まると音声がMuseに届きます。"))
            if let choose = bus.setWake {
                if bus.media.wakeEnabled {
                    Label(cabinText("Wake listening allowed", "待ち受けを許可済み"), systemImage: "checkmark.circle")
                } else {
                    Button(cabinText("Allow listening for Hey Muse", "「Hey Muse」の待ち受けを許可")) {
                        guard selection.accepts(.controls(owner), in: room, session: session) else { return }
                        choose(true)
                    }
                    .accessibilityIdentifier("setup.allowWake")
                }
                Text(cabinText("Optional. You can change permission in Conversation settings. Hands-free answers to invitations need a separate choice.",
                               "待ち受けは任意です。会話の設定で許可を変更できます。お誘いに声で返事するには、別に許可が必要です。"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text(cabinText("Without a passcode, anyone using this iPad can change settings.",
                           "パスコードを設定しない場合、このiPadを操作する人が設定を変更できます。"))
            NavigationLink { PasscodeEditor() } label: {
                Label(bus.passcodeSet ? cabinText("Change passcode", "パスコードを変更") :
                    cabinText("Set a passcode", "パスコードを設定"), systemImage: "lock.shield")
            }
            Button(bus.passcodeSet ? cabinText("Continue", "続ける") :
                   cabinText("Set up later", "あとで設定")) {
                guard selection.accepts(.controls(owner), in: room, session: session) else { return }
                selection = PairingStep.controls(owner).continued(in: bus.link)
            }
        }
    }

    @ViewBuilder private func finish(for owner: String) -> some View {
        let session = room.accessSession
        Section {
            HStack {
                if bus.link.vaultAccess == .ready, let url = bus.link.avatar, let image = UIImage(contentsOfFile: url.path) {
                    Image(uiImage: image).resizable().scaledToFill().frame(width: 66, height: 66).clipShape(Circle())
                } else {
                    Image(systemName: "person.crop.circle.fill").font(.largeTitle)
                }
                Text(bus.link.name).font(.title)
            }
            if bus.link.waitingForService {
                Text(bus.link.status.caption).font(.headline)
                Text(cabinText("Your pairing is saved. You can use the room offline and talk when Muse reconnects.",
                               "ペアリングは保存されています。オフラインでも部屋は使えます。会話は再接続後に始められます。"))
            }
            Text(cabinText("When connected, tap Muse to talk. The red button ends a conversation. The gear opens Settings.",
                           "接続中はMuseをタップして会話を始め、赤いボタンで終了します。歯車から設定を開けます。"))
            Button(cabinText("Enter the room", "部屋に入る")) {
                guard selection.accepts(.complete(owner), in: room, session: session) else { return }
                room.closeOverlay()
            }
        }
    }
}
#endif
