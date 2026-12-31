#if os(iOS)
import Foundation
import Security
import UIKit
import XCTest
@testable import MusePad

/// No actual storage, Contacts, CallKit, microphone, speech or network calls.
@MainActor final class RegistrationFixture: PhoneCallSource {
    var record: PhoneArchive?
    var current = [PhoneObservation]()
    var changed: ((PhoneObservation) -> Void)?
    var loads = 0
    var saves = 0
    var erases = 0
    var starts = 0
    var permissionChecks = 0
    var contactAccess: PhoneBook.Permission = .limited
    var fetches = 0
    var addressBook: [PhonePerson]?
    var protectedData = true
    var failLoad = false
    var failSave = false
    var dropSave = false
    var failErase = false
    var restriction: Data?
    var failRestrictionRead = false
    var failRestrictionWrite = false
    var failRestrictionClear = false
    var delayFetch = false
    var foreground = true
    var speechPermission = PhoneSpeechPermission.allowed
    var speechResult = PhoneSpeechPermission.allowed
    var speechRequests = 0
    var delaySpeech = false
    var supportsSpeech = true
    var canDial = true
    var handoffs = [URL]()

    init() {
        let now = Date.now.addingTimeInterval(-30)
        var saved = PhoneArchive(owner: "owner")
        saved.preferences.selectedContacts = ["selection"]
        saved.preferences.savesCalls = true
        saved.preferences.receivesNotes = true
        saved.preferences.spokenDecisions = true
        saved.preferences.reads = .init(notifications: .ongoing, calls: .ongoing, contacts: .ongoing)
        // This fixture starts with an existing grant for its simulated
        // limited selection. Legacy unbound archives are exercised separately.
        saved.preferences.reads.contactGrant = .limited(["selection"])
        saved.trust = PhoneTrust(identity: .init(key: Data(count: 32)), routingHint: UUID(), lastProof: now)
        saved.history.record(.init(id: UUID(), time: now, title: "Sample", message: "local", bundleID: "unit"), now: now)
        saved.history.record(.init(id: UUID(), outgoing: true, connected: false, held: false, ended: true), now: now)
        record = saved
    }

    func start(_ changed: @escaping (PhoneObservation) -> Void) {
        starts += 1
        self.changed = changed
    }

    func stop() { changed = nil }

    func make(_ access: LinkVaultAccess = .ready, owner: String? = "owner") -> (RoomBus, MusePhone) {
        let bus = RoomBus()
        bus.link.owner = owner
        bus.link.status = owner == nil ? .unpaired : .ready
        bus.link.vaultAccess = access
        let phone = installPhone(in: bus)
        bus.update(RoomConditions(foreground: true, authorized: true, linked: owner != nil,
                                  ready: owner != nil, owner: owner))
        return (bus, phone)
    }

    func makePhoneRoom() -> (RoomController, MusePhone) {
        let room = RoomController(installFeatures: { _, _ in })
        room.foreground = true
        let bus = room.bus
        let owner = record?.owner
        bus.link.owner = owner
        bus.link.status = owner == nil ? .unpaired : .ready
        bus.link.vaultAccess = .ready
        bus.passcodeSet = false
        let phone = installPhone(in: bus)
        bus.update(RoomConditions(foreground: true, authorized: true, linked: owner != nil,
                                  ready: owner != nil, owner: owner))
        return (room, phone)
    }

    func installPhone(in bus: RoomBus) -> MusePhone {
        let device = PhoneDevice(calls: self, load: {
            self.loads += 1
            if self.failLoad { throw RoomFailure("Test read failure") }
            return self.record
        }, save: { value in
            self.saves += 1
            if self.failSave { throw RoomFailure("Test write failure") }
            if !self.dropSave { self.record = value }
        }, erase: {
            self.erases += 1
            if self.failErase { throw RoomFailure("Simulated phone removal failure") }
            self.record = nil
            self.restriction = nil
        }, readRestriction: {
            if self.failRestrictionRead { throw RoomFailure("Test pending change unreadable") }
            guard let bytes = self.restriction else { return nil }
            return try JSONDecoder().decode(PhoneRestriction.self, from: bytes)
        }, recordRestriction: { change in
            if self.failRestrictionWrite { throw RoomFailure("Test pending change write failure") }
            self.restriction = try JSONEncoder().encode(change)
        }, clearRestriction: {
            if self.failRestrictionClear { throw RoomFailure("Test pending change cleanup failure") }
            self.restriction = nil
        },
           protectedData: { self.protectedData }, foreground: { self.foreground },
           speechPermission: { self.speechPermission }, requestSpeech: {
            self.speechRequests += 1
            let end = ContinuousClock.now.advanced(by: .seconds(2))
            while self.delaySpeech && ContinuousClock.now < end { await Task.yield() }
            self.speechPermission = self.speechResult
        }, supportsSpeech: { self.supportsSpeech },
           canDial: { _ in self.canDial }, handoff: { self.handoffs.append($0); return true },
           contacts: { self.permissionChecks += 1; return self.contactAccess }, fetch: { ids in
            self.fetches += 1
            let end = ContinuousClock.now.advanced(by: .seconds(2))
            while self.delayFetch && ContinuousClock.now < end { await Task.yield() }
            if let book = self.addressBook { return book }
            guard ids == ["selection"] else { return [] }
            return [PhonePerson(identifier: "selection", name: "Sample", numbers: [
                .init(number: "+12025550100", kind: .mobile)])]
        })
        return MusePhone(bus, device: device)
    }
}

@MainActor private final class RegistrationSpeech: PhoneVoiceListener {
    var uptime = 100.0
    var stopped = false
    var answer: PhoneVoiceInput.Callback?
    func append(_ frame: [Int16]) {}
    func stop() { stopped = true }
}

final class PhoneRegistrationTests: XCTestCase {
    @MainActor private func waitFor(_ check: () -> Bool) async {
        let end = ContinuousClock.now.advanced(by: .seconds(2))
        while !check() && ContinuousClock.now < end { await Task.yield() }
        XCTAssertTrue(check())
    }

    @MainActor func testScheduledRetryWaitsForRestoredPhonePolicyWithoutRevivingARevokedGrant() async throws {
        enum Entry: CaseIterable { case launch, resume, unreadable, requiredPhone, restoredPolicy }
        for entry in Entry.allCases {
            let suite = "NoticePhoneTests." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: root)
            }
            let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-04T23:55:00Z"))
            let notice = try PanelNotice(["name": "brief", "request": "Morning", "time": "00:05"],
                                         at: date.addingTimeInterval(-3600))
            let policyID = entry == .restoredPolicy ? UUID() : nil
            let pending = PendingNotice(revision: notice.id, day: 20260105, previous: nil,
                                        attempts: 2, retryAfter: date, noticePolicyID: policyID)
            let thread = UUID()
            let archive = RoomArchive(root: root, scope: "owner")
            var library = try archive.load()
            try library.put(notice)
            library.deviceChat = thread
            library.attempted[notice.name] = pending.day
            library.setPending(pending, for: notice.name)
            try archive.publish(library)

