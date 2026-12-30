#if os(iOS)
import Foundation
import UIKit

struct PhoneSelection: Identifiable {
    enum Purpose { case once, lookup }
    let id = UUID()
    let purpose: Purpose
}

extension MusePhone {
    private var ownerCheckNeeded: Bool {
        guard let bus else { return true }
        return bus.passcodeSet && !(bus.trustedDevicePresent && radio.verified)
    }

    private var admitted: Bool {
        guard let bus, usable, bus.link.status == .ready, archive.owner != nil,
              bus.conditions.owner == archive.owner, bus.conditions.ready,
              device.foreground(), bus.chatAllowed,
              recipientReady, bus.link.chatStorage == .ready, !bus.link.chatCreating,
              bus.link.vaultAccess == .ready, !archive.preferences.requiresPhone || radio.verified,
              operationID == nil || (operationRecipient == recipient && operationGate == bus.chatPermissionRevision),
              approvedByVoice == nil || (!bus.passcodeSet && approvedByVoice == bus.phoneVoiceInput?.id &&
                                         bus.media.inCall && archive.preferences.spokenDecisions == true),
              !bus.phoneBusy, !bus.phoneCardVisible, !calls.busy, !bus.browserVisible,
              !bus.conditions.manualRest, !bus.conditions.autoRest, !bus.link.sending,
              !bus.media.noteRecording, !bus.trainingVisible, bus.media.invitation == nil,
              bus.spokenPromptID == nil, !Task.isCancelled else { return false }
        return true
    }

    private func check(_ ticket: UUID) throws {
        guard admitted, operationID == ticket else { throw RoomFailure("Phone authorization changed.") }
    }

    private func contactAccessMatches(_ expected: PhoneBook.Permission) -> Bool {
        guard usable, expected.canLookUp, contactsPermission == expected else { return false }
        guard device.contacts() == expected else {
            // A queued result cannot become valid again when the system
            // permission is changed back before its final write.
            contactsChanged()
            return false
        }
        return true
    }

    private typealias DirectoryMatch = (records: [PhonePerson], grant: PhoneContactGrant)

    private func people(_ query: String, for ticket: UUID) async throws -> [PhonePerson] {
        let match = try await scopedPeople(query, for: ticket)
        return match.records
    }

    private func scopedPeople(_ query: String, for ticket: UUID) async throws -> DirectoryMatch {
        try check(ticket)
        let current = contactsPermission
        let selected = archive.preferences.selectedContacts
        let permit = PhoneLookupPermit(ticket: ticket, identifiers: selected)
        guard permit.permits(operationID, allowed: selected, authorized: contactAccessMatches(current)) else {
            throw RoomFailure("Missing authorization. Select accessible contacts in Phone settings.")
        }
        let available: [PhonePerson]
        do { available = try await device.fetch(selected) }
        catch { throw RoomFailure("Contact source unavailable. Check Contacts access.") }
        try check(ticket)
        guard permit.permits(operationID, allowed: archive.preferences.selectedContacts,
                             authorized: contactAccessMatches(current)) else {
            throw RoomFailure("Contact permission changed.")
        }
        let visible = selected.intersection(available.map(\.identifier))
        let grant: PhoneContactGrant = current == .limited ? .limited(visible) : .full
        let reads = archive.preferences.reads
        if reads.contacts == .ongoing && reads.contactGrant != grant {
            // Limited access can change without a status change or an
            // observed notification. Compare the whole selected set before
            // filtering the query, even when the matching person is unchanged.
            let wasRead = operationScope == .contacts
            guard commit({ $0.preferences.expireContactGrant() }) else {
                throw RoomFailure("Contact permission changed.")
            }
            if wasRead {
                invalidate()
                throw RoomFailure("Contact permission changed.")
            }
        }
        return (PhonePerson.search(query, authorized: selected, among: available), grant)
    }

    private func recheckPeople(_ query: String, for ticket: UUID,
                               grant: PhoneContactGrant) async -> [PhonePerson]? {
        guard let fresh = try? await scopedPeople(query, for: ticket), operationID == ticket else { return nil }
        guard fresh.grant == grant else {
            // A one-time permission must not survive a new limited selection.
            invalidate()
            return nil
        }
        return fresh.records
    }

