/// Match the two setup paths and explain recovery without changing the
/// presence requirement or releasing the owner's audio pause.
struct PhoneConnectionGuide {
    let registered: Bool

    func setup(in language: CabinLanguage = .current) -> String {
        if registered {
            return language.select(
                "To reconnect, open both MusePad apps in private and allow presence on the registered iPhone. If reconnecting manually, choose its session here. MusePad verifies the saved pairing. The five code groups appear only during initial pairing.",
                "再接続するときは、周囲に人がいない場所で両方のMusePadを開き、登録したiPhoneで在席確認を許可してください。手動で再接続するときは、ここでそのセッションを選びます。保存した登録情報で確認するため、5組のコードは初回登録時だけ表示されます。",
                "重新连接时，请在私密场所打开两台设备上的 MusePad，并在已配对的 iPhone 上允许确认在附近。手动重新连接时，在此选择该会话。MusePad 会验证已保存的配对信息。仅首次配对时显示五组代码。",
                "重新連線時，請在私人場所開啟兩部裝置上的 MusePad，並在已配對的 iPhone 上允許確認在附近。手動重新連線時，在此選擇該工作階段。MusePad 會驗證已儲存的配對資訊。只有首次配對時會顯示五組代碼。")
        }
        return language.select(
            "Use the separate MusePad iPhone helper. Open both apps in a private place, start pairing on iPhone, then find the session here. Compare all five code groups on both devices. A device name or speaker connection proves nothing.",
            "別途インストールするiPhone版MusePadを使います。周囲に人がいない場所で両アプリを開き、iPhoneで登録を開始してからここで検索します。両方に表示された5組のコードをすべて照合してください。端末名やスピーカー接続だけでは確認できません。",
            "请使用单独的 MusePad iPhone 助手。在私密场所打开两个应用，先在 iPhone 上开始配对，再在这里查找配对会话。请对照两台设备核对全部五组代码。设备名称或扬声器连接都不能证明身份。",
            "請使用獨立的 MusePad iPhone 助手。在私人場所開啟兩個 App，先在 iPhone 上開始配對，再在這裡尋找配對工作階段。請比對兩部裝置上的全部五組代碼。裝置名稱或揚聲器連線都不能證明身分。")
    }

    static func stopTitle(live: Bool, autoConnect: Bool, in language: CabinLanguage = .current) -> String {
        switch (live, autoConnect) {
        case (true, true):
            return language.select("Disconnect and turn off automatic reconnection", "切断して自動再接続をオフにする",
                                   "断开连接并关闭自动重新连接", "中斷連線並關閉自動重新連線")
        case (false, true):
            return language.select("Stop verification and turn off automatic reconnection", "確認を中止して自動再接続をオフにする",
                                   "停止验证并关闭自动重新连接", "停止驗證並關閉自動重新連線")
        case (true, false):
            return language.select("Disconnect", "切断", "断开连接", "中斷連線")
        case (false, false):
            return language.select("Stop verification", "確認を中止", "停止验证", "停止驗證")
        }
    }

    func restriction(required: Bool, verified: Bool, pause: CompanionCallPause, callInProgress: Bool,
                     in language: CabinLanguage = .current) -> String? {
        guard required, !verified else { return nil }
        let connection = registered
            ? language.select("reconnect your iPhone", "再接続", "重新连接 iPhone", "重新連接 iPhone")
            : language.select("pair an iPhone", "iPhoneを登録", "配对 iPhone", "配對 iPhone")
        if pause.manual != nil {
            return language.select(
                "Conversation paused. Check on your iPhone that all calls have ended. Manually release any remaining audio pause in Settings → Phone. Then \(connection) or review the restriction.",
                "会話を停止中です。iPhoneですべての通話が終わったことを確認してください。音声の一時停止が続いている場合は「設定」→「スマートフォン」で手動で解除してください。その後、\(connection)するか、制限を見直してください。",
                "对话已暂停。请先在 iPhone 上确认所有通话均已结束。如果音频仍处于暂停状态，请到“设置”→“手机”手动解除暂停。然后可\(connection)或调整限制。",
                "對話已暫停。請先在 iPhone 上確認所有通話均已結束。如果音訊仍處於暫停狀態，請到「設定」→「手機」手動解除暫停。然後可\(connection)或調整限制。")
        }
        if callInProgress {
            return language.select(
                "Conversation paused. Once all calls have ended, \(connection) or review the restriction in Settings → Phone.",
                "会話を停止中です。すべての通話が終わってから、「設定」→「スマートフォン」で\(connection)するか、制限を見直してください。",
                "对话已暂停。请等所有通话结束后，再到“设置”→“手机”\(connection)或调整限制。",
                "對話已暫停。請等所有通話結束後，再到「設定」→「手機」\(connection)或調整限制。")
        }
        return language.select(
            "Conversation paused. In Settings → Phone, \(connection) or turn off the restriction.",
            "会話を停止中です。「設定」→「スマートフォン」で\(connection)するか、制限をオフにしてください。",
            "对话已暂停。请在“设置”→“手机”\(connection)或关闭此限制。",
            "對話已暫停。請在「設定」→「手機」\(connection)或關閉此限制。")
    }
}

#if os(iOS)
import Combine
import Contacts
import CoreBluetooth
import CryptoKit
import Foundation
import SwiftUI
import UIKit

/// The Bluetooth prompt may briefly inactivate the app. Only the original
/// Phone settings visit may continue that search, on the first return.
struct PhoneBluetoothReturn {
    enum Outcome {
        case resume(PhoneSearchWindow)
        case refusal(CBManagerAuthorization)
        case expired
    }

    private var request: (visit: UUID, window: PhoneSearchWindow)?

    mutating func begin(_ authorization: CBManagerAuthorization, visit: UUID?, window: PhoneSearchWindow?) {
        request = nil
        guard authorization == .notDetermined, let visit, let window, !window.automatic else { return }
        request = (visit, window)
    }

    mutating func cancel() { request = nil }

    mutating func consume(visit: UUID?, at now: ContinuousClock.Instant = .now, date: Date = .now,
                          authorization: @autoclosure () -> CBManagerAuthorization) -> Outcome? {
        defer { self.request = nil }
        guard let request, visit == request.visit else { return nil }
        guard !request.window.expired(at: now, date: date) else { return .expired }
        let result = authorization()
        return result == .allowedAlways ? .resume(request.window) : .refusal(result)
    }
}

struct PhoneArchive: Codable, Equatable {
    var owner: String?
    var preferences = PhonePreferences()
    var history = PhoneHistory()
    var trust: PhoneTrust?
    var environment: EnvironmentHistory?
    // This is a CoreBluetooth routing hint for an optional external lux
    // reading, never identity, nearby proof or an iPhone authorization.
    var lightSensor: UUID?
    var noticePolicyID: UUID?
}

/// A brief departure can interrupt both CallKit observation and the radio.
/// Retain only local observation metadata and the interrupted note scope.
/// A fresh observer and a fresh peer proof remain mandatory on return.
struct PhoneInterruption {
    private struct Scope: Equatable {
        let owner: String?
        let registration: UUID
        let peer: Data?
        let noticePolicy: UUID?
        let requiresPhone, allowsOwnerAccess, receivesNotes, savesCalls: Bool
        let calls, notifications: PhoneAccess
        let muted: Set<String>

        init?(_ archive: PhoneArchive, registration: UUID) {
            // A verified local room has no remote owner. Its registration
            // revision still changes on loss of verification or replacement.
            guard archive.owner?.isEmpty != true else { return nil }
            owner = archive.owner
            self.registration = registration
            peer = archive.trust.map { Data(SHA256.hash(data: $0.identity.key)) }
            noticePolicy = archive.noticePolicyID
            let preferences = archive.preferences
            requiresPhone = preferences.requiresPhone
            allowsOwnerAccess = preferences.allowOwnerAccess
            receivesNotes = preferences.receivesNotes
            savesCalls = preferences.savesCalls
            calls = preferences.reads.calls
            notifications = preferences.reads.notifications
            muted = preferences.mutedSources
        }
    }

    private let scope: Scope
    private let left: ContinuousClock.Instant
    private let calls: ObservedCalls
    private let window: ObservationWindow
    private var notes = NoteRecovery()
    var callIDs: Set<UUID> { calls.exclusionIDs }
    var activeCallIDs: [UUID] { calls.active.map(\.id) }
    func missingDeadline(_ id: UUID) -> ContinuousClock.Instant? { window.missingDeadline(id) }

