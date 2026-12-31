#if os(iOS)
import Foundation
import SwiftUI

enum WakeDestination { case shortcut, chat }

/// The requester owns the lifetime of the exact data, scope and recipient.
@MainActor struct OwnerQuestion {
    enum Kind { case phone, widget, browser }
    let id: UUID
    let kind: Kind
    let title: String
    let message: String
    let action: String
    let valid: @MainActor () -> Bool
}

enum LinkStatus: Equatable {
    case unpaired, enrolling, reconnecting, offline, ready, damaged
    /// The paired VM was selected but its service did not connect.
    case serviceUnavailable
    /// The local registration is not established. Never mount the retained owner.
    case unavailable
}

struct RoomLinkState: Equatable {
    var status = LinkStatus.unpaired
    var vaultAccess = LinkVaultAccess.checking
    /// A retry handle, never an authorization to begin a new removal.
    var removalTicket: UUID?
    /// Local features share this exact test, even while a restore is
    /// publishing its fields. A retained owner name alone proves nothing.
    var registrationVerified: Bool {
        guard vaultAccess == .ready, removalTicket == nil else { return false }
        switch status {
        case .unpaired, .enrolling, .damaged: return owner == nil
        case .ready, .offline, .reconnecting, .serviceUnavailable: return owner?.isEmpty == false
        case .unavailable: return false
        }
    }
    var verifiedMediaOwner: String? { registrationVerified ? owner : nil }
    var waitingForService: Bool {
        registrationVerified && (status == .reconnecting || status == .serviceUnavailable || status == .offline)
    }
    /// Stable opaque pairing/workspace scope. Never a token or user-facing name.
    var owner: String?
    var name = "Muse"
    var avatar: URL?
    var avatarVideo: URL?
    var avatarSync: LinkAvatarSync?
    var tokenSuffix: String?
    var deviceName: String?
    var pairingEnds: Date?
    var pairingDetail: String?
    var suspended = false
    var unavailableSince: Date?
    var awaitingCallEnd = false
    var closingCall = false
    var chatNames = ["Main"]
    var chatDestinations = [LinkDestination.main]
    var chatStorage = LinkChatStorage.State.ready
    var chatCreating = false
    var chatCreationNotice: ChatCreationNotice?
    var chatGeneration: UInt64 = 0
    var deviceChatGeneration: UUID?
    var selection = "Main"
    var selectionID: UUID?
    var activeChat: String?
    var activeChatID: UUID?
    var greeting = ""
    var sending = false
}

struct RoomLine: Identifiable, Equatable {
    enum Speaker { case owner, muse }
    let id: String
    let speaker: Speaker
    var text: String
    var partial = false
}

enum InvitationPresentation { case normal, clarify, connecting }

struct RoomMediaState: Equatable {
    var phase = RoomPhase.idle
    var wakeEnabled = false
    var wakeListening = false
    var wakeUnavailable = false
    var capturing = false
    var level = 0.0
    var countdown: Int?
    var invitation: String?
    var invitationDetail: String?
    var invitationPresentation = InvitationPresentation.normal
    var playerTitle: String?
    var announcement = false
    var deferringCard = false
    var noteRecording = false
    var playing = false
    var video = false
    var inCall: Bool {
        guard !announcement else { return false }
        switch phase {
        case .connect, .listen, .think, .speak, .wait: return true
        default: return false
        }
    }
}

struct RoomConditions: Equatable {
    var foreground = false
    var muted = false
    var manualRest = false
    var autoRest = false
    var modal = false
    /// A protected sheet can keep a live session, never start another one.
    var preserveCall = false
    var holdInput = false
    var pendingDecision = false
    var preparingConversation = false
    /// A browser approval may complete while the media service is still
    /// holding input. Other simultaneous decisions always take precedence.
    var browserDecisionOnly = false
    var authorized = false
    var phoneBusy = false
    var presenceAllowed = true
    var night = false
    var linked = false
    var ready = false
    var inCall = false
    var owner: String?
    var phase = RoomPhase.idle

    func permitsConversation(existing: Bool) -> Bool {
        guard foreground, !muted, !manualRest, !phoneBusy, !preparingConversation, presenceAllowed,
              linked, ready, owner != nil else { return false }
        if modal { return preserveCall && inCall && existing }
        return existing || (!pendingDecision && !holdInput)
    }
}

