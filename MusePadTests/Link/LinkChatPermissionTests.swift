#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

final class LinkChatPermissionTests: XCTestCase {
    @MainActor func testTextGreetingAndRecordedNoteRefuseBeforeAccessingTheService() async throws {
        let bus = RoomBus()
        // Install callbacks only. No foreground transition or microphone access.
        MuseLink().install(in: bus)
        bus.presenceAllowed = false
        let send = try XCTUnwrap(bus.sendText)
        let wake = try XCTUnwrap(bus.sendWakeText)
        let create = try XCTUnwrap(bus.createChat)
        let note = try XCTUnwrap(bus.linkAudio.sendNote)
        let expected = bus.chatPhoneHelp()
        do { try await send("Hello"); XCTFail() }
        catch let reason as RoomFailure { XCTAssertEqual(reason.reason, expected) }
        do { try await wake("Question", { false }); XCTFail() }
        catch LinkFailure.refused {}
        do { try await wake("Question", { true }); XCTFail() }
        catch let reason as RoomFailure { XCTAssertEqual(reason.reason, expected) }
        do { try await create("Test", true); XCTFail() }
        catch let reason as RoomFailure { XCTAssertEqual(reason.reason, expected) }
        do { try await note(Data([1]), true, { true }); XCTFail() }
        catch let reason as RoomFailure { XCTAssertEqual(reason.reason, expected) }
        XCTAssertFalse(bus.link.sending)
        XCTAssertNil(bus.link.owner)
    }

    @MainActor func testMessageAndGreetingExplainPresenceAndDeferSetupForEitherCallSignal() throws {
        let bus = RoomBus()
        bus.presenceAllowed = false
        for language in CabinLanguage.allCases {
            let path = language.select("Settings → Phone", "「設定」→「スマートフォン」", "“设置”→“手机”", "「設定」→「手機」")
            let first = language.select("first message", "最初のメッセージ", "首条消息", "首則訊息")
            let pair = language.select("no iPhone is paired", "未登録の場合", "尚未配对", "尚未配對")
            let find = language.select("Find an iPhone", "iPhoneを探す", "查找 iPhone", "尋找 iPhone")
            let saved = language.select("If already paired", "登録済みの場合", "如果已配对", "若已配對")
            let proof = language.select("allow presence", "在席確認を許可", "允许确认在附近", "允許確認在附近")
            let retry = language.select("Reconnect", "再接続", "重新连接", "重新連線")
            let end = language.select("all calls to end", "すべての通話が終わる", "所有通话结束", "所有通話結束")
            let manual = language.select("manually release", "手動で解除", "手动解除", "手動解除")
            for greeting in [false, true] {
                let guide = bus.chatPhoneHelp(firstMessage: greeting, in: language)
                XCTAssertEqual(guide.contains(first), greeting)
                var remaining = guide[...]
                for step in [path, pair, find, saved, proof, retry] {
                    let range = try XCTUnwrap(remaining.range(of: step))
                    remaining = remaining[range.upperBound...]
                }
                for live in [false, true] {
                    bus.phoneBusy = live
                    bus.conditions.phoneBusy = !live
                    let paused = bus.chatPhoneHelp(firstMessage: greeting, in: language)
                    XCTAssertEqual(paused.contains(first), greeting)
                    XCTAssertTrue(paused.contains(path) && paused.contains(end) && paused.contains(manual))
                    XCTAssertFalse(paused.contains(find) || paused.contains(retry))
                    let expected = bus.chatPhoneHelp()
                    XCTAssertThrowsError(try bus.chatPermission()) { error in
                        XCTAssertEqual((error as? RoomFailure)?.reason, expected)
                    }
                    bus.phoneBusy = false
                    bus.conditions.phoneBusy = false
                }
                XCTAssertEqual(bus.chatPhoneHelp(firstMessage: greeting, in: language), guide)
            }
        }
        XCTAssertFalse(bus.chatAllowed || bus.link.sending)
    }

    @MainActor private func telephoneSignals(_ bus: RoomBus) -> [(Bool) -> Void] {
        [{ bus.phoneBusy = $0 }, { bus.conditions.phoneBusy = $0 }, { bus.phoneCardVisible = $0 }]
    }