    static func sameScope(_ prior: PhoneArchive, _ next: PhoneArchive, registration: UUID) -> Bool {
        guard let scope = Scope(prior, registration: registration) else { return false }
        return Scope(next, registration: registration) == scope
    }

    init?(archive: PhoneArchive, registration: UUID, calls: ObservedCalls, window: ObservationWindow,
          notes: NoteRecovery, date: Date, at now: ContinuousClock.Instant) {
        guard let scope = Scope(archive, registration: registration) else { return nil }
        self.scope = scope
        left = now
        self.calls = calls
        self.window = window
        if scope.peer != nil && scope.receivesNotes {
            var interrupted = notes
            interrupted.disconnected(date: date, at: now)
            self.notes = interrupted
        }
    }

    func resume(archive: PhoneArchive, registration: UUID, snapshot: [PhoneObservation],
                at now: ContinuousClock.Instant) -> (calls: ObservedCalls, window: ObservationWindow, notes: NoteRecovery)? {
        guard now >= left, now <= left.advanced(by: .seconds(120)),
              Scope(archive, registration: registration) == scope else { return nil }
        let prior = calls.awaitingConfirmation(in: snapshot, window: window, departed: left, at: now)
        return (prior, window.retaining(prior.trackedIDs), notes)
    }
}

private struct PhoneRecipient: Equatable {
    let owner: String?
    let status: LinkStatus
    let selection: String
    let selectionID: UUID?
    let active: String?
    let activeID: UUID?
    let generation: UInt64
    let storage: LinkChatStorage.State
    let ready: Bool

    init(_ link: RoomLinkState) {
        owner = link.owner
        status = link.status
        selection = link.selection
        selectionID = link.selectionID
        active = link.activeChat
        activeID = link.activeChatID
        generation = link.chatGeneration
        storage = link.chatStorage
        ready = link.vaultAccess == .ready && !link.sending && !link.chatCreating &&
            link.verifiedChatSelection != nil
    }
}

/// A suspended phone request keeps its own service alive. Release its
/// continuation when the room goes away, even without an explicit reset.
/// The room retains this observer, whose callback captures the service weakly.
private final class PhoneRoomLifetime {
    private let retire: @MainActor @Sendable () -> Void
    init(_ retire: @escaping @MainActor @Sendable () -> Void) { self.retire = retire }

    deinit {
        let callback = retire
        Task { @MainActor in callback() }
    }
}

@MainActor final class MusePhone: ObservableObject {
    private(set) weak var bus: RoomBus?
    let radio = PhoneRadio()
    private(set) lazy var environment = EnvironmentMonitor(radio)
    let device: PhoneDevice
    private let archiveStore: PhoneArchiveStore
    private var registration: PhoneRegistration
    private var registrationObserver: AnyCancellable?
    private(set) var registrationRevision = UUID()
    @Published var consultation = PhoneConsultation()
    var consultationRequest: LinkConsultation?
    var consultationWorker: Task<Void, Never>?
    var awaitingCallCheck: Bool {
        !checkOnRestore.isEmpty || audioChecks.values.contains { $0 > .now }
    }
    private var observation = UUID()
    private var priorityPending = false
    private var awaitingProtectedData = false
    private var excludeCurrentCalls = false
    @Published private(set) var archive = PhoneArchive()
    @Published private(set) var loaded = false
    @Published private(set) var damaged = false
    @Published private(set) var calls = ObservedCalls()
    @Published private(set) var companionPause = CompanionCallPause()
    private var pauseConnection: UUID?
    private var pauseOwner: PhoneRegistration?
    @Published private(set) var banners = PhoneBannerStack() {
        didSet {
            let ids = banners.cards.map(\.id)
            if let bus, ids != bus.phoneNoticeIDs { bus.phoneNoticeIDs = ids }
        }
    }
    @Published private(set) var ending: ObservedCalls.Active?
    private(set) var endedAt: Date?
    @Published private(set) var directory = [PhonePerson]()
    @Published private(set) var contactsPermission: PhoneBook.Permission = .undecided
    @Published var feedback: String?
    @Published var review: PhoneReview?
    @Published var voiceEvent: PhoneVoiceEvent?
    var voiceConversation: UUID?
    var voicePrompt: UUID?
    weak var reviewVoiceInput: PhoneVoiceInput?
    var approvedByVoice: UUID?
    @Published var verificationPending = false
    @Published var choosing: PhoneSelection?
    var approval: CheckedContinuation<PhoneAnswer, Never>?
    var timer: Task<Void, Never>?
    var verification: Task<Void, Never>?
    var operationID: UUID?
    var operationRecipient: UUID?
    var operationGate: UInt64?
    // Held from the question through the last transport authorization.
    var operationScope: PhoneScope?
    private(set) var recipient = UUID()
    private(set) var recipientReady = false
    private var destinationObserver: AnyCancellable?
    var dialInProgress = false
    var dialSource: CompanionDialSource?
    @Published var dialJob: CompanionDialJob?
    var dialCheck: Task<Void, Never>?
    var deniedDestinations = PhoneDialRefusals()
    @Published private(set) var settingsVisible = false
    private weak var settingsRoom: RoomController?
    private var settingsSession: UUID?
    @Published private(set) var requestingSpeech = false
    @Published private(set) var speechUnavailable = false
    @Published private(set) var speechApproval: UUID?
    private var passcodeObserver: AnyCancellable?
    @Published private(set) var sessionRevision = UUID()
    private(set) var epoch = UUID()
    private var refreshing: Task<Void, Never>?
    private var reconnect: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var noteExpiry: Task<Void, Never>?
    private var endedExpiry: Task<Void, Never>?
    private var callWatch: Task<Void, Never>?
    private var callWindow = ObservationWindow()
    private var interruption: PhoneInterruption?
    private var subscriptions = [NSObjectProtocol]()
    // Exclusions survive a lock and a temporarily empty observer. Keep no
    // call details, ID, owner or time in this process-only suppression set.
    private var ignoredCalls = Set<Data>()
    // A new observer can initially report no calls. Retiring a card must
    // not also retire the short check for system audio priority.
    private var checkOnRestore = Set<Data>()
    private var audioChecks = [Data: ContinuousClock.Instant]()
    private var lastAttempt: ContinuousClock.Instant?
    private var notes = NoteRecovery()
    private var directoryGeneration = UUID()
    private var active = false
    private var resetting = false
    private enum OwnerErase { case idle, pending, cleared }
    private var ownerErase = OwnerErase.idle
    private var resumePermission = PhoneBluetoothReturn()

    init(_ bus: RoomBus, device: PhoneDevice) {
        self.bus = bus
        self.device = device
        archiveStore = PhoneArchiveStore(device)
        registration = PhoneRegistration(bus.link)
        // Hold admission until the encrypted owner preferences have loaded.
        bus.beginNoticePermissionCheck()
        bus.presenceAllowed = false
        bus.onReset { [weak self] in
            guard let self else { return }
            self.active = false
            self.settingsVisible = false
            self.registration = .unavailable
            self.ownerErase = .pending
            self.clearSession()
        }
        // Registration owns the durable removal journal. A cold retry has
        // no mounted archive, and a successful area may be called again
        // while another area is still pending.
        bus.onOwnerErase(.phone) { [weak self] in
            guard let self, self.ownerErase != .idle, !self.active, !self.loaded else {
                throw LinkFailure.storage
            }
            self.ownerErase = .pending
            guard self.device.protectedData() else { throw LinkFailure.storage }
            try self.archiveStore.erase()
            self.ownerErase = .cleared
        }
        bus.onChange { [weak self] state in self?.reconcile(state) }
        bind(to: bus)
        bus.retain(PhoneRoomLifetime { [weak self] in
            guard let self, self.bus == nil else { return }
            self.registration = .unavailable
            self.registrationRevision = UUID()
            self.suspendRegistration()
            for token in self.subscriptions { NotificationCenter.default.removeObserver(token) }
            self.subscriptions.removeAll()
        })
    }

    static func install(in bus: RoomBus) {
        let service = MusePhone(bus, device: .current())
        bus.retain(service)
        bus.phoneSettings = { AnyView(PhoneSettings(phone: service, radio: service.radio)) }
        bus.phoneCard = { AnyView(PhoneRingCard(phone: service)) }
        bus.phoneOverlay = { AnyView(PhoneOverlay(phone: service)) }
        for command in PhoneOperation.commands({ [weak service] request in
            guard let service else { throw RoomFailure("Phone unavailable.") }
            return try await service.perform(request)
        }) { bus.register(command) }
        service.updateGuide()
        service.bindNotifications()
    }