/// A category, never the actual memo or the names of imported files.
enum OfflineRoomContents: Equatable { case unknown, empty, memo, media, memoAndMedia }

struct RoomWidget: Identifiable, Equatable {
    var id: String
    var name: String
    var full = false
    var right = false
    var words: [String] = []
}

/// One instance per process. Modules install callbacks before the foreground
/// transition, keep mutable service state private, and publish display snapshots.
@MainActor final class RoomBus: ObservableObject {
    /// A live call can finish synchronously between two shortcut steps.
    /// Entering or leaving the same chat keeps the request valid. A change
    /// of destination, even a round trip, retires the earlier request.
    private(set) var shortcutDestinationRevision: UInt64 = 0
    @Published var recordingNotice: LinkRecordingNotice?
    @Published var link = RoomLinkState() {
        didSet {
            if link.owner != oldValue.owner, recordingNotice != nil { recordingNotice = nil }
            let previousThread = oldValue.activeChat == nil ? oldValue.selectionID : oldValue.activeChatID
            let currentThread = link.activeChat == nil ? link.selectionID : link.activeChatID
            if link.selection != oldValue.selection || link.selectionID != oldValue.selectionID ||
                link.chatGeneration != oldValue.chatGeneration || link.chatStorage != oldValue.chatStorage ||
                link.status != oldValue.status || link.suspended != oldValue.suspended ||
                (link.activeChat ?? link.selection) != (oldValue.activeChat ?? oldValue.selection) ||
                currentThread != previousThread {
                shortcutDestinationRevision &+= 1
            }
            // Wait for assignment, not the publisher's willSet. Stopping a
            // live audio session can itself clear link.activeChat.
            if link.status != oldValue.status || link.verifiedMediaOwner != oldValue.verifiedMediaOwner ||
                link.suspended != oldValue.suspended || link.awaitingCallEnd != oldValue.awaitingCallEnd ||
                link.chatStorage != oldValue.chatStorage || link.chatGeneration != oldValue.chatGeneration ||
                link.selection != oldValue.selection || link.selectionID != oldValue.selectionID ||
                link.activeChat != oldValue.activeChat || link.activeChatID != oldValue.activeChatID ||
                link.chatCreating != oldValue.chatCreating {
                // Never carry a partial local transcript into another chat,
                // even if the selection returns before the recognition callback.
                retireWakeRequest()
            }
            if link.verifiedMediaOwner != oldValue.verifiedMediaOwner { mediaRegistrationChanged() }
        }
    }
    /// Name of the owner-scoped chat whose messages or call captions are on screen.
    /// A selection made during a call applies to the next conversation.
    var lineDestination: String? {
        didSet {
            if lineDestination == nil { lineThread = nil }
            else { lineThread = link.activeChat == nil ? link.selectionID : link.activeChatID }
        }
    }
    private(set) var lineThread: UUID?
    @Published var lines: [RoomLine] = []
    @Published var media = RoomMediaState() {
        didSet {
            if media.phase == .speak || media.playing || !media.inCall {
                phoneVoiceInput?.playback()
                widgetVoiceInput?.playback()
            }
        }
    }
    @Published var conditions = RoomConditions() {
        didSet {
            if conditions.presenceAllowed != oldValue.presenceAllowed { conversationGateChanged() }
            if oldValue.permitsConversation(existing: false) && !conditions.permitsConversation(existing: false) {
                retireWakeRequest()
            }
            if !conditions.foreground || conditions.muted || !conditions.presenceAllowed ||
                conditions.phoneBusy || conditions.manualRest || conditions.autoRest {
                retireWidgetSpeech()
                phoneVoiceInput?.cancel()
            } else if conditions.modal || conditions.holdInput { retireWidgetSpeech() }
        }
    }
    @Published var presenceAllowed = true {
        didSet {
            if oldValue != presenceAllowed { conversationGateChanged() }
            if !presenceAllowed { holdVoiceInput() }
        }
    }
    // Contact and notification permissions are separate from conversation access.
    // A phone reconnect cannot revive an earlier pending send.
    private(set) var chatPermissionRevision: UInt64 = 0
    var chatAllowed: Bool { presenceAllowed && conditions.presenceAllowed }

