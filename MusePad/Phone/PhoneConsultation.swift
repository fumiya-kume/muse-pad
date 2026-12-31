import Foundation

/// Volatile, owner-scoped notes. Never a PhoneArchive entry, normal chat
/// draft, contact, transcript, notification, remote command or audio source.
struct PhoneConsultation {
    struct Owner: Equatable {
        let pairing: String
        let registration: UUID
    }

    struct Input: Equatable {
        let id = UUID()
        let call: UUID
    }

    struct Note: Identifiable {
        let id = UUID()
        let call: UUID?
        let created: Date
        var text = ""
        var revision = UUID()
        var ended = false
        var result: LinkConsultationOutcome?
        var recipient: LinkDestination?

        var editable: Bool { result == nil || result == .notSent }
    }

    struct Context: Equatable {
        let generation: UInt64
        let permission: UInt64
        let selection: UInt64
        let session: UInt64
        let destinations: [LinkDestination]
    }

    struct Review: Identifiable, Equatable {
        let id = UUID()
        let reader: UUID
        let note: UUID
        let revision: UUID
        let recipient: LinkDestination
        let context: Context
        let text: String
    }

    private(set) var owner: Owner?
    private var notes: [Note] = []
    private(set) var input: Input?
    private var reader: UUID?
    private var selected: UUID?
    private var confirmedEnd = false
    // A call without a note may outlast the one the note belongs to. A
    // missing observer row, even after its display timeout, is not an end.
    // Retain only pending IDs while these temporary notes exist.
    private var pendingEnds = Set<UUID>()
    private var incompleteEnds = false
    private(set) var recipient: LinkDestination?
    private(set) var review: Review?
    private(set) var sending: Review?
    var open: Bool { reader != nil }

    /// A second ring, transfer gap or another selected call closes the
    /// editor. A previously held call can be reopened only by a fresh tap.
    static func writable(visible: UUID?, live: [PhoneObservation]) -> UUID? {
        let talking = live.filter { !$0.ended && !$0.held }
        guard talking.count == 1, let only = talking.first, only.id == visible, only.connected else { return nil }
        return only.id
    }

    private static func valid(_ text: String) -> Bool {
        text.utf8.count <= 65_536 && !text.unicodeScalars.contains {
            $0 != "\n" && CharacterSet.controlCharacters.contains($0)
        }
    }

    mutating func begin(_ call: UUID, owner: Owner, observed: Set<UUID> = [], at time: Date = .now) -> Input? {
        guard !open, sending == nil, self.owner == nil || self.owner == owner else { return nil }
        self.owner = owner
        if let prior = notes.first(where: { $0.call == call }) {
            guard !prior.ended, prior.editable else { return nil }
        } else {
            notes.append(Note(call: call, created: time))
        }
        observeOpenCall(call)
        for id in observed where id != call { observeOpenCall(id) }
        input = Input(call: call)
        return input
    }

    func maskedInput(_ token: Input) -> String {
        guard token == input else { return "" }
        return notes.first { $0.call == token.call }?.text ?? ""
    }

    @discardableResult
    mutating func type(_ text: String, for token: Input) -> Bool {
        guard input == token, Self.valid(text), let index = notes.firstIndex(where: { $0.call == token.call })
        else { return false }
        notes[index].text = text
        notes[index].revision = UUID()
        return true
    }

    mutating func closeInput(_ token: Input) {
        guard token == input else { return }
        input = nil
        notes.removeAll { $0.call == token.call && $0.text.isEmpty }
        forgetEndsIfEmpty()
    }

    private mutating func forgetEndsIfEmpty() {
        guard notes.isEmpty else { return }
        pendingEnds.removeAll()
        incompleteEnds = false
    }

    mutating func observeOpenCall(_ call: UUID) {
        guard !notes.isEmpty else { return }
        confirmedEnd = false
        invalidateRecipient()
        guard !pendingEnds.contains(call) else { return }
        // Beyond the observation budget require an explicit check rather
        // than silently forgetting an unresolved call.
        if pendingEnds.count < 128 { pendingEnds.insert(call) }
        else { incompleteEnds = true }
    }

    mutating func ended(_ call: UUID) {
        pendingEnds.remove(call)
        if let input, input.call == call { closeInput(input) }
        if let index = notes.firstIndex(where: { $0.call == call }) { notes[index].ended = true }
    }

