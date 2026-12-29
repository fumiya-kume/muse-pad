#if os(iOS)
import Foundation
import UIKit

struct PhoneSelection: Identifiable {
    enum Purpose { case once, lookup }
    let id = UUID()
    let purpose: Purpose
}

struct PhoneReview: Identifiable {
    let id = UUID()
    let operation: PhoneOperation?
    let choices: [PhoneChoice]
    let created = Date.now
    let limit = ContinuousClock.now.advanced(by: Duration.seconds(40))
    var locked: Bool
    var deadline: Date { created.addingTimeInterval(40) }
    var current: Bool { ContinuousClock.now < limit && Date.now < deadline }
    var local: Bool { operation == nil }
}

enum PhoneAnswer: Equatable {
    case once, ongoing, dial(PhoneChoice), declined, timeout, cancelled
}

extension MusePhone {
    private var ownerCheckNeeded: Bool {
        bus.passcodeSet && !(bus.trustedDevicePresent && radio.verified)
    }

    private var admitted: Bool {
        guard usable, bus.link.status == .ready, archive.owner != nil,
              bus.conditions.owner == archive.owner, bus.conditions.ready,
              bus.presenceAllowed, !archive.preferences.requiresPhone || radio.verified,
              !bus.phoneBusy, !bus.phoneCardVisible, !calls.busy, !bus.browserVisible,
              !bus.conditions.manualRest, !bus.conditions.autoRest, !bus.link.sending,
              !bus.media.noteRecording, !bus.trainingVisible, bus.media.invitation == nil,
              bus.spokenPromptID == nil, !Task.isCancelled else { return false }
        return true
    }

    private func check(_ ticket: UUID) throws {
        guard admitted, operationID == ticket else { throw RoomFailure("Phone authorization changed.") }
    }

    private func people(_ query: String, for ticket: UUID) async throws -> [PhonePerson] {
        try check(ticket)
        let selected = archive.preferences.selectedContacts
        guard PhoneBook.permission.canLookUp, !selected.isEmpty else {
            throw RoomFailure("Missing authorization. Select accessible contacts in Phone settings.")
        }
        let available: [PhonePerson]
        do { available = try await PhoneBook.fetch(selected) }
        catch { throw RoomFailure("Contact source unavailable. Check Contacts access.") }
        try check(ticket)
        guard PhoneBook.permission.canLookUp, archive.preferences.selectedContacts == selected else {
            throw RoomFailure("Contact permission changed.")
        }
        return PhonePerson.search(query, authorized: selected, among: available)
    }