    // Foreground entry closes the live conversation gate until the phone
    // preferences are known. Unsent scheduled requests and confirmed update
    // refusals can wait for this check. Every existing writer loses access.
    private enum NoticeCheck { case complete, readingPhone, waitingForRoom }
    private var noticeCheck = NoticeCheck.complete
    private(set) var noticePermissionRevision: UInt64 = 0
    // Restored with the phone policy. A matching ID can never replace the
    // live checks above. Legacy reservations and unchanged policies omit it.
    var noticePolicyID: UUID?
    var noticePermissionPending: Bool { noticeCheck != .complete }

    func beginNoticePermissionCheck() {
        noticeCheck = .readingPhone
    }

    func finishNoticePermissionCheck(requiresPhone: Bool) {
        guard noticeCheck == .readingPhone else { return }
        if requiresPhone || !presenceAllowed {
            // A required live proof never survives suspension, even if a
            // new proof arrives before the next scheduler tick.
            invalidateNoticePermission()
            noticeCheck = .complete
        } else {
            // RoomConditions may still mirror the closed boot-time gate.
            noticeCheck = conditions.presenceAllowed ? .complete : .waitingForRoom
        }
    }

    var revokeScheduledRetries: (@MainActor () -> Void)?

    func invalidateNoticePermission() {
        noticePermissionRevision &+= 1
        // The process may exit before the next regular scheduling pulse.
        // Close saved retries immediately after retiring live authorization.
        revokeScheduledRetries?()
    }

    private func conversationGateChanged() {
        chatPermissionRevision &+= 1
        switch noticeCheck {
        case .complete: invalidateNoticePermission()
        case .readingPhone: break
        case .waitingForRoom:
            if !presenceAllowed { invalidateNoticePermission() }
            if !presenceAllowed || chatAllowed { noticeCheck = .complete }
        }
    }

    /// A local, optional veto on unsolicited speech. It provides no owner,
    /// microphone or conversation authorization and exposes no radio data.
    typealias AnnouncementCheck = @MainActor () -> Bool
    var prepareAnnouncement: (@MainActor () async -> AnnouncementCheck)?
    /// An audio route, unlocked screen or disabled call gate never proves companion identity.
    @Published var trustedDevicePresent = false {
        didSet {
            guard trustedDevicePresent != oldValue else { return }
            trainingPhoneRevision &+= 1
            trainingAuthorityChanged()
        }
    }
    var interruptForPhone: () -> Void = {}
    @Published var phoneBusy = false {
        didSet {
            if phoneBusy && !oldValue { holdVoiceInput(); interruptForPhone() }
        }
    }
    @Published var phoneNoticeIDs = [UUID]()
    @Published var phoneCardVisible = false {
        didSet {
            if phoneCardVisible && !oldValue { holdVoiceInput(); interruptForPhone() }
        }
    }
    /// Owned by the current call. The visible phone sheet closes the remote
    /// microphone path synchronously, including before SwiftUI reconciliation.
    weak var phoneVoiceInput: PhoneVoiceInput?
    @Published var phonePromptVisible = false {
        didSet {
            if phonePromptVisible { retireWakeRequest(); retireWidgetSpeech() }
            if oldValue != phonePromptVisible { phoneVoiceInput?.visibility(phonePromptVisible) }
        }
    }
    @Published var trainingVisible = false {
        didSet { if trainingVisible { holdVoiceInput() } }
    }
    var browserVideoFailure: (() -> Void)?
    var refreshBrowserDecision: (() -> Void)?
    @Published var browserDecisionVisible = false {
        didSet {
            guard oldValue != browserDecisionVisible else { return }
            if browserDecisionVisible {
                // Close the live input gate before the first decision frame.
                refreshBrowserDecision?()
            } else {
                // Dismissal can occur inside another conditions transition.
                // Recompute all holds after that transition has finished.
                Task { @MainActor [weak self] in self?.refreshBrowserDecision?() }
            }
        }
    }
    @Published var browserPlaying = false
    @Published var browserVisible = false {
        didSet {
            if browserVisible { holdVoiceInput() }
            else {
                if browserPlaying { browserPlaying = false }
                if browserDecisionVisible { browserDecisionVisible = false }
            }
        }
    }
    @Published var widgets: [RoomWidget] = []
    @Published var memo = ""
    // Local reminders receive only future times. They cannot send a notice,
    // claim a display day or read the widget request.
    var preparationTimes: (Date) -> [Date] = { _ in [] }
    var preparationsChanged: () -> Void = {}
    @Published var scheduledWidget: String?
    @Published var scheduledWidgetsBySide: [RoomPanel: String] = [:]
    @Published var contentRevision = UUID()
    @Published var customScene = false
    @Published var selectedWidget: String?
    @Published var panel = RoomPanel.center
    @Published var passcodeSet = false {
        didSet {
            if passcodeSet { phoneVoiceInput?.cancel() }
            guard passcodeSet != oldValue else { return }
            trainingPolicyRevision &+= 1
            trainingAuthorityChanged()
        }
    }

