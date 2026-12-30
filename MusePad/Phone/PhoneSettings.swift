#if os(iOS)
import SwiftUI
import UIKit

private enum PhoneAction: Identifiable {
    case require, release, unlock, forget, enableNotes, saveCalls, voice(UUID), remove(PhoneScope), reset

    var id: String {
        if case .voice(let id) = self { return id.uuidString }
        return heading
    }
    var destructive: Bool {
        switch self {
        case .remove, .forget, .reset: return true
        default: return false
        }
    }
    var heading: String {
        switch self {
        case .require: return cabinText("Require this iPhone?", "このiPhoneを必須にしますか？")
        case .release: return cabinText("Allow conversations without iPhone?", "iPhoneなしで会話できるようにしますか？")
        case .unlock: return cabinText("Allow nearby iPhone for owner checks?", "近くのiPhoneで本人確認を許可しますか？")
        case .forget: return cabinText("Remove iPhone trust?", "iPhoneの登録を解除しますか？")
        case .enableNotes: return cabinText("Show notes in the room?", "部屋にメモを表示しますか？")
        case .saveCalls: return cabinText("Keep observed call activity?", "確認できた通話の履歴を残しますか？")
        case .voice: return cabinText("Allow spoken decisions during voice conversations?", "音声での会話中に声での確認を許可しますか？")
        case .remove(let scope): return cabinText("Delete ", "削除しますか？　") + scope.title
        case .reset: return cabinText("Reset all phone data?", "電話データをリセットしますか？")
        }
    }
    var detail: String {
        switch self {
        case .require:
            return cabinText("Talking, wake listening and invitations stop when either app leaves the foreground or the phone cannot be verified. To recover, open Phone settings with your usual settings access and turn this restriction off.",
                             "どちらかのアプリが非アクティブになるか、iPhoneを確認できなくなると会話、呼びかけ、お誘いを停止します。復旧するには通常どおり設定を開き、「スマートフォン」でこの制限をオフにしてください。")
        case .release:
            return cabinText("This keeps any registered iPhone and does not authorize sharing with Muse.",
                             "登録済みのiPhoneはそのままです。Museへの共有は許可されません。")
        case .unlock:
            return cabinText("While this iPhone is verified nearby, anyone at the iPad can open Settings and approve protected actions without the settings passcode. This cannot identify who is holding the phone. Sharing still needs separate permission.",
                             "登録したiPhoneを確認できる間は、iPadの前にいる人が設定用パスコードなしで設定を開き、保護された操作を承認できます。持ち主かどうかは判別できません。共有には個別の許可が必要です。")
        case .forget:
            return cabinText("This deletes the pairing and its notes, cancels requests and clears recurring approvals. If you require an iPhone, conversations stay blocked until you reconnect a new phone or turn off that restriction separately.",
                             "登録と受信メモを削除し、保留中の依頼と継続許可を解除します。iPhoneが必須の場合、新しい端末を登録するか制限を別途オフにするまで会話できません。")
        case .enableNotes:
            return cabinText("Everyone in the room may see notes sent manually from your iPhone. Notes stay encrypted on this iPad for up to seven days. This does not grant Muse read access.",
                             "iPhoneから手動で送ったメモが部屋にいる人に見えることがあります。メモはこのiPadで暗号化して最長7日間保存します。Museの読み取りは別に許可します。")
        case .voice:
            return cabinText("Anyone nearby could say yes to share private data once or open a single number in the system dialer. The iPad listens only while a request is visible in an active voice conversation. Recognition stays on this iPad. Use touch for ongoing access and when a settings passcode is set.",
                             "近くの人の「はい」でも、個人情報を一度だけ共有したり、候補が1件の発信画面を開いたりできます。音声で会話中に確認画面を表示している間だけ、このiPad内で認識します。継続許可と、設定用パスコードがある場合の確認にはタッチが必要です。")
        case .saveCalls:
            return cabinText("Save only times and call states reported here. No caller identities or audio. History stays encrypted for up to seven days. Muse needs separate permission.",
                             "ここで確認できた通話の時刻と状態だけを保存します。相手の情報や音声は含みません。履歴は暗号化し、最長7日間保存します。Museへの共有は別に許可します。")
        case .remove(let scope):
            if scope == .contacts {
                return cabinText("This clears the lookup list. It does not edit the system address book.",
                                 "検索対象から全員を外します。端末の連絡先は変更しません。")
            }
            return cabinText("This erases the history from this iPad. Previously shared copies may remain with Muse.",
                             "このiPadの履歴を消去します。以前共有したデータがMuse側に残ることがあります。")
        case .reset:
            return cabinText("This deletes phone trust, restrictions, selected contacts, notes, call history and approvals from this iPad. It does not delete system contacts or remote copies.",
                             "このiPadのiPhone登録、制限、連絡先の選択、メモ、通話履歴、許可を削除します。端末の連絡先や共有済みデータは削除しません。")
        }
    }
}