    private var readState: PhoneReadPermit.State {
        PhoneReadPermit.State(ticket: operationID, owner: archive.owner, recipient: recipient,
                              preferences: archive.preferences, history: archive.history, passcode: bus?.passcodeSet ?? true,
                              trusted: bus?.trustedDevicePresent ?? false, nearby: radio.verified)
    }

    private func retire(_ ticket: UUID) {
        guard operationID == ticket else { return }
        operationID = nil
        operationRecipient = nil
        operationGate = nil
        operationScope = nil
        approvedByVoice = nil
        finish(.cancelled)
    }

    func perform(_ incoming: PhoneOperation) async throws -> RoomReply {
        try incoming.requireProvider()
        if case .candidates = incoming { throw RoomFailure("Unknown phone operation.") }
        guard admitted, operationID == nil, !settingsVisible, bus?.conditions.modal == false,
              bus?.conditions.pendingDecision == false, bus?.phonePromptVisible == false,
              review == nil, !dialInProgress else {
            throw RoomFailure("busy: keep the room open and check the current phone connection.")
        }
        switch incoming {
        case .contacts: refreshContactAuthorization()
        case .call(let target) where !PhoneDestination.requiresNumber(target): refreshContactAuthorization()
        default: break
        }
        let ticket = UUID()
        operationID = ticket
        operationRecipient = recipient
        operationGate = bus?.chatPermissionRevision
        var queued = false
        defer { if !queued { retire(ticket) } }
        purge()
        try check(ticket)
        let request: PhoneOperation
        if case .call(let target) = incoming {
            request = try await requestHandoff(target, ticket: ticket)
        } else { request = incoming }
        guard let scope = request.readScope else { throw RoomFailure("Operation unavailable.") }
        let preferences = archive.preferences
        let contactAccess = contactsPermission
        let policy = preferences.reads[scope]
        guard policy != .blocked else {
            throw RoomFailure("Read access disabled. The owner can review Phone settings. Do not repeat.")
        }
        switch scope {
        case .light, .proximity:
            break
        case .contacts:
            guard contactAccessMatches(contactAccess), !preferences.selectedContacts.isEmpty else {
                throw RoomFailure("No authorized contacts selected on this iPad.")
            }
        case .notifications:
            guard !archive.history.notices.isEmpty || (preferences.receivesNotes && radio.verified) else {
                throw RoomFailure("No authorized note source. Only explicitly sent iPhone notes are available.")
            }
        case .calls:
            guard preferences.savesCalls || !archive.history.calls.isEmpty else {
                throw RoomFailure("Call observation history is off. This iPad has no system call log access.")
            }
        }

        operationScope = scope
        let selectedHistory = archive.history
        let readingDevice = archive.trust?.identity
        let measurementRevision = environment.revision
        let question = PhoneReview(operation: request, choices: [], locked: ownerCheckNeeded)
        var approvedOnce = false
        var approvedDirectory: DirectoryMatch?
        guard let privacy = bus?.trainingPolicyRevision, let proof = bus?.trainingPhoneRevision else {
            throw RoomFailure("Owner authorization changed.")
        }
        if policy == .ask || ownerCheckNeeded {
            let answer = await decide(question)
            try check(ticket)
            guard bus?.trainingPolicyRevision == privacy, bus?.trainingPhoneRevision == proof,
                  scope != .contacts || contactAccessMatches(contactAccess),
                  archive.preferences.selectedContacts == preferences.selectedContacts,
                  selectedHistory.matches(archive.history, for: scope) else {
                throw RoomFailure("Owner authorization changed.")
            }
            if scope == .light || scope == .proximity {
                guard readingDevice == archive.trust?.identity, measurementRevision == environment.revision else {
                    throw RoomFailure("Measurement request changed.")
                }
            }
            switch answer {
            case .once: approvedOnce = true
            case .ongoing:
                switch request {
                case .candidates(let query, let choices):
                    let fresh = try await scopedPeople(query, for: ticket)
                    guard PhoneChoice.options(fresh.records) == choices else {
                        throw RoomFailure("Contact details changed. No handoff.")
                    }
                    approvedDirectory = fresh
                case .contacts(let query):
                    approvedDirectory = try await scopedPeople(query, for: ticket)
                default: break
                }
                guard question.current else { throw failure(.timeout) }
                try check(ticket)
                guard bus?.trainingPolicyRevision == privacy, bus?.trainingPhoneRevision == proof,
                      scope != .contacts || contactAccessMatches(contactAccess) else {
                    throw RoomFailure("Owner authorization changed.")
                }
                guard commit({ state in
                    state.preferences.reads.record(.ongoing, for: scope)
                    if let approvedDirectory { state.preferences.reads.contactGrant = approvedDirectory.grant }
                }) else {
                    throw RoomFailure("Unable to save the permission.")
                }
            default: throw failure(answer)
            }
            guard question.current else { throw failure(.timeout) }
        }
        try check(ticket)
        purge()
        try check(ticket)
        guard selectedHistory.matches(archive.history, for: scope) else {
            throw RoomFailure("Phone authorization changed.")
        }
        let permit = PhoneReadPermit(state: readState, scope: scope, review: question, approvedOnce: approvedOnce)
        let authorized: @MainActor () -> Bool = { [weak self] in
            guard let self, self.admitted, !self.settingsVisible, self.review == nil,
                  self.bus?.phonePromptVisible == false else { return false }
            return permit.permits(self.readState, admitted: self.admitted,
                                  contactsAllowed: scope != .contacts || self.contactAccessMatches(contactAccess))
        }
        let payload: RoomCommand.Object
        let revalidate: (@MainActor () async -> Bool)?
        let finalCheck: @MainActor () -> Bool
        switch request {
        case .candidates(let query, let choices):
            let refreshed = try await scopedPeople(query, for: ticket)
            guard PhoneChoice.options(refreshed.records) == choices else {
                throw RoomFailure("Contact details changed. No handoff.")
            }
            payload = try PhoneResults.candidates(choices)
            finalCheck = authorized
            revalidate = { [weak self, grant = refreshed.grant] in
                guard let fresh = await self?.recheckPeople(query, for: ticket, grant: grant) else { return false }
                return PhoneChoice.options(fresh) == choices
            }
        case .lightNow, .lightLog, .nearby, .nearbyLog:
            let value = try await readEnvironment(request, authorized: authorized)
            try check(ticket)
            payload = value.result
            finalCheck = value.valid
            revalidate = nil
        case .contacts(let query):
            finalCheck = authorized
            let directory: DirectoryMatch
            if let approvedDirectory { directory = approvedDirectory }
            else { directory = try await scopedPeople(query, for: ticket) }
            try check(ticket)
            payload = PhoneResults.contacts(directory.records)
            // An iOS limited-access grant can change while its authorization
            // status remains "limited". Re-read the same scoped contacts once
            // the socket queue clears, never the whole address book.
            revalidate = { [weak self] in
                guard let fresh = await self?.recheckPeople(query, for: ticket, grant: directory.grant) else { return false }
                return fresh.sorted { $0.identifier < $1.identifier } ==
                    directory.records.sorted { $0.identifier < $1.identifier }
            }
        case .notifications(let limit):
            finalCheck = authorized
            payload = PhoneResults(now: .now).notifications(archive.history.notices, limit: limit)
            revalidate = nil
        case let .calls(kind, query, limit):
            finalCheck = authorized
            let calls = archive.history.selectedCalls(kind: kind, query: query)
            payload = PhoneResults(now: .now).calls(calls, limit: limit)
            revalidate = nil
        default: throw RoomFailure("Phone source unavailable.")
        }
        let reply = RoomReply(payload, authorized: { finalCheck() }, revalidate: revalidate,
                              retire: { [weak self] in self?.retire(ticket) })
        guard reply.authorized else { throw RoomFailure("Phone authorization changed.") }
        queued = true
        return reply
    }