    private var modules: [AnyObject] = []
    /// Installed implementations are the inventory, including operations that
    /// require an owner's equipment check or a completed enrollment.
    private(set) var commands: [String: RoomCommand] = [:]
    var trainingDestination: () -> LinkDestination? = { nil }
    var availableTraining: () -> Set<String> = { [] }
    @Published var registeredTraining: Set<String> = []
    var refreshTrainingRegistration: () -> Bool = { false }
    var canRefreshTraining: Bool {
        conditions.foreground && conditions.modal && conditions.authorized &&
        conditions.ready && conditions.owner != nil && conditions.owner == link.verifiedMediaOwner &&
        link.status == .ready && !link.sending && link.activeChat == nil &&
        !conditions.inCall && !conditions.preserveCall && !conditions.pendingDecision &&
        !media.inCall && !media.noteRecording && !media.capturing && !media.announcement &&
        media.invitation == nil && !trainingVisible && !browserVisible &&
        !phoneBusy && !conditions.phoneBusy && !phoneCardVisible && !phonePromptVisible &&
        spokenPromptID == nil && registeredTraining != availableTraining()
    }
    private var changes: [(RoomConditions) -> Void] = []
    private var resets: [() -> Void] = []
    var guides: [String: String] = [:]
    func retain(_ module: AnyObject) { modules.append(module) }
    func register(_ command: RoomCommand) {
        precondition(commands[command.name] == nil, "Duplicate device command")
        commands[command.name] = command
    }
    func onChange(_ handler: @escaping (RoomConditions) -> Void) { changes.append(handler) }
    func onReset(_ handler: @escaping () -> Void) { resets.append(handler) }

    /// Registered before the first foreground transition. Unlike a one-time
    /// memory reset, every operation must be safe to repeat after interruption.
    enum OwnerDataArea: CaseIterable { case updates, media, phone, content, browser }
    private var ownerErasers: [OwnerDataArea: () throws -> Void] = [:]
    var ownerEraseAreas: Set<OwnerDataArea> { Set(ownerErasers.keys) }

    func onOwnerErase(_ area: OwnerDataArea, _ erase: @escaping () throws -> Void) {
        precondition(ownerErasers[area] == nil, "Duplicate owner data area")
        ownerErasers[area] = erase
    }

    /// Only called for a confirmed removal. Missing coverage keeps the
    /// removal pending, but cannot prevent cleanup in the other modules.
    func eraseOwnerData() throws {
        var failed = false
        for area in OwnerDataArea.allCases {
            guard let erase = ownerErasers[area] else { failed = true; continue }
            do { try erase() } catch { failed = true }
        }
        if failed { throw LinkFailure.storage }
    }

    func update(_ next: RoomConditions) {
        guard next != conditions else { return }
        conditions = next
        for handler in changes { handler(next) }
    }
    /// Link calls synchronously before admitting any different owner and on revocation.
    func discardOwner() {
        recordingNotice = nil
        endCall()
        lineDestination = nil
        registeredTraining = []
        lines = []
        media = RoomMediaState()
        trustedDevicePresent = false
        spokenPromptID = nil
        browserVisible = false
        phoneCardVisible = false
        phonePromptVisible = false
        phoneVoiceInput = nil
        trainingVisible = false
        widgets = []
        memo = ""
        scheduledWidget = nil
        scheduledWidgetsBySide = [:]
        selectedWidget = nil
        panel = .center
        customScene = false
        contentRevision = UUID()
        for handler in resets { handler() }
    }

