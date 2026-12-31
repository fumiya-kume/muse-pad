#if os(iOS) && DEBUG
import Foundation
import XCTest
@testable import MusePad

/// The application installs the commands and owns the destination book.
/// Only the service connection, account bytes and local files are synthetic.
@MainActor private final class ChatCommandHost: LinkChatHost {
    private final class Memory {
        var data: Data
        var rejectWrite = false
        var writable = true
        init(_ book: LinkChatBook) throws { data = try JSONEncoder().encode(book) }
    }

    let room = RoomBus()
    let peer = LinkTestService()
    let chats: LinkChats
    let pairing: String
    let authority: LinkAuthority?
    private let memory: Memory

    var bus: RoomBus? { room }
    var scope: String? { room.link.owner }
    var registered: LinkMultiplexer? {
        guard room.link.verifiedMediaOwner != nil, room.link.status == .ready, !peer.mux.closed else { return nil }
        return peer.mux
    }
    var book: LinkChatBook { LinkChatBook.restore(memory.data) }
    var posts: [LinkTestService.Request] { peer.seen.filter { $0.path == "/chat/stream" } }

    init() throws {
        var account = try LinkAccount(provision: ["ssid": "", "password": "", "token_type": "device",
            "access_token": UUID().uuidString, "refresh_token": UUID().uuidString], node: LinkIdentity().node)
        account.boundVM = "room"
        let owner = try LinkOwnerStore.scope(account)
        pairing = owner
        let entry = LinkVault.Entry(installation: UUID(), sdk: "mgst_" + LinkWire.url64(LinkWire.randomBytes(32)),
                                    account: account)
        authority = LinkAuthority(entry: entry, api: LinkAPI { _ in
            XCTFail("The registered operations must use the current connection")
            throw LinkFailure.closed
        }) { _ in XCTFail("No credential writes") }
        var initial = LinkChatBook()
        for name in ["Zulu", "Alpha"] { try initial.insert(initial.proposed(name), select: false) }
        let file = try Memory(initial)
        memory = file
        chats = LinkChats(openStorage: { requested in
            XCTAssertEqual(requested, owner)
            return LinkChatStorage(read: { file.data }, write: { bytes in
                if file.rejectWrite { throw LinkFailure.storage }
                file.data = bytes
            }, writable: { file.writable })
        })
        room.link.owner = owner
        room.link.vaultAccess = .ready
        room.link.status = .ready
        chats.install(self, bus: room)
        chats.load(scope: owner, newPairing: false)
        room.update(RoomConditions(foreground: true, linked: true, ready: true, owner: owner))
    }

    func corrupt() {
        memory.data = Data([0xff])
        chats.load(scope: pairing, newPairing: false)
    }

    func handleChat(_ frame: LinkTestService.Request, loseReceipt: Bool = false, diskFull: Bool = false,
                    readOnly: Bool = false) throws {
        guard frame.kind == 2 else { return }
        if frame.path == "/chat/subscribe" {
            try peer.send(frame.stream, status: 200)
            return
        }
        XCTAssertEqual(frame.path, "/chat/stream")
        let body = try LinkWire.object(frame.body)
        let thread = try XCTUnwrap(body["session_id"] as? String)
        XCTAssertNotNil(UUID(uuidString: thread))
        XCTAssertFalse(book.all.contains { $0.thread == thread })
        XCTAssertEqual(body["device_id"] as? String, authority?.entry.account?.node)
        XCTAssertEqual(body["message"] as? String, room.link.greeting)
        XCTAssertEqual(body["output_modality"] as? String, "text")
        if loseReceipt { try peer.reset(frame.stream); return }
        memory.rejectWrite = diskFull
        memory.writable = !readOnly
        let receipt: LinkObject = ["message_id": UUID().uuidString, "is_thread": true, "session_id": thread]
        try peer.send(frame.stream, status: 200, body: LinkWire.encode(receipt), end: true)
    }

    func run(_ name: String, _ input: LinkObject = [:]) async throws -> LinkObject {
        let command = try XCTUnwrap(room.commands[name])
        XCTAssertTrue(LinkCommands.accepts(command, args: input))
        return try await command.run(input)
    }