    @MainActor func testDestinationScreenExplainsTelephoneHoldAndKeepsMuseVoiceSelection() throws {
        let bus = RoomBus()
        bus.switchDestination = { _ in XCTFail("Rendering must not select a destination") }
        bus.reviewChat = { _, _ in XCTFail("Rendering must not review a greeting"); throw LinkFailure.refused }
        bus.approveChat = { _ in XCTFail("Rendering must not approve a greeting") }
        bus.link.greeting = "Opening"
        bus.link.status = .ready
        bus.link.activeChat = LinkDestination.main.name
        bus.update(RoomConditions(foreground: true, modal: true, preserveCall: true, holdInput: true,
                                  pendingDecision: true, authorized: true, linked: true, ready: true, inCall: true))
        for language in CabinLanguage.allCases {
            let destination = language.select("chat destination", "会話の保存先", "对话目标", "對話目標")
            let creation = language.select("create a chat", "新しいチャットの作成", "新建对话", "新增對話")
            let end = language.select("all calls to end", "すべての通話が終わる", "所有通话结束", "所有通話結束")
            let path = language.select("Settings → Phone", "「設定」→「スマートフォン」", "“设置”→“手机”", "「設定」→「手機」")
            let release = language.select("manually release", "手動で解除", "手动解除", "手動解除")
            for signal in telephoneSignals(bus) {
                signal(true)
                for allowed in [true, false] {
                    bus.presenceAllowed = allowed
                    let paused = ChatSelectionAvailability(bus, working: false, in: language)
                    XCTAssertFalse(paused.canSelect || paused.canReview)
                    let help = try XCTUnwrap(paused.callHelp)
                    for part in [destination, creation, end, path, release] { XCTAssertTrue(help.contains(part)) }
                    XCTAssertFalse(help.contains(language.select("Reconnect", "再接続", "重新连接", "重新連線")))
                }
                signal(false)
                let local = ChatSelectionAvailability(bus, working: false, in: language)
                XCTAssertNil(local.callHelp)
                XCTAssertTrue(local.canSelect)
                XCTAssertFalse(local.canReview)
                bus.presenceAllowed = true
                let available = ChatSelectionAvailability(bus, working: false, in: language)
                XCTAssertNil(available.callHelp)
                XCTAssertTrue(available.canSelect && available.canReview)
            }
        }
        bus.link.status = .offline
        let offline = ChatSelectionAvailability(bus, working: false)
        XCTAssertTrue(offline.canSelect)
        XCTAssertFalse(offline.canReview)
        bus.link.status = .ready
        let working = ChatSelectionAvailability(bus, working: true)
        XCTAssertFalse(working.canSelect || working.canReview)
        bus.link.sending = true
        let sending = ChatSelectionAvailability(bus, working: false)
        XCTAssertFalse(sending.canSelect || sending.canReview)
        bus.link.sending = false
        bus.link.chatCreating = true
        let pending = ChatSelectionAvailability(bus, working: false)
        XCTAssertFalse(pending.canSelect || pending.canReview)
    }

    @MainActor func testSettingsTapCannotResumeAfterCallOrDepartureBetweenFrames() {
        let bus = RoomBus()
        bus.update(RoomConditions(foreground: true, modal: true, authorized: true))
        for signal in telephoneSignals(bus) {
            let visit = ChatSettingsAccess(bus)
            XCTAssertTrue(visit.current)
            signal(true)
            XCTAssertFalse(ChatSettingsAccess(bus).current)
            signal(false)
            XCTAssertFalse(visit.current)
            XCTAssertTrue(ChatSettingsAccess(bus).current)
        }
        let conditions: [(Bool) -> Void] = [
            { bus.conditions.foreground = $0 }, { bus.conditions.modal = $0 }, { bus.conditions.authorized = $0 }
        ]
        for required in conditions {
            let visit = ChatSettingsAccess(bus)
            XCTAssertTrue(visit.current)
            required(false)
            required(true)
            XCTAssertFalse(visit.current)
            XCTAssertTrue(ChatSettingsAccess(bus).current)
        }
    }

    @MainActor func testBothPresenceUpdatesRevokePendingSendWithoutGrantingOtherAccess() async throws {
        let bus = RoomBus()
        let original = try bus.chatPermission()
        XCTAssertTrue(original())
        bus.presenceAllowed = false
        XCTAssertFalse(original())
        bus.presenceAllowed = true
        XCTAssertFalse(original())
        let current = try bus.chatPermission()
        bus.update(RoomConditions(presenceAllowed: false))
        XCTAssertThrowsError(try bus.chatPermission())
        bus.update(RoomConditions(presenceAllowed: true))
        XCTAssertFalse(current())
        XCTAssertTrue(try bus.chatPermission()())
        XCTAssertFalse(bus.trustedDevicePresent)
        XCTAssertFalse(bus.conditions.authorized)
        XCTAssertFalse(bus.conditions.linked)
    }