struct PhoneSettings: View {
    @ObservedObject var phone: MusePhone
    @ObservedObject var radio: PhoneRadio
    @Environment(\.openURL) private var openURL
    @State private var number = ""
    @State private var decision: PhoneAction?
    private var preferences: PhonePreferences { phone.archive.preferences }
    private var trust: PhoneTrust? { phone.archive.trust }
    private var history: PhoneHistory { phone.archive.history }

    var body: some View {
        Group {
            if !phone.registrationAvailable || !phone.settingsVisible {
                Text(cabinText("Phone data is unavailable until this iPad is unlocked and registration is verified. Reopen Phone settings after verification.",
                               "iPadのロック解除と登録情報の確認が終わるまで、電話データを表示できません。確認後に「スマートフォン」設定を開き直してください。"))
                    .padding()
            } else if let review = phone.review, review.local {
                PhoneDecisionPanel(phone: phone, question: review).id(review.id)
            } else {
                Form {
                    if phone.callInProgress {
                        Label(cabinText("During a call, you can stop saving, revoke access or delete data. Wait until the call ends to dial, grant access, pair an iPhone or change the iPhone requirement.",
                                        "通話中も保存の停止、許可の取り消し、データの削除ができます。発信、許可の追加、iPhoneの登録、会話に必要な端末の設定変更は通話終了後に行ってください。"),
                              systemImage: "phone.fill")
                            .font(.callout)
                            .accessibilityIdentifier("phone.settings.callInProgress")
                    }
                    if let message = phone.feedback { Text(message).font(.callout) }
                    if phone.damaged || !phone.loaded {
                        recovery.disabled(phone.callInProgress)
                    } else {
                        dialer.disabled(!phone.canConfigure)
                        nearby
                        directory
                        notes
                        activity
                        sharing
                        voice
                        limits
                    }
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .privacySensitive()
        .accessibilityIdentifier("phone.settings")
        .onAppear { phone.enterSettings() }
        .onDisappear { if phone.choosing == nil { phone.leaveSettings() } }
        .onChange(of: phone.sessionRevision) { _, _ in
            number = ""
            decision = nil
        }
        .onChange(of: phone.speechApproval) { _, approval in
            if case .voice(let id)? = decision, approval != id { decision = nil }
        }
        .onChange(of: phone.callInProgress) { _, busy in
            if busy {
                number = ""
                decision = nil
            }
        }
        .sheet(item: $phone.choosing) { selection in
            PhoneContactPicker { person in phone.picked(person, selection: selection) }
        }
        .alert(item: $decision) { item in
            let cancel = Alert.Button.cancel(Text(cabinText("Cancel", "キャンセル"))) {
                if case .voice(let id) = item { phone.cancelSpokenDecisions(id) }
            }
            let action: Alert.Button = item.destructive ?
                .destructive(Text(cabinText("Remove", "削除"))) { perform(item) } :
                .default(Text(cabinText("Confirm", "確認"))) { perform(item) }
            return Alert(title: Text(item.heading), message: Text(item.detail), primaryButton: action, secondaryButton: cancel)
        }
    }

    private func perform(_ item: PhoneAction) {
        switch item {
        case .require: phone.setGate(true)
        case .release: phone.setGate(false)
        case .unlock: phone.setOwnerAccess(true)
        case .forget: phone.forget()
        case .enableNotes: phone.enableNotes(true)
        case .saveCalls: phone.saveCalls(true)
        case .voice(let id): phone.setSpokenDecisions(true, confirming: id)
        case .remove(let scope): phone.eraseHistory(scope)
        case .reset: phone.recover(erase: true)
        }
    }

    private var recovery: some View {
        Section {
            if let message = phone.restrictionRecovery {
                Text(message)
                Button(cabinText("Retry saving changes", "変更の保存を再試行")) { phone.recover(erase: false) }
                    .accessibilityIdentifier("phone.retrySaving")
            } else {
                Text(cabinText("Saved phone settings could not be verified. Conversations stay paused until the settings are available.",
                               "保存した電話設定を確認できません。設定を確認するまで会話を停止します。"))
                Button(cabinText("Retry after unlocking", "ロック解除後に再試行")) { phone.recover(erase: false) }
            }
            if phone.damaged {
                Button(cabinText("Reset phone data", "電話データをリセット"), role: .destructive) { decision = .reset }
            }
        }
    }

    private var dialer: some View {
        Section {
            Button {
                phone.choose(.once)
            } label: {
                Label(cabinText("Choose a contact just once", "今回だけ連絡先を選択"), systemImage: "person.crop.circle")
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("phone.picker")
            TextField(cabinText("Phone number", "電話番号"), text: $number)
                .keyboardType(.phonePad)
                .textContentType(.telephoneNumber)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .frame(minHeight: 44)
                .accessibilityIdentifier("phone.number")
            Button {
                phone.localNumber(number)
                if phone.review != nil { number = "" }
            } label: {
                Label(cabinText("Review number", "番号を確認"), systemImage: "phone")
                    .frame(minHeight: 44)
            }
            .disabled(number.isEmpty)
            .accessibilityIdentifier("phone.review")
        } header: {
            Text(cabinText("Calls from this iPad", "このiPadからの通話"))
        } footer: {
            Text(cabinText("Selecting a contact works without a phone service and does not add it to Muse lookup. A supported calling app or Calls on Other Devices is needed to open a number. The system chooses the route. For emergency calls, use a phone directly.",
                           "通話サービスがなくても連絡先を選べます。Museの検索対象には加えません。発信には対応アプリまたは「ほかのデバイスでの通話」が必要で、経路はシステムが選びます。緊急時は電話機から直接かけてください。"))
        }
    }

    private var nearby: some View {
        Section {
            Label(radio.status.isEmpty ? cabinText("No live iPhone", "接続中のiPhoneなし") : radio.status,
                  systemImage: radio.verified ? "checkmark.shield.fill" : "iphone")
                .font(.headline)
            if let trust {
                LabeledContent(cabinText("Registered pair ID", "登録ID"), value: trust.identity.label)
                LabeledContent(cabinText("Last confirmed", "最終確認")) {
                    Text(radio.lastSeen ?? trust.lastProof, format: .dateTime.month().day().hour().minute().second())
                }
            }
            Text(cabinText("Use the separate MusePad iPhone helper. Open both apps in a private place, start on iPhone, then find the session here. Compare all five code groups on both devices. A device name or speaker connection proves nothing.",
                           "別途インストールするiPhone版MusePadを使います。周囲に人がいない場所で両アプリを開き、iPhoneで開始してからここで検索します。両方に表示された5組のコードをすべて照合してください。端末名やスピーカー接続だけでは確認できません。"))
                .font(.footnote).foregroundStyle(.secondary)
            if radio.running {
                search
            } else {
                Button(trust == nil ? cabinText("Find an iPhone", "iPhoneを探す") : cabinText("Reconnect", "再接続")) {
                    phone.connect()
                }
                .disabled(!phone.canConfigure)
                .accessibilityIdentifier("phone.find")
                if radio.needsSettings { openSettings }
            }
            if trust != nil {
                Toggle(cabinText("Reconnect automatically", "自動再接続"), isOn: Binding(
                    get: { preferences.autoConnect }, set: { phone.setAutoConnect($0) }))
                    .disabled(phone.callInProgress && !preferences.autoConnect)
            }
            Toggle(cabinText("Require iPhone to talk", "会話にはiPhoneが必要"), isOn: Binding(
                get: { preferences.requiresPhone }, set: { decision = $0 ? .require : .release }))
                .disabled(phone.callInProgress || (!preferences.requiresPhone && !radio.verified))
                .accessibilityIdentifier("phone.require")
            if preferences.requiresPhone && !radio.verified {
                Text(cabinText("Conversation is blocked. Reconnect or turn off this restriction here.",
                               "会話を停止中です。再接続するか、ここで制限をオフにしてください。"))
                    .font(.callout.bold())
            }
            if trust != nil {
                if phone.bus.passcodeSet {
                    Toggle(cabinText("Allow iPhone to unlock Settings and owner checks", "iPhoneで設定のロック解除と本人確認を許可"),
                           isOn: Binding(get: { preferences.allowOwnerAccess }, set: {
                        if $0 { decision = .unlock } else { phone.setOwnerAccess(false) }
                    })).disabled(!preferences.allowOwnerAccess && (!radio.verified || phone.callInProgress))
                } else {
                    Text(cabinText("Set a settings passcode before allowing an iPhone to unlock Settings.",
                                   "iPhoneで設定を開くには、先に設定用パスコードを作成してください。"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button(cabinText("Remove trusted iPhone", "iPhoneの登録を解除"), role: .destructive) { decision = .forget }
            }
        } header: {
            Text(cabinText("Trusted iPhone · optional", "信頼するiPhone・任意"))
        } footer: {
            Text(cabinText("Both apps must stay open and unlocked. Backgrounding either app can interrupt verification. Automatic reconnection tries about every 30 seconds while open. iPad passcode recovery is separate. Phone presence alone never grants Muse access to private data.",
                           "両アプリを開き、端末をロックしないでください。バックグラウンドになると確認が途切れることがあります。自動再接続は使用中に約30秒ごとに試みます。iPadによるパスコード復旧は別の機能です。近くにiPhoneがあるだけでは個人情報はMuseに共有されません。"))
        }
    }

    @ViewBuilder private var search: some View {
        if let end = radio.deadline {
            LabeledContent(cabinText("Time left", "残り時間")) {
                Text(timerInterval: end.addingTimeInterval(-120)...end, countsDown: true).monospacedDigit()
            }
        }
        ForEach(radio.options) { option in
            Button { if phone.canConfigure { radio.select(option.id) } } label: {
                Label(option.name, systemImage: "iphone.gen3").frame(minHeight: 44)
            }
            .disabled(!phone.canConfigure)
        }
        if let code = radio.comparison {
            Text(verbatim: code).font(.title3.monospaced().bold())
            if !radio.accepted {
                Button(cabinText("Codes match · trust this iPhone", "一致を確認してこのiPhoneを登録")) {
                    if phone.canConfigure { radio.confirm(code) }
                }
                .disabled(!phone.canConfigure)
            }
        }
        Button(radio.live ? cabinText("Disconnect and stop reconnecting", "切断して自動再接続を停止") :
                   cabinText("Stop verification", "確認を中止"), role: .destructive) { phone.disconnect() }
    }

    private var openSettings: some View {
        Button(cabinText("Open iPad Settings", "iPadの設定を開く")) {
            if phone.canConfigure, let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
        .disabled(!phone.canConfigure)
    }

    private var directory: some View {
        Section {
            switch phone.contactsPermission {
            case .undecided:
                Button(cabinText("Allow selected contact lookup", "選択した連絡先の検索を許可")) { phone.requestDirectory() }
                    .disabled(!phone.canConfigure)
                    .accessibilityIdentifier("phone.contacts.allow")
            case .restricted:
                Text(cabinText("Contacts access is restricted on this device.", "この端末では連絡先へのアクセスが制限されています。"))
            case .denied:
                Text(cabinText("Lookup is off. Allow Contacts in Settings, or pick a person just once above.",
                               "検索はオフです。設定で連絡先を許可するか、上で今回だけ使う人を選んでください。"))
                openSettings
            case .allowed, .limited:
                if phone.contactsPermission == .limited {
                    Text(cabinText("Limited iPad access. Only permitted people can be added.", "iPadのアクセスは制限中です。許可済みの人だけ追加できます。"))
                    openSettings
                }
                Button {
                    phone.choose(.lookup)
                } label: {
                    Label(cabinText("Add a person for lookup", "検索対象に1人追加"), systemImage: "person.badge.plus")
                        .frame(minHeight: 44)
                }
                .disabled(!phone.canConfigure || preferences.selectedContacts.count >= 32)
            }
            ForEach(phone.directory, id: \.identifier) { person in
                HStack(alignment: .center) {
                    Text(verbatim: person.name.isEmpty ? cabinText("Unnamed contact", "名前のない連絡先") : person.name)
                    Spacer()
                    Button(cabinText("Remove", "外す"), role: .destructive) { phone.unselect(person.identifier) }
                        .buttonStyle(.borderless)
                        .frame(minHeight: 44)
                }
            }
            if !preferences.selectedContacts.isEmpty {
                if phone.directory.count < preferences.selectedContacts.count {
                    Text(cabinText("Unavailable selections stay private.", "アクセスできない連絡先は共有されません。"))
                        .foregroundStyle(.secondary)
                }
                Button(cabinText("Clear all selections", "選択をすべて解除"), role: .destructive) { decision = .remove(.contacts) }
            }
        } header: {
            Text(cabinText("Look up selected people", "選んだ相手の検索"))
        } footer: {
            Text(cabinText("Only people added here, up to 32, are searchable for dialing and approved Muse requests. iPad contacts can differ from your phone. Adding a person does not let Muse read the directory.",
                           "発信や許可したMuseの依頼で検索できるのは、ここに追加した最大32人です。iPadとスマートフォンの連絡先は異なる場合があります。追加だけではMuseによる読み取りを許可しません。"))
        }
    }

    private var notes: some View {
        Section {
            if trust != nil {
                Toggle(cabinText("Receive and display iPhone notes", "iPhoneのメモを受信して表示"), isOn: Binding(
                    get: { preferences.receivesNotes }, set: {
                        if $0 { decision = .enableNotes } else { phone.enableNotes(false) }
                    }))
                    .disabled(phone.callInProgress && !preferences.receivesNotes)
            } else {
                Text(cabinText("Pair the optional iPhone helper to receive notes you send from it.",
                               "自分で送ったメモを受け取るには、iPhone版MusePadを登録してください。"))
            }
            ForEach(preferences.knownSources.sorted(), id: \.self) { id in
                Toggle(isOn: Binding(get: { !preferences.mutedSources.contains(id) },
                                     set: { phone.allowSource(id, enabled: $0) })) {
                    Text("MusePad · iPhone")
                    Text(verbatim: id).font(.caption)
                }
                .disabled(phone.callInProgress && preferences.mutedSources.contains(id))
            }
            if !history.notices.isEmpty {
                DisclosureGroup(cabinText("Note history", "メモの履歴") + " (\(history.notices.count))") {
                    ForEach(history.notices) { note in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: note.title).font(.headline)
                            Text(verbatim: note.message)
                            Text(note.time, format: .dateTime.month().day().hour().minute()).font(.footnote)
                        }.padding(.vertical, 6)
                    }
                }
                Button(cabinText("Delete note history", "メモの履歴を削除"), role: .destructive) { decision = .remove(.notifications) }
            }
        } header: {
            Text(cabinText("Room notifications", "部屋の通知"))
        } footer: {
            Text(cabinText("Only manually sent MusePad notes are supported. Other apps’ notifications and call events are excluded. Turning off a source stops new display and storage. Earlier notes remain until deleted or expired.",
                           "手動で送信したMusePadのメモだけに対応します。他のアプリの通知や通話は含みません。送信元をオフにすると新しい表示と保存を停止します。以前のメモは削除または期限まで残ります。"))
        }
    }

    private var activity: some View {
        Section {
            Toggle(cabinText("Save observed call states", "確認できた通話の状態を保存"), isOn: Binding(
                get: { preferences.savesCalls }, set: {
                    if $0 { decision = .saveCalls } else { phone.saveCalls(false) }
                }))
                .disabled(phone.callInProgress && !preferences.savesCalls)
                .accessibilityIdentifier("phone.saveCalls")
            if !history.calls.isEmpty {
                DisclosureGroup(cabinText("Call activity", "通話履歴") + " (\(history.calls.count))") {
                    ForEach(history.calls) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.kind.title)
                            Text(item.time, format: .dateTime.month().day().hour().minute()).font(.footnote)
                        }.padding(.vertical, 5)
                    }
                }
                Button(cabinText("Delete call activity", "通話履歴を削除"), role: .destructive) { decision = .remove(.calls) }
            }
        } header: {
            Text(cabinText("Call activity on iPad", "iPadで確認できた通話"))
        } footer: {
            Text(cabinText("CallKit can report some calls on this iPad. It does not identify people or reliably distinguish missed and declined calls. Phone-only calls may be invisible. Notes and call states share an encrypted history of at most 500 events and seven days.",
                           "CallKitでこのiPadの一部の通話を確認します。相手の特定や不在着信と拒否の判別はできません。電話機だけの通話は把握できないことがあります。メモと通話は合わせて最大500件、7日間まで暗号化して保持します。"))
        }
    }

    private var sharing: some View {
        Section {
            ForEach(PhoneScope.allCases, id: \.rawValue) { scope in
                VStack(alignment: .leading, spacing: 4) {
                    Text(scope.title).font(.headline)
                    switch preferences.reads[scope] {
                    case .ask:
                        Text(cabinText("Ask before sharing", "共有前に確認"))
                        Button(cabinText("Block requests", "依頼を停止"), role: .destructive) {
                            phone.allowPrompts(scope, enabled: false)
                        }.buttonStyle(.borderless).frame(minHeight: 44)
                    case .ongoing:
                        Text(cabinText("Ongoing access allowed", "継続許可中"))
                        Button(cabinText("Revoke access", "許可を取り消す"), role: .destructive) {
                            phone.allowPrompts(scope, enabled: false)
                        }.buttonStyle(.borderless).frame(minHeight: 44)
                    case .blocked:
                        Text(cabinText("Blocked", "停止中"))
                        Button(cabinText("Allow requests again", "確認を再開")) { phone.allowPrompts(scope, enabled: true) }
                            .buttonStyle(.borderless).frame(minHeight: 44)
                            .disabled(!phone.canConfigure)
                    }
                }
            }
        } header: {
            Text(cabinText("What Muse can read", "Museの読み取り許可"))
        } footer: {
            Text(cabinText("Sharing is optional for each category. Declining a request or waiting 40 seconds blocks that category until you enable requests again. Deleting local history cannot remove copies already shared.",
                           "読み取りは種類ごとに選べます。拒否または40秒の時間切れで、その種類の依頼は再開するまで停止します。このiPadの履歴を削除しても共有済みのデータは削除できません。"))
        }
    }

    private var voice: some View {
        let permission = phone.speechPermission
        let enabled = preferences.spokenDecisions == true
        return Section {
            Toggle(cabinText("Accept a spoken yes or no", "「はい」「いいえ」を声で受け付ける"), isOn: Binding(
                get: { preferences.spokenDecisions == true },
                set: { value in
                    if !value { phone.setSpokenDecisions(false) }
                    else if let id = phone.prepareSpokenDecisions() { decision = .voice(id) }
                }))
                .disabled(!enabled && (permission != .allowed || phone.requestingSpeech ||
                                       phone.bus.passcodeSet || phone.callInProgress))
                .accessibilityIdentifier("phone.spokenDecisions")
            if phone.bus.passcodeSet {
                Text(cabinText("A settings passcode is set. Use touch for every decision.",
                               "設定用パスコードがあるため、すべての確認にタッチが必要です。"))
            } else if phone.requestingSpeech {
                Text(cabinText("Waiting for iPad permission. After allowing access, turn on the switch and confirm.",
                               "iPadの許可を待っています。許可した後、このスイッチをオンにして確認してください。"))
            } else if permission == .undecided {
                Text(cabinText("Allow Speech Recognition first. Then return here, turn on the switch and confirm. Permission alone leaves spoken answers off.",
                               "まずiPadの音声認識を許可してください。許可しただけではオンになりません。ここに戻り、スイッチをオンにして確認してください。"))
                Button(cabinText("Allow Speech Recognition", "音声認識を許可")) { phone.requestSpeechPermission() }
                    .disabled(!phone.canConfigure)
                    .accessibilityIdentifier("phone.allowSpeech")
            } else if permission == .denied {
                Text(cabinText("Speech Recognition is off or restricted. Check iPad Settings, then return here and turn on the switch. You can still use touch.",
                               "音声認識がオフまたは制限中です。iPadの設定を確認し、ここに戻ってスイッチをオンにしてください。タッチは引き続き使えます。"))
                openSettings
            } else if phone.speechUnavailable {
                Text(cabinText("On-device recognition is unavailable. Check your language and try again, or use touch.",
                               "端末内で認識できません。言語を確認して再試行するか、タッチを使ってください。"))
            } else if !enabled {
                Text(cabinText("Speech Recognition is allowed. To use spoken answers, turn on the switch and confirm.",
                               "音声認識は許可済みです。声で返事をするには、スイッチをオンにして確認してください。"))
                    .accessibilityIdentifier("phone.confirmSpeech")
            }
        } header: {
            Text(cabinText("During a voice conversation", "音声での会話中"))
        } footer: {
            Text(cabinText("While a phone request is visible, Muse receives no microphone audio. If enabled, this iPad can recognize one short answer locally. Yes shares once or opens the only proposed number. No declines. Anyone nearby can speak. Use touch for multiple choices, ongoing access or unavailable recognition.",
                           "電話の確認画面を表示中はマイクの音声をMuseに送りません。有効にすると、このiPadで短い返事を1回だけ認識します。「はい」は今回のみ共有、または候補1件の発信画面を開き、「いいえ」は拒否します。近くの人の声にも反応します。複数候補や継続許可、認識できない場合は画面で確認してください。"))
        }
    }

    private var limits: some View {
        Section {
            Label(cabinText("Call recording is off and unavailable", "通話録音はオフ・利用不可"), systemImage: "mic.slash")
            Text(cabinText("Use the call provider to answer, decline, end, mute or transfer calls. MusePad cannot access system call audio, record a call, start a private aside or send a recording to Muse.",
                           "応答、拒否、終了、消音、転送は通話アプリで行ってください。MusePadではシステムの通話音声の取得、録音、通話中の非公開会話、Museへの録音送信はできません。"))
                .foregroundStyle(.secondary)
        } header: {
            Text(cabinText("System controls", "システム側の操作"))
        }
    }
}
#endif