    func perform(_ request: PhoneOperation) async throws -> RoomCommand.Object {
        if let failure = request.unavailable { throw failure }
        guard admitted, operationID == nil, !settingsVisible, !bus.conditions.modal,
              !bus.conditions.pendingDecision, !bus.phonePromptVisible, review == nil, !dialInProgress else {
            throw RoomFailure("busy: keep the room open and check the current phone connection.")
        }
        let ticket = UUID()
        operationID = ticket
        defer {
            if operationID == ticket {
                operationID = nil
                finish(.cancelled)
            }
        }
        purge()
        try check(ticket)
        if case .call(let target) = request {
            try await requestHandoff(target, ticket: ticket)
            throw RoomFailure("System handoff only. No call placement confirmed. Do not retry.")
        }
        guard let scope = request.readScope else { throw RoomFailure("Operation unavailable.") }
        let preferences = archive.preferences
        let policy = preferences.reads[scope]
        guard policy != .blocked else {
            throw RoomFailure("Read access disabled. The owner can review Phone settings. Do not repeat.")
        }
        switch scope {
        case .contacts:
            guard PhoneBook.permission.canLookUp, !preferences.selectedContacts.isEmpty else {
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

        if policy == .ask || ownerCheckNeeded {
            let question = PhoneReview(operation: request, choices: [], locked: ownerCheckNeeded)
            let answer = await decide(question)
            try check(ticket)
            switch answer {
            case .once: break
            case .ongoing:
                guard commit({ $0.preferences.reads[scope] = .ongoing }) else {
                    throw RoomFailure("Unable to save the permission.")
                }
            default: throw failure(answer)
            }
            guard question.current else { throw failure(.timeout) }
        }
        // Look up contacts only after the sharing decision and recheck the
        // allowlist, OS authorization, owner epoch and channel before returning.
        try check(ticket)
        guard archive.preferences.reads[scope] != .blocked else { throw RoomFailure("Read access revoked.") }
        switch request {
        case .contacts(let query):
            let records = try await people(query, for: ticket)
            try check(ticket)
            return PhoneResults.contacts(records)
        case .notifications(let limit):
            purge()
            try check(ticket)
            return PhoneResults(now: .now).notifications(archive.history.notices, limit: limit)
        case let .calls(kind, query, limit):
            purge()
            try check(ticket)
            let calls = archive.history.selectedCalls(kind: kind, query: query)
            return PhoneResults(now: .now).calls(calls, limit: limit)
        default: throw RoomFailure("Phone source unavailable.")
        }
    }

    private func requestHandoff(_ target: String, ticket: UUID) async throws {
        deniedDestinations = deniedDestinations.filter { $0.value > .now }
        if deniedDestinations[PhoneText.nameKey(target)] != nil {
            throw RoomFailure("declined: wait for the owner to initiate a new request.")
        }
        let choices: [PhoneChoice]
        if PhoneDestination.looksNumeric(target) {
            guard let number = PhoneDestination(target) else {
                throw RoomFailure("Emergency, special and invalid numbers cannot be opened.")
            }
            choices = [PhoneChoice(destination: number)]
        } else {
            let matches = try await people(target, for: ticket)
            choices = PhoneChoice.options(matches)
        }
        try check(ticket)
        guard !choices.isEmpty else { throw RoomFailure("No match with a valid destination.") }
        guard choices.count <= 8 else { throw RoomFailure("Too many candidates. Ask for a more specific name.") }
        guard choices.contains(where: available) else { throw RoomFailure("System dialer unavailable on this iPad.") }
        let question = PhoneReview(operation: .call(to: target), choices: choices, locked: ownerCheckNeeded)
        let answer = await decide(question)
        try check(ticket)
        guard case .dial(let choice) = answer, choices.contains(choice) else { throw failure(answer) }
        if let id = choice.contact {
            guard archive.preferences.selectedContacts.contains(id), PhoneBook.permission.canLookUp else {
                throw RoomFailure("Contact authorization changed.")
            }
            let available = try await people(target, for: ticket)
            guard PhoneChoice.options(available) == choices else {
                throw RoomFailure("Contact details changed. No handoff.")
            }
        }
        try check(ticket)
        guard question.current else { throw failure(.timeout) }
        let result = try await open(choice)
        guard result else { throw RoomFailure("System handoff cancelled or unavailable. No confirmed call.") }
    }

    private func failure(_ answer: PhoneAnswer) -> RoomFailure {
        switch answer {
        case .timeout: return RoomFailure("no_answer: the decision expired. Do not repeat.")
        case .declined: return RoomFailure("declined: the owner refused. Do not repeat.")
        default: return RoomFailure("Authorization cancelled. No action was approved.")
        }
    }

    private func decide(_ question: PhoneReview) async -> PhoneAnswer {
        guard admitted, !bus.conditions.modal, !bus.conditions.pendingDecision, review == nil,
              !bus.phonePromptVisible, operationID != nil else { return .cancelled }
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
        review = question
        if !question.local { bus.phonePromptVisible = true }
        bus.activity()
        timer = Task { [weak self] in
            do { try await Task.sleep(until: question.limit, clock: .continuous) } catch { return }
            if self?.review?.id == question.id { self?.finish(.timeout) }
        }
    }

    func unlock(_ id: UUID) {
        guard let question = review, question.id == id, question.current, question.locked,
              !question.local, admitted, !verificationPending, let verify = bus.authorizeOwner else { return }
        verificationPending = true
        verification = Task { [weak self] in
            let authorized = await verify()
            guard let self, self.review?.id == id, !Task.isCancelled else { return }
            self.verification = nil
            self.verificationPending = false
            if !question.current { self.finish(.timeout) }
            else if authorized && self.admitted { self.review?.locked = false }
            else { self.finish(.declined) }
        }
    }

    func answer(_ answer: PhoneAnswer, id: UUID) {
        guard let question = review, question.id == id, !verificationPending else { return }
        guard question.current else { finish(.timeout); return }
        if answer == .declined { finish(.declined); return }
        guard !question.locked else { return }
        if question.local {
            guard canConfigure, case .dial(let choice) = answer, question.choices.contains(choice) else { return }
            finish(answer)
            let ticket = epoch
            Task { [weak self] in
                guard let self, self.canConfigure, self.epoch == ticket, question.current else { return }
                do {
                    let opened = try await self.open(choice)
                    guard self.epoch == ticket else { return }
                    self.feedback = opened
                        ? cabinText("The system opened the handoff. No call is confirmed.", "システムに引き継ぎました。発信したかは確認できません。")
                        : cabinText("Handoff cancelled or unavailable.", "引き継ぎがキャンセルされたか、利用できません。")
                } catch {
                    guard self.epoch == ticket else { return }
                    self.feedback = self.handoffUnavailable
                }
            }
            return
        }
        guard admitted else { finish(.cancelled); return }
        switch answer {
        case .dial(let choice):
            guard question.choices.contains(choice) else { return }
        case .once, .ongoing:
            guard question.operation?.readScope != nil else { return }
        default: return
        }
        finish(answer)
    }

    func finish(_ result: PhoneAnswer) {
        guard let question = review else { return }
        timer?.cancel()
        timer = nil
        verification?.cancel()
        verification = nil
        verificationPending = false
        let pending = approval
        approval = nil
        review = nil
        if !question.local { bus.phonePromptVisible = false }
        if result == .declined || result == .timeout {
            if let scope = question.operation?.readScope {
                _ = commit { $0.preferences.reads[scope] = .blocked }
            }
            if case .call(let query)? = question.operation {
                if deniedDestinations.count >= 32 { deniedDestinations.removeAll() }
                deniedDestinations[PhoneText.nameKey(query)] = ContinuousClock.now.advanced(by: .seconds(120))
            }
            if question.local, result == .timeout {
                feedback = cabinText("Confirmation expired. Nothing was opened.", "確認期限が切れました。発信画面は開いていません。")
            }
        }
        pending?.resume(returning: result)
        bus.activity()
    }

    func localNumber(_ text: String) {
        guard let destination = PhoneDestination(text) else {
            feedback = cabinText("Use 3–15 digits and an optional leading +. Emergency and service numbers are blocked.",
                                 "数字3〜15桁、先頭のみ＋を使えます。緊急通報や特殊番号は扱えません。")
            return
        }
        localChoices([PhoneChoice(destination: destination)])
    }

    func localChoices(_ choices: [PhoneChoice]) {
        guard canConfigure, review == nil, !dialInProgress else { return }
        feedback = nil
        if choices.isEmpty {
            feedback = cabinText("No eligible numbers. Emergency, special and malformed numbers are blocked.",
                                 "使える番号がありません。緊急通報、特殊番号、不正な番号は扱えません。")
        } else if choices.count > 8 {
            feedback = cabinText("More than eight numbers. Type the intended number instead.",
                                 "候補が8件を超えています。使う番号を直接入力してください。")
        } else {
            present(PhoneReview(operation: nil, choices: choices, locked: false))
        }
    }

    var handoffUnavailable: String {
        cabinText("No system dialer is available. Check your calling app or Calls on Other Devices. You can still select a contact.",
                  "発信画面を開けません。通話アプリまたは「ほかのデバイスでの通話」を確認してください。連絡先の選択は利用できます。")
    }

    func available(_ choice: PhoneChoice) -> Bool {
        guard let safe = PhoneDestination(choice.destination.number), let url = safe.url else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    private func open(_ choice: PhoneChoice) async throws -> Bool {
        guard usable, !bus.phoneBusy, !calls.busy, !dialInProgress, !Task.isCancelled,
              let safe = PhoneDestination(choice.destination.number), let url = safe.url,
              UIApplication.shared.applicationState == .active, UIApplication.shared.canOpenURL(url) else {
            throw RoomFailure("No authorized system dialing handoff is available here.")
        }
        dialInProgress = true
        defer { dialInProgress = false }
        if bus.media.inCall || bus.media.invitation != nil { bus.endCall() }
        return await UIApplication.shared.open(url, options: [:])
    }
}
#endif