    private func bind(to bus: RoomBus) {
        bus.prepareAnnouncement = { [weak self] in
            guard let self else { return { false } }
            return await self.prepareLocalAnnouncement()
        }
        passcodeObserver = bus.$passcodeSet.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.speechApproval = nil
            self?.closeConsultation()
        }
        registrationObserver = bus.$link.map(PhoneRegistration.init).removeDuplicates().dropFirst().sink {
            [weak self] next in self?.registrationChanged(next)
        }
        destinationObserver = bus.$link.map(PhoneRecipient.init).removeDuplicates().sink { [weak self] next in
            // RoomBus publishes from the main actor. Invalidate the revision
            // synchronously. Dismiss the UI after @Published finishes willSet.
            guard let self else { return }
            self.recipient = UUID()
            self.recipientReady = next.ready
            if let job = self.dialJob, job.offer.picksNumber {
                let id = job.offer.id
                Task { @MainActor [weak self] in
                    if self?.dialJob?.offer.id == id { self?.finish(.cancelled) }
                }
            }
            guard let ticket = self.operationID else { return }
            let changedRecipient = self.recipient
            Task { @MainActor [weak self] in
                guard let self, self.operationID == ticket else { return }
                // A reviewed handoff can synchronously close the active chat.
                // Keep only its passive receipt, and only for that exact
                // change. A later switch (including away and back) retires it.
                if let job = self.dialJob, job.offer.awaitingReceipt, job.source.ticket == ticket,
                   job.closedRecipient == changedRecipient, self.recipient == changedRecipient { return }
                self.invalidate()
            }
        }
        radio.admit = { [weak self] proof in self?.admit(proof) == true }
        radio.stopped = { [weak self] in self?.lostPhone() }
        radio.searchExpired = { [weak self] target in self?.searchExpired(target) }
        radio.callQuestion = { [weak self] in
            guard let self, var pending = self.companionPause.question else { return nil }
            if let deadline = self.settingsRoom?.reviewTimer.deadline {
                pending.limit(to: deadline)
            }
            return pending
        }
        radio.pauseRequest = { [weak self] in
            self?.checkCompanionQuestion()
            return self?.verifiedPauseRequest
        }
        radio.countRequest = { [weak self] request in
            self?.checkCompanionQuestion()
            guard let self, self.verifiedPauseRequest == request else { return nil }
            return self.companionPause.countScope
        }
        radio.pauseReply = { [weak self] frame, request in
            self?.receiveCallActivity(frame, requested: request)
        }
        radio.nextDial = { [weak self] in self?.nextDial() }
        radio.dialProgress = { [weak self] id, response in self?.dialProgress(id, response: response) }
        radio.dialSelection = { [weak self] id, number in self?.receivePhoneSelection(number, for: id) }
        radio.allowPickerRead = { [weak self] id in self?.allowPickerRead(id) == true }
        radio.allowDialWrite = { [weak self] id in self?.allowDialWrite(id) == true }
        radio.authorizeDialRead = { [weak self] id in self?.authorizeDialRead(id) == true }
        radio.mayReceive = { [weak self] in
            guard let self, self.usable, self.radio.verified else { return false }
            let preferences = self.archive.preferences
            return preferences.receivesNotes &&
                (preferences.knownSources.isEmpty || !preferences.knownSources.isSubset(of: preferences.mutedSources))
        }
        radio.noteScope = { [weak self] in
            guard let self, self.usable, self.radio.verified, self.archive.trust != nil,
                  self.archive.preferences.receivesNotes else { return nil }
            return self.notes.connected(date: .now, at: .now)
        }
        radio.receive = { [weak self] in self?.receive($0) == true }
        radio.withdraw = { [weak self] id in
            self?.notes.withdraw(id)
            self?.dismissNote(id)
        }
    }

    private func bindNotifications() {
        let center = NotificationCenter.default
        subscriptions.append(center.addObserver(forName: UIApplication.willResignActiveNotification,
                                                 object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.speechApproval = nil
                self?.closeConsultation()
                if self?.dialSource != nil { self?.invalidate() }
                self?.retireCompanionPause()
            }
        })
        subscriptions.append(center.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.contactsChanged() }
        })
        subscriptions.append(center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
                                                 object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.awaitingProtectedData = true
                self.suspendRegistration()
                self.enforcePendingStop()
            }
        })
        subscriptions.append(center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                                                 object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let bus = self.bus else { return }
                self.awaitingProtectedData = false
                self.reconcile(bus.conditions)
            }
        })
        subscriptions.append(center.addObserver(forName: UIApplication.significantTimeChangeNotification,
                                                 object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.purge() }
        })
        subscriptions.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                 object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resumePermission.cancel() }
        })
    }

    var registrationAvailable: Bool {
        guard let bus, ownerErase != .pending, !awaitingProtectedData,
              case .verified(let owner) = registration else { return false }
        return PhoneRegistration(bus.link) == registration && bus.conditions.owner == owner &&
            bus.conditions.foreground && device.protectedData()
    }

    var usable: Bool {
        active && loaded && !damaged && !resetting && registrationAvailable && archive.owner == bus?.link.owner
    }

    private func registrationChanged(_ next: PhoneRegistration) {
        closeConsultation(erase: true)
        // @Published emits before assigning link. Close the gate, stop sources
        // and drop the old in-memory state here, without reading or writing
        // link or performing any storage operation during this notification.
        registration = next
        let revision = UUID()
        registrationRevision = revision
        if active || loaded || damaged || settingsVisible || interruption != nil { suspendRegistration() }
        // Media teardown can itself write link.activeChat. Run it as soon as
        // the publisher has completed, before reopening even for the same owner.
        Task { @MainActor [weak self] in
            guard let self, let bus = self.bus, self.registrationRevision == revision else { return }
            self.reconcile(bus.conditions)
        }
    }

    private func suspendRegistration() {
        holdUnrestrictedNotices()
        active = false
        if let bus {
            priorityPending = priorityPending || (bus.presenceAllowed && !bus.phoneBusy)
            bus.presenceAllowed = false
            bus.trustedDevicePresent = false
        }
        settingsVisible = false
        resumePermission.cancel()
        lastAttempt = nil
        deniedDestinations = PhoneDialRefusals()
        excludePriorCalls(recheckOnRestore: true)
        excludeCurrentCalls = true
        invalidate()
        endSession(saveProof: false)
        damaged = false
    }

    private func enforcePendingStop() {
        guard priorityPending else { return }
        priorityPending = false
        bus?.enforcePhonePriority()
    }

    /// Hiding a ringing card does not end the underlying call. Owners may
    /// still stop collection and revoke access from the visible settings.
    var callInProgress: Bool { calls.busy || (usable && companionPause.blocking) || bus?.phoneBusy == true }

    var canReduceAccess: Bool {
        usable && settingsVisible && bus?.conditions.authorized == true && bus?.phoneCardVisible == false
    }

    var canConfigure: Bool { canReduceAccess && !callInProgress }

    private func canChangePermission(enabling: Bool) -> Bool {
        enabling ? canConfigure : canReduceAccess
    }

    private func updateGuide() {
        var text = "On this iPad, phone.contacts searches only selected iPad contacts. phone.calls can read saved, observed call states, no caller identities. phone.notifications covers only manually shared MusePad iPhone notes. Separate permissions apply. phone.call requests a reviewed dialer handoff, never a confirmed call. Only the owner may select the paired iPhone on screen. Never specify a device or read numbers aloud. Never retry it. No answering, hang-up, recording, transfer or system audio access."
        text += " light.now and light.log report screen brightness and optional lux at a selected external sensor, separately from phone.nearby and phone.nearby_log. Ask only as needed. Never infer location, identity or presence, add readings to chat history, or speak raw signal strength unless requested."
        if loaded && !damaged {
            text += archive.trust != nil && radio.verified ? " Nearby helper verified." : " No live helper."
        }
        bus?.guides["phone"] = text
    }

    private func reconcile(_ state: RoomConditions) {
        guard let bus else { return }
        enforcePendingStop()
        if !state.foreground {
            if !device.protectedData() {
                if active || loaded || settingsVisible || interruption != nil { suspendRegistration() }
                enforcePendingStop()
                return
            }
            if active {
                archiveStore.recordIfNeeded()
                holdUnrestrictedNotices()
                active = false
                invalidate()
                endSession(saveProof: device.protectedData() && registration == .verified(archive.owner))
            }
            return
        }
        guard registrationAvailable else {
            if active || loaded || damaged || interruption != nil { suspendRegistration() }
            enforcePendingStop()
            return
        }
        let first = !active
        ownerErase = .idle
        active = true
        let incoming = bus.link.owner
        if first || archive.owner != incoming || (!loaded && !damaged) {
            if loaded && archive.owner != incoming && !reset() { return }
            restore(for: incoming)
            guard usable else { resumePermission.cancel(); return }
            if settingsVisible { refreshDirectory() }
            if let result = resumePermission.consume(visit: dialSettingsSession, authorization: CBManager.authorization) {
                switch result {
                case .resume(let window):
                    radio.start(saved: archive.trust, automatic: false, resuming: window)
                case .refusal(let permission):
                    radio.reportBluetoothRefusal(permission)
                case .expired:
                    radio.reportBluetoothExpiry()
                }
            }
            scheduleReconnect()
        }
        if !state.ready || state.owner != archive.owner || state.phoneBusy ||
            state.manualRest || state.autoRest || bus.browserVisible || bus.media.invitation != nil ||
            !bus.presenceAllowed || bus.trainingVisible || bus.spokenPromptID != nil {
            if operationID != nil { invalidate() }
        }
        if state.phoneBusy || state.modal {
            if !banners.cards.isEmpty { banners.clear() }
        }
        if !state.authorized && settingsVisible { leaveSettings() }
        checkCompanionQuestion()
        if review?.local == true, settingsSession != nil, !state.modal || dialSettingsSession == nil {
            finish(.cancelled)
        }
        if state.manualRest || state.autoRest { closeConsultation() }
        else { checkConsultationCall() }
        if usable && !bus.passcodeSet && archive.preferences.allowOwnerAccess {
            _ = commit { $0.preferences.allowOwnerAccess = false }
        }
        publishAccess()
    }

    private func restore(for owner: String?) {
        guard active, registrationAvailable, registration == .verified(owner) else { return }
        do {
            let restored = try archiveStore.load(owner: owner)
            if restored.clearedCalls { excludeCurrentCalls = true }
            if let pauseOwner, pauseOwner != .verified(owner) {
                companionPause = CompanionCallPause()
                self.pauseOwner = nil
            }
            archive = restored.archive
            guard archive.trust == nil || archive.trust?.identity.key.count == 32 else {
                throw NearbyWire.Problem.storage
            }
            loaded = true
            damaged = false
            purge()
            guard usable else { return }
            refreshContactAuthorization()
            checkSpeechPermission()
            guard usable else { return }
            startObserving()
            environment.start(self)
        } catch {
            storageFailure()
        }
        publishAccess()
        updateGuide()
    }

    private func callTag(_ id: UUID) -> Data {
        Data(SHA256.hash(data: Data(id.uuidString.utf8)))
    }

    private func excludePriorCalls(recheckOnRestore: Bool = false) {
        for id in calls.exclusionIDs.union(interruption?.callIDs ?? []) {
            ignoredCalls.insert(callTag(id))
        }
        if recheckOnRestore {
            // Only an actual observation can start another bounded check.
            // Repeated locks during an empty interval add no new time.
            for id in calls.active.map(\.id) + (interruption?.activeCallIDs ?? []) {
                let tag = callTag(id)
                if let deadline = callWindow.missingDeadline(id) ?? interruption?.missingDeadline(id) {
                    audioChecks[tag] = min(audioChecks[tag] ?? deadline, deadline)
                } else {
                    checkOnRestore.insert(tag)
                }
            }
        }
    }

    private func needsCallSnapshot(at now: ContinuousClock.Instant) -> Bool {
        if !audioChecks.isEmpty {
            let remaining = audioChecks.filter { now <= $0.value }
            // With no returning card, the last check can expire without
            // another call event to refresh the permission button.
            if remaining.isEmpty { objectWillChange.send() }
            audioChecks = remaining
        }
        return callWindow.monitoring || !audioChecks.isEmpty
    }

    private func cancelCallReturn() {
        guard calls.hasPendingReturns else { return }
        calls.discardReturns()
        callWindow = callWindow.retaining(calls.trackedIDs)
    }

    private func startObserving() {
        let token = UUID()
        observation = token
        device.calls.start { [weak self] event in
            guard let self, self.observation == token else { return }
            self.observe(event)
        }
        let snapshot = device.calls.current
        let previous = interruption
        interruption = nil
        if excludeCurrentCalls {
            // A call already underway when an account was locked or replaced
            // still blocks capture, but is not the new owner's card or history.
            for event in snapshot { ignoredCalls.insert(callTag(event.id)) }
            excludeCurrentCalls = false
        } else if let resumed = previous?.resume(archive: archive, registration: registrationRevision,
                                                snapshot: snapshot, at: .now) {
            calls = resumed.calls
            callWindow = resumed.window
            notes = resumed.notes
        }
        let limit = ContinuousClock.now.advanced(by: .seconds(8))
        for tag in checkOnRestore where audioChecks[tag] == nil { audioChecks[tag] = limit }
        checkOnRestore.removeAll()
        // Retain the original cutoff separately, without any presentation
        // metadata, in case the owner deletes history during this wait.
        for (id, deadline) in calls.returnLimits {
            let tag = callTag(id)
            audioChecks[tag] = min(audioChecks[tag] ?? deadline, deadline)
        }
        calls.retain(Set(snapshot.map(\.id)))
        for event in snapshot { observe(event, snapshot: snapshot) }
        if needsCallSnapshot(at: .now) { startCallWatch() }
        publishCall()
    }

    private func stopObserving() {
        // Only the local interlock can survive a lock or foreground change.
        // The same owner must explicitly release it on return.
        pauseConnection = nil
        if resetting || ownerErase != .idle {
            companionPause = CompanionCallPause()
            pauseOwner = nil
        } else {
            companionPause.withdraw()
        }
        callWatch?.cancel()
        callWatch = nil
        callWindow = ObservationWindow()
        observation = UUID()
        device.calls.stop()
        calls = ObservedCalls()
        ending = nil
        endedAt = nil
        endedExpiry?.cancel()
        bus?.phoneCardVisible = false
        bus?.phoneBusy = false
    }

    @discardableResult
    func commit(_ change: (inout PhoneArchive) -> Void) -> Bool {
        guard usable else { return false }
        var next = archive
        change(&next)
        let replaced = next.trust?.identity != archive.trust?.identity
        let meterChanged = next.lightSensor != archive.lightSensor
        if meterChanged { next.discardMeterReadings() }
        if replaced || next.preferences.receivesNotes != archive.preferences.receivesNotes ||
            next.preferences.mutedSources != archive.preferences.mutedSources {
            notes = NoteRecovery()
        }
        if (replaced && archive.trust != nil) || !next.preferences.logging {
            next.environment = nil
        }
        if replaced, next.preferences.reads[.proximity] == .ongoing {
            next.preferences.reads[.proximity] = .ask
        }
        let restart = replaced || next.preferences.logging != archive.preferences.logging
        next.history.purge(at: .now)
        guard next != archive else { return true }
        let retireRead = !archive.history.matches(next.history, for: operationScope)
        if retireRead, let scope = operationScope, next.preferences.reads[scope] == .ongoing {
            // A purge in the same save as an approval must not grant a new
            // recurring permission for records the owner was never asked about.
            next.preferences.reads[scope] = archive.preferences.reads[scope]
        }
        // Commit the revocation marker with the policy itself. The room
        // archive may be unreadable until after this process has exited.
        let policyChanged = archive.preferences.requiresPhone != next.preferences.requiresPhone ||
            (replaced && archive.preferences.requiresPhone)
        if policyChanged { next.noticePolicyID = UUID() }
        do {
            try archiveStore.save(next, replacing: archive)
            if policyChanged {
                // A live proof can keep conversation access open during a
                // policy change. It cannot authorize an older queued notice.
                bus?.noticePolicyID = next.noticePolicyID
                bus?.invalidateNoticePermission()
            }
            if (calls.hasPendingReturns || notes.recovering) &&
                !PhoneInterruption.sameScope(archive, next, registration: registrationRevision) {
                cancelCallReturn()
                if notes.recovering { notes = NoteRecovery() }
            }
            archive = next
            if replaced { retireCompanionPause() }
            if meterChanged { environment.meterChanged() }
            if retireRead || (meterChanged && operationScope == .light) { invalidate() }
            if restart { environment.start(self) }
            planPurge()
            return true
        } catch {
            storageFailure()
            return false
        }
    }

    /// A missed automatic sample can wait for the next interval. Keep the
    /// last successfully published archive if storage is temporarily full.
    func storeEnvironment(_ entry: EnvironmentEntry, at now: Date, elapsed: TimeInterval) {
        guard usable, archive.preferences.logging else { return }
        var history = archive.environment ?? EnvironmentHistory()
        history.record(entry, now: now, stableClock: elapsed >= 30, elapsed: elapsed)
        guard !history.rows.isEmpty, history != archive.environment else { return }
        var next = archive
        next.environment = history
        do {
            try archiveStore.save(next, replacing: archive)
            archive = next
        } catch { return }
    }

    func setEnvironmentLogging(_ enabled: Bool) {
        guard canChangePermission(enabling: enabled), enabled != archive.preferences.logging else { return }
        invalidate()
        environment.stop()
        _ = commit { $0.preferences.recordsEnvironment = enabled }
    }

    func setNearbyAnnouncements(_ enabled: Bool) {
        guard canConfigure, !enabled || archive.trust != nil else { return }
        invalidate()
        _ = commit { $0.preferences.announcementsNearOnly = enabled }
    }

    func setSystemDialing(_ enabled: Bool) {
        guard canChangePermission(enabling: enabled) else { return }
        invalidate()
        _ = commit { $0.preferences.systemDialing = enabled }
    }

    var restrictionRecovery: String? {
        guard archiveStore.needsRetry else { return nil }
        if archiveStore.recorded {
            return cabinText("A privacy change is pending. Phone sharing and iPhone verification are paused. Unlock this iPad, make space if needed and retry in Phone settings.",
                             "プライバシー設定の変更が保留中です。電話データの共有とiPhoneの確認を停止しました。iPadのロックを解除し、必要なら空き容量を増やして「スマートフォン」で再試行してください。",
                      "隐私更改待处理。手机分享和 iPhone 验证已暂停。请解锁此 iPad，必要时腾出空间，然后在“手机”设置中重试。", "隱私權變更待處理。手機分享和 iPhone 驗證已暫停。請解鎖此 iPad，必要時騰出空間，然後在「手機」設定中再試一次。")
        }
        return cabinText("This iPad could not save the change. Phone sharing and iPhone verification are paused. Keep MusePad open, free up space and retry now in Phone settings.",
                         "変更を保存できません。電話データの共有とiPhoneの確認を停止しました。MusePadを開いたまま空き容量を増やし、すぐに「スマートフォン」で再試行してください。",
                  "这台 iPad 无法保存更改。手机分享和 iPhone 验证已暂停。请保持 MusePad 打开，腾出空间并立即在“手机”设置中重试。", "這部 iPad 無法儲存變更。手機分享和 iPhone 驗證已暫停。請保持 MusePad 開啟，騰出空間並立即在「手機」設定中再試一次。")
    }

    private func storageFailure() {
        excludePriorCalls(recheckOnRestore: true)
        interruption = nil
        notes = NoteRecovery()
        environment.stop()
        damaged = true
        loaded = false
        publishAccess()
        sessionRevision = UUID()
        stopObserving()
        archive = PhoneArchive(owner: bus?.link.owner)
        invalidate()
        directory.removeAll()
        radio.stop(forget: true)
        banners.clear()
        publishAccess()
        updateGuide()
        if let message = restrictionRecovery {
            feedback = nil
            if !settingsVisible { bus?.notify(message) }
        } else {
            feedback = cabinText("Phone data is unavailable. Recent changes may not have been saved. Unlock the iPad, retry and check your settings, or reset Phone.",
                                 "電話データにアクセスできません。変更が保存されていない可能性があります。iPadのロックを解除して再試行し、設定を確認するか、電話データをリセットしてください。",
                      "手机数据不可用。最近的更改可能尚未保存。请解锁 iPad，重试并检查设置，或重置手机数据。", "手機資料無法使用。最近的變更可能尚未儲存。請解鎖 iPad，再試一次並檢查設定，或重置手機資料。")
        }
    }

    func recover(erase: Bool) {
        guard let bus, active, settingsVisible, bus.conditions.authorized, !callInProgress, !bus.phoneCardVisible else { return }
        guard registrationAvailable else {
            feedback = cabinText("Unlock the iPad and restore the account before retrying.",
                                 "iPadのロックを解除し、アカウントを復旧してから再試行してください。",
                      "请先解锁 iPad 并恢复账户再重试。", "請先解鎖 iPad 並復原帳號，再試一次。")
            return
        }
        if erase && !reset() { return }
        let retrying = archiveStore.needsRetry
        feedback = nil
        restore(for: bus.link.owner)
        if usable && retrying {
            feedback = cabinText("Privacy changes saved.", "プライバシー設定の変更を保存しました。", "隐私更改已保存。", "隱私權變更已儲存。")
            refreshDirectory()
        }
    }

    private func endSession(saveProof: Bool) {
        closeConsultation(erase: !saveProof)
        if saveProof && loaded && !damaged && !awaitingProtectedData {
            interruption = PhoneInterruption(archive: archive, registration: registrationRevision, calls: calls,
                                             window: callWindow, notes: notes, date: .now, at: .now)
        } else {
            interruption = nil
        }
        notes = NoteRecovery()
        environment.stop()
        sessionRevision = UUID()
        if saveProof, radio.verified, let seen = radio.lastSeen, loaded, !damaged {
            var finalState = archive
            finalState.trust?.lastProof = seen
            try? archiveStore.save(finalState, replacing: archive)
        }
        stopObserving()
        radio.stop(forget: true)
        expiry?.cancel()
        noteExpiry?.cancel()
        reconnect?.cancel()
        endedExpiry?.cancel()
        refreshing?.cancel()
        directory.removeAll()
        contactsPermission = .undecided
        banners = PhoneBannerStack()
        bus?.trustedDevicePresent = false
        bus?.presenceAllowed = false
        loaded = false
        archive = PhoneArchive()
        feedback = nil
        updateGuide()
    }

    private func clearSession() {
        bus?.invalidateNoticePermission()
        registrationRevision = UUID()
        resetting = true
        invalidate()
        excludePriorCalls(recheckOnRestore: true)
        excludeCurrentCalls = true
        deniedDestinations = PhoneDialRefusals()
        resumePermission.cancel()
        lastAttempt = nil
        endSession(saveProof: false)
        damaged = false
        resetting = false
        publishAccess()
    }

    // Local Phone recovery and owner changes may also need a fresh
    // archive. Never restore the old contents when deletion failed.
    private func reset() -> Bool {
        clearSession()
        do {
            try archiveStore.erase()
            return true
        } catch {
            storageFailure()
            return false
        }
    }

    func invalidate() {
        epoch = UUID()
        speechApproval = nil
        speechUnavailable = false
        directoryGeneration = UUID()
        refreshing?.cancel()
        choosing = nil
        operationID = nil
        operationRecipient = nil
        operationGate = nil
        operationScope = nil
        approvedByVoice = nil
        finish(.cancelled)
    }

    private func holdUnrestrictedNotices() {
        if loaded, !damaged, !archive.preferences.requiresPhone {
            bus?.beginNoticePermissionCheck()
        }
    }

    private func publishAccess() {
        guard let bus else { return }
        if usable { bus.noticePolicyID = archive.noticePolicyID }
        PhonePriority.apply(usable ? archive : nil, liveProof: radio.verified, busy: calls.busy || companionPause.blocking, to: bus)
        if usable { bus.finishNoticePermissionCheck(requiresPhone: archive.preferences.requiresPhone) }
    }

    private func planPurge() {
        expiry?.cancel()
        let history = archive.history
        guard let oldest = [history.notices.last?.time, history.calls.last?.time].compactMap({ $0 }).min() else { return }
        let delay = max(0.1, oldest.addingTimeInterval(PhoneHistory.maximumAge).timeIntervalSinceNow)
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.purge()
        }
    }

    func purge() {
        guard usable else { return }
        banners.expire(.now)
        if commit({ $0.history.purge(at: .now) }) { planPurge() }
    }

    // A swipe can dismiss the sheet before onDisappear or the next
    // RoomConditions update. Reopening it starts a different access session.
    var dialSettingsSession: UUID? {
        guard canConfigure, let bus, !bus.phonePromptVisible, bus.conditions.foreground,
              bus.conditions.modal, !bus.conditions.pendingDecision,
              let room = settingsRoom, room.bus === bus, room.accessSession == settingsSession,
              room.foreground, room.registrationAvailable, room.settingsAllowed,
              room.resting == .awake, !room.deciding, let route = room.overlay else { return nil }
        let destination = room.destination(for: route)
        guard destination == .settings || (destination == .wakeSettings && room.bus.wakeChoiceSettings == nil)
        else { return nil }
        return room.accessSession
    }

    func enterSettings(in room: RoomController? = nil) {
        guard registrationAvailable else { return }
        if operationID != nil || (settingsVisible && settingsSession != room?.accessSession) { invalidate() }
        settingsRoom = room
        settingsSession = room?.accessSession
        settingsVisible = true
        checkCompanionQuestion()
        speechApproval = nil
        refreshContactAuthorization()
        checkSpeechPermission()
        purge()
        refreshDirectory()
    }

    func leaveSettings() {
        checkCompanionQuestion(leaving: true)
        resumePermission.cancel()
        closeConsultation()
        environment.meter.dismiss()
        settingsRoom = nil
        settingsSession = nil
        settingsVisible = false
        speechApproval = nil
        directory.removeAll()
        feedback = nil
        if operationID == nil { invalidate() }
        if archive.trust == nil && radio.running { radio.stop() }
    }
}