    /// Only an independently verified settings screen can issue a reader.
    /// No previous draft or destination is selected on entry.
    mutating func unlock(for owner: Owner) -> UUID? {
        guard input == nil, sending == nil, !open, self.owner == nil || self.owner == owner else { return nil }
        self.owner = owner
        reader = UUID()
        return reader
    }

    func unlocked(_ token: UUID, for owner: Owner) -> Bool { reader == token && self.owner == owner }

    func entries(_ token: UUID) -> [Note] { token == reader ? notes : [] }

    func current(_ token: UUID) -> Note? {
        guard token == reader else { return nil }
        return notes.first { $0.id == selected }
    }

    mutating func select(_ id: UUID?, reader: UUID) {
        guard reader == self.reader, sending == nil else { return }
        selected = notes.first { $0.id == id }?.id
        recipient = nil
        confirmedEnd = false
        review = nil
    }

    mutating func create(reader: UUID, at time: Date = .now) {
        guard reader == self.reader, sending == nil else { return }
        let note = Note(call: nil, created: time)
        notes.append(note)
        select(note.id, reader: reader)
    }

    mutating func discard(_ id: UUID, reader: UUID) {
        guard reader == self.reader, sending == nil, selected == id else { return }
        notes.removeAll { $0.id == id }
        forgetEndsIfEmpty()
        select(nil, reader: reader)
    }

    @discardableResult
    mutating func edit(_ text: String, note: UUID, reader: UUID) -> Bool {
        guard current(reader)?.id == note, review == nil, sending == nil, Self.valid(text),
              let index = notes.firstIndex(where: { $0.id == note }), notes[index].editable else { return false }
        notes[index].text = text
        notes[index].revision = UUID()
        notes[index].result = nil
        notes[index].recipient = nil
        return true
    }

    func needsEndCheck(_ token: UUID) -> Bool {
        guard let note = current(token) else { return true }
        return !confirmedEnd && (!note.ended || !pendingEnds.isEmpty || incompleteEnds)
    }

    mutating func confirmEnd(_ id: UUID, reader: UUID) {
        guard current(reader)?.id == id, sending == nil else { return }
        confirmedEnd = true
    }

    mutating func choose(_ destination: LinkDestination, reader: UUID) {
        guard current(reader)?.editable == true, sending == nil else { return }
        review = nil
        recipient = destination
    }

    mutating func prepare(_ token: UUID, context: Context) {
        guard let note = current(token), note.editable, !needsEndCheck(token),
              !note.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let recipient, recipient.valid, context.destinations.contains(recipient),
              sending == nil, review == nil else { return }
        review = Review(reader: token, note: note.id, revision: note.revision, recipient: recipient,
                        context: context, text: note.text)
    }

    mutating func cancelReview() { review = nil }

    /// A destination that has vanished may reappear with the same display
    /// name. Preserve the local text, never a choice from a prior connection.
    mutating func invalidateRecipient() {
        guard sending == nil else { return }
        recipient = nil
        review = nil
    }

    mutating func submit(_ value: Review, context: Context) -> Bool {
        guard review == value, value.context == context, current(value.reader)?.revision == value.revision,
              !needsEndCheck(value.reader), sending == nil else { return false }
        review = nil
        sending = value
        return true
    }

    mutating func finish(_ value: Review, outcome: LinkConsultationOutcome) {
        guard value == sending, let index = notes.firstIndex(where: {
            $0.id == value.note && $0.revision == value.revision
        }) else { return }
        notes[index].recipient = value.recipient
        notes[index].result = outcome
        recipient = nil
        sending = nil
    }

    mutating func lock(outcome: LinkConsultationOutcome = .notSent) {
        if let sending { finish(sending, outcome: outcome) }
        if let input { closeInput(input) }
        reader = nil
        selected = nil
        recipient = nil
        review = nil
        confirmedEnd = false
        notes.removeAll { $0.text.isEmpty }
        forgetEndsIfEmpty()
    }
}

#if os(iOS)
extension MusePhone {
    var consultationOwner: PhoneConsultation.Owner? {
        guard usable, let pairing = bus?.link.verifiedMediaOwner else { return nil }
        return .init(pairing: pairing, registration: registrationRevision)
    }