    @MainActor func testPresenceRevokedAtSubscriptionCannotResumeAnOldPost() async throws {
        for kind in ["text", "greeting", "note"] {
            let bus = RoomBus()
            let peer = LinkTestService()
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                XCTAssertEqual(request.path, "/chat/subscribe")
                bus.presenceAllowed = false
                bus.presenceAllowed = true
                try peer.send(request.stream, status: 200)
            }
            let api = LinkChatClient(mux: peer.mux, node: "test")
            let permission = try bus.chatPermission()
            var saved = try JSONEncoder().encode(LinkChatBook())
            let routes = LinkChatStorage(read: { saved }, write: { saved = $0 })
            routes.load()
            do {
                if kind == "greeting" {
                    try await routes.create("Other", select: true, greeting: "Opening", client: api,
                                            authorized: permission, confirm: { _, _ in true })
                } else {
                    let attachment = LinkAttachment(file: "voice_note.wav", mime: "audio/wav", bytes: Data([1]))
                    let post = LinkPost(destination: .main, text: kind == "text" ? "Text" : "",
                                        attachment: kind == "note" ? attachment : nil)
                    _ = try await api.post(post, creating: false, authorized: permission)
                }
                XCTFail()
            } catch {}
            XCTAssertFalse(permission())
            XCTAssertTrue(bus.chatAllowed)
            XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.map(\.path), ["/chat/subscribe"])
            XCTAssertEqual(LinkChatBook.restore(saved).all, [.main])
            peer.mux.close()
        }
    }

    @MainActor func testLossDuringLongVoiceNoteStopsAllLaterBodyChunks() async throws {
        let bus = RoomBus()
        let peer = LinkTestService()
        peer.handle = { [weak peer] request in
            guard let peer else { return }
            if request.path == "/chat/subscribe" {
                try peer.send(request.stream, status: 200)
            } else if request.kind == 4 {
                bus.presenceAllowed = false
                bus.presenceAllowed = true
            }
        }
        let api = LinkChatClient(mux: peer.mux, node: "test")
        let item = LinkAttachment(file: "voice_note.wav", mime: "audio/wav", bytes: Data(count: 80_000))
        let post = LinkPost(destination: .main, text: "", attachment: item)
        do {
            _ = try await api.post(post, creating: false, authorized: bus.chatPermission())
            XCTFail()
        } catch LinkFailure.uncertain {}
        XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
        XCTAssertEqual(peer.seen.filter { $0.kind == 4 }.map { $0.body.count }, [16_384])
        XCTAssertFalse(peer.seen.contains { $0.kind == 4 && $0.closed })
        peer.mux.close()
    }

    @MainActor func testWakeQuestionCannotLeaveQueueAfterPriorPermissionIsLost() async throws {
        for interruption in ["mute", "muteAndRestore", "manualRest", "owner", "phone", "cancel"] {
            let bus = RoomBus()
            bus.link.owner = "room"
            bus.link.vaultAccess = .ready
            bus.link.status = .ready
            bus.link.sending = true
            bus.update(RoomConditions(foreground: true, autoRest: true, linked: true, ready: true, owner: "room"))
            let presence = try bus.chatPermission()
            let revision = bus.wakeRequestRevision
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let blocker = try await peer.mux.open(LinkRequest("/hold"), duplex: true)
            let api = LinkChatClient(mux: peer.mux, node: "test")
            let subscribed = expectation(description: "Waiting for response headers")
            var subscription: UInt64 = 0
            peer.handle = { [weak peer] request in
                if request.path == "/chat/subscribe" {
                    subscription = request.stream
                    subscribed.fulfill()
                } else if request.path == "/chat/stream" {
                    XCTFail("An invalidated wake request reached the service")
                    try peer?.send(request.stream, status: 403, end: true)
                }
            }
            var queued = false
            var pending: Task<Void, Error>?
            let job = Task { @MainActor in
                let post = LinkPost(destination: .main, text: "Question")
                _ = try await api.post(post, creating: false, authorized: {
                    presence() && bus.link.verifiedMediaOwner == "room"
                }, uploadAllowed: {
                    pending?.isCancelled == false && bus.wakeRequestRevision == revision &&
                        bus.conditions.permitsConversation(existing: false)
                }, beforePost: { queued = true })
            }
            pending = job
            await fulfillment(of: [subscribed], timeout: 2)
            try await blocker.write(Data([1]), revalidate: {
                do { try peer.send(subscription, status: 200) }
                catch { XCTFail("Synthetic subscription failed"); return false }
                let limit = ContinuousClock.now.advanced(by: .seconds(2))
                while !queued && ContinuousClock.now < limit { await Task.yield() }
                XCTAssertTrue(queued)
                switch interruption {
                case "mute": bus.conditions.muted = true
                case "muteAndRestore":
                    bus.conditions.muted = true
                    bus.conditions.muted = false
                    XCTAssertTrue(bus.conditions.permitsConversation(existing: false))
                    XCTAssertNotEqual(bus.wakeRequestRevision, revision)
                case "manualRest": bus.conditions.manualRest = true
                case "owner": bus.link.vaultAccess = .locked
                case "phone":
                    bus.presenceAllowed = false
                    bus.presenceAllowed = true
                default: job.cancel()
                }
                return true
            })
            do { try await job.value; XCTFail(interruption) } catch {}
            pending = nil
            XCTAssertFalse(peer.seen.contains { $0.path == "/chat/stream" })
        }
    }

    @MainActor func testWakeTextRequiresTheOriginalOwnerButNotAnOpenMicAfterUpload() async throws {
        for removed in [false, true] {
            let bus = RoomBus()
            bus.link.owner = "original"
            bus.link.vaultAccess = .ready
            bus.link.status = .ready
            bus.update(RoomConditions(foreground: true, autoRest: true, linked: true, ready: true, owner: "original"))
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let api = LinkChatClient(mux: peer.mux, node: "test")
            let question = "What is the weather?"
            let caption = try LinkWire.line(["type": "event", "event": "message.assistant",
                "payload": ["id": "answer", "parent_message_id": "owner", "content": "Reply"]])
            var stream: UInt64 = 0
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                if request.path == "/chat/subscribe" {
                    stream = request.stream
                    try peer.send(stream, status: 200)
                } else {
                    XCTAssertEqual(request.path, "/chat/stream")
                    let body = try LinkWire.object(request.body)
                    XCTAssertEqual(body["message"] as? String, question)
                    XCTAssertEqual(body["output_modality"] as? String, "text")
                    XCTAssertNil(body["items"])
                    // The entire text is already at the service.
                    bus.conditions.muted = true
                    if removed { bus.link.owner = "other" }
                    try peer.send(stream, body: caption + caption, end: true)
                    try peer.send(request.stream, status: 200,
                                  body: LinkWire.encode(["message_id": "owner"]), end: true)
                }
            }
            let permission = try bus.chatPermission()
            do {
                let (receipt, source) = try await api.post(LinkPost(destination: .main, text: question),
                    creating: false, authorized: { permission() && bus.link.verifiedMediaOwner == "original" },
                    uploadAllowed: { bus.conditions.permitsConversation(existing: false) })
                XCTAssertFalse(removed)
                let turn = LinkTurn(room: .main, receipt: receipt)
                let result = try await api.replies(turn, stream: XCTUnwrap(source)) { _ in }
                XCTAssertEqual(result.rows.map { $0.text }, ["Reply"])
            } catch LinkFailure.uncertain { XCTAssertTrue(removed) }
            XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
        }
    }

    @MainActor private func makeRoom() -> RoomBus {
        let bus = RoomBus()
        bus.link.owner = "original"
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: "original"))
        return bus
    }

    @MainActor private func presentation(_ source: RoomBus?) throws -> LinkChatPresentation {
        let bus = try XCTUnwrap(source)
        return try LinkChatPresentation(bus, destination: .main, permission: bus.chatPermission())
    }

    @MainActor func testAcknowledgedTurnCannotKeepADismissedRoomAliveOrSpeakAfterReentry() async throws {
        enum Interruption: CaseIterable { case afterReceipt, downloading, fallback, sameName, presence, none }
        for interruption in Interruption.allCases {
            let peer = LinkTestService()
            defer { peer.mux.close() }
            var source: RoomBus? = makeRoom()
            // Observe the original instance even if the presentation loses
            // access while its room is still owned by this test.
            let original = { [weak source] in source }
            var output = [String]()
            source?.linkAudio.spokenReply = { _, text in output.append(text) }
            let view = try presentation(source)
            XCTAssertTrue(view.canSpeak)
            let client = LinkChatClient(mux: peer.mux, node: "device")
            var subscription: UInt64 = 0
            let transcript = try LinkWire.line(["type": "event", "event": "message.assistant",
                "payload": ["id": "reply", "parent_message_id": "me", "content": "Visible answer"]])
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                switch request.path {
                case "/chat/subscribe":
                    subscription = request.stream
                    try peer.send(request.stream, status: 200)
                case "/chat/stream":
                    try peer.send(request.stream, status: 200,
                                  body: LinkWire.encode(["message_id": "me"]), end: true)
                case "/api/voice/tts-stream?message_id=reply":
                    switch interruption {
                    case .afterReceipt:
                        XCTFail("A closed room requested speech")
                    case .downloading, .fallback:
                        XCTAssertTrue(view.canSpeak)
                        XCTAssertTrue(view.current === original())
                        source = nil
                        XCTAssertNil(original())
                    case .sameName:
                        source?.link.selectionID = UUID()
                        source?.link.selectionID = nil
                    case .presence:
                        source?.presenceAllowed = false
                        source?.presenceAllowed = true
                    case .none: break
                    }
                    try peer.send(request.stream, status: interruption == .fallback ? 503 : 200,
                                  body: Data([1]), end: true)
                default: XCTFail("Unexpected request")
                }
            }
            let post = LinkPost(destination: .main, text: "A voice turn", voice: true)
            let (receipt, channel) = try await client.post(post, creating: false, authorized: { view.current != nil })
            XCTAssertEqual(receipt.user, "me")
            XCTAssertEqual(original()?.link.verifiedMediaOwner, "original")
            XCTAssertTrue(view.current === original())
            if interruption == .afterReceipt {
                source = nil
                XCTAssertNil(original())
            }
            try peer.send(subscription, body: transcript, end: true)
            let turn = LinkTurn(room: .main, receipt: receipt)
            let reply = try await client.replies(turn, stream: XCTUnwrap(channel)) { _ in
                if interruption == .afterReceipt { XCTAssertNil(view.current) }
            }
            XCTAssertEqual(reply.rows.map(\.text), ["Visible answer"])
            await view.speak(reply.rows, client: client, authorized: { true })
            XCTAssertEqual(output, interruption == .none ? ["Visible answer"] : [])
            XCTAssertEqual(view.canSpeak, interruption == .none)
            XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
            XCTAssertEqual(peer.seen.filter { $0.path.contains("tts-stream") }.count,
                           interruption == .afterReceipt ? 0 : 1)
            switch interruption {
            case .sameName, .presence, .none:
                XCTAssertNotNil(original(), "Revoking a turn does not require destroying its room")
            case .afterReceipt, .downloading, .fallback:
                XCTAssertNil(original())
            }
            source = nil
            XCTAssertNil(original())
            XCTAssertNil(view.current)
        }
    }

    @MainActor func testPresenceLossDuringGreetingApprovalDoesNotSendOrBlockLocalSelection() async throws {
        let bus = RoomBus()
        let peer = LinkTestService()
        peer.handle = { _ in XCTFail(); throw LinkFailure.refused }
        let api = LinkChatClient(mux: peer.mux, node: "test")
        var list = LinkChatBook()
        let side = try list.proposed("Local")
        try list.insert(side, select: false)
        var saved = try JSONEncoder().encode(list)
        let routes = LinkChatStorage(read: { saved }, write: { saved = $0 })
        routes.load()
        let permission = try bus.chatPermission()
        do {
            try await routes.create("Other", select: true, greeting: "Hello", client: api, authorized: permission) {
                _, _ in
                bus.presenceAllowed = false
                return true
            }
            XCTFail()
        } catch {}
        XCTAssertTrue(peer.seen.isEmpty)
        XCTAssertFalse(routes.creating)
        try routes.choose(side.name)
        XCTAssertEqual(try routes.active(), side)
        XCTAssertTrue(try routes.claimDeviceChat(UUID()))
        XCTAssertFalse(bus.chatAllowed)
        peer.mux.close()
    }
}
#endif