// MARK: - Confirmation of a particular nearby peer

extension MusePhone {
    var connectionGuide: PhoneConnectionGuide { PhoneConnectionGuide(registered: archive.trust != nil) }

    var requiredPhoneMessage: String? {
        connectionGuide.restriction(required: archive.preferences.requiresPhone, verified: radio.verified,
                                    pause: companionPause, callInProgress: callInProgress)
    }

    func connect() {
        guard canConfigure, !radio.running else { return }
        reconnect?.cancel()
        lastAttempt = .now
        let permission = CBManager.authorization
        let visit = dialSettingsSession
        radio.start(saved: archive.trust, automatic: false)
        resumePermission.begin(permission, visit: visit, window: radio.search)
    }

    func disconnect() {
        guard canReduceAccess else { return }
        cancelCallReturn()
        notes = NoteRecovery()
        resumePermission.cancel()
        reconnect?.cancel()
        if archive.preferences.autoConnect { _ = commit { $0.preferences.autoConnect = false } }
        radio.stop()
    }

    private func scheduleReconnect() {
        reconnect?.cancel()
        guard usable, !callInProgress, archive.preferences.autoConnect, archive.trust != nil, !radio.running,
              CBManager.authorization == .allowedAlways else { return }
        let next = lastAttempt?.advanced(by: .seconds(30)) ?? .now
        reconnect = Task { [weak self] in
            do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
            guard !Task.isCancelled, let self, self.usable, !self.callInProgress, !self.radio.running,
                  self.archive.preferences.autoConnect,
                  let saved = self.archive.trust else { return }
            self.lastAttempt = .now
            self.radio.start(saved: saved, automatic: true)
        }
    }