    private func requestHandoff(_ target: String, ticket: UUID) async throws -> PhoneOperation {
        guard archive.preferences.systemDialing != false else {
            throw RoomFailure("System handoff is disabled in Phone settings.")
        }
        let choices: [PhoneChoice]
        if PhoneDestination.requiresNumber(target) {
            guard let number = PhoneDestination(target) else {
                throw RoomFailure("Emergency, special and invalid numbers cannot be opened.")
            }
            choices = [PhoneChoice(destination: number)]
        } else {
            let matches = try await people(target, for: ticket)
            choices = PhoneChoice.options(matches)
        }
        try check(ticket)
        guard !choices.isEmpty else { throw RoomFailure("not_found: no match with a valid destination.") }
        guard choices.count <= 8 else { throw RoomFailure("ambiguous: ask for a more specific name.") }
        guard choices.contains(where: available) else { throw RoomFailure("System dialer unavailable on this iPad.") }
        if choices.count > 1 { return .candidates(query: target, matches: choices) }
        if let choice = choices.first, let refusal = deniedDestinations.decision(for: choice.destination) {
            throw failure(refusal)
        }
        guard let privacy = bus?.trainingPolicyRevision, let proof = bus?.trainingPhoneRevision else {
            throw RoomFailure("Owner authorization changed.")
        }
        let question = PhoneReview(operation: .call(to: target), choices: choices, locked: ownerCheckNeeded)
        let answer = await decide(question)
        try check(ticket)
        guard case .dial(let choice) = answer, choices.contains(choice) else { throw failure(answer) }
        if let id = choice.contact {
            guard archive.preferences.selectedContacts.contains(id), device.contacts().canLookUp else {
                throw RoomFailure("Contact authorization changed.")
            }
            let available = try await people(target, for: ticket)
            guard PhoneChoice.options(available) == choices else {
                throw RoomFailure("Contact details changed. No handoff.")
            }
        }
        try check(ticket)
        guard question.current else { throw failure(.timeout) }
        guard bus?.trainingPolicyRevision == privacy, bus?.trainingPhoneRevision == proof,
              bus?.phonePromptVisible == false, !settingsVisible else {
            throw RoomFailure("Owner authorization changed.")
        }
        let result = try await open(choice)
        guard result else { throw RoomFailure("System handoff cancelled or unavailable. No confirmed call.") }
        throw RoomFailure("System handoff only. No call placement confirmed. Do not retry.")
    }