    func expect(_ code: String, _ name: String, _ input: LinkObject = [:], line: UInt = #line) async {
        do {
            _ = try await run(name, input)
            XCTFail("Unexpected success for \(name)", line: line)
        } catch {
            XCTAssertEqual((error as? RoomFailure)?.reason, code, name, line: line)
        }
    }
}

final class LinkChatCommandTests: XCTestCase {
    @MainActor func testFourRegisteredOperationsRoundTripThroughControlAndOnlyApprovedGreetingsPost() async throws {
        let host = try ChatCommandHost()
        let control = LinkControl(commands: host.room.commands)
        let accountNode = try XCTUnwrap(host.authority?.entry.account?.node)
        var registeredNode: String?
        var reviews = [String]()
        host.room.confirmChat = { [weak host] label, message in
            guard let host else { return false }
            XCTAssertEqual(message, host.room.link.greeting)
            XCTAssertFalse(message.isEmpty)
            XCTAssertTrue(host.room.link.chatCreating)
            XCTAssertEqual(host.posts.count, reviews.filter { $0 != "Decline" }.count)
            reviews.append(label)
            return label != "Decline"
        }
        typealias Step = (name: String, input: LinkObject, next: String, error: String?)
        let steps: [Step] = [
            ("chat.current", [:], "Main", nil),
            ("chat.list", [:], "Main", nil),
            ("chat.switch", ["name": "Zulu"], "Zulu", nil),
            ("chat.switch", ["name": ""], "Zulu", "invalid_name"),
            ("chat.switch", ["name": NSNull()], "Zulu", "invalid_name"),
            ("chat.switch", ["name": "Missing"], "Zulu", "unknown_chat"),
            ("chat.create", ["name": "Skip", "select": true], "Zulu", "confirmation_required"),
            ("chat.create", ["name": "Skip", "confirmed": false, "select": true], "Zulu", "confirmation_required"),
            ("chat.create", ["name": "Skip", "confirmed": 1, "select": true], "Zulu", "confirmation_required"),
            ("chat.create", ["name": "   ", "confirmed": true, "select": true], "Zulu", "invalid_name"),
            ("chat.create", ["name": "Alpha", "confirmed": true, "select": true], "Zulu", "duplicate_chat"),
            ("chat.create", ["name": "Decline", "confirmed": true, "select": true], "Zulu", "confirmation_required"),
            ("chat.create", ["name": "  Notes  ", "confirmed": true, "select": false], "Zulu", nil),
            ("chat.create", ["name": "Garden", "confirmed": true, "select": true], "Garden", nil),
            ("chat.list", [:], "Garden", nil),
            ("chat.switch", ["name": "Main Chat"], "Main", nil)
        ]
        let invocations = try steps.enumerated().map { index, step in
            try LinkRecords.encode(["method": "link.invoke", "id": String(index),
                                    "command": step.name, "params": step.input])
        }
        var received = 0
        host.peer.handle = { [weak host] frame in
            guard let host else { return }
            if frame.kind == 2, frame.path != "/api/gadget/control" {
                XCTAssertNotNil(registeredNode)
                XCTAssertTrue(["Notes", "Garden"].contains(reviews.last ?? ""))
                try host.handleChat(frame)
                return
            }
            guard frame.kind == 4 else { return }
            var decoder = LinkRecords()
            let record = try XCTUnwrap(decoder.read(frame.body).first)
            if record["method"] as? String == "link.register" {
                let params = try XCTUnwrap(record["params"] as? LinkObject)
                XCTAssertNil(registeredNode)
                registeredNode = try XCTUnwrap(params["node_id"] as? String)
                XCTAssertEqual(registeredNode, accountNode)
                let menu = try XCTUnwrap(params["commands_v2"] as? [String: LinkObject])
                XCTAssertEqual(Set(menu.keys), ["chat.current", "chat.list", "chat.switch", "chat.create"])
                for (name, item) in menu {
                    let fields = try XCTUnwrap(item["required"] as? [String: LinkObject])
                    var expected = [String: String]()
                    if ["chat.switch", "chat.create"].contains(name) { expected["name"] = "string" }
                    if name == "chat.create" { expected["confirmed"] = "boolean"; expected["select"] = "boolean" }
                    XCTAssertEqual(fields.compactMapValues { $0["type"] as? String }, expected)
                }
                let id = try XCTUnwrap(record["id"] as? String)
                let ready = try LinkRecords.encode(["id": id, "ok": true])
                try host.peer.send(frame.stream, status: 200, body: ready + invocations[0])
                return
            }
            XCTAssertEqual(record["method"] as? String, "link.result")
            guard received < steps.count else { return XCTFail("Duplicate result") }
            let step = steps[received]
            XCTAssertEqual(record["id"] as? String, String(received))
            XCTAssertEqual(LinkWire.bool(record["ok"]), step.error == nil)
            XCTAssertEqual(record["error"] as? String, step.error)
            if step.error != nil { XCTAssertNil(record["payload"]) }
            else {
                let payload = try XCTUnwrap(record["payload"] as? LinkObject)
                XCTAssertEqual(payload["next"] as? String, step.next)
                XCTAssertTrue(payload["active"] is NSNull)
                if step.name == "chat.list" {
                    let names = step.next == "Main" ? ["Main", "Zulu", "Alpha"] : ["Main", "Zulu", "Alpha", "Notes", "Garden"]
                    XCTAssertEqual(payload["names"] as? [String], names)
                } else { XCTAssertNil(payload["names"]) }
            }
            XCTAssertEqual(try host.book.active().name, step.next)
            received += 1
            if received == steps.count {
                try host.peer.send(frame.stream, body: LinkRecords.encode(["event": "node.unpaired"]))
            } else {
                let call = invocations[received]
                // A duplicate wire ID cannot launch another review or post.
                try host.peer.send(frame.stream, body: call + call)
            }
        }
        let timeout = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            XCTFail("No result for chat step \(received)")
            control.stop()
        }
        defer { timeout.cancel(); host.peer.mux.close() }
        do { try await control.run(host.peer.mux, node: accountNode); XCTFail("Expected simulated removal") }
        catch LinkFailure.revoked {}
        XCTAssertEqual(received, steps.count)
        XCTAssertEqual(reviews, ["Decline", "Notes", "Garden"])
        let announced = try XCTUnwrap(registeredNode)
        let sent = try host.posts.map { frame in
            let payload = try LinkWire.object(frame.body)
            XCTAssertEqual(payload["device_id"] as? String, announced)
            return try XCTUnwrap(payload["session_id"] as? String)
        }
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(Set(sent).count, 2)
        XCTAssertEqual(host.book.rooms.suffix(2).compactMap(\.thread), sent)
        let subscriptions = try host.peer.seen.filter { $0.path == "/chat/subscribe" }.map { frame in
            let payload = try LinkWire.object(frame.body)
            return try XCTUnwrap(payload["session_id"] as? String)
        }
        XCTAssertEqual(subscriptions, sent)
    }

    @MainActor func testHiddenTelephoneCallBlocksBothSettingsActionsWithoutReportingStorageFailure() async throws {
        for direct in [true, false] {
            let host = try ChatCommandHost()
            defer { host.peer.mux.close() }
            let room = host.room
            room.update(RoomConditions(foreground: true, modal: true, authorized: true,
                                       phoneBusy: !direct, linked: true, ready: true, owner: host.pairing))
            room.phoneBusy = direct
            XCTAssertTrue(room.chatAllowed)
            XCTAssertFalse(room.phoneCardVisible)
            let next = try XCTUnwrap(host.book.rooms.first)
            let choose = try XCTUnwrap(room.switchDestination)
            let review = try XCTUnwrap(room.reviewChat)
            do {
                try await choose(next)
                XCTFail("A hidden telephone call must still block a change")
            } catch {
                XCTAssertEqual(LinkChatIssue.classify(error, state: room.link.chatStorage), .busy)
            }
            XCTAssertThrowsError(try review("Later", true)) { error in
                XCTAssertEqual(LinkChatIssue.classify(error, state: room.link.chatStorage), .busy)
            }
            XCTAssertFalse(room.link.chatCreating)
            XCTAssertEqual(try host.book.active(), .main)
            XCTAssertTrue(host.peer.seen.isEmpty)
        }
    }

    @MainActor func testBriefPhoneInterruptionCannotReviveAReviewedGreeting() async throws {
        for direct in [true, false] {
            let host = try ChatCommandHost()
            defer { host.peer.mux.close() }
            let room = host.room
            let sheet = RoomConditions(foreground: true, modal: true, authorized: true,
                                       linked: true, ready: true, owner: host.pairing)
            room.update(sheet)
            let review = try XCTUnwrap(room.reviewChat)
            let approve = try XCTUnwrap(room.approveChat)
            let earlier = try review("Earlier", true)
            host.peer.handle = { _ in throw LinkFailure.refused }
            if direct {
                room.phoneBusy = true
                room.phoneBusy = false
            } else {
                var busy = sheet
                busy.phoneBusy = true
                room.update(busy)
                room.update(sheet)
            }
            do {
                try await approve(earlier)
                XCTFail("The old approval must not survive a phone call")
            } catch {}
            XCTAssertTrue(host.peer.seen.isEmpty)
            XCTAssertEqual(try host.book.active(), .main)
            XCTAssertFalse(room.link.chatCreating)
            let replacement = try review("Earlier", true)
            XCTAssertNotEqual(earlier.id, replacement.id)
            room.cancelChat(replacement)
        }
    }

    @MainActor func testLocalSelectionDuringMuseVoiceKeepsTheCurrentChatEvenWhileOffline() async throws {
        let host = try ChatCommandHost()
        defer { host.peer.mux.close() }
        let room = host.room
        let current = try XCTUnwrap(host.book.rooms.first)
        let next = try XCTUnwrap(host.book.rooms.last)
        room.link.activeChat = current.name
        room.link.activeChatID = current.id
        room.lineDestination = current.name
        room.lines = [RoomLine(id: "caption", speaker: .muse, text: "Current conversation")]
        room.link.status = .offline
        room.update(RoomConditions(foreground: true, modal: true, preserveCall: true,
                                   holdInput: true, pendingDecision: true, authorized: true,
                                   linked: true, inCall: true, owner: host.pairing))
        let choose = try XCTUnwrap(room.switchDestination)
        try await choose(next)
        XCTAssertEqual(room.link.activeChatID, current.id)
        XCTAssertEqual(room.link.selectionID, next.id)
        XCTAssertEqual(try host.book.active(), next)
        XCTAssertEqual(room.priorLines(in: current.name).map(\.id), ["caption"])
        XCTAssertTrue(host.peer.seen.isEmpty)
    }

    @MainActor func testRemoteChoiceKeepsTheActiveCallAndOnlyLocalSettingsCanSwitchOffline() async throws {
        let host = try ChatCommandHost()
        defer { host.peer.mux.close() }
        let room = host.room
        let current = try XCTUnwrap(host.book.rooms.first)
        let next = try XCTUnwrap(host.book.rooms.last)
        room.link.activeChat = current.name
        room.link.activeChatID = current.id
        room.lineDestination = current.name
        room.lines = [RoomLine(id: "caption", speaker: .muse, text: "Existing call")]
        for method in ["chat.switch", "chat.current", "chat.list"] {
            let reply = try await host.run(method, method == "chat.switch" ? ["name": next.name] : [:])
            XCTAssertEqual(reply["active"] as? String, current.name)
            XCTAssertEqual(reply["next"] as? String, next.name)
            XCTAssertEqual(room.link.activeChatID, current.id)
            XCTAssertEqual(room.link.selectionID, next.id)
            XCTAssertEqual(room.priorLines(in: current.name).map(\.id), ["caption"])
            XCTAssertTrue(room.priorLines(in: next.name).isEmpty)
        }
        room.link.activeChat = nil
        room.link.activeChatID = nil
        room.reconcileChatLines()
        XCTAssertTrue(room.lines.isEmpty)
        host.chats.disconnected()
        room.link.status = .offline
        room.update(RoomConditions(foreground: true, modal: true, authorized: true, linked: true, owner: host.pairing))
        await host.expect("disconnected", "chat.switch", ["name": current.name])
        await host.expect("disconnected", "chat.create", ["name": "New", "select": true, "confirmed": true])
        XCTAssertEqual(try host.book.active(), next)
        let choose = try XCTUnwrap(room.switchDestination)
        try await choose(current)
        XCTAssertEqual(try host.book.active(), current)
        XCTAssertEqual(room.link.selectionID, current.id)
        room.link.status = .ready
        room.update(RoomConditions(foreground: true, linked: true, ready: true, owner: host.pairing))
        host.chats.load(scope: host.pairing, newPairing: false)
        let restored = try await host.run("chat.current")
        XCTAssertTrue(restored["active"] is NSNull)
        XCTAssertEqual(restored["next"] as? String, current.name)
        XCTAssertTrue(host.peer.seen.isEmpty)
    }

    @MainActor func testApprovedRepairPublishesGenerationForBothDeviceSendersWithoutMovingCaptions() async throws {
        let host = try ChatCommandHost()
        defer { host.peer.mux.close() }
        let room = host.room
        room.update(RoomConditions(foreground: true, modal: true, authorized: true,
                                   linked: true, ready: true, owner: host.pairing))
        room.authorizeOwner = { true }
        XCTAssertNil(room.link.deviceChatGeneration)
        host.corrupt()
        let review = try XCTUnwrap(room.reviewChatRepair)
        let repair = try XCTUnwrap(room.repairChats)
        let declined = try await review()
        room.cancelChatRepair()
        XCTAssertThrowsError(try repair(declined, true))
        XCTAssertNil(room.link.deviceChatGeneration)
        XCTAssertEqual(room.link.chatStorage, .damaged)
        let allowed = try await review()
        try repair(allowed, true)
        let generation = try XCTUnwrap(room.link.deviceChatGeneration)
        XCTAssertEqual(host.book.deviceChatGeneration, generation)
        XCTAssertEqual(room.link.chatStorage, .ready)
        host.chats.load(scope: host.pairing, newPairing: false)
        XCTAssertEqual(room.link.deviceChatGeneration, generation)
        XCTAssertTrue(host.peer.seen.isEmpty)

        room.confirmChat = { _, _ in true }
        host.peer.handle = { [weak host] request in try host?.handleChat(request) }
        _ = try await host.run("chat.create", ["name": "Next", "confirmed": true, "select": true])
        let selected = try host.book.active()
        XCTAssertNotNil(selected.id)
        room.link.activeChat = LinkDestination.main.name
        room.lineDestination = LinkDestination.main.name
        room.lines = [RoomLine(id: "kept", speaker: .muse, text: "Caption")]
        let revision = room.shortcutDestinationRevision
        let notice = UUID(), update = UUID()
        let ids = Set([notice, update].map { $0.uuidString.lowercased() })
        var accepted = Set<String>()
        host.peer.handle = { [weak host] frame in
            guard let host, frame.kind == 2 else { return }
            let id = try XCTUnwrap(LinkWire.object(frame.body)["session_id"] as? String)
            XCTAssertTrue(ids.contains(id))
            if frame.path == "/chat/subscribe" {
                let known = accepted.contains(id)
                try host.peer.send(frame.stream, status: known ? 200 : 404, end: !known)
            } else {
                XCTAssertEqual(frame.path, "/chat/stream")
                XCTAssertTrue(accepted.insert(id).inserted)
                let reply: LinkObject = ["session_id": id, "is_thread": true, "message_id": UUID().uuidString]
                try host.peer.send(frame.stream, status: 200, body: LinkWire.encode(reply), end: true)
            }
        }
        let schedule = try XCTUnwrap(room.postDevice)
        let version = try XCTUnwrap(room.postUpdate)
        try await schedule("Schedule", notice, { true }, {})
        try await version("Version", update, { true }, {})
        XCTAssertEqual(accepted, ids)
        XCTAssertEqual(host.posts.count, 3)
        XCTAssertEqual(room.link.deviceChatGeneration, generation)
        XCTAssertEqual(room.shortcutDestinationRevision, revision)
        XCTAssertEqual(room.priorLines(in: LinkDestination.main.name).map(\.id), ["kept"])
        XCTAssertEqual(room.link.activeChat, LinkDestination.main.name)
        XCTAssertEqual(room.link.verifiedChatSelection, selected)
        XCTAssertEqual(host.book.all, [.main, selected])
        XCTAssertFalse(try host.book.needsDeviceChat(notice))
        XCTAssertFalse(try host.book.needsDeviceChat(update))
    }

    @MainActor func testRegisteredCommandsDistinguishInvalidRegistrationVMAndCorruptDestinations() async throws {
        let host = try ChatCommandHost()
        defer { host.peer.mux.close() }
        host.room.confirmChat = { _, _ in XCTFail("Invalid destination must not prompt"); return false }
        let calls: [(String, LinkObject)] = [
            ("chat.current", [:]), ("chat.list", [:]),
            ("chat.switch", ["name": "Zulu"]),
            ("chat.create", ["name": "New", "confirmed": true, "select": true])
        ]
        host.room.link.owner = nil
        host.room.link.status = .unpaired
        for (method, input) in calls { await host.expect("unpaired", method, input) }
        host.room.link.owner = "different"
        host.room.link.status = .ready
        for (method, input) in calls { await host.expect("vm_changed", method, input) }
        host.room.link.owner = host.pairing
        host.room.link.status = .offline
        for (method, input) in calls { await host.expect("disconnected", method, input) }
        XCTAssertEqual(try host.book.active(), .main)
        host.room.link.status = .ready
        host.corrupt()
        XCTAssertTrue(host.room.link.chatStorage.canRepair)
        for (method, input) in calls { await host.expect("invalid_chats", method, input) }
        XCTAssertTrue(host.peer.seen.isEmpty)
    }

    @MainActor func testRemoteFirstPostLosingItsConnectionLeavesAdviceOnlyForTheApprovingRegistration() async throws {
        enum Event: CaseIterable { case beforePost, refused, disconnected, protected, replaced }
        for event in Event.allCases {
            let host = try ChatCommandHost()
            defer { host.peer.mux.close() }
            let bus = host.room
            _ = try await host.run("chat.switch", ["name": "Alpha"])
            let previous = try host.book.active()
            var messages = [String]()
            bus.notify = { messages.append($0) }
            bus.confirmChat = { label, _ in label == "Test destination" }
            host.peer.handle = { [weak host] frame in
                guard let host, frame.kind == 2 else { return }
                if frame.path == "/chat/subscribe" {
                    if event == .beforePost { host.peer.mux.close() }
                    else { try host.peer.send(frame.stream, status: 200) }
                    return
                }
                XCTAssertEqual(frame.path, "/chat/stream")
                if event == .refused {
                    try host.peer.send(frame.stream, status: 403, end: true)
                    return
                }
                host.chats.disconnected()
                bus.link.status = .offline
                if event == .protected { bus.link.vaultAccess = .locked }
                if event == .replaced { bus.link.owner = "another-registration" }
                host.peer.mux.close()
            }
            let input: LinkObject = ["name": "Test destination", "confirmed": true, "select": true]
            await host.expect(event == .beforePost ? "disconnected" : "create_unconfirmed", "chat.create", input)
            XCTAssertEqual(host.posts.count, event == .beforePost ? 0 : 1)
            XCTAssertEqual(try host.book.active(), previous)
            XCTAssertFalse(host.book.rooms.contains { $0.name == "Test destination" })
            XCTAssertNil(ChatCreationNotice.current(in: bus))
            let expected = event == .disconnected || event == .protected
            XCTAssertEqual(bus.link.chatCreationNotice != nil, expected)
            XCTAssertEqual(messages.count, event == .disconnected ? 1 : 0)
            bus.update(RoomConditions(foreground: true, modal: true, authorized: true, linked: true, owner: bus.link.owner))
            if event == .protected {
                XCTAssertNil(ChatCreationNotice.current(in: bus))
                bus.link.vaultAccess = .ready
            }
            guard expected else {
                XCTAssertNil(ChatCreationNotice.current(in: bus))
                continue
            }
            let notice = try XCTUnwrap(ChatCreationNotice.current(in: bus))
            XCTAssertFalse(notice.message().contains("Test destination"))
            if event == .disconnected { XCTAssertEqual(messages, [notice.message()]) }
            bus.link.owner = "replacement"
            XCTAssertNil(ChatCreationNotice.current(in: bus))
        }
    }

    @MainActor func testRegisteredCreationRetiresPermissionAndDistinguishesLostReceiptFromSaveFailure() async throws {
        enum Event: String, CaseIterable {
            case decline, phoneRoundTrip, disconnect, receiptLost, saveFailed, readOnly, revokedAfterPost
        }
        let create: LinkObject = ["name": "Calendar", "select": true, "confirmed": true]
        for event in Event.allCases {
            let host = try ChatCommandHost()
            defer { host.peer.mux.close() }
            _ = try await host.run("chat.switch", ["name": "Alpha"])
            let original = try host.book.active()
            var prompts = 0
            host.room.confirmChat = { [weak host] label, greeting in
                guard let host else { return false }
                prompts += 1
                guard prompts == 1 else { XCTFail("Concurrent creation reached a second review"); return false }
                XCTAssertEqual(label, "Calendar")
                XCTAssertEqual(greeting, host.room.link.greeting)
                await host.expect("busy", "chat.switch", ["name": "Zulu"])
                await host.expect("busy", "chat.create", create)
                XCTAssertTrue(host.peer.seen.isEmpty, "No subscription or post before local approval")
                switch event {
                case .decline: return false
                case .phoneRoundTrip:
                    host.room.presenceAllowed = false
                    host.room.presenceAllowed = true
                case .disconnect:
                    host.chats.disconnected()
                    host.room.link.status = .offline
                    host.room.link.status = .ready
                case .receiptLost, .saveFailed, .readOnly, .revokedAfterPost: break
                }
                return true
            }
            host.peer.handle = { [weak host] request in
                if event == .revokedAfterPost, request.path == "/chat/stream" {
                    host?.room.presenceAllowed = false
                    host?.room.presenceAllowed = true
                }
                try host?.handleChat(request, loseReceipt: event == .receiptLost, diskFull: event == .saveFailed,
                                     readOnly: event == .readOnly || event == .revokedAfterPost)
            }
            let code: String
            switch event {
            case .decline: code = "confirmation_required"
            case .phoneRoundTrip, .disconnect: code = "disconnected"
            case .receiptLost, .revokedAfterPost: code = "create_unconfirmed"
            case .saveFailed, .readOnly: code = "storage_error"
            }
            await host.expect(code, "chat.create", create)
            XCTAssertEqual(prompts, 1, event.rawValue)
            let posted = [Event.receiptLost, .saveFailed, .readOnly, .revokedAfterPost].contains(event)
            XCTAssertEqual(host.posts.count, posted ? 1 : 0, event.rawValue)
            XCTAssertEqual(host.room.link.chatCreationNotice != nil, event == .receiptLost || event == .revokedAfterPost)
            XCTAssertFalse(host.room.link.chatCreating)
            XCTAssertEqual(try host.book.active(), original)
            let list = try await host.run("chat.list")
            XCTAssertEqual(list["names"] as? [String], ["Main", "Zulu", "Alpha"])
            XCTAssertEqual(list["next"] as? String, original.name)
        }
    }

    @MainActor func testPhoneRoundTripAfterGreetingApprovalRequiresFreshReviewBeforePosting() async throws {
        for telephone in [true, false] {
            let host = try ChatCommandHost()
            defer { host.peer.mux.close() }
            let room = host.room
            room.update(RoomConditions(foreground: true, modal: true, authorized: true,
                                       linked: true, ready: true, owner: host.pairing))
            let review = try XCTUnwrap(room.reviewChat)
            let approve = try XCTUnwrap(room.approveChat)
            let first = try review("Later", true)
            host.peer.handle = { [weak host] request in
                guard let host else { return }
                if request.kind == 2, request.path == "/chat/subscribe" {
                    if telephone {
                        host.room.phoneBusy = true
                        host.room.phoneBusy = false
                    } else {
                        host.room.presenceAllowed = false
                        host.room.presenceAllowed = true
                    }
                }
                try host.handleChat(request)
            }
            do {
                try await approve(first)
                XCTFail("Reopening the gate must not release a queued first message")
            } catch {
                XCTAssertNotEqual(error as? LinkChatIssue, .unconfirmed)
            }
            XCTAssertEqual(host.peer.seen.filter { $0.kind == 2 }.map(\.path), ["/chat/subscribe"])
            XCTAssertTrue(host.posts.isEmpty)
            XCTAssertFalse(room.link.chatCreating)
            XCTAssertEqual(try host.book.active(), .main)
            XCTAssertTrue(room.chatAllowed)
            XCTAssertFalse(room.phoneBusy)
            host.peer.handle = { [weak host] request in try host?.handleChat(request) }
            let second = try review("Later", true)
            XCTAssertNotEqual(first.id, second.id)
            try await approve(second)
            XCTAssertEqual(host.posts.count, 1)
            XCTAssertEqual(try host.book.active(), second.request.room)
        }
    }
}
#endif