    private func admit(_ proof: PhoneTrust) -> Bool {
        guard usable, radio.verified else { return false }
        resumePermission.cancel()
        if let pinned = archive.trust {
            guard pinned.identity == proof.identity else { return false }
            if pinned.routingHint != proof.routingHint || proof.lastProof.timeIntervalSince(pinned.lastProof) >= 60 {
                guard commit({ $0.trust = proof }) else { return false }
            }
        } else {
            guard canConfigure, radio.accepted, commit({ $0.trust = proof }) else { return false }
        }
        publishAccess()
        updateGuide()
        return true
    }

    private func searchExpired(_ target: PhoneTrust) {
        // A passcode can unlock the current sheet even when the owner
        // also enabled iPhone verification. Check that same sheet below.
        let localUnlock = settingsVisible && settingsSession != nil &&
            bus?.passcodeSet == true && settingsRoom?.unlocked == true
        guard let bus, usable, device.foreground(), archive.trust == target,
              !archive.preferences.requiresPhone, !archive.preferences.allowOwnerAccess || localUnlock,
              !radio.running, !radio.live, !bus.trustedDevicePresent, bus.chatAllowed,
              !bus.conditions.manualRest, !bus.conditions.autoRest, !bus.conditions.phoneBusy,
              !callInProgress, !localCallPriority, !calls.hasPendingReturns, !bus.phoneCardVisible,
              pauseConnection == nil, dialSource == nil, dialJob == nil,
              !settingsVisible || (canConfigure && (settingsSession == nil || dialSettingsSession != nil)) else {
            lostPhone()
            return
        }
        // Preserve the original tickets and deadlines. No proof was gained
        // or lost and this attempt cannot grant any access.
        scheduleReconnect()
    }