    private func failure(_ answer: PhoneAnswer) -> RoomFailure {
        switch answer {
        case .timeout: return RoomFailure("no_answer: the decision expired. Do not repeat.")
        case .declined: return RoomFailure("declined: the owner refused. Do not repeat.")
        default: return RoomFailure("Authorization cancelled. No action was approved.")
        }
    }

    private func decide(_ question: PhoneReview) async -> PhoneAnswer {
        // Do not hold the room across the suspension. Its lifetime observer
        // retires an unanswered review if the room is torn down.
        guard admitted, bus?.conditions.modal == false, bus?.conditions.pendingDecision == false,
              review == nil, bus?.phonePromptVisible == false, operationID != nil else { return .cancelled }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                approval = continuation
                present(question)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.review?.id == question.id { self?.finish(.cancelled) }
            }
        }
    }

    private func present(_ question: PhoneReview) {
        guard let bus else {
            let pending = approval
            approval = nil
            pending?.resume(returning: .cancelled)
            return
        }
        voicePrompt = nil
        voiceConversation = nil
        voiceEvent = nil
        if archive.preferences.spokenDecisions == true, bus.media.inCall, !bus.media.video,
           question.spokenAnswer(.yes, id: question.id, passcodeSet: bus.passcodeSet) != nil,
           let conversation = bus.phoneVoiceInput {
            voiceConversation = conversation.id
            voiceEvent = .waiting
        }
        review = question
        if !question.local { bus.phonePromptVisible = true }
        bus.activity()
        timer = Task { [weak self] in
            do { try await Task.sleep(until: question.limit, clock: .continuous) } catch { return }
            if self?.review?.id == question.id { self?.finish(.timeout) }
        }
    }

    private func permitsVoice(_ id: UUID) -> Bool {
        guard let bus, voicePrompt == id, let conversation = voiceConversation, bus.phoneVoiceInput?.id == conversation,
              admitted, bus.phonePromptVisible, !verificationPending, !bus.passcodeSet, !bus.conditions.muted,
              !UIAccessibility.isVoiceOverRunning, bus.media.inCall, !bus.media.video, operationID != nil,
              archive.preferences.spokenDecisions == true, let question = review,
              question.spokenAnswer(.yes, id: id, passcodeSet: bus.passcodeSet) != nil else { return false }
        return true
    }

    /// Arm only after SwiftUI has presented the actual request. Reappearing
    /// views and late recognition callbacks cannot grant a second attempt.
    func displayed(_ id: UUID) {
        guard review?.id == id, voiceEvent == .waiting, voicePrompt == nil else { return }
        voicePrompt = id
        guard permitsVoice(id), let input = bus?.phoneVoiceInput else { voiceEvent = .touch; return }
        reviewVoiceInput = input
        input.displayed(id, permitted: { [weak self] in self?.permitsVoice(id) == true }) { [weak self] event in
            guard let self, self.review?.id == id, self.voicePrompt == id else { return }
            guard case .answer(let word) = event else { self.voiceEvent = event; return }
            guard let bus = self.bus, self.permitsVoice(id), let question = self.review,
                  let decision = question.spokenAnswer(word, id: id, passcodeSet: bus.passcodeSet) else {
                self.voiceEvent = .touch
                return
            }
            if word == .yes { self.approvedByVoice = self.voiceConversation }
            self.answer(decision, id: id)
        }
    }

    func stopVoice(_ id: UUID) {
        guard voicePrompt == id else { return }
        voicePrompt = nil
        voiceConversation = nil
        voiceEvent = .touch
        let input = reviewVoiceInput ?? bus?.phoneVoiceInput
        reviewVoiceInput = nil
        input?.cancel(id)
    }

    func unlock(_ id: UUID) {
        guard let bus, let question = review, question.id == id, question.current, question.locked,
              !question.local, admitted, !verificationPending, let verify = bus.authorizeQuestion,
              let ticket = operationID else { return }
        let policy = bus.trainingPolicyRevision
        let proof = bus.trainingPhoneRevision
        let access = readState
        let title = question.operation?.readScope?.title ?? cabinText("Review number", "発信先を確認", "核对号码", "核對號碼")
        let request = OwnerQuestion(id: id, kind: .phone, title: title,
            message: cabinText("Review this request on the iPad. Choose whether to proceed on the next screen.",
                               "このiPadで依頼内容を確認します。実行するかは次の画面で選べます。",
                      "请在 iPad 上查看此请求，并在下一个画面决定是否继续。", "請在 iPad 上查看此要求，並在下一個畫面決定是否繼續。"),
            action: cabinText("Review request", "依頼内容を確認", "查看请求", "查看要求")) { [weak self] in
                guard let self, let currentBus = self.bus, self.admitted, self.verificationPending, self.operationID == ticket,
                      currentBus.phonePromptVisible, currentBus.trainingPolicyRevision == policy,
                      currentBus.trainingPhoneRevision == proof, currentBus.passcodeSet,
                      self.recipient == access.recipient, self.archive.owner == access.owner,
                      self.archive.preferences == access.preferences, let current = self.review,
                      access.history.matches(self.archive.history, for: current.operation?.readScope),
                      current.id == id, current.current, current.locked, current.operation == question.operation,
                      current.choices == question.choices else { return false }
                return true
            }
        verificationPending = true
        verification = Task { [weak self] in
            let authorized = await verify(request)
            guard let self, self.review?.id == id, !Task.isCancelled else { return }
            let matches = request.valid()
            self.verification = nil
            self.verificationPending = false
            if !question.current { self.finish(.timeout) }
            else if authorized && matches { self.review?.locked = false }
            else if self.admitted { self.finish(.declined) }
            else { self.finish(.cancelled) }
        }
    }

    func answer(_ answer: PhoneAnswer, id: UUID) {
        guard let question = review, question.id == id, !verificationPending else { return }
        guard question.current else { finish(.timeout); return }
        guard question.permits(answer, id: id) else { return }
        if answer == .declined { finish(.declined); return }
        if question.local {
            guard canConfigure, case .dial(let choice) = answer else { return }
            finish(answer)
            let ticket = epoch
            Task { [weak self] in
                guard let self, self.canConfigure, self.epoch == ticket, question.current else { return }
                do {
                    let opened = try await self.open(choice)
                    guard self.epoch == ticket else { return }
                    self.feedback = opened
                        ? cabinText("The system opened the handoff. No call is confirmed.", "システムに引き継ぎました。発信したかは確認できません。",
                                  "系统已打开拨号界面。尚未确认电话是否已拨出。", "系統已開啟撥號畫面。尚未確認電話是否已撥出。")
                        : cabinText("Handoff cancelled or unavailable.", "引き継ぎがキャンセルされたか、利用できません。",
                                  "操作已取消或无法转交系统处理。", "操作已取消或無法交給系統處理。")
                } catch {
                    guard self.epoch == ticket else { return }
                    self.feedback = self.handoffUnavailable
                }
            }
            return
        }
        guard admitted else { finish(.cancelled); return }
        finish(answer)
    }

    func finish(_ answer: PhoneAnswer) {
        guard let question = review else { return }
        let result: PhoneAnswer = bus == nil ? .cancelled : answer
        bus?.retireQuestion(question.id)
        stopVoice(question.id)
        voiceEvent = nil
        voiceConversation = nil
        timer?.cancel()
        timer = nil
        verification?.cancel()
        verification = nil
        verificationPending = false
        let pending = approval
        approval = nil
        review = nil
        if !question.local { bus?.phonePromptVisible = false }
        if result == .declined || result == .timeout {
            if let scope = question.operation?.readScope {
                _ = commit { $0.preferences.reads.record(result, for: scope) }
            }
            deniedDestinations.record(result, for: question)
            if question.local, result == .timeout {
                feedback = cabinText("Confirmation expired. Nothing was opened.", "確認期限が切れました。発信画面は開いていません。",
                          "确认已过期，未打开任何内容。", "確認已過期，未開啟任何內容。")
            }
        }
        pending?.resume(returning: result)
        if result != .cancelled { bus?.activity() }
    }

    func localNumber(_ text: String) {
        guard canConfigure else { return }
        guard let destination = PhoneDestination(text) else {
            feedback = cabinText("Use 3–15 digits, an optional leading + and up to 40 characters in all. Check the separators. Emergency and service numbers are blocked.",
                                 "数字3〜15桁、先頭の＋と区切りを含めて40文字以内です。区切り方を確認してください。緊急通報や特殊番号は扱えません。",
                      "请输入 3 到 15 位数字，可在开头加上 +。总长度不超过 40 个字符。请检查分隔符。紧急号码和服务号码不可用。", "請輸入 3 到 15 位數字，開頭可加上 +。總長度不超過 40 個字元。請檢查分隔符號。緊急號碼和服務號碼無法使用。")
            return
        }
        localChoices([PhoneChoice(destination: destination)])
    }

    func localChoices(_ choices: [PhoneChoice]) {
        guard canConfigure, review == nil, !dialInProgress else { return }
        feedback = nil
        if choices.isEmpty {
            feedback = cabinText("No eligible numbers. Emergency, special and malformed numbers are blocked.",
                                 "使える番号がありません。緊急通報、特殊番号、不正な番号は扱えません。",
                      "没有可用号码。紧急号码、特殊号码和格式错误的号码不可用。", "沒有可用號碼。緊急號碼、特殊號碼和格式錯誤的號碼無法使用。")
        } else if choices.count > 8 {
            feedback = cabinText("More than eight numbers. Type the intended number instead.",
                                 "候補が8件を超えています。使う番号を直接入力してください。",
                      "超过 8 个号码。请直接输入要拨打的号码。", "超過 8 個號碼。請直接輸入要撥打的號碼。")
        } else {
            present(PhoneReview(operation: nil, choices: choices, locked: false))
        }
    }

    var handoffUnavailable: String {
        cabinText("No system dialer is available. Check your calling app or Calls on Other Devices. You can still select a contact.",
                  "発信画面を開けません。通話アプリまたは「ほかのデバイスでの通話」を確認してください。連絡先の選択は利用できます。",
                  "系统拨号功能不可用。请检查通话应用或“在其他设备上通话”设置。你仍可选择联系人。", "系統撥號功能無法使用。請檢查通話 App 或「在其他裝置上通話」設定。你仍可選擇聯絡人。")
    }

    func available(_ choice: PhoneChoice) -> Bool {
        guard archive.preferences.systemDialing != false,
              let safe = PhoneDestination(choice.destination.number), let url = safe.url else { return false }
        return device.canDial(url)
    }

    private func open(_ choice: PhoneChoice) async throws -> Bool {
        guard usable, archive.preferences.systemDialing != false, bus?.phoneBusy == false, !calls.busy,
              bus?.phoneCardVisible == false, !dialInProgress, !Task.isCancelled,
              let safe = PhoneDestination(choice.destination.number), let url = safe.url,
              device.foreground(), device.canDial(url) else {
            throw RoomFailure("No authorized system dialing handoff is available here.")
        }
        dialInProgress = true
        defer { dialInProgress = false }
        let session = sessionRevision
        let ticket = operationID
        if bus?.media.inCall == true || bus?.media.invitation != nil { bus?.endCall() }
        guard !Task.isCancelled, usable, session == sessionRevision, operationID == ticket,
              bus?.phoneBusy == false, !calls.busy, bus?.phoneCardVisible == false, device.foreground(), device.canDial(url),
              archive.preferences.systemDialing != false else {
            throw RoomFailure("System handoff cancelled.")
        }
        return await device.handoff(url)
    }
}
#endif