    private var writableSnapshot: (id: UUID, live: [PhoneObservation])? {
        guard consultationOwner != nil, let bus, bus.phoneBusy, bus.phoneCardVisible,
              device.foreground(), !bus.media.inCall, !bus.media.capturing, !bus.media.noteRecording,
              !bus.conditions.manualRest, !bus.conditions.autoRest, !companionPause.blocking,
              !calls.hasPendingReturns, let id = calls.card?.id,
              PhoneConsultation.writable(visible: id, live: calls.active.map(\.event)) == id else { return nil }
        let live = device.calls.current
        guard PhoneConsultation.writable(visible: id, live: live) == id else { return nil }
        return (id, live)
    }

    var writableCall: UUID? { writableSnapshot?.id }

    func beginCallNote(_ call: UUID) -> PhoneConsultation.Input? {
        guard let snapshot = writableSnapshot, snapshot.id == call, let owner = consultationOwner else { return nil }
        // A held call may already be in the OS snapshot when its first
        // observer callback has not yet reached the call card.
        let live = snapshot.live.filter { !$0.ended }.map(\.id)
        return consultation.begin(call, owner: owner, observed: calls.exclusionIDs.union(live))
    }

    /// Hidden cards and transient empty snapshots are not evidence of an end.
    /// A missing terminal event also requires a separate owner confirmation.
    var canReadConsultation: Bool {
        guard let bus, consultationOwner != nil, canConfigure, device.foreground(), !awaitingCallCheck,
              !calls.hasPendingReturns, ending == nil, !device.calls.current.contains(where: { !$0.ended }),
              !bus.phonePromptVisible, !bus.browserVisible, !bus.trainingVisible, bus.spokenPromptID == nil,
              !bus.media.inCall, !bus.media.capturing, !bus.media.noteRecording, bus.media.invitation == nil,
              review == nil, choosing == nil else { return false }
        let state = bus.conditions
        return state.modal && state.foreground && state.authorized && !state.pendingDecision &&
            !state.phoneBusy && !state.inCall && !state.manualRest && !state.autoRest
    }

    var consultationContext: PhoneConsultation.Context? {
        guard canReadConsultation, let bus, bus.chatAllowed, bus.conditions.ready, bus.link.status == .ready,
              !bus.link.chatCreating, !bus.link.suspended, !bus.link.awaitingCallEnd, bus.link.activeChat == nil,
              bus.link.verifiedChatSelection != nil, bus.sendConsultation != nil else { return nil }
        return .init(generation: bus.link.chatGeneration, permission: bus.chatPermissionRevision,
                     selection: bus.shortcutDestinationRevision, session: bus.wakeRequestRevision,
                     destinations: bus.link.chatDestinations)
    }

    func closeConsultation(erase: Bool = false) {
        guard erase || consultation.open || consultation.input != nil || consultationRequest != nil else { return }
        consultationRequest?.cancel()
        consultationWorker?.cancel()
        if erase { consultation = PhoneConsultation() }
        else { consultation.lock(outcome: consultationRequest?.outcome ?? .notSent) }
        consultationWorker = nil
        consultationRequest = nil
    }

    func checkConsultationCall() {
        if let input = consultation.input, writableCall != input.call { consultation.closeInput(input) }
        if consultation.open && !canReadConsultation { closeConsultation() }
    }

    func sendConsultation(_ value: PhoneConsultation.Review, visible: @escaping @MainActor () -> Bool) {
        guard consultationRequest == nil, let owner = consultationOwner,
              consultation.unlocked(value.reader, for: owner), let bus, !bus.link.sending,
              let send = bus.sendConsultation, let context = consultationContext, visible(),
              consultation.submit(value, context: context) else { return }
        let request = LinkConsultation(owner: owner.pairing, destination: value.recipient,
                                       text: value.text) { [weak self] in
            guard let self, self.consultationOwner == owner, self.consultationContext == value.context,
                  self.consultation.sending == value, self.consultation.unlocked(value.reader, for: owner)
            else { return false }
            return visible()
        }
        consultationRequest = request
        consultationWorker = Task { @MainActor [weak self] in
            guard !Task.isCancelled, self?.consultationRequest === request else { return }
            await send(request)
            guard let self, self.consultationRequest === request else { return }
            self.consultation.finish(value, outcome: request.outcome)
            self.consultationRequest = nil
            self.consultationWorker = nil
        }
    }
}
#endif