    private func lostPhone() {
        guard active, !resetting else { return }
        if device.foreground() { resumePermission.cancel() }
        notes.disconnected(date: .now, at: .now)
        retireCompanionPause()
        // Close any required gate before persistence or a UI notification.
        publishAccess()
        if usable, let seen = radio.lastSeen, archive.trust != nil {
            _ = commit { $0.trust?.lastProof = seen }
        }
        invalidate()
        if let message = requiredPhoneMessage { bus?.notify(message) }
        publishAccess()
        updateGuide()
        scheduleReconnect()
    }

    func setGate(_ enabled: Bool) {
        guard canConfigure, !enabled || (radio.verified && archive.trust != nil) else { return }
        if commit({ $0.preferences.requiresPhone = enabled }) { publishAccess() }
    }

    func setOwnerAccess(_ enabled: Bool) {
        guard canChangePermission(enabling: enabled),
              !enabled || (bus?.passcodeSet == true && radio.verified && archive.trust != nil) else { return }
        if commit({ $0.preferences.allowOwnerAccess = enabled }) { publishAccess() }
    }

    func setAutoConnect(_ enabled: Bool) {
        guard canChangePermission(enabling: enabled), archive.trust != nil,
              commit({ $0.preferences.autoConnect = enabled }) else { return }
        if enabled {
            scheduleReconnect()
        } else {
            reconnect?.cancel()
            radio.cancelAutomaticSearch()
        }
    }

    func forget() {
        // Forgetting revokes trust and clears notes. It never opens a
        // required presence gate, even during a call.
        guard canReduceAccess else { return }
        invalidate()
        reconnect?.cancel()
        resumePermission.cancel()
        excludePriorCalls()
        closeConsultation(erase: true)
        if commit({ $0.forgetPhone() }) {
            radio.stop(forget: true)
            banners.clear()
            publishAccess()
            updateGuide()
        }
    }
}

// MARK: - Optional, connection-scoped iPhone call interruption

extension MusePhone {
    var companionConnection: UUID? {
        guard usable, device.foreground(), case .connected(let id) = radio.link(for: archive.trust) else { return nil }
        return id
    }

    var companionCard: UUID? {
        guard usable, !calls.busy, ending == nil else { return nil }
        return companionPause.card
    }

    private var verifiedPauseRequest: UUID? {
        guard let connection = pauseConnection, pauseOwner == registration,
              companionConnection == connection else { return nil }
        return companionPause.scope
    }

    // A local observation takes precedence, including a just-arrived call
    // whose delegate callback has not reached the card yet. Neither source
    // can identify which calls the other device sees.
    private var localCallPriority: Bool {
        calls.busy || ending != nil || awaitingCallCheck || device.calls.current.contains { !$0.ended }
    }

    func companionCounts(for card: UUID) -> CompanionCountPresentation? {
        guard companionPause.countScope != nil else { return nil }
        return CompanionCountPresentation(companionPause, card: card, verified: verifiedPauseRequest != nil,
                                          localPriority: localCallPriority, at: .now)
    }

    private var companionQuestionLimit: Duration {
        .seconds(60 * RoomReviewTimer.minutes(for: settingsRoom?.sleepMinutes ?? 0))
    }

    // A reply may race dismissal or a call, before onDisappear or the
    // scheduled settings timeout. Recheck on both sides of each radio poll.
    // An established permission no longer belongs to the settings sheet.
    private func checkCompanionQuestion(leaving: Bool = false) {
        guard let question = companionPause.question else { return }
        guard leaving || !question.current(in: dialSettingsSession, at: .now) || localCallPriority else { return }
        companionPause.cancelQuestion(question.id)
        if companionPause.scope == nil {
            pauseConnection = nil
            pauseOwner = nil
        }
    }