    // Link
    let linkAudio = LinkAudioPort()
    var reviewRegistration: ((LinkRegistrationRequest) async throws -> LinkRegistrationReview)?
    var cancelRegistration: (LinkRegistrationReview) -> Void = { _ in }
    var saveToken: ((String, LinkRegistrationReview, Bool) throws -> Void)?
    var confirmChat: ((String, String) async -> Bool)?
    let pairingAccess = LinkPairingAccess()
    var startPairing: ((LinkPairingAccess.Approval) throws -> Void)?
    func stopPairing() { pairingAccess.cancel() }
    var unpair: ((LinkRegistrationReview, Bool) throws -> Void)?
    var reconnect: () -> Void = {}
    var prepareConversation: (() async throws -> Void)?
    var prepareNotice: ((String, @escaping @MainActor () -> Bool) async -> Void)?
    var finishRemoval: ((UUID) -> Void)?
    func canRetryRemoval(_ ticket: UUID) -> Bool {
        finishRemoval != nil && link.removalTicket == ticket &&
            link.status == .unavailable && link.vaultAccess == .locked &&
            conditions.foreground && conditions.modal && conditions.authorized &&
            !conditions.pendingDecision && !conditions.phoneBusy && !phoneBusy
    }
    func retryRemoval(_ ticket: UUID) {
        guard canRetryRemoval(ticket) else { return }
        finishRemoval?(ticket)
    }
    var refreshAvatar: () -> Void = {}
    var sendText: ((String) async throws -> Void)?
    /// Owner-only, post-call text. Never projects a turn into the room.
    var sendConsultation: (@MainActor (LinkConsultation) async -> Void)?
    /// The extra permission applies only through the last write, not to
    /// receiving an already submitted message's text and captions.
    var sendWakeText: ((String, @escaping @MainActor () -> Bool) async throws -> Void)?
    var switchChat: ((String) async throws -> Void)?
    var switchDestination: ((LinkDestination) async throws -> Void)?
    var reloadChats: (() throws -> Void)?
    var reviewChatRepair: (() async throws -> LinkChatStorage.Review)?
    var repairChats: ((LinkChatStorage.Review, Bool) throws -> Void)?
    var cancelChatRepair: () -> Void = {}
    var createChat: ((String, Bool) async throws -> Void)?
    var reviewChat: ((String, Bool) throws -> LinkChatStorage.Confirmation)?
    var approveChat: ((LinkChatStorage.Confirmation) async throws -> Void)?
    var cancelChat: (LinkChatStorage.Confirmation) -> Void = { _ in }
    var download: ((String, Int) async throws -> Data)?
    var fileTransfer: (() -> AnyView)?
    /// A scheduled message stays bound to its owner, display day and revision.
    /// Check eligibility on every write. Call the last closure once immediately
    /// before the first POST bytes can leave, even after a subscription delay.
    var postDevice: ((String, UUID, @escaping @MainActor () -> Bool,
                      @escaping @MainActor () throws -> Void) async throws -> Void)?
    var postUpdate: ((String, UUID, @escaping @MainActor () -> Bool, @escaping @MainActor () throws -> Void) async throws -> Void)?