            let bus = RoomBus()
            let source = RegistrationFixture()
            source.failLoad = entry == .unreadable
            source.record?.noticePolicyID = policyID
            source.record?.preferences.requiresPhone = entry == .requiredPhone
            // Preserve RoomFeatures order. Link restores the owner inside
            // the foreground callback, then Content and finally Phone run.
            bus.onChange { [weak bus] state in
                guard let bus, state.foreground, bus.link.owner == nil else { return }
                var link = bus.link
                link.owner = "owner"
                link.vaultAccess = .ready
                link.status = entry == .resume ? .reconnecting : .ready
                bus.link = link
            }
            let content = MuseContent(root: root, defaults: defaults, now: { date })
            content.delivery.zone = { TimeZone(secondsFromGMT: 0)! }
            content.install(in: bus)
            let phone = source.installPhone(in: bus)
            @MainActor func sync(_ foreground: Bool = true) {
                bus.update(RoomConditions(foreground: foreground, authorized: foreground,
                                          presenceAllowed: bus.presenceAllowed, linked: bus.link.owner != nil,
                                          ready: bus.link.status == .ready, owner: bus.link.owner))
            }
            defer { sync(false) }
            var posts = 0
            bus.postDevice = { [weak bus] _, id, allowed, submit in
                XCTAssertTrue(bus?.chatAllowed == true)
                XCTAssertTrue(bus?.noticePermissionPending == false)
                XCTAssertEqual(bus?.noticePolicyID, policyID)
                XCTAssertTrue(allowed())
                XCTAssertEqual(id, thread)
                try submit()
                posts += 1
                throw LinkFailure.http(403, nil)
            }
            let policy = bus.noticePermissionRevision
            sync()
            XCTAssertTrue(bus.noticePermissionPending)
            XCTAssertFalse(bus.chatAllowed)
            XCTAssertEqual(try archive.load().pendingNotices?[notice.name], pending)
            sync()
            if entry == .unreadable {
                XCTAssertFalse(phone.usable)
                XCTAssertTrue(bus.noticePermissionPending)
                content.tick()
                XCTAssertTrue(try archive.matchesPublished(library))
                sync(false)
                source.failLoad = false
                sync()
            }
            XCTAssertTrue(phone.usable)
            XCTAssertFalse(bus.chatAllowed)
            XCTAssertEqual(posts, 0)
            if entry == .requiredPhone {
                XCTAssertFalse(bus.noticePermissionPending)
                XCTAssertNotEqual(bus.noticePermissionRevision, policy)
                XCTAssertFalse(bus.presenceAllowed)
                XCTAssertNil(try archive.load().pendingNotices)
                // Let a genuine off/on transition finish before the tick.
                phone.enterSettings()
                phone.setGate(false)
                phone.leaveSettings()
                XCTAssertTrue(bus.presenceAllowed)
            } else {
                XCTAssertTrue(bus.noticePermissionPending)
                content.tick()
                XCTAssertEqual(try archive.load().pendingNotices?[notice.name], pending)
            }
            if entry == .resume {
                sync()
                XCTAssertTrue(content.delivery.busy)
                XCTAssertTrue(bus.chatAllowed)
                let previous = bus.chatPermissionRevision
                sync(false)
                XCTAssertFalse(bus.presenceAllowed)
                XCTAssertTrue(bus.noticePermissionPending)
                XCTAssertNotEqual(bus.chatPermissionRevision, previous)
                bus.link.status = .ready
                sync()
                XCTAssertFalse(bus.chatAllowed)
                XCTAssertEqual(try archive.load().pendingNotices?[notice.name]?.attempts, 2)
            }
            sync()
            XCTAssertTrue(bus.chatAllowed)
            XCTAssertFalse(bus.noticePermissionPending)
            await waitFor { !content.delivery.busy }
            if entry != .requiredPhone { XCTAssertEqual(bus.noticePermissionRevision, policy) }
            XCTAssertEqual(posts, entry == .requiredPhone ? 0 : 1)
            let saved = try archive.load()
            XCTAssertNil(saved.pendingNotices)
            XCTAssertEqual(saved.attempted[notice.name], pending.day)
        }
    }

    @MainActor func testChangingPhoneRestrictionClosesSavedWaitBeforeAnotherPulseOrRestart() async throws {
        enum Storage: CaseIterable {
            case writable, temporarilyUnreadable, unreadableUntilRestart, differentOwner
            case savedDenial, newRevision, changedPermission, changedReservation
        }
        for storage in Storage.allCases {
            let suite = "NoticeRevocationTests." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: root)
            }
            let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-04T23:55:00Z"))
            let notice = try PanelNotice(["name": "brief", "request": "Morning", "time": "00:05"],
                                         at: now.addingTimeInterval(-3600))
            let archive = RoomArchive(root: root, scope: "owner")
            var library = try archive.load()
            try library.put(notice)
            try archive.publish(library)

            let source = RegistrationFixture()
            source.record?.preferences.requiresPhone = true
            let (bus, phone) = source.make()
            phone.enterSettings()
            bus.link.status = .reconnecting
            PhonePriority.apply(phone.archive, liveProof: true, busy: false, to: bus)
            XCTAssertTrue(bus.chatAllowed)
            let oldPermission = bus.chatPermissionRevision
            let oldPolicy = bus.noticePermissionRevision
            let content = MuseContent(root: root, defaults: defaults, now: { now })
            content.delivery.zone = { TimeZone(secondsFromGMT: 0)! }
            bus.postDevice = { _, _, _, _ in XCTFail("Connection not ready") }
            content.install(in: bus)
            XCTAssertTrue(content.delivery.busy)
            XCTAssertEqual(try archive.load().pendingNotices?[notice.name]?.attempts, 0)
            let index = root.appending(path: "Library.plist")
            let held = root.appending(path: "held.plist")
            var replacement: Data?
            let hosts = ["first.example.org", "second.example.org"]
            switch storage {
            case .writable: break
            case .temporarilyUnreadable, .unreadableUntilRestart:
                try FileManager.default.moveItem(at: index, to: held)
            case .differentOwner:
                replacement = try PropertyListEncoder().encode(RoomArchive.Envelope(scope: "another", library: library))
            case .savedDenial, .newRevision, .changedPermission, .changedReservation:
                let bytes = Data("<p>Brief</p>".utf8)
                let widget = try SavedPanel(name: "note", asset: RoomAsset(.html, bytes: bytes.count),
                                            layout: CardLayout([:]), window: nil, words: [],
                                            access: WidgetAccess(requesting: hosts))
                let store = try XCTUnwrap(content.archive)
                let asset = try store.stage(bytes, as: widget.asset.id)
                try content.commit { try $0.put(widget) }
                let question = try XCTUnwrap(content.prompt)
                var snapshot = content.library
                // Leave a real pending denial alongside the reservation.
                // The main index cannot be saved while the asset is absent.
                try FileManager.default.moveItem(at: asset, to: held)
                content.promptAppeared(question)
                content.choose(.decline, for: question)
                try FileManager.default.moveItem(at: held, to: asset)
                XCTAssertTrue(content.stopPending(widget, host: hosts[0]))
                XCTAssertFalse(content.stopPending(widget, host: hosts[1]))
                XCTAssertFalse(try store.matchesPublished(content.library))
                switch storage {
                case .newRevision:
                    try snapshot.edit("note") { $0.access = WidgetAccess(requesting: hosts) }
                case .changedPermission:
                    try snapshot.edit("note") {
                        try $0.access.decide(.remember, hosts: [hosts[0]], revision: widget.access.revision)
                    }
                case .changedReservation:
                    let prior = try XCTUnwrap(snapshot.pendingNotices?[notice.name])
                    snapshot.setPending(PendingNotice(revision: prior.revision, day: prior.day,
                                                      previous: prior.previous, attempts: prior.attempts + 1,
                                                      retryAfter: prior.retryAfter), for: notice.name)
                default: break
                }
                if storage != .savedDenial {
                    replacement = try PropertyListEncoder().encode(RoomArchive.Envelope(scope: "owner", library: snapshot))
                }
            }
            try replacement?.write(to: index, options: .atomic)
            phone.setGate(false)
            XCTAssertFalse(phone.archive.preferences.requiresPhone)
            XCTAssertTrue(bus.chatAllowed)
            XCTAssertEqual(bus.chatPermissionRevision, oldPermission)
            XCTAssertNotEqual(bus.noticePermissionRevision, oldPolicy)
            let savedPolicy = try XCTUnwrap(source.record?.noticePolicyID)
            XCTAssertEqual(bus.noticePolicyID, savedPolicy)
            XCTAssertFalse(content.delivery.busy)
            if let replacement {
                XCTAssertEqual(try Data(contentsOf: index), replacement)
                bus.update(RoomConditions())
                continue
            }
            if storage == .temporarilyUnreadable {
                XCTAssertNotNil(content.library.pendingNotices)
                try FileManager.default.moveItem(at: held, to: index)
                content.tick()
            }
            // No further pulse in the old process. The room can stay
            // inaccessible through shutdown, with its original reservation.
            var cancelled: RoomLibrary
            if storage == .unreadableUntilRestart {
                bus.update(RoomConditions())
                try FileManager.default.moveItem(at: held, to: index)
                cancelled = try archive.load()
                let stale = try XCTUnwrap(cancelled.pendingNotices?[notice.name])
                XCTAssertEqual(stale.attempts, 0)
                XCTAssertNil(stale.noticePolicyID)
                cancelled.closePending(for: notice.name)
            } else {
                cancelled = try archive.load()
            }
            XCTAssertNil(cancelled.pendingNotices)
            XCTAssertEqual(cancelled.attempted[notice.name], 20260105)
            if storage == .savedDenial {
                XCTAssertFalse(content.widgetStopsPending)
                let panel = try XCTUnwrap(cancelled.panel("note"))
                XCTAssertEqual(panel.access.denied, [hosts[0]])
                XCTAssertEqual(panel.access.pending, [hosts[1]])
                XCTAssertTrue(panel.access.allowed.isEmpty)
            }
            bus.update(RoomConditions())
            let (freshBus, restoredPhone) = source.make()
            let reopened = MuseContent(root: root, defaults: defaults, now: { now })
            reopened.delivery.zone = { TimeZone(secondsFromGMT: 0)! }
            freshBus.postDevice = { _, _, _, _ in XCTFail("Earlier request survived a policy change") }
            reopened.install(in: freshBus)
            for _ in 0..<6 { await Task.yield() }
            XCTAssertTrue(restoredPhone.usable)
            XCTAssertEqual(freshBus.noticePolicyID, savedPolicy)
            XCTAssertTrue(freshBus.chatAllowed)
            XCTAssertFalse(reopened.delivery.busy)
            XCTAssertEqual(reopened.library, cancelled)
            XCTAssertTrue(try archive.matchesPublished(cancelled))
            freshBus.update(RoomConditions())
        }
    }

    @MainActor private func assertClosed(_ phone: MusePhone, _ bus: RoomBus) {
        XCTAssertFalse(phone.loaded || phone.usable || phone.canConfigure || phone.settingsVisible)
        XCTAssertEqual(phone.archive, PhoneArchive())
        XCTAssertNil(phone.review)
        XCTAssertNil(phone.operationID)
        XCTAssertNil(phone.voiceEvent)
        XCTAssertNil(phone.choosing)
        XCTAssertTrue(phone.directory.isEmpty)
        XCTAssertTrue(phone.banners.cards.isEmpty)
        XCTAssertNil(phone.calls.card)
        XCTAssertNil(phone.ending)
        XCTAssertNil(phone.endedAt)
        XCTAssertFalse(phone.calls.busy || phone.radio.running || phone.radio.verified)
        XCTAssertFalse(bus.presenceAllowed || bus.trustedDevicePresent || bus.phoneBusy)
        XCTAssertFalse(bus.phoneCardVisible || bus.phonePromptVisible)
    }

    @MainActor private func selectSideChat(_ bus: RoomBus) throws {
        var book = LinkChatBook()
        let room = try book.proposed("Side")
        try book.insert(room, select: true)
        let selection = try book.active()
        var next = bus.link
        next.chatDestinations = book.all
        next.chatNames = book.all.map { $0.name }
        next.selection = selection.name
        next.selectionID = selection.id
        bus.link = next
    }

    @MainActor func testChangedHistoryRetiresTheQuestionDuringOwnerVerificationOrDirectReview() async throws {
        enum Edit: CaseIterable {
            case sameSource, newSource, clearNotes, appendCall, updateCall, clearCalls

            var operation: PhoneOperation {
                switch self {
                case .sameSource, .newSource, .clearNotes: return .notifications(limit: 1)
                default: return .calls(kind: nil, query: nil, limit: 1)
                }
            }

            func apply(to state: inout PhoneArchive) {
                let now = Date.now
                switch self {
                case .sameSource, .newSource:
                    let source = self == .sameSource ? "unit" : "different"
                    state.preferences.knownSources.insert(source)
                    state.history.record(PhoneNotice(id: UUID(), time: now, title: "sample",
                                                     message: "new", bundleID: source), now: now)
                case .clearNotes: state.history.eraseNotices()
                case .clearCalls: state.history.eraseCalls()
                case .appendCall, .updateCall:
                    let id = self == .appendCall ? UUID() : (state.history.calls.first?.id ?? UUID())
                    state.history.record(PhoneObservation(id: id, outgoing: true, connected: true,
                                                          held: false, ended: true), now: now)
                }
            }
        }
        for edit in Edit.allCases {
            for pin in [false, true] {
                let source = RegistrationFixture()
                let scope = try XCTUnwrap(edit.operation.readScope)
                source.record?.preferences.reads[scope] = .ask
                source.record?.preferences.knownSources = ["unit"]
                let (bus, phone) = source.make()
                bus.passcodeSet = pin
                var verification: OwnerQuestion?
                var retired: UUID?
                bus.authorizeQuestion = { question in
                    verification = question
                    while !Task.isCancelled && question.valid() { await Task.yield() }
                    return true // a positive answer arriving after cancellation
                }
                bus.retireQuestion = { retired = $0 }
                let request = Task { @MainActor in try await phone.perform(edit.operation) }
                defer { request.cancel() }
                await waitFor { phone.review != nil }
                let review = try XCTUnwrap(phone.review)
                XCTAssertEqual(review.locked, pin)
                if pin {
                    phone.unlock(review.id)
                    await waitFor { verification != nil }
                    XCTAssertEqual(verification?.valid(), true)
                }
                XCTAssertTrue(phone.commit { edit.apply(to: &$0) })
                XCTAssertEqual(retired, review.id)
                XCTAssertNil(phone.review)
                XCTAssertFalse(phone.verificationPending || bus.phonePromptVisible)
                XCTAssertFalse(verification?.valid() ?? false)
                phone.answer(.ongoing, id: review.id)
                do {
                    let reply = try await request.value
                    reply.finish()
                    XCTFail("A retired decision disclosed a changed feed")
                } catch { XCTAssertTrue(error is RoomFailure) }
                XCTAssertEqual(source.record?.preferences.reads[scope], .ask)
                XCTAssertEqual(phone.archive.preferences.reads[scope], .ask)
                XCTAssertNil(phone.operationID)
            }
        }
    }

    @MainActor func testEmptyOptionalPhoneSearchKeepsOneReviewedNoteReadOnlyUntilDisconnection() async throws {
        enum Stage: CaseIterable { case reviewing, resuming, queued }
        for stage in Stage.allCases {
            let source = RegistrationFixture()
            source.record?.preferences.reads.notifications = .ask
            source.record?.preferences.knownSources = ["unit"]
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            // Deliver the radio outcome directly, without starting a Bluetooth scan.
            let target = try XCTUnwrap(phone.archive.trust)
            let request = Task { @MainActor in try await phone.perform(.notifications(limit: 1)) }
            defer { request.cancel() }
            await waitFor { phone.review != nil }
            let prompt = try XCTUnwrap(phone.review)
            if stage == .reviewing { phone.radio.searchExpired(target) }
            XCTAssertTrue(bus.phonePromptVisible)
            XCTAssertEqual(phone.review?.id, prompt.id)
            XCTAssertEqual(phone.review?.limit, prompt.limit)
            phone.answer(.once, id: prompt.id)
            if stage == .resuming { phone.radio.searchExpired(target) }
            let reply = try await request.value
            defer { reply.finish() }
            if stage == .queued { phone.radio.searchExpired(target) }
            XCTAssertTrue(reply.authorized && reply.isProtected, String(describing: stage))
            XCTAssertEqual(reply.payload["count"] as? Int, 1)
            XCTAssertEqual(source.record?.preferences.reads.notifications, .ask)
            XCTAssertFalse(bus.phonePromptVisible || bus.trustedDevicePresent)
            phone.radio.stopped()
            XCTAssertFalse(reply.authorized)
            phone.radio.searchExpired(target)
            XCTAssertFalse(reply.authorized)
        }
    }

    @MainActor func testApprovedReadCannotSwitchHistoryWhileResumingOrWhileQueued() async throws {
        for queued in [false, true] {
            let source = RegistrationFixture()
            source.record?.preferences.reads.notifications = .ask
            source.record?.preferences.knownSources = ["unit"]
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            let request = Task { @MainActor in try await phone.perform(.notifications(limit: 1)) }
            defer { request.cancel() }
            await waitFor { phone.review != nil }
            let original = phone.archive.history
            phone.answer(.ongoing, id: try XCTUnwrap(phone.review?.id))
            var result: RoomReply?
            if queued {
                result = try await request.value
                XCTAssertEqual(result?.authorized, true)
            }
            let now = Date.now
            XCTAssertTrue(phone.commit { archive in
                archive.history.record(PhoneNotice(id: UUID(), time: now, title: "sample",
                                                   message: "new", bundleID: "unit"), now: now)
            })
            XCTAssertTrue(phone.commit { $0.history = original })
            if let result {
                XCTAssertFalse(result.authorized)
                result.finish()
            } else {
                do {
                    let unexpected = try await request.value
                    unexpected.finish()
                    XCTFail("History changed between answering and saving the approval")
                } catch { XCTAssertTrue(error is RoomFailure) }
            }
            XCTAssertEqual(phone.archive.preferences.reads.notifications, queued ? .ongoing : .ask)
        }
    }

    @MainActor func testCurrentPasscodeReviewStillNeedsAChoiceBeforeAnyContactFetch() async throws {
        let operations: [PhoneOperation] = [.contacts(query: "Sample"), .notifications(limit: 1),
                                            .calls(kind: nil, query: nil, limit: 1)]
        for operation in operations {
            let source = RegistrationFixture()
            let scope = try XCTUnwrap(operation.readScope)
            source.record?.preferences.reads[scope] = .ask
            let (bus, phone) = source.make()
            bus.passcodeSet = true
            bus.authorizeQuestion = { $0.valid() }
            let before = source.fetches
            let request = Task { @MainActor in try await phone.perform(operation) }
            defer { request.cancel() }
            await waitFor { phone.review != nil }
            let review = try XCTUnwrap(phone.review)
            XCTAssertTrue(review.locked)
            XCTAssertEqual(source.fetches, before)
            phone.unlock(review.id)
            await waitFor { phone.review?.locked == false }
            XCTAssertEqual(source.fetches, before)
            phone.answer(.once, id: review.id)
            let result = try await request.value
            XCTAssertTrue(result.authorized)
            XCTAssertEqual(source.fetches, scope == .contacts ? before + 1 : before)
            XCTAssertEqual(phone.archive.preferences.reads[scope], .ask)
            result.finish()
            withExtendedLifetime(bus) {}
        }
    }

    @MainActor func testMainAndSelectedSideChatAllowReviewedContactReadAndOnlyAConfirmedHandoff() async throws {
        for side in [false, true] {
            let source = RegistrationFixture()
            source.record?.preferences.reads.contacts = .ask
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            if side { try selectSideChat(bus) }
            XCTAssertEqual(bus.link.selection, side ? "Side" : "Main")
            XCTAssertEqual(bus.link.selectionID != nil, side)
            let request = Task { @MainActor in try await phone.perform(.contacts(query: "Sample")) }
            defer { request.cancel() }
            await waitFor { phone.review != nil }
            let read = try XCTUnwrap(phone.review)
            XCTAssertEqual(read.operation, .contacts(query: "Sample"))
            XCTAssertTrue(bus.phonePromptVisible)
            phone.answer(.once, id: read.id)
            let reply = try await request.value
            XCTAssertTrue(reply.authorized)
            let revalidated = await reply.revalidate?()
            XCTAssertEqual(revalidated, true)
            XCTAssertEqual(reply.payload["count"] as? Int, 1)
            reply.finish()
            XCTAssertEqual(source.record?.preferences.reads.contacts, .ask)

            let dial = Task { @MainActor in try await phone.perform(.call(to: "Sample")) }
            defer { dial.cancel() }
            await waitFor { phone.review != nil }
            let question = try XCTUnwrap(phone.review)
            let choice = try XCTUnwrap(question.choices.first)
            XCTAssertEqual(choice.contact, "selection")
            XCTAssertTrue(source.handoffs.isEmpty)
            phone.answer(.dial(choice), id: question.id)
            do { _ = try await dial.value; XCTFail("System handoff claimed to place a call") }
            catch let failure as RoomFailure { XCTAssertTrue(failure.reason.hasPrefix("System handoff only.")) }
            XCTAssertEqual(source.handoffs.map { $0.absoluteString }, ["tel:+12025550100"])
            XCTAssertNil(phone.operationID)
            XCTAssertFalse(bus.phonePromptVisible)
        }
    }

    @MainActor func testLegacyNamesRequireExactMainSideAndActiveIdentitiesForPhoneAccess() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        let main = bus.link
        for name in ["Main", "メイン", "主对话", "主對話"] {
            let old = LinkDestination(name: name, id: UUID())
            var state = main
            state.chatDestinations = [.main, old]
            state.chatNames = state.chatDestinations.map(\.name)
            state.activeChat = "Main"
            bus.link = state
            let primary = try await phone.perform(.contacts(query: "Sample"))
            XCTAssertTrue(primary.authorized)
            primary.finish()

            state.selection = name
            state.selectionID = old.id
            bus.link = state
            let queued = try await phone.perform(.contacts(query: "Sample"))
            XCTAssertTrue(queued.authorized)
            var switched = state
            switched.activeChat = name
            switched.activeChatID = old.id
            bus.link = switched
            bus.link = state
            XCTAssertFalse(queued.authorized)
            queued.finish()

            for mutation in 0..<5 {
                var broken = state
                switch mutation {
                case 0: broken.selectionID = UUID()
                case 1: broken.activeChatID = UUID()
                case 2:
                    broken.chatDestinations.append(LinkDestination(name: "Archive", id: old.id))
                    broken.chatNames.append("Archive")
                case 3:
                    broken.chatDestinations.append(LinkDestination(name: old.name, id: UUID()))
                    broken.chatNames.append(old.name)
                default: broken.chatDestinations = [.main]
                }
                bus.link = broken
                let attempts = source.fetches
                do {
                    let reply = try await phone.perform(.contacts(query: "Sample"))
                    reply.finish()
                    XCTFail("Unverified chat admitted")
                } catch let error as RoomFailure { XCTAssertTrue(error.reason.hasPrefix("busy:")) }
                XCTAssertEqual(source.fetches, attempts)
                XCTAssertNil(phone.review)
            }
        }
        XCTAssertTrue(source.handoffs.isEmpty)
    }

    @MainActor func testIncompleteOrInconsistentChatCannotReadOrRequestAHandoff() async throws {
        let source = RegistrationFixture()
        source.canDial = false
        let (bus, phone) = source.make()
        let main = bus.link
        var invalid = [RoomLinkState]()
        for state in [LinkChatStorage.State.unavailable, .missing, .damaged, .unknownSelection] {
            var value = main
            value.chatStorage = state
            invalid.append(value)
        }
        var creating = main
        creating.chatCreating = true
        invalid.append(creating)
        var preparing = main
        preparing.status = .reconnecting
        invalid.append(preparing)
        var wrongMain = main
        wrongMain.selectionID = UUID()
        invalid.append(wrongMain)
        var side = main
        side.chatNames = ["Main", "Side"]
        side.selection = "Side"
        invalid.append(side)
        side.selectionID = UUID()
        side.chatNames = ["Main"]
        invalid.append(side)
        var unknown = main
        unknown.activeChat = "Unknown"
        invalid.append(unknown)
        for names in [[], ["Main", "Main"], ["Side", "Main"], ["Main", " main "], ["Main", "メイン"]] {
            var value = main
            value.chatNames = names
            invalid.append(value)
        }
        for state in invalid {
            bus.link = state
            for operation in [PhoneOperation.contacts(query: "Sample"), .call(to: "Sample")] {
                do {
                    let reply = try await phone.perform(operation)
                    reply.finish()
                    XCTFail("Unexpected authorization with inconsistent chat metadata")
                } catch let failure as RoomFailure {
                    XCTAssertTrue(failure.reason.hasPrefix("busy:"))
                }
            }
            XCTAssertNil(phone.review)
            XCTAssertNil(phone.operationID)
        }
        XCTAssertEqual(source.fetches, 0)
        XCTAssertTrue(source.handoffs.isEmpty)
        bus.link = main
        let ready = try await phone.perform(.contacts(query: "Sample"))
        XCTAssertTrue(ready.authorized)
        ready.finish()
    }

    @MainActor func testMainDisclosureCannotSurviveRebindingOrRevocation() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        let main = bus.link
        XCTAssertNil(main.selectionID)
        for mutation in 0..<3 {
            let reply = try await phone.perform(.contacts(query: "Sample"))
            XCTAssertTrue(reply.authorized)
            switch mutation {
            case 0: try selectSideChat(bus)
            case 1: bus.link.chatNames = []
            default: bus.link.chatCreating = true
            }
            bus.link = main
            XCTAssertFalse(reply.authorized)
            let revalidated = await reply.revalidate?()
            XCTAssertEqual(revalidated, false)
            reply.finish()
        }
        let queued = try await phone.perform(.notifications(limit: 1))
        XCTAssertTrue(queued.authorized)
        phone.enterSettings()
        phone.allowPrompts(.notifications, enabled: false)
        phone.leaveSettings()
        XCTAssertFalse(queued.authorized)
        queued.finish()
        XCTAssertEqual(source.record?.preferences.reads.notifications, .blocked)
    }

    @MainActor func testLateDialDecisionCannotFollowSelectionAwayFromMainAndBack() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let main = bus.link
        let dial = Task { @MainActor in try await phone.perform(.call(to: "Sample")) }
        defer { dial.cancel() }
        await waitFor { phone.review != nil }
        let question = try XCTUnwrap(phone.review)
        let choice = try XCTUnwrap(question.choices.first)
        try selectSideChat(bus)
        bus.link = main
        phone.answer(.dial(choice), id: question.id)
        do { _ = try await dial.value; XCTFail("Late decision disclosed a result") }
        catch { XCTAssertTrue(error is RoomFailure) }
        XCTAssertTrue(source.handoffs.isEmpty)
        XCTAssertFalse(bus.phonePromptVisible)
        XCTAssertNil(phone.operationID)
    }

    @MainActor func testUnverifiedStartupDoesNotMountOrEraseEvenWithAnOwnerStillPresent() async throws {
        for access in [LinkVaultAccess.checking, .locked, .corrupt] {
            let source = RegistrationFixture()
            let saved = try XCTUnwrap(source.record)
            let (bus, phone) = source.make(access)
            phone.enterSettings()
            phone.recover(erase: true)
            PhonePriority.apply(saved, liveProof: true, busy: true, to: bus)
            assertClosed(phone, bus)
            XCTAssertEqual(source.loads + source.saves + source.erases + source.starts + source.permissionChecks, 0)
            XCTAssertEqual(source.record, saved)
            bus.link.status = .unavailable
            bus.link.vaultAccess = .ready
            await Task.yield()
            assertClosed(phone, bus)
            XCTAssertEqual(source.loads, 0)
            bus.link.status = .offline
            await waitFor { phone.usable }
            XCTAssertTrue(bus.presenceAllowed)
            XCTAssertFalse(bus.trustedDevicePresent)
            XCTAssertEqual(phone.archive, saved)
            XCTAssertEqual(source.loads, 1)
            XCTAssertEqual(source.starts, 1)
            XCTAssertNil(phone.operationID)
        }
    }

    @MainActor func testServiceOutageKeepsTheSamePhoneSettingsObserverAndLocalAdmission() {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        phone.enterSettings()
        defer { phone.leaveSettings() }
        let original = phone.archive
        let epoch = phone.epoch
        let reads = source.loads
        let starts = source.starts
        let writes = source.saves
        XCTAssertTrue(phone.canConfigure)
        for status in [LinkStatus.serviceUnavailable, .reconnecting, .serviceUnavailable, .offline, .ready] {
            bus.link.status = status
            var state = bus.conditions
            state.ready = status == .ready
            bus.update(state)
            XCTAssertTrue(phone.usable && phone.canConfigure && phone.settingsVisible)
            XCTAssertEqual(phone.epoch, epoch)
            XCTAssertEqual(phone.archive, original)
            XCTAssertTrue(bus.presenceAllowed)
            XCTAssertEqual(source.loads, reads)
            XCTAssertEqual(source.starts, starts)
            XCTAssertEqual(source.saves, writes)
            XCTAssertEqual(source.erases, 0)
        }
        bus.link.status = .unavailable
        assertClosed(phone, bus)
        XCTAssertEqual(source.record, original)
        XCTAssertEqual(source.erases, 0)
    }

    @MainActor func testTemporaryFailureInvalidatesEveryQueuedScopeEvenOnImmediateRecovery() async throws {
        let reads: [PhoneOperation] = [.notifications(limit: 1), .calls(kind: nil, query: nil, limit: 1),
                                       .contacts(query: "Sample")]
        for access in [LinkVaultAccess.checking, .locked, .corrupt] {
            for request in reads {
                let source = RegistrationFixture()
                let (bus, phone) = source.make()
                var stops = 0
                bus.enforcePhonePriority = { stops += 1 }
                let saved = phone.archive
                let ticket = try await phone.perform(request)
                XCTAssertTrue(ticket.authorized)
                bus.trustedDevicePresent = true
                bus.link.vaultAccess = access
                assertClosed(phone, bus)
                XCTAssertFalse(ticket.authorized)
                XCTAssertNil(source.changed)
                XCTAssertFalse(phone.commit { $0.history.eraseNotices() })
                bus.link.vaultAccess = .ready
                await waitFor { phone.usable }
                XCTAssertEqual(stops, 1)
                XCTAssertEqual(phone.archive, saved)
                XCTAssertFalse(ticket.authorized)
                if let revalidate = ticket.revalidate {
                    let allowed = await revalidate()
                    XCTAssertFalse(allowed)
                    XCTAssertEqual(source.fetches, 1)
                }
                let next = try await phone.perform(request)
                ticket.finish()
                XCTAssertTrue(next.authorized)
                next.finish()
                XCTAssertNil(phone.operationID)
                XCTAssertEqual(source.saves + source.erases, 0)
                XCTAssertEqual(source.record, saved)
            }
        }
    }

    @MainActor func testCallObserverRetiresAndCannotAttributeOldCallsToANewSession() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        let old = try XCTUnwrap(source.changed)
        let ring = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
        old(ring)
        XCTAssertTrue(bus.phoneBusy && bus.phoneCardVisible)
        let last = source.record
        let writes = source.saves
        bus.link.vaultAccess = .locked
        assertClosed(phone, bus)
        XCTAssertNil(source.changed)
        var ended = ring
        ended.ended = true
        old(ended)
        XCTAssertEqual(source.record, last)
        source.current = [ring]
        bus.link.vaultAccess = .ready
        await waitFor { phone.usable }
        XCTAssertTrue(bus.phoneBusy)
        XCTAssertFalse(bus.phoneCardVisible)
        old(ended)
        XCTAssertTrue(bus.phoneBusy)
        source.changed?(ended)
        XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
        XCTAssertEqual(source.saves, writes)
        XCTAssertEqual(source.record, last)
        var fresh = ring
        fresh.id = UUID()
        source.changed?(fresh)
        XCTAssertTrue(bus.phoneBusy && bus.phoneCardVisible)
        XCTAssertEqual(source.saves, writes + 1)
    }

    @MainActor func testSuspendedDirectoryAndContactPickerCannotCrossOwners() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        phone.enterSettings()
        await waitFor { phone.directory.count == 1 }
        source.delayFetch = true
        phone.refreshDirectory()
        await waitFor { source.fetches == 2 }
        let chooser = PhoneSelection(purpose: .lookup)
        phone.choosing = chooser
        let selected = try XCTUnwrap(phone.directory.first)
        let saved = source.record
        let old = try XCTUnwrap(source.changed)
        bus.link.vaultAccess = .corrupt
        assertClosed(phone, bus)
        source.delayFetch = false
        phone.picked(selected, selection: chooser)
        phone.recover(erase: true)
        XCTAssertEqual(source.record, saved)
        XCTAssertEqual(source.erases, 0)
        bus.link.owner = "replacement"
        bus.link.vaultAccess = .ready
        await Task.yield()
        assertClosed(phone, bus)
        XCTAssertEqual(source.erases, 0)
        var next = bus.conditions
        next.owner = "replacement"
        bus.update(next)
        XCTAssertTrue(phone.usable)
        XCTAssertEqual(phone.archive, PhoneArchive(owner: "replacement"))
        XCTAssertEqual(source.erases, 1)
        XCTAssertNil(source.record)
        old(.init(id: UUID(), outgoing: false, connected: false, held: false, ended: false))
        await Task.yield()
        XCTAssertTrue(phone.directory.isEmpty)
        XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
        XCTAssertFalse(phone.settingsVisible)
        XCTAssertEqual(source.fetches, 2)
    }

    @MainActor func testPendingDecisionAndLateVoiceApprovalAreDiscardedWithoutGrantingOrBlocking() async throws {
        let source = RegistrationFixture()
        source.record?.preferences.reads.notifications = .ask
        let saved = source.record
        let (bus, phone) = source.make()
        let speech = RegistrationSpeech()
        let input = PhoneVoiceInput { callback in speech.answer = callback; return speech }
        defer { input.cancel() }
        input.readiness = { .ready }
        bus.phoneVoiceInput = input
        bus.media.phase = .listen
        bus.link.activeChat = "Main"
        let request = Task { @MainActor in try await phone.perform(.notifications(limit: 1)) }
        defer { request.cancel() }
        await waitFor { phone.review != nil }
        let decision = try XCTUnwrap(phone.review)
        XCTAssertTrue(bus.phonePromptVisible)
        XCTAssertEqual(phone.voiceEvent, .waiting)
        var approvals = 0
        input.begin(decision.id, permitted: { true }) { event in
            if event == .answer(.yes) { approvals += 1 }
        }
        input.route([Int16](repeating: 0, count: 480))
        let late = try XCTUnwrap(speech.answer)
        bus.link.vaultAccess = .checking
        assertClosed(phone, bus)
        XCTAssertTrue(speech.stopped)
        bus.link.vaultAccess = .ready
        await waitFor { phone.usable }
        late(.answer(.yes))
        phone.answer(.ongoing, id: decision.id)
        XCTAssertEqual(approvals, 0)
        XCTAssertEqual(phone.archive.preferences.reads.notifications, .ask)
        XCTAssertEqual(source.record, saved)
        XCTAssertEqual(source.saves + source.erases, 0)
        if phone.review != nil { request.cancel() }
        do { _ = try await request.value; XCTFail("A stale prompt disclosed a result") }
        catch { XCTAssertTrue(error is RoomFailure) }
    }

    /// Keep the service, the simulated microphone and the pending request
    /// alive beyond the owning room. This covers teardown without a reset
    /// as well as cancellation scheduled on the next main-actor turn.
    @MainActor private func leavePendingReview(_ operation: PhoneOperation, from source: RegistrationFixture,
                                               input: PhoneVoiceInput, speech: RegistrationSpeech,
                                               cancel: Bool) async throws -> (MusePhone, PhoneReview, Task<RoomReply, Error>) {
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        bus.retain(phone)
        bus.phoneVoiceInput = input
        bus.media.phase = .listen
        bus.link.activeChat = "Main"
        let request = Task { @MainActor in try await phone.perform(operation) }
        await waitFor { phone.review != nil }
        let question = try XCTUnwrap(phone.review)
        XCTAssertTrue(bus.phonePromptVisible)
        XCTAssertNotNil(phone.approval)
        phone.displayed(question.id)
        speech.uptime += 2.1
        input.route([Int16](repeating: 0, count: 480))
        if UIAccessibility.isVoiceOverRunning { XCTAssertNil(speech.answer) }
        else { XCTAssertNotNil(speech.answer) }
        if cancel { request.cancel() }
        return (phone, question, request)
    }

    @MainActor func testRoomReleaseRetiresPendingReadAndDialWithOrWithoutConcurrentCancellation() async throws {
        for operation in [PhoneOperation.contacts(query: "Sample"), .call(to: "+12025550100")] {
            for cancel in [false, true] {
                let source = RegistrationFixture()
                source.record?.preferences.reads.contacts = .ask
                let before = source.record
                let speech = RegistrationSpeech()
                let input = PhoneVoiceInput(uptime: { speech.uptime }) { callback in
                    speech.answer = callback
                    return speech
                }
                input.readiness = { .ready }
                defer { input.cancel() }
                weak var released: MusePhone?
                do {
                    let (phone, question, request) = try await leavePendingReview(
                        operation, from: source, input: input, speech: speech, cancel: cancel)
                    released = phone
                    await waitFor { phone.bus == nil && !phone.loaded && phone.review == nil && phone.operationID == nil }
                    XCTAssertFalse(phone.usable)
                    XCTAssertNil(phone.approval)
                    XCTAssertNil(phone.verification)
                    XCTAssertNil(phone.timer)
                    XCTAssertNil(phone.reviewVoiceInput)
                    XCTAssertNil(source.changed)
                    if speech.answer != nil { XCTAssertTrue(speech.stopped) }
                    speech.answer?(.answer(.yes))
                    if let choice = question.choices.first { phone.answer(.dial(choice), id: question.id) }
                    else { phone.answer(.ongoing, id: question.id) }
                    // A failure above must not leave a live 40-second request.
                    if phone.review != nil { phone.invalidate(); request.cancel() }
                    do {
                        let reply = try await request.value
                        reply.finish()
                        XCTFail("A released room authorized an operation")
                    } catch { XCTAssertTrue(error is RoomFailure) }
                    XCTAssertEqual(source.fetches, 0)
                    XCTAssertEqual(source.record, before)
                    XCTAssertTrue(source.handoffs.isEmpty)
                }
                await waitFor { released == nil }
            }
        }
    }

    @MainActor private func leaveQueuedRead(_ source: RegistrationFixture) async throws -> (MusePhone, RoomReply) {
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        bus.retain(phone)
        let reply = try await phone.perform(.notifications(limit: 1))
        XCTAssertTrue(reply.authorized)
        return (phone, reply)
    }

    @MainActor func testRoomReleaseRevokesAPreviouslyAuthorizedQueuedRead() async throws {
        let source = RegistrationFixture()
        let before = source.record
        let (phone, reply) = try await leaveQueuedRead(source)
        defer { reply.finish() }
        await waitFor { phone.bus == nil && !phone.loaded && phone.operationID == nil }
        XCTAssertFalse(reply.authorized)
        XCTAssertEqual(source.record, before)
        XCTAssertTrue(source.handoffs.isEmpty)
    }

    @MainActor func testFirstSpeechGrantOnlyUpdatesSystemAccessEvenAcrossInactivity() async throws {
        for interrupted in [false, true] {
            let source = RegistrationFixture()
            source.record?.preferences.spokenDecisions = false
            source.speechPermission = .undecided
            source.delaySpeech = true
            let (bus, phone) = source.make()
            let original = bus.conditions
            phone.enterSettings()
            XCTAssertNil(phone.prepareSpokenDecisions())
            XCTAssertEqual(source.speechRequests, 0)
            phone.requestSpeechPermission()
            phone.requestSpeechPermission()
            await waitFor { source.speechRequests == 1 }
            XCTAssertTrue(phone.requestingSpeech)
            if interrupted {
                bus.update(RoomConditions())
                bus.update(original)
                phone.enterSettings()
            }
            source.delaySpeech = false
            await waitFor { !phone.requestingSpeech }
            XCTAssertEqual(phone.speechPermission, .allowed)
            XCTAssertEqual(source.speechRequests, 1)
            XCTAssertEqual(source.saves, 0)
            XCTAssertNil(phone.speechApproval)
            XCTAssertEqual(phone.archive.preferences.spokenDecisions, false)
            let approval = try XCTUnwrap(phone.prepareSpokenDecisions())
            phone.setSpokenDecisions(true, confirming: approval)
            XCTAssertEqual(source.record?.preferences.spokenDecisions, true)
            XCTAssertEqual(source.saves, 1)
            XCTAssertEqual(source.speechRequests, 1)
            phone.leaveSettings()
            withExtendedLifetime(bus) {}
        }
    }

    @MainActor func testFirstSpeechDenialRemainsOffAndDoesNotAskAgain() async {
        let source = RegistrationFixture()
        source.record?.preferences.spokenDecisions = false
        source.speechPermission = .undecided
        source.speechResult = .denied
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        phone.enterSettings()
        phone.requestSpeechPermission()
        await waitFor { !phone.requestingSpeech }
        XCTAssertEqual(phone.speechPermission, .denied)
        XCTAssertNil(phone.prepareSpokenDecisions())
        phone.requestSpeechPermission()
        XCTAssertFalse(phone.requestingSpeech)
        XCTAssertEqual(source.speechRequests, 1)
        XCTAssertEqual(source.saves, 0)
        XCTAssertEqual(source.record?.preferences.spokenDecisions, false)
    }

    @MainActor func testAlreadyAuthorizedSpeechSetupNeedsOnlyOneCurrentTouchAndNoSystemRequest() throws {
        let source = RegistrationFixture()
        source.record?.preferences.spokenDecisions = false
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        phone.enterSettings()
        let cancelled = try XCTUnwrap(phone.prepareSpokenDecisions())
        phone.cancelSpokenDecisions(cancelled)
        phone.setSpokenDecisions(true, confirming: cancelled)
        XCTAssertEqual(source.saves, 0)
        let superseded = try XCTUnwrap(phone.prepareSpokenDecisions())
        let fresh = try XCTUnwrap(phone.prepareSpokenDecisions())
        phone.setSpokenDecisions(true, confirming: superseded)
        XCTAssertEqual(source.saves, 0)
        phone.setSpokenDecisions(true, confirming: fresh)
        XCTAssertNil(phone.speechApproval)
        XCTAssertEqual(source.record?.preferences.spokenDecisions, true)
        phone.setSpokenDecisions(false)
        phone.setSpokenDecisions(true, confirming: fresh)
        XCTAssertEqual(source.record?.preferences.spokenDecisions, false)
        XCTAssertEqual(source.saves, 2)
        XCTAssertEqual(source.speechRequests, 0)
    }

    @MainActor func testEmptySearchKeepsSpeechConfirmationOnlyWhileIndependentAndCurrent() throws {
        enum Change: CaseIterable { case none, required, stopped, call, inactive, permission }
        for change in Change.allCases {
            let source = RegistrationFixture()
            source.record?.preferences.spokenDecisions = false
            source.record?.preferences.requiresPhone = change == .required
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            phone.enterSettings()
            let target = try XCTUnwrap(phone.archive.trust)
            let approval = try XCTUnwrap(phone.prepareSpokenDecisions())
            switch change {
            case .none, .required: break
            case .stopped: phone.radio.stopped()
            case .call:
                // The system already reports a call, but its delegate is still queued.
                source.current = [.init(id: UUID(), outgoing: false, connected: false, held: false, ended: false)]
            case .inactive: source.foreground = false
            case .permission: source.speechPermission = .denied
            }
            phone.radio.searchExpired(target)
            XCTAssertEqual(source.record?.preferences.spokenDecisions, false)
            XCTAssertEqual(bus.presenceAllowed, change != .required)
            source.current = []
            source.foreground = true
            phone.setSpokenDecisions(true, confirming: approval)
            source.speechPermission = .allowed
            phone.setSpokenDecisions(true, confirming: approval)
            XCTAssertEqual(source.record?.preferences.spokenDecisions, change == .none, String(describing: change))
            XCTAssertNil(phone.speechApproval)
            XCTAssertEqual(source.speechRequests, 0)
        }
    }

    @MainActor func testInvalidatedSpeechSetupCannotUseAnOldConfirmation() async throws {
        enum Change: CaseIterable {
            case permission, support, settings, access, passcode, session, inactive, vault, call
        }
        for change in Change.allCases {
            let source = RegistrationFixture()
            source.record?.preferences.spokenDecisions = false
            source.record?.preferences.savesCalls = false
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            phone.enterSettings()
            let approval = try XCTUnwrap(phone.prepareSpokenDecisions())
            let state = bus.conditions
            switch change {
            case .permission: source.speechPermission = .denied
            case .support: source.supportsSpeech = false
            case .settings:
                phone.leaveSettings()
                phone.enterSettings()
            case .access:
                var revoked = state
                revoked.authorized = false
                bus.update(revoked)
                bus.update(state)
                phone.enterSettings()
            case .passcode:
                bus.passcodeSet = true
                bus.passcodeSet = false
            case .session:
                bus.update(RoomConditions())
                bus.update(state)
                phone.enterSettings()
            case .inactive: source.foreground = false
            case .vault:
                bus.link.vaultAccess = .locked
                bus.link.vaultAccess = .ready
                await waitFor { phone.usable }
                phone.enterSettings()
            case .call:
                var call = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
                source.changed?(call)
                phone.dismissCall(call.id)
                call.ended = true
                source.changed?(call)
            }
            phone.setSpokenDecisions(true, confirming: approval)
            if change == .support { XCTAssertTrue(phone.speechUnavailable) }
            source.speechPermission = .allowed
            source.supportsSpeech = true
            source.foreground = true
            phone.setSpokenDecisions(true, confirming: approval)
            XCTAssertEqual(source.record?.preferences.spokenDecisions, false)
            XCTAssertEqual(source.saves, 0)
            XCTAssertEqual(source.speechRequests, 0)
            XCTAssertNil(phone.speechApproval)
        }
    }

    @MainActor func testLateSystemPermissionCannotOptInAReplacementOwner() async {
        let source = RegistrationFixture()
        source.record?.preferences.spokenDecisions = false
        source.speechPermission = .undecided
        source.delaySpeech = true
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        phone.enterSettings()
        phone.requestSpeechPermission()
        await waitFor { source.speechRequests == 1 }
        bus.link.owner = "replacement"
        var state = bus.conditions
        state.owner = "replacement"
        bus.update(state)
        phone.enterSettings()
        source.delaySpeech = false
        await waitFor { !phone.requestingSpeech }
        XCTAssertTrue(phone.usable)
        XCTAssertEqual(phone.archive.owner, "replacement")
        XCTAssertEqual(phone.speechPermission, .allowed)
        XCTAssertNil(phone.speechApproval)
        XCTAssertNotEqual(phone.archive.preferences.spokenDecisions, true)
        XCTAssertEqual(source.saves, 0)
    }

    @MainActor func testRevokedSpeechAccessDoesNotReenableAfterSystemPermissionReturns() {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        let state = bus.conditions
        XCTAssertEqual(phone.archive.preferences.spokenDecisions, true)
        bus.update(RoomConditions())
        source.speechPermission = .denied
        bus.update(state)
        phone.enterSettings()
        XCTAssertEqual(source.record?.preferences.spokenDecisions, false)
        XCTAssertNil(phone.prepareSpokenDecisions())
        phone.requestSpeechPermission()
        XCTAssertFalse(phone.requestingSpeech)
        bus.update(RoomConditions())
        source.speechPermission = .allowed
        bus.update(state)
        XCTAssertEqual(phone.archive.preferences.spokenDecisions, false)
        XCTAssertEqual(source.speechRequests, 0)
        XCTAssertEqual(source.saves, 1)
    }

    @MainActor func testProtectedDataLossAndReadFailureAreRecoverableWithoutDestroyingOwnerData() async throws {
        let source = RegistrationFixture()
        let saved = source.record
        let (bus, phone) = source.make()
        let state = bus.conditions
        phone.enterSettings()
        let pending = PhoneSelection(purpose: .once)
        phone.choosing = pending
        source.protectedData = false
        bus.update(RoomConditions())
        assertClosed(phone, bus)
        bus.update(state)
        assertClosed(phone, bus)
        XCTAssertEqual(source.loads, 1)
        source.protectedData = true
        source.failLoad = true
        bus.update(RoomConditions())
        bus.update(state)
        XCTAssertTrue(phone.damaged)
        XCTAssertFalse(phone.usable || bus.presenceAllowed)
        XCTAssertNil(source.changed)
        XCTAssertEqual(source.record, saved)
        XCTAssertEqual(source.erases, 0)
        source.failLoad = false
        phone.enterSettings()
        phone.recover(erase: false)
        XCTAssertTrue(phone.usable)
        XCTAssertEqual(phone.archive, saved)
        XCTAssertTrue(bus.presenceAllowed)
        XCTAssertEqual(source.erases, 0)
        XCTAssertEqual(source.starts, 2)
        phone.leaveSettings()
    }

    @MainActor func testHiddenCallAllowsRevocationAndStoppingStorageButNoNewAuthorityOrDialing() async throws {
        let source = RegistrationFixture()
        source.record?.preferences.knownSources = ["unit"]
        let (bus, phone) = source.make()
        let queued = try await phone.perform(.calls(kind: nil, query: nil, limit: 1))
        defer { queued.finish() }
        var call = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
        source.changed?(call)
        XCTAssertFalse(queued.authorized)
        XCTAssertTrue(bus.phoneBusy && bus.phoneCardVisible)
        phone.dismissCall(call.id)
        phone.enterSettings()
        defer { phone.leaveSettings() }
        XCTAssertTrue(phone.callInProgress && phone.canReduceAccess)
        XCTAssertFalse(bus.phoneCardVisible || phone.canConfigure)
        for scope in PhoneScope.allCases {
            phone.allowPrompts(scope, enabled: false)
            phone.allowPrompts(scope, enabled: true)
            XCTAssertEqual(source.record?.preferences.reads[scope], .blocked)
        }
        phone.saveCalls(false)
        phone.enableNotes(false)
        phone.allowSource("unit", enabled: false)
        phone.setSpokenDecisions(false)
        phone.unselect("selection")
        phone.eraseHistory(.notifications)
        let stopped = try XCTUnwrap(source.record)
        XCTAssertFalse(stopped.preferences.savesCalls || stopped.preferences.receivesNotes)
        XCTAssertEqual(stopped.preferences.spokenDecisions, false)
        XCTAssertTrue(stopped.preferences.mutedSources.contains("unit"))
        XCTAssertTrue(stopped.preferences.selectedContacts.isEmpty)
        XCTAssertTrue(stopped.history.notices.isEmpty)
        XCTAssertEqual(stopped.history.calls.count, 2)
        XCTAssertEqual(stopped.preferences.reads.contacts, .blocked)
        phone.saveCalls(true)
        phone.enableNotes(true)
        phone.allowSource("unit", enabled: true)
        XCTAssertNil(phone.prepareSpokenDecisions())
        phone.setSpokenDecisions(true)
        phone.setAutoConnect(true)
        phone.choose(.once)
        phone.choose(.lookup)
        phone.localNumber("+12025550100")
        phone.recover(erase: true)
        XCTAssertNil(phone.choosing)
        XCTAssertNil(phone.review)
        XCTAssertEqual(source.erases, 0)
        XCTAssertEqual(source.record, stopped)
        call.connected = true
        source.changed?(call)
        call.ended = true
        source.changed?(call)
        XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
        XCTAssertTrue(phone.canConfigure)
        XCTAssertFalse(queued.authorized)
        XCTAssertEqual(source.record, stopped)
        phone.saveCalls(true)
        XCTAssertEqual(source.record?.preferences.savesCalls, true)
        phone.allowPrompts(.calls, enabled: true)
        XCTAssertEqual(source.record?.preferences.reads.calls, .ask)
    }

    @MainActor func testHiddenActiveCallCannotRecreateErasedHistoryAtHangup() throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        var call = PhoneObservation(id: UUID(), outgoing: true, connected: true, held: false, ended: false)
        source.changed?(call)
        phone.dismissCall(call.id)
        phone.enterSettings()
        defer { phone.leaveSettings() }
        XCTAssertTrue(bus.phoneBusy && !bus.phoneCardVisible)
        XCTAssertEqual(source.record?.history.calls.count, 2)
        phone.eraseHistory(.calls)
        XCTAssertEqual(source.record?.history.calls.count, 0)
        XCTAssertEqual(source.record?.preferences.savesCalls, true)
        call.held = true
        source.changed?(call)
        call.ended = true
        source.changed?(call)
        source.changed?(call)
        XCTAssertFalse(phone.callInProgress)
        XCTAssertEqual(source.record?.history.calls.count, 0)
        let fresh = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
        source.changed?(fresh)
        XCTAssertEqual(source.record?.history.calls.map { $0.id }, [fresh.id])
    }

    @MainActor func testHiddenCallDoesNotLiftOwnerChecksOrTheRequiredPhoneGate() {
        let source = RegistrationFixture()
        source.record?.preferences.requiresPhone = true
        let (bus, phone) = source.make()
        let call = PhoneObservation(id: UUID(), outgoing: true, connected: true, held: false, ended: false)
        source.changed?(call)
        phone.dismissCall(call.id)
        phone.enterSettings()
        phone.setGate(false)
        XCTAssertFalse(bus.presenceAllowed)
        XCTAssertEqual(source.record?.preferences.requiresPhone, true)
        var conditions = bus.conditions
        conditions.authorized = false
        bus.update(conditions)
        let saved = source.record
        phone.saveCalls(false)
        phone.eraseHistory(.calls)
        phone.allowPrompts(.contacts, enabled: false)
        phone.forget()
        XCTAssertFalse(phone.canReduceAccess)
        XCTAssertEqual(saved, source.record)
        conditions.authorized = true
        bus.update(conditions)
        phone.enterSettings()
        phone.forget()
        XCTAssertNil(source.record?.trust)
        XCTAssertEqual(source.record?.preferences.requiresPhone, true)
        XCTAssertFalse(bus.presenceAllowed)
        XCTAssertTrue(bus.phoneBusy)
    }

    @MainActor private func addSelection(_ phone: MusePhone) async throws {
        let person = PhonePerson(identifier: "selection", name: "Sample", numbers: [])
        phone.choose(.lookup)
        let selection = try XCTUnwrap(phone.choosing)
        phone.picked(person, selection: selection)
        await waitFor { phone.archive.preferences.selectedContacts == ["selection"] }
    }

    @MainActor func testContactRefusalNeedsExplicitResumeAfterClearOrSystemReauthorization() async throws {
        for result in [PhoneAnswer.declined, .timeout] {
            let source = RegistrationFixture()
            source.record?.preferences.reads.contacts = .ask
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            let pending = Task { @MainActor in try await phone.perform(.contacts(query: "Sample")) }
            defer { pending.cancel() }
            await waitFor { phone.review != nil }
            let question = try XCTUnwrap(phone.review)
            if result == .declined { phone.answer(result, id: question.id) }
            else { phone.finish(.timeout) }
            do { _ = try await pending.value; XCTFail("Refusal disclosed contact data") }
            catch { XCTAssertTrue(error is RoomFailure) }
            XCTAssertEqual(source.record?.preferences.reads.contacts, .blocked)
            phone.enterSettings()
            phone.eraseHistory(.contacts)
            XCTAssertEqual(source.record?.preferences.reads.contacts, .blocked)
            try await addSelection(phone)
            XCTAssertEqual(source.record?.preferences.reads.contacts, .blocked)
            source.contactAccess = .denied
            phone.contactsChanged()
            XCTAssertTrue(phone.archive.preferences.selectedContacts.isEmpty)
            XCTAssertEqual(source.record?.preferences.reads.contacts, .blocked)
            source.contactAccess = .limited
            phone.contactsChanged()
            try await addSelection(phone)
            phone.leaveSettings()
            XCTAssertEqual(source.record?.preferences.reads.contacts, .blocked)
            guard phone.archive.preferences.reads.contacts == .blocked else { return }
            do { _ = try await phone.perform(.contacts(query: "Sample")); XCTFail("Blocked lookup succeeded") }
            catch { XCTAssertTrue(error is RoomFailure) }
            XCTAssertNil(phone.review)
            phone.enterSettings()
            phone.allowPrompts(.contacts, enabled: true)
            XCTAssertEqual(source.record?.preferences.reads.contacts, .ask)
            XCTAssertEqual(source.record?.preferences.reads.calls, .ongoing)
            phone.leaveSettings()
        }
    }

    @MainActor func testSystemRevocationDropsRecurringConsentAndQueuedResultsAfterReauthorization() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let sent = try await phone.perform(.contacts(query: "Sample"))
        defer { sent.finish() }
        XCTAssertTrue(sent.authorized)
        source.contactAccess = .denied
        phone.contactsChanged()
        XCTAssertFalse(sent.authorized)
        XCTAssertTrue(phone.archive.preferences.selectedContacts.isEmpty)
        XCTAssertEqual(source.record?.preferences.reads.contacts, .ask)
        source.contactAccess = .limited
        phone.contactsChanged()
        phone.enterSettings()
        try await addSelection(phone)
        phone.leaveSettings()
        XCTAssertFalse(sent.authorized)
        XCTAssertEqual(source.record?.preferences.reads.contacts, .ask)
    }

    @MainActor func testLimitedContactChangeCannotReuseEarlierGrantOrLiftRefusal() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let pending = try await phone.perform(.contacts(query: "Sample"))
        defer { pending.finish() }
        XCTAssertTrue(pending.authorized)
        phone.contactsChanged()
        XCTAssertFalse(pending.authorized)
        XCTAssertEqual(source.record?.preferences.reads.contacts, .ask)
        phone.enterSettings()
        phone.allowPrompts(.contacts, enabled: false)
        phone.contactsChanged()
        XCTAssertEqual(source.record?.preferences.reads.contacts, .blocked)
        XCTAssertEqual(source.record?.preferences.reads.notifications, .ongoing)
        phone.leaveSettings()
    }

    @MainActor private func approveRecurringContactRead(_ phone: MusePhone, source: RegistrationFixture) async throws -> RoomReply {
        let before = source.fetches
        let request = Task { @MainActor in try await phone.perform(.contacts(query: "Sample")) }
        defer { request.cancel() }
        await waitFor { phone.review != nil }
        let question = try XCTUnwrap(phone.review)
        XCTAssertEqual(question.operation?.readScope, .contacts)
        XCTAssertEqual(source.fetches, before)
        phone.answer(.ongoing, id: question.id)
        let reply = try await request.value
        XCTAssertTrue(reply.authorized)
        XCTAssertEqual(source.fetches, before + 1)
        return reply
    }

    @MainActor func testContactGrantRequiresFreshDecisionAfterBackgroundOrColdPermissionChange() async throws {
        for initial in [PhoneBook.Permission.allowed, .limited] {
            for restart in [false, true] {
                let source = RegistrationFixture()
                source.contactAccess = initial
                source.record?.preferences.reads.contacts = .ask
                let (bus, phone) = source.make()
                defer { withExtendedLifetime(bus) {} }
                let queued = try await approveRecurringContactRead(phone, source: source)
                defer { queued.finish() }
                let expected: PhoneContactGrant = initial == .allowed ? .full : .limited(["selection"])
                XCTAssertEqual(source.record?.preferences.reads.contactGrant, expected)
                let original = bus.conditions
                bus.update(RoomConditions())
                XCTAssertFalse(queued.authorized)
                let saved = try JSONEncoder().encode(XCTUnwrap(source.record))
                source.record = try JSONDecoder().decode(PhoneArchive.self, from: saved)
                source.contactAccess = initial == .allowed ? .limited : .allowed
                // No store notification while the app is not running.
                let (nextBus, restored): (RoomBus, MusePhone)
                if restart {
                    (nextBus, restored) = source.make()
                } else {
                    bus.update(original)
                    (nextBus, restored) = (bus, phone)
                }
                defer { withExtendedLifetime(nextBus) {} }
                XCTAssertTrue(restored.usable)
                XCTAssertEqual(source.fetches, 1)
                XCTAssertFalse(queued.authorized)
                XCTAssertEqual(restored.archive.preferences.selectedContacts, ["selection"])
                XCTAssertEqual(restored.archive.preferences.reads.contacts, .ask)
                XCTAssertNil(source.record?.preferences.reads.contactGrant)
                XCTAssertEqual(source.record?.preferences.reads.calls, .ongoing)
                let request = Task { @MainActor in try await restored.perform(.contacts(query: "Sample")) }
                defer { request.cancel() }
                await waitFor { restored.review != nil }
                let fresh = try XCTUnwrap(restored.review)
                XCTAssertEqual(source.fetches, 1)
                restored.answer(.declined, id: fresh.id)
                do { _ = try await request.value; XCTFail("Refusal disclosed contacts") }
                catch let failure as RoomFailure { XCTAssertTrue(failure.reason.hasPrefix("declined:")) }
                nextBus.update(RoomConditions())
                source.contactAccess = initial
                nextBus.update(original)
                XCTAssertEqual(restored.archive.preferences.reads.contacts, .blocked)
                XCTAssertNil(restored.archive.preferences.reads.contactGrant)
                XCTAssertFalse(queued.authorized)
                XCTAssertEqual(source.fetches, 1)
                XCTAssertTrue(source.handoffs.isEmpty)
            }
        }
    }

    @MainActor func testLegacyUnboundGrantRequiresNewChoiceButDoesNotLiftARefusalOrReadContacts() throws {
        for access in [PhoneBook.Permission.limited, .allowed] {
            for saved in [PhoneAccess.ongoing, .blocked, .ask] {
                let source = RegistrationFixture()
                source.contactAccess = access
                source.record?.preferences.reads.contacts = saved
                source.record?.preferences.reads.contactGrant = nil
                let legacy = try JSONEncoder().encode(XCTUnwrap(source.record))
                XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("contactGrant"))
                source.record = try JSONDecoder().decode(PhoneArchive.self, from: legacy)
                let (bus, restored) = source.make()
                defer { withExtendedLifetime(bus) {} }
                XCTAssertEqual(restored.archive.preferences.reads.contacts, saved == .blocked ? .blocked : .ask)
                XCTAssertEqual(restored.archive.preferences.selectedContacts, ["selection"])
                XCTAssertEqual(restored.archive.preferences.reads.calls, .ongoing)
                XCTAssertEqual(restored.archive.preferences.reads.notifications, .ongoing)
                XCTAssertNil(restored.review)
                XCTAssertEqual(source.fetches, 0)
                XCTAssertEqual(source.saves, saved == .ongoing ? 1 : 0)
            }
        }
    }

    @MainActor func testLimitedSelectionChangeInvalidatesUnchangedMatchAndNeverRecordsUnselectedPeople() async throws {
        let source = RegistrationFixture()
        let first = PhonePerson(identifier: "selection", name: "Sample", numbers: [
            .init(number: "+12025550100", kind: .mobile)])
        let second = PhonePerson(identifier: "second", name: "Other", numbers: [
            .init(number: "+12025550101", kind: .home)])
        let outside = PhonePerson(identifier: "outside", name: "Sample", numbers: [
            .init(number: "+12025550102", kind: .work)])
        source.addressBook = [first, second, outside]
        source.record?.preferences.selectedContacts = ["selection", "second"]
        source.record?.preferences.reads.contacts = .ask
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let queued = try await approveRecurringContactRead(phone, source: source)
        XCTAssertEqual(queued.payload["count"] as? Int, 1)
        XCTAssertEqual(source.record?.preferences.reads.contactGrant, .limited(["selection", "second"]))
        source.addressBook = [first, outside]
        let fresh = await queued.revalidate?()
        XCTAssertEqual(fresh, false)
        XCTAssertFalse(queued.authorized)
        queued.finish()
        XCTAssertEqual(source.record?.preferences.reads.contacts, .ask)
        XCTAssertNil(source.record?.preferences.reads.contactGrant)
        XCTAssertEqual(phone.archive.preferences.selectedContacts, ["selection", "second"])

        let answer = try await approveRecurringContactRead(phone, source: source)
        XCTAssertEqual(answer.payload["count"] as? Int, 1)
        XCTAssertEqual(source.record?.preferences.reads.contactGrant, .limited(["selection"]))
        let encoded = try JSONEncoder().encode(phone.archive.preferences.reads)
        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(text.contains("outside") || text.contains("Sample") || text.contains("555"))
        answer.finish()
        bus.update(RoomConditions())
        let attempts = source.fetches
        let (nextBus, restored) = source.make()
        defer { withExtendedLifetime(nextBus) {} }
        XCTAssertEqual(source.fetches, attempts)
        guard restored.archive.preferences.reads.contacts == .ongoing else {
            return XCTFail("Unchanged limited access lost the owner's decision")
        }
        let unchanged = try await restored.perform(.contacts(query: "Sample"))
        XCTAssertTrue(unchanged.authorized)
        unchanged.finish()
        let original = nextBus.conditions
        nextBus.update(RoomConditions())
        source.addressBook = [first, second, outside]
        nextBus.update(original)
        XCTAssertEqual(source.fetches, attempts + 1)
        do {
            let invalid = try await restored.perform(.contacts(query: "Sample"))
            invalid.finish()
            XCTFail("Reappearing selected contact inherited the old grant")
        } catch { XCTAssertTrue(error is RoomFailure) }
        XCTAssertEqual(source.record?.preferences.reads.contacts, .ask)
        XCTAssertNil(source.record?.preferences.reads.contactGrant)
        XCTAssertNil(restored.operationID)
        XCTAssertNil(restored.review)
    }

    @MainActor func testQueuedOneTimeReadExpiresWhenOnlyAnUnmatchedSelectedContactDisappears() async throws {
        let source = RegistrationFixture()
        let first = PhonePerson(identifier: "selection", name: "Sample", numbers: [
            .init(number: "+12025550100", kind: .mobile)])
        let second = PhonePerson(identifier: "second", name: "Other", numbers: [
            .init(number: "+12025550101", kind: .home)])
        source.record?.preferences.selectedContacts = ["selection", "second"]
        source.record?.preferences.reads.contacts = .ask
        source.addressBook = [first, second]
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let request = Task { @MainActor in try await phone.perform(.contacts(query: "Sample")) }
        defer { request.cancel() }
        await waitFor { phone.review != nil }
        let question = try XCTUnwrap(phone.review)
        XCTAssertEqual(source.fetches, 0)
        phone.answer(.once, id: question.id)
        let reply = try await request.value
        defer { reply.finish() }
        XCTAssertTrue(reply.authorized)
        source.addressBook = [first]
        let fresh = await reply.revalidate?()
        XCTAssertEqual(fresh, false)
        source.addressBook = [first, second]
        XCTAssertFalse(reply.authorized)
        XCTAssertNil(phone.operationID)
        XCTAssertNil(source.record?.preferences.reads.contactGrant)
        XCTAssertEqual(source.record?.preferences.reads.contacts, .ask)
    }

    @MainActor func testQueuedContactGrantCannotReappearAfterTemporarySystemChange() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let queued = try await phone.perform(.contacts(query: "Sample"))
        defer { queued.finish() }
        XCTAssertTrue(queued.authorized)
        source.contactAccess = .allowed
        XCTAssertFalse(queued.authorized)
        source.contactAccess = .limited
        XCTAssertFalse(queued.authorized)
        let rechecked = await queued.revalidate?()
        XCTAssertEqual(rechecked, false)
        XCTAssertEqual(source.fetches, 1)
        XCTAssertEqual(source.record?.preferences.reads.contacts, .ask)
        XCTAssertNil(source.record?.preferences.reads.contactGrant)
    }

    @MainActor func testFailedContactScopeDowngradeReplaysBeforeRestoringAccess() throws {
        let source = RegistrationFixture()
        source.record?.preferences.reads.contactGrant = .full
        source.failSave = true
        let (firstBus, suspended) = source.make()
        defer { withExtendedLifetime(firstBus) {} }
        XCTAssertFalse(suspended.usable)
        XCTAssertTrue(suspended.damaged)
        XCTAssertNotNil(source.restriction)
        XCTAssertEqual(source.fetches, 0)
        source.failSave = false
        let (nextBus, restored) = source.make()
        defer { withExtendedLifetime(nextBus) {} }
        XCTAssertTrue(restored.usable)
        XCTAssertNil(source.restriction)
        XCTAssertEqual(restored.archive.preferences.reads.contacts, .ask)
        XCTAssertNil(restored.archive.preferences.reads.contactGrant)
        XCTAssertEqual(restored.archive.preferences.reads.notifications, .ongoing)
        XCTAssertEqual(source.fetches, 0)
    }

    @MainActor private func installOtherRemovalAreas(_ bus: RoomBus) {
        XCTAssertEqual(bus.ownerEraseAreas, [.phone])
        for area in RoomBus.OwnerDataArea.allCases where area != .phone {
            bus.onOwnerErase(area) {}
        }
    }

    @MainActor func testPhoneRemovalFailureKeepsAccessClosedUntilSuccessfulRetry() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        installOtherRemovalAreas(bus)
        let pending = try await phone.perform(.notifications(limit: 1))
        defer { pending.finish() }
        XCTAssertTrue(pending.authorized)
        let old = try XCTUnwrap(source.changed)
        let saved = source.record
        source.failErase = true
        bus.discardOwner()
        let cleared = phone.sessionRevision
        bus.link.vaultAccess = .locked
        XCTAssertThrowsError(try bus.eraseOwnerData())
        XCTAssertFalse(pending.authorized)
        XCTAssertEqual(source.record, saved)
        XCTAssertEqual(source.erases, 1)
        assertClosed(phone, bus)
        old(.init(id: UUID(), outgoing: true, connected: true, held: false, ended: false))
        // Even a stale ready publication must not reopen a pending removal.
        bus.link.vaultAccess = .ready
        await Task.yield()
        phone.enterSettings()
        phone.recover(erase: false)
        assertClosed(phone, bus)
        XCTAssertEqual(source.loads, 1)
        XCTAssertEqual(source.record, saved)
        bus.link.vaultAccess = .locked
        source.failErase = false
        source.protectedData = false
        XCTAssertThrowsError(try bus.eraseOwnerData())
        XCTAssertEqual(source.erases, 1)
        source.protectedData = true
        try bus.eraseOwnerData()
        XCTAssertNil(source.record)
        XCTAssertEqual(source.erases, 2)
        try bus.eraseOwnerData()
        XCTAssertEqual(source.erases, 3)
        XCTAssertEqual(phone.sessionRevision, cleared)
        XCTAssertNil(source.changed)
        assertClosed(phone, bus)
        XCTAssertFalse(pending.authorized)
    }

    @MainActor func testColdRemovalCanFinishWithoutReadingDamagedPhoneStorage() throws {
        let source = RegistrationFixture()
        source.failLoad = true
        source.failErase = true
        do {
            let (bus, phone) = source.make(.checking, owner: nil)
            installOtherRemovalAreas(bus)
            XCTAssertThrowsError(try bus.eraseOwnerData())
            XCTAssertEqual(source.erases, 0)
            bus.discardOwner()
            XCTAssertThrowsError(try bus.eraseOwnerData())
            XCTAssertNotNil(source.record)
            assertClosed(phone, bus)
        }
        source.failErase = false
        let (bus, phone) = source.make(.checking, owner: nil)
        installOtherRemovalAreas(bus)
        bus.discardOwner()
        try bus.eraseOwnerData()
        assertClosed(phone, bus)
        XCTAssertNil(source.record)
        XCTAssertEqual(source.loads + source.saves + source.starts + source.permissionChecks, 0)
        XCTAssertEqual(source.erases, 2)
    }

    @MainActor func testExplicitPhoneOnlyRecoveryDoesNotMountStaleDataOnEraseFailure() throws {
        let source = RegistrationFixture()
        source.failLoad = true
        let saved = source.record
        let (bus, phone) = source.make()
        phone.enterSettings()
        XCTAssertTrue(phone.damaged)
        source.failLoad = false
        source.failErase = true
        phone.recover(erase: true)
        XCTAssertTrue(phone.damaged)
        XCTAssertFalse(phone.loaded || phone.usable || bus.presenceAllowed)
        XCTAssertEqual(source.record, saved)
        XCTAssertEqual(source.loads, 1)
        source.failErase = false
        phone.recover(erase: true)
        XCTAssertTrue(phone.usable)
        XCTAssertTrue(bus.presenceAllowed)
        XCTAssertEqual(phone.archive, PhoneArchive(owner: "owner"))
        XCTAssertNil(source.record)
        XCTAssertEqual(source.erases, 2)
        XCTAssertEqual(source.loads, 2)
    }

    @MainActor func testOwnerRemovalRequiresBothKeychainAndDirectoryAbsence() throws {
        var accessible = false
        var exists = true
        var marked = false
        var canMark = false
        var keyDelete: OSStatus = errSecInteractionNotAllowed
        var keyRead: OSStatus = errSecSuccess
        var diskBlocked = true
        var diskDelete = false
        var deletes = 0
        var diskAttempts = 0
        func erase() throws {
            try NearbyStorage.eraseOwner(archiveExists: {
                if !accessible { throw NearbyWire.Problem.storage }
                return exists
            }, mark: {
                guard canMark else { throw NearbyWire.Problem.storage }
                marked = true
            }, removeKeys: {
                deletes += 1
                return keyDelete
            }, findKey: { keyRead }, removeArchive: {
                diskAttempts += 1
                if diskBlocked { throw NearbyWire.Problem.storage }
                if diskDelete { exists = false }
            })
        }
        XCTAssertThrowsError(try erase())
        XCTAssertFalse(marked)
        XCTAssertEqual(deletes, 0)
        accessible = true
        XCTAssertThrowsError(try erase())
        XCTAssertEqual(deletes, 0)
        canMark = true
        XCTAssertThrowsError(try erase())
        XCTAssertTrue(marked && exists)
        keyDelete = errSecSuccess
        XCTAssertThrowsError(try erase())
        keyRead = errSecInteractionNotAllowed
        XCTAssertThrowsError(try erase())
        XCTAssertEqual(diskAttempts, 0)
        keyRead = errSecItemNotFound
        keyDelete = errSecItemNotFound
        XCTAssertThrowsError(try erase())
        diskBlocked = false
        XCTAssertThrowsError(try erase())
        diskDelete = true
        try erase()
        XCTAssertFalse(exists)
        // Even when no files remain, an orphaned or locked key must be removed.
        marked = false
        keyRead = errSecSuccess
        XCTAssertThrowsError(try erase())
        keyDelete = errSecSuccess
        keyRead = errSecItemNotFound
        try erase()
        XCTAssertFalse(marked)
        XCTAssertEqual(deletes, 8)
        XCTAssertEqual(diskAttempts, 3)
    }

    @MainActor func testVerifiedUnpairedRoomStillSupportsLocalPhoneSettings() async throws {
        let source = RegistrationFixture()
        source.record = nil
        let (bus, phone) = source.make(.checking, owner: nil)
        assertClosed(phone, bus)
        bus.link.vaultAccess = .ready
        await waitFor { phone.usable }
        XCTAssertNil(phone.archive.owner)
        XCTAssertTrue(bus.presenceAllowed)
        phone.enterSettings()
        XCTAssertTrue(phone.canConfigure)
        phone.saveCalls(true)
        XCTAssertEqual(source.record?.preferences.savesCalls, true)
        XCTAssertFalse(bus.trustedDevicePresent)
        installOtherRemovalAreas(bus)
        bus.discardOwner()
        try bus.eraseOwnerData()
        assertClosed(phone, bus)
        XCTAssertNil(source.record)
        XCTAssertEqual(source.erases, 1)
        XCTAssertNil(source.changed)
    }
}
#endif