    var companionCountSettingsSession: UUID? {
        guard companionPause.canRequestCounts, let session = dialSettingsSession,
              verifiedPauseRequest != nil, !localCallPriority else { return nil }
        return session
    }

    func requestCompanionCounts(_ request: UUID, settings: UUID) {
        guard companionCountSettingsSession == settings, companionPause.scope == request else { return }
        companionPause.requestCounts(settings: settings, limit: companionQuestionLimit)
    }

    func stopCompanionCounts(_ request: UUID) {
        guard canReduceAccess, companionPause.countScope == request else { return }
        let card = companionPause.card
        companionPause.stopCounts(request)
        if companionPause.card != card { publishCall() }
    }

    var companionPauseAccess: CompanionPauseAccess {
        guard !localCallPriority else { return .checkingCalls }
        guard companionPause.scope == nil, let settings = dialSettingsSession else { return .settingsUnavailable }
        return .ready(settings)
    }

    func requestCompanionPause(connection: UUID) {
        guard let settings = companionPauseAccess.session, companionConnection == connection else { return }
        pauseOwner = registration
        pauseConnection = connection
        companionPause.request(settings: settings, limit: companionQuestionLimit)
    }

    func stopCompanionPause(_ request: UUID) {
        guard canReduceAccess, companionPause.scope == request else { return }
        retireCompanionPause(keepSettings: true)
    }

    private func retireCompanionPause(keepSettings: Bool = false) {
        guard companionPause.scope != nil || companionPause.status == .unsupported else { return }
        pauseConnection = nil
        companionPause.withdraw()
        if keepSettings, let id = companionPause.manual { companionPause.hide(id) }
        if !companionPause.blocking { pauseOwner = nil }
        publishCall()
    }

    private func receiveCallActivity(_ frame: NearbyFrame, requested: UUID) {
        checkCompanionQuestion()
        guard verifiedPauseRequest == requested else { return }
        var next = companionPause
        next.receive(frame, requested: requested, requestedCounts: radio.requestedCounts, at: .now)
        guard next != companionPause else { return }
        let previouslyBlocking = companionPause.blocking
        let changedCard = companionPause.card != next.card || companionPause.status != next.status
        companionPause = next
        if next.scope == nil {
            pauseConnection = nil
            if !next.blocking { pauseOwner = nil }
        }
        if previouslyBlocking != next.blocking { banners.suppress(at: .now) }
        if next.blocking && !previouslyBlocking {
            publishAccess()
            invalidate()
            resumePermission.cancel()
            reconnect?.cancel()
        }
        // The view observes counts directly. A fresh sample alone must
        // never change audio priority, start a consultation or end a call.
        if changedCard || previouslyBlocking != next.blocking { publishCall() }
    }

    func hideCompanionCard(_ id: UUID) {
        guard companionCard == id else { return }
        companionPause.hide(id)
        publishCall()
        bus?.activity()
    }

    func resumeCompanionAudio(_ id: UUID, onCard: Bool) {
        guard let bus, usable, device.foreground(), companionPause.manual == id,
              pauseOwner == registration, !calls.busy, ending == nil,
              !device.calls.current.contains(where: { !$0.ended }) else { return }
        if onCard {
            guard !bus.passcodeSet, bus.phoneCardVisible, companionCard == id else { return }
        } else {
            guard canReduceAccess else { return }
        }
        companionPause.resume(id)
        pauseOwner = nil
        publishCall()
        scheduleReconnect()
        bus.activity()
    }
}

// MARK: - Observable calls and companion notes

extension MusePhone {
    private func observe(_ callback: PhoneObservation, snapshot: [PhoneObservation]? = nil,
                         at instant: ContinuousClock.Instant = .now) {
        guard usable else { return }
        let tag = callTag(callback.id)
        let excluded = ignoredCalls.contains(tag)
        let verify = !callback.ended && (calls.needsConfirmation(callback.id) || audioChecks[tag] != nil ||
            (excluded && !calls.active.contains(where: { $0.id == callback.id })))
        let event: PhoneObservation
        if verify {
            // A delayed callback is not evidence that the call returned.
            // Use the live snapshot, including its current hold state.
            guard let activeCall = (snapshot ?? device.calls.current).first(where: {
                $0.id == callback.id && !$0.ended
            }) else { return }
            event = activeCall
        } else { event = callback }
        let wasBusy = calls.busy
        let visible = calls.card
        if calls.hasPendingReturns {
            calls.discardReturns(at: instant, checking: event)
            callWindow = callWindow.retaining(calls.trackedIDs)
        }
        var updated = calls
        guard updated.receive(event, now: .now, confirmedActive: verify) else { return }
        audioChecks[tag] = nil
        callWindow.observe(event, at: instant)
        if excluded || callWindow.expired(event.id, at: instant) { updated.dismiss(event.id) }
        calls = updated
        if consultation.owner != nil {
            if event.ended { consultation.ended(event.id) }
            else { consultation.observeOpenCall(event.id) }
        }
        if calls.busy { startCallWatch() }
        if calls.busy && !wasBusy {
            publishAccess()
            invalidate()
            resumePermission.cancel()
            reconnect?.cancel()
            if radio.running && !radio.verified { radio.stop() }
        }
        if event.ringing || calls.busy || wasBusy { banners.suppress(at: .now) }
        endedExpiry?.cancel()
        ending = nil
        endedAt = nil
        if event.ended, visible?.id == event.id, calls.card == nil, !calls.busy {
            endedAt = .now
            ending = visible
            endedExpiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, self.ending?.id == event.id, !Task.isCancelled else { return }
                self.ending = nil
                self.endedAt = nil
                self.publishCall()
            }
        }
        publishCall()
        if !excluded && archive.preferences.savesCalls {
            _ = commit { $0.history.record(event, now: .now) }
        }
        if event.ended { ignoredCalls.remove(tag) }
        if wasBusy && !calls.busy { scheduleReconnect() }
    }

    private func startCallWatch() {
        guard callWatch == nil else { return }
        let token = observation
        callWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.observation == token else { return }
                if self.usable { self.reconcileObservedCalls(at: .now) }
                if !self.usable || !self.needsCallSnapshot(at: .now) { self.callWatch = nil; return }
            }
        }
    }

    func reconcileObservedCalls(at instant: ContinuousClock.Instant) {
        guard usable, needsCallSnapshot(at: instant) else { return }
        let reported = device.calls.current
        checkConsultationCall()
        for event in reported where !calls.active.contains(where: { $0.event == event }) {
            observe(event, snapshot: reported, at: instant)
        }
        guard usable, callWindow.monitoring else { return }
        let present = Set(reported.filter { !$0.ended }.map(\.id))
        var next = calls
        callWindow.refresh(present, at: instant, calls: &next)
        guard calls != next else { return }
        calls = next
        publishCall()
        if !next.busy { scheduleReconnect() }
    }

    private func publishCall() {
        guard let bus else { return }
        let visible = usable && (calls.card != nil || ending != nil || companionCard != nil)
        publishAccess()
        if bus.phoneCardVisible != visible { bus.phoneCardVisible = visible }
        checkConsultationCall()
    }

    func dismissCall(_ id: UUID) {
        guard (calls.card ?? ending)?.id == id else { return }
        calls.dismiss(id)
        if ending?.id == id { ending = nil; endedAt = nil }
        publishCall()
        bus?.activity()
    }

    private func receive(_ note: NearbyNote) -> Bool {
        guard let bus, usable, radio.verified, note.valid, archive.preferences.accepts(note.source) else { return false }
        let time = Date.now
        switch notes.check(note, date: time, at: .now) {
        case .ignore: return false
        case .duplicate:
            if let original = notes.originalID(for: note) { banners.acknowledge(note.id, for: original) }
            return true
        case .accept: break
        }
        if let received = archive.history.notices.first(where: { $0.id == note.id }) {
            return received.bundleID == note.source && received.message == note.text
        }
        let notice = PhoneNotice(companion: note, time: time)
        let arrivedDuringReview = bus.phonePromptVisible
        guard commit({ state in
            state.preferences.knownSources.insert(note.source)
            state.history.record(notice, now: time)
        }) else { return false }
        notes.published(note)
        let state = bus.conditions
        if !arrivedDuringReview && !callInProgress && !state.modal && state.foreground &&
            !bus.phoneCardVisible && !bus.phonePromptVisible && !bus.trainingVisible && bus.spokenPromptID == nil {
            banners.show(notice, now: time)
            scheduleBanners()
        }
        return true
    }

    private func scheduleBanners() {
        noteExpiry?.cancel()
        guard let earliest = banners.cards.first else { return }
        let delay = max(0.05, earliest.time.addingTimeInterval(8).timeIntervalSinceNow)
        noteExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.banners.expire(.now)
            self?.scheduleBanners()
        }
    }

    func dismissNote(_ id: UUID) {
        banners.remove(id)
        scheduleBanners()
    }

    func saveCalls(_ enabled: Bool) {
        guard canChangePermission(enabling: enabled) else { return }
        _ = commit { $0.preferences.savesCalls = enabled }
    }

    func enableNotes(_ enabled: Bool) {
        guard canChangePermission(enabling: enabled), !enabled || archive.trust != nil else { return }
        if commit({ $0.preferences.receivesNotes = enabled }) && !enabled { banners.clear() }
    }

    func allowSource(_ id: String, enabled: Bool) {
        guard canChangePermission(enabling: enabled), archive.preferences.knownSources.contains(id) else { return }
        _ = commit { state in
            if enabled { state.preferences.mutedSources.remove(id) }
            else { state.preferences.mutedSources.insert(id) }
        }
        if !enabled {
            for card in banners.cards where card.bundleID == id { dismissNote(card.id) }
        }
    }

    func eraseHistory(_ scope: PhoneScope) {
        guard canReduceAccess else { return }
        invalidate()
        switch scope {
        case .notifications:
            banners.clear()
            notes = NoteRecovery()
            _ = commit { $0.history.eraseNotices() }
        case .calls:
            closeConsultation(erase: true)
            excludePriorCalls()
            cancelCallReturn()
            _ = commit { $0.history.eraseCalls() }
        case .contacts:
            directory.removeAll()
            _ = commit { $0.preferences.clearContacts() }
        case .light, .proximity:
            setEnvironmentLogging(false)
        }
    }

    var speechPermission: PhoneSpeechPermission { device.speechPermission() }

    private var canSetUpSpeech: Bool {
        guard let bus else { return false }
        return canConfigure && device.foreground() && !bus.passcodeSet && review == nil && choosing == nil &&
            !bus.phonePromptVisible && !bus.trainingVisible && bus.spokenPromptID == nil &&
            !bus.browserVisible && bus.media.invitation == nil
    }

    private func checkSpeechPermission() {
        guard usable, archive.preferences.spokenDecisions == true, speechPermission != .allowed else { return }
        _ = commit { $0.preferences.spokenDecisions = false }
    }

    // System permission alone never opts into spoken decisions. An iPad
    // permission sheet can interrupt this Settings session at any point.
    func requestSpeechPermission() {
        guard canSetUpSpeech, speechPermission == .undecided, !requestingSpeech else { return }
        speechApproval = nil
        requestingSpeech = true
        let revision = epoch
        Task { [weak self] in
            guard let self else { return }
            defer { self.requestingSpeech = false }
            guard self.epoch == revision, self.canSetUpSpeech, self.speechPermission == .undecided else { return }
            await self.device.requestSpeech()
        }
    }

    func prepareSpokenDecisions() -> UUID? {
        speechApproval = nil
        guard canSetUpSpeech, !requestingSpeech, speechPermission == .allowed,
              archive.preferences.spokenDecisions != true else { return nil }
        speechUnavailable = !device.supportsSpeech()
        guard !speechUnavailable else { return nil }
        let id = UUID()
        speechApproval = id
        return id
    }

    func cancelSpokenDecisions(_ id: UUID) {
        if speechApproval == id { speechApproval = nil }
    }

    func setSpokenDecisions(_ enabled: Bool, confirming id: UUID? = nil) {
        guard enabled else {
            guard canReduceAccess else { return }
            invalidate()
            _ = commit { $0.preferences.spokenDecisions = false }
            return
        }
        guard let id, speechApproval == id else { return }
        speechApproval = nil
        guard canSetUpSpeech, !requestingSpeech, speechPermission == .allowed else { return }
        speechUnavailable = !device.supportsSpeech()
        guard !speechUnavailable else { return }
        feedback = nil
        _ = commit { $0.preferences.spokenDecisions = true }
    }

    func allowPrompts(_ scope: PhoneScope, enabled: Bool) {
        guard canChangePermission(enabling: enabled) else { return }
        invalidate()
        _ = commit { $0.preferences.reads[scope] = enabled ? .ask : .blocked }
    }
}