    // Media
    var mediaRegistrationChanged: () -> Void = {}
    var revealWakeRequest: (WakeDestination) -> Bool = { _ in false }
    var wakeRoomActive: () -> Bool = { false }
    private(set) var wakeRequestRevision: UInt64 = 0
    var stopTextListener: (() -> Void)?
    private func holdVoiceInput() {
        retireWakeRequest()
        retireWidgetSpeech()
        phoneVoiceInput?.cancel()
    }
    private func retireWakeRequest() {
        wakeRequestRevision &+= 1
        stopTextListener?()
    }
    /// Track changes request automatic focus. Explicit display and touches
    /// receive the actual presentation decision and can renew an open player.
    var spotlightMusic: ((Int) -> Void)?
    var requestMusic: (Int) -> Bool = { _ in false }
    var widgetWindow: ((WidgetSurface) -> WidgetWindow?)?
    var deferWidgetQuestion: ((UUID) -> Void)?
    weak var widgetVoiceInput: PhoneVoiceInput?
    @Published var widgetVoiceStatus: PhoneVoiceEvent?
    private(set) var widgetPromptRevision: UInt64 = 0
    private func retireWidgetSpeech() {
        // A brief interruption may begin and end before SwiftUI redraws.
        if spokenPromptID != nil {
            widgetPromptRevision &+= 1
            widgetVoiceInput?.cancel()
        }
    }
    @Published var spokenPromptID: UUID? {
        didSet {
            guard oldValue != spokenPromptID else { return }
            widgetPromptRevision &+= 1
            widgetVoiceStatus = nil
            if oldValue != nil { widgetVoiceInput?.visibility(false) }
            if spokenPromptID != nil {
                retireWakeRequest()
                phoneVoiceInput?.cancel()
                widgetVoiceInput?.visibility(true)
            }
        }
    }
    var prepareWidgetAnswer: ((UUID) -> WidgetSpeechReply)?
    var consumeSpokenAnswer: ((String, UUID) -> Bool)?
    var wakeChoiceSettings: (() -> AnyView)?
    var setWake: ((Bool) -> Void)?
    var voiceNote: (() -> AnyView)?
    var remoteAction: (String, RoomCommand.Object) -> ((RoomCommand.Object) -> Void)? = { _, _ in nil }
    var startCall: (() -> Void)?
    var endCall: () -> Void = {}
    var interrupt: () -> Void = {}
    /// Installed for this room's lifetime. Only a visible invitation can
    /// produce an action, and the card retains it for that invitation alone.
    typealias InvitationAnswerAction = @MainActor (Bool) -> Void
    var prepareInvitationAnswer: (@MainActor () -> InvitationAnswerAction?)?
    var answer: InvitationAnswerAction? { prepareInvitationAnswer?() }
    var enforcePhonePriority: () -> Void = {}
    var trainingOverlay: (() -> AnyView)?
    private(set) var trainingPhoneRevision: UInt64 = 0
    private(set) var trainingPolicyRevision: UInt64 = 0
    var trainingAuthorityChanged: () -> Void = {}
    var trainingSettingsAccess: () -> TrainingReviewAccess? = { nil }
    var reviewTraining: (() async -> TrainingReviewAccess?)?
    var leaveTrainingSettings: () -> Bool = { false }
    var mediaSettings: (() -> AnyView)?
    var shortcutSettings: (() -> AnyView)?
    var musicSettings: (() -> AnyView)?
    @Published var player: (() -> AnyView)?
    var videoSurface: (() -> AnyView)?

    // Content
    var saveMemo: ((String) async throws -> Void)?
    var scene: ((CGSize, RoomPanel, RoomPhase, Bool) -> AnyView)?
    var widget: ((String) -> AnyView)?
    var offlineContents: () -> OfflineRoomContents = { .unknown }
    var contentSettings: (() -> AnyView)?
    var contentOverlay: (() -> AnyView)?
    var resolveWidget: ((String) -> String?)?

    // Browser and phone
    var browser: (() -> AnyView)?
    var openBrowser: (() -> Void)?
    var closeBrowser: () -> Void = {}
    var browserSettings: (() -> AnyView)?
    var phoneSettings: (() -> AnyView)?
    var phoneCard: (() -> AnyView)?
    var phoneOverlay: (() -> AnyView)?

    // Experience
    var notify: (String) -> Void = { _ in }
    var showWidget: (String, Int) -> Bool = { _, _ in false }
    var showWidgetOnUpdate: ((String, Int) -> Bool)?
    var hideWidget: () -> Bool = { false }
    var showPlayer: () -> Void = {}
    var dismissPlayer: () -> Void = {}
    var dismissPausedPlayer: (() -> Void)?
    var openPlayer: (() -> Void)?
    var brightnessPermissionRevision: UInt64 = 0
    var setBrightness: ((Int) throws -> Int)?
    var brightnessPercent: () -> Int = { 0 }
    var activity: () -> Void = {}
    var rest: () -> Void = {}
    var authorizeQuestion: ((OwnerQuestion) async -> Bool)?
    var retireQuestion: (UUID) -> Void = { _ in }
    var authorizeOwner: (() async -> Bool)?
}
#endif