// MARK: - Contact permission and allowlist

extension MusePhone {
    func requestDirectory() {
        guard canConfigure else { return }
        let revision = epoch
        Task { [weak self] in
            guard let self, self.canConfigure, self.epoch == revision else { return }
            await PhoneBook.request()
            guard self.canConfigure, self.epoch == revision else { return }
            self.contactsChanged()
        }
    }

    func refreshContactAuthorization(storeChanged: Bool = false) {
        guard usable else { return }
        let current = device.contacts()
        if contactsPermission != current { contactsPermission = current }
        let reads = archive.preferences.reads
        if !current.canLookUp {
            _ = commit { $0.preferences.clearContacts() }
        } else if reads.contacts == .ongoing,
                  reads.contactGrant?.isLimited != (current == .limited) || (current == .limited && storeChanged) {
            // A return from suspension or a cold launch may have missed the
            // store notification. A missing or mismatched grant needs a new
            // decision. Never fetch the directory just to mount the archive.
            _ = commit { $0.preferences.expireContactGrant() }
        }
    }

    func contactsChanged() {
        guard usable else { return }
        invalidate()
        directory.removeAll()
        refreshContactAuthorization(storeChanged: true)
        refreshDirectory()
    }

    func choose(_ purpose: PhoneSelection.Purpose) {
        guard canConfigure, choosing == nil else { return }
        if purpose == .lookup {
            guard device.contacts().canLookUp, archive.preferences.selectedContacts.count < 32 else { return }
        }
        feedback = nil
        choosing = PhoneSelection(purpose: purpose)
    }

    func refreshDirectory() {
        refreshing?.cancel()
        let identifiers = archive.preferences.selectedContacts
        guard canReduceAccess, !identifiers.isEmpty, device.contacts().canLookUp else {
            directory.removeAll()
            return
        }
        let revision = UUID()
        directoryGeneration = revision
        refreshing = Task { [weak self] in
            do {
                guard let self, self.canReduceAccess, self.directoryGeneration == revision else { return }
                let list = try await self.device.fetch(identifiers)
                guard self.canReduceAccess, self.directoryGeneration == revision else { return }
                self.directory = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            } catch {
                guard let self, self.directoryGeneration == revision, !Task.isCancelled else { return }
                self.directory.removeAll()
                self.feedback = cabinText("Check access to your selected contacts.", "選んだ連絡先へのアクセスを確認してください。",
                          "请检查是否可访问所选联系人。", "請檢查是否可取用所選聯絡人。")
            }
        }
    }

    func picked(_ person: PhonePerson?, selection: PhoneSelection) {
        guard canConfigure, choosing?.id == selection.id else { return }
        choosing = nil
        guard let person else { return }
        switch selection.purpose {
        case .once: localChoices(PhoneChoice.options([person]))
        case .lookup:
            guard device.contacts().canLookUp, archive.preferences.selectedContacts.count < 32 else { return }
            let current = epoch
            Task { [weak self] in
                guard let self, self.canConfigure, self.epoch == current else { return }
                let match = try? await self.device.fetch([person.identifier])
                guard self.canConfigure, self.epoch == current,
                      self.archive.preferences.selectedContacts.count < 32 else { return }
                guard self.device.contacts().canLookUp, match?.first?.identifier == person.identifier else {
                    self.feedback = cabinText("This person is outside your permitted contacts. Only a one-time call is available.",
                                              "この人は許可した連絡先に含まれません。今回だけの発信は利用できます。",
                              "此人不在允许访问的联系人中。仅可进行一次性拨号。", "此人不在允許取用的聯絡人中。僅可進行一次性撥號。")
                    return
                }
                _ = self.commit { $0.preferences.selectContact(person.identifier) }
                self.refreshDirectory()
            }
        }
    }

    func unselect(_ id: String) {
        guard canReduceAccess else { return }
        invalidate()
        directory.removeAll { $0.identifier == id }
        _ = commit { $0.preferences.removeContact(id) }
        refreshDirectory()
    }
}
#endif
