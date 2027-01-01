import Foundation
import XCTest
#if os(iOS)
import Combine
import UIKit
#endif
@testable import MusePad

final class LinkTransferAccessTests: XCTestCase {
    private let path = "workspace/花.txt"

    @MainActor private func make(_ mux: LinkMultiplexer, chat: Bool, access: LinkTransferAccess,
                                 count: Int = 1) throws -> LinkTransferIntent {
        let file = try LinkTransferFile(name: "花.txt", mime: "text/plain", bytes: Data(repeating: 90, count: count))
        let target: LinkTransferIntent.Target = chat ? .chat(.main, "One message") : .workspace(path, overwrite: false)
        return try LinkTransferIntent(file: file, target: target, scope: "owner", channel: mux, access: access)
    }

    @MainActor private func deliver(_ intent: LinkTransferIntent, using mux: LinkMultiplexer) async throws {
        let target = try intent.consume(approved: true, owner: "owner", session: mux, current: .main)
        switch target {
        case .chat(let destination, _):
            let api = LinkChatClient(mux: mux, node: "unit")
            try await intent.sendChat(channel: mux) { text, item, authorized in
                let post = LinkPost(destination: destination, text: text, attachment: item)
                let (_, response) = try await api.post(post, creating: false, authorized: authorized)
                response?.stream.cancel()
            }
        case .workspace(let path, let replace):
            try await intent.upload(path, overwrite: replace, channel: mux)
        }
    }

    @MainActor func testReturningToValidStateCannotReuseReviewOrStartANewTransferWithoutConsent() async throws {
        for chat in [true, false] {
            let peer = LinkTestService()
            peer.handle = { _ in XCTFail("No approved write"); throw LinkFailure.refused }
            var live = true
            let access = LinkTransferAccess { live }
            let intent = try make(peer.mux, chat: chat, access: access)
            live = false
            XCTAssertFalse(access.permits())
            live = true
            XCTAssertFalse(access.permits())
            do { try await deliver(intent, using: peer.mux); XCTFail() } catch LinkFailure.refused {}
            do { try await deliver(intent, using: peer.mux); XCTFail() } catch LinkFailure.refused {}
            let next = try make(peer.mux, chat: chat, access: LinkTransferAccess { true })
            next.revoke()
            do { try await deliver(next, using: peer.mux); XCTFail() } catch LinkFailure.refused {}
            XCTAssertTrue(peer.seen.isEmpty)
            peer.mux.close()
        }
    }

    @MainActor func testRevocationAfterConsumptionPreventsBothRoutesBeforeFirstWrite() async throws {
        for chat in [true, false] {
            let peer = LinkTestService()
            let access = LinkTransferAccess { true }
            let intent = try make(peer.mux, chat: chat, access: access)
            _ = try intent.consume(approved: true, owner: "owner", session: peer.mux, current: .main)
            access.invalidate()
            do {
                if chat {
                    try await intent.sendChat(channel: peer.mux) { _, _, _ in XCTFail() }
                } else {
                    try await intent.upload(path, overwrite: false, channel: peer.mux)
                }
                XCTFail()
            } catch LinkFailure.refused {}
            XCTAssertTrue(peer.seen.isEmpty)
            XCTAssertThrowsError(try intent.consume(approved: true, owner: "owner", session: peer.mux, current: .main))
            peer.mux.close()
        }
    }

    @MainActor func testInterruptedChunkedUploadStopsBothPostBodiesAndNeverRetries() async throws {
        for chat in [true, false] {
            let peer = LinkTestService()
            let access = LinkTransferAccess { true }
            let intent = try make(peer.mux, chat: chat, access: access, count: 95_000)
            peer.handle = { [weak peer] request in
                guard let peer else { return }
                if request.path == "/chat/subscribe" { try peer.send(request.stream, status: 200) }
                else if request.kind == 4 {
                    access.invalidate()
                    if request.closed { try peer.send(request.stream, status: 403, end: true) }
                }
            }
            do { try await deliver(intent, using: peer.mux); XCTFail() } catch LinkFailure.uncertain {}
            do { try await deliver(intent, using: peer.mux); XCTFail() } catch LinkFailure.refused {}
            let requests = peer.seen.filter { $0.kind == 2 }
            let chunks = peer.seen.filter { $0.kind == 4 }
            XCTAssertEqual(requests.map(\.path), chat ? ["/chat/subscribe", "/chat/stream"] : ["/fs/upload"])
            XCTAssertEqual(chunks.map { $0.body.count }, [16_384])
            XCTAssertFalse(chunks.contains { $0.closed })
            peer.mux.close()
        }
    }

    @MainActor func testWorkspaceRevocationBetweenTwoTransportFragmentsStopsTheTail() async throws {
        let access = LinkTransferAccess { true }
        var pieces = 0
        let mux = LinkMultiplexer(authorizedSink: { envelope, authorized in
            let check = try XCTUnwrap(authorized)
            try await LinkAssemblies.sendPieces(envelope, authorized: check) { packet in
                let fragment = try LinkProto(packet)
                XCTAssertEqual(try fragment.integer(3), 2)
                pieces += 1
                access.invalidate()
            }
            XCTFail("Neither a complete envelope nor its tail may pass")
            throw LinkFailure.closed
        })
        // Build a single HTTP post just below the body-chunk threshold and
        // above the transport fragment limit once request headers are added.
        let one = try LinkPaths.upload(path, data: Data([90]), filename: "花.txt", mime: "text/plain", approved: true)
        let intent = try make(mux, chat: false, access: access, count: 65_537 - one.body.count)
        do { try await deliver(intent, using: mux); XCTFail() } catch LinkFailure.uncertain {}
        XCTAssertEqual(pieces, 1)
        XCTAssertTrue(mux.closed)
    }

    @MainActor func testLateAcknowledgementAfterInvalidationIsNeverClaimedOrReplayed() async throws {
        for chat in [true, false] {
            let peer = LinkTestService()
            let access = LinkTransferAccess { true }
            let intent = try make(peer.mux, chat: chat, access: access)
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                if request.path == "/chat/subscribe" {
                    try peer.send(request.stream, status: 200)
                } else {
                    access.invalidate()
                    let result: LinkObject = chat ? ["message_id": "receipt"] : ["ok": true]
                    try peer.send(request.stream, status: 200, body: LinkWire.encode(result), end: true)
                }
            }
            do { try await deliver(intent, using: peer.mux); XCTFail() } catch LinkFailure.uncertain {}
            do { try await deliver(intent, using: peer.mux); XCTFail() } catch LinkFailure.refused {}
            XCTAssertEqual(peer.seen.filter { $0.kind == 2 && $0.path != "/chat/subscribe" }.count, 1)
            peer.mux.close()
        }
    }

    @MainActor func testConfirmedUploadRequiresNewDecisionForEveryOperationAndExactBytes() async throws {
        for chat in [true, false] {
            let peer = LinkTestService()
            let intent = try make(peer.mux, chat: chat, access: LinkTransferAccess { true }, count: 7)
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                if request.path == "/chat/subscribe" {
                    try peer.send(request.stream, status: 200)
                } else if chat {
                    let body = try LinkWire.object(request.body)
                    let items = try XCTUnwrap(body["items"] as? [LinkObject])
                    XCTAssertEqual(items.compactMap { $0["type"] as? String }, ["text", "file"])
                    XCTAssertEqual(items.first?["text"] as? String, "One message")
                    XCTAssertEqual(items.last?["filename"] as? String, "花.txt")
                    XCTAssertEqual(items.last?["mime_type"] as? String, "text/plain")
                    let value = try XCTUnwrap(items.last?["data_base64"] as? String)
                    XCTAssertEqual(Data(base64Encoded: value), Data(repeating: 90, count: 7))
                    try peer.send(request.stream, status: 200, body: LinkWire.encode(["message_id": "ok"]), end: true)
                } else {
                    let body = String(decoding: request.body, as: UTF8.self)
                    XCTAssertTrue(body.contains("filename=\"花.txt\"\r\nContent-Type: text/plain\r\n\r\nZZZZZZZ\r\n"))
                    XCTAssertFalse(body.contains("name=\"overwrite\""))
                    try peer.send(request.stream, status: 204, end: true)
                }
            }
            try await deliver(intent, using: peer.mux)
            do { try await deliver(intent, using: peer.mux); XCTFail() } catch LinkFailure.refused {}
            XCTAssertEqual(peer.seen.filter { $0.kind == 2 && $0.path != "/chat/subscribe" }.count, 1)
            peer.mux.close()
        }
    }

    @MainActor func testSizeLimitsRemainDistinct() async throws {
        let peer = LinkTestService()
        _ = try make(peer.mux, chat: true, access: LinkTransferAccess { true }, count: 2_097_152)
        XCTAssertThrowsError(try make(peer.mux, chat: true, access: LinkTransferAccess { true }, count: 2_097_153))
        _ = try make(peer.mux, chat: false, access: LinkTransferAccess { true }, count: 33_554_432)
        XCTAssertThrowsError(try make(peer.mux, chat: false, access: LinkTransferAccess { true }, count: 33_554_433))
        XCTAssertTrue(peer.seen.isEmpty)
        peer.mux.close()
    }
}

extension LinkTransferAccessTests {
    @MainActor func testRevocationWhileWaitingBehindAnUnrelatedWriteNeverReachesTransport() async throws {
        for chat in [true, false] {
            let blocked = expectation(description: "synthetic transport blocked")
            let enqueued = expectation(description: "approved operation has started")
            var release: CheckedContinuation<Void, Never>?
            var first = true
            var sensitiveWrites = 0
            let mux = LinkMultiplexer(authorizedSink: { envelope, _ in
                if first {
                    first = false
                    await withCheckedContinuation { continuation in
                        release = continuation
                        blocked.fulfill()
                    }
                } else {
                    // Only reset frames may follow the unrelated write.
                    // Also catch a regression that omits the check entirely.
                    let outer = try LinkProto(envelope)
                    let frame = try LinkProto(outer.bytes(2))
                    if frame.fields.contains(where: { (2...4).contains($0.0) }) {
                        sensitiveWrites += 1
                        throw LinkFailure.refused
                    }
                }
            })
            let holder = Task { try await mux.open(LinkRequest("/hold")) }
            await fulfillment(of: [blocked], timeout: 2)
            var checks = 0
            let access = LinkTransferAccess {
                checks += 1
                if checks == 4 { enqueued.fulfill() }
                return true
            }
            let intent = try make(mux, chat: chat, access: access)
            let send = Task { try await deliver(intent, using: mux) }
            await fulfillment(of: [enqueued], timeout: 2)
            XCTAssertGreaterThanOrEqual(checks, 4)
            access.invalidate()
            release?.resume()
            do { try await send.value; XCTFail() } catch {}
            _ = try? await holder.value
            XCTAssertEqual(sensitiveWrites, 0)
            mux.close()
        }
    }
}

#if os(iOS)
extension LinkTransferAccessTests {
    /// Synthetic state publishers only. No room controller, keychain, file
    /// picker, provider, audio device, or application network is initialized.
    @MainActor private final class Screen {
        let bus = RoomBus()
        let lifecycle = NotificationCenter()
        @Published var foreground = true
        @Published var unlocked = true
        @Published var overlay: RoomOverlay? = .settings
        var expectedOverlay = RoomOverlay.settings

        init() {
            bus.link.owner = "owner"
            bus.link.status = .ready
            bus.link.vaultAccess = .ready
            bus.passcodeSet = true
            bus.update(RoomConditions(foreground: true, modal: true, authorized: true,
                                      linked: true, ready: true, owner: "owner"))
        }

        func approval(chat: Bool) throws -> LinkTransferAccess {
            let context = LinkTransferAccess.Settings(
                foreground: $foreground, overlay: $overlay, entry: overlay,
                destination: { [weak self] route in route == .unlock ? self?.expectedOverlay : route },
                unlocked: $unlocked, verifiedLocally: unlocked)
            let target: LinkTransferIntent.Target = chat ? .chat(.main, "One message")
                                                        : .workspace("workspace/花.txt", overwrite: false)
            return try LinkTransferAccess.review(in: bus, settings: context, owner: "owner",
                                                 target: target, notifications: lifecycle) { true }
        }
    }

    @MainActor func testHiddenPhoneCallExplainsTransferHoldEvenWhenPresenceIsAllowed() throws {
        for direct in [true, false] {
            let screen = Screen()
            let bus = screen.bus
            let old = try screen.approval(chat: true)
            XCTAssertNil(LinkTransferPhoneHelp.current(in: bus))
            if direct { bus.phoneBusy = true }
            else { bus.conditions.phoneBusy = true }
            XCTAssertFalse(bus.phoneCardVisible)
            XCTAssertTrue(bus.chatAllowed)
            XCTAssertFalse(old.permits())
            XCTAssertThrowsError(try screen.approval(chat: true))
            XCTAssertThrowsError(try screen.approval(chat: false))
            for language in CabinLanguage.allCases {
                let hold = try XCTUnwrap(LinkTransferPhoneHelp.current(in: bus, language: language))
                let ended = language.select("all calls have ended", "すべての通話が終わった", "所有通话均已结束", "所有通話均已結束")
                let manual = language.select("manually resuming audio", "手動で解除", "手动恢复音频", "手動恢復音訊")
                XCTAssertTrue(hold.contains(ended) && hold.contains(manual))
                XCTAssertFalse(hold.contains(language.select("Reconnect", "再接続", "重新连接", "重新連線")))
            }
            bus.phoneBusy = false
            bus.conditions.phoneBusy = false
            XCTAssertNil(LinkTransferPhoneHelp.current(in: bus))
            XCTAssertFalse(old.permits())
            XCTAssertTrue(try screen.approval(chat: true).permits())
            XCTAssertTrue(try screen.approval(chat: false).permits())
            XCTAssertFalse(bus.link.sending)
        }
    }

    @MainActor func testUnlockSheetCanDeliverOnlyWhileShowingTheSameSettings() async throws {
        for chat in [true, false] {
            let screen = Screen()
            let peer = LinkTestService()
            screen.unlocked = false
            screen.overlay = .unlock
            XCTAssertThrowsError(try screen.approval(chat: chat))
            screen.unlocked = true
            let initial = try screen.approval(chat: chat)
            screen.expectedOverlay = .nextChat
            XCTAssertFalse(initial.permits())
            XCTAssertThrowsError(try screen.approval(chat: chat))
            screen.expectedOverlay = .settings
            XCTAssertFalse(initial.permits())

            let replaced = try screen.approval(chat: chat)
            screen.overlay = .settings
            screen.overlay = .unlock
            XCTAssertFalse(replaced.permits())
            XCTAssertTrue(peer.seen.isEmpty)

            let valid = try screen.approval(chat: chat)
            let intent = try make(peer.mux, chat: chat, access: valid)
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                if request.path == "/chat/subscribe" {
                    try peer.send(request.stream, status: 200)
                } else if chat {
                    try peer.send(request.stream, status: 200, body: LinkWire.encode(["message_id": "ok"]), end: true)
                } else {
                    try peer.send(request.stream, status: 204, end: true)
                }
            }
            try await deliver(intent, using: peer.mux)
            XCTAssertEqual(peer.seen.filter { $0.kind == 2 && $0.path != "/chat/subscribe" }.count, 1)
            peer.mux.close()
        }
    }

    @MainActor func testMomentaryLossCannotBeHiddenByASingleSwiftUIUpdate() async throws {
        enum Change: CaseIterable {
            case requiredPhone, verification, foreground, settings, unlock, policy, owner, sameName,
                 destination, generation, link, phoneInterrupt, deviceLock, scene, background
        }
        for chat in [true, false] {
            for change in Change.allCases {
                let screen = Screen()
                let bus = screen.bus
                let peer = LinkTestService()
                let access = try screen.approval(chat: chat)
                let intent = try make(peer.mux, chat: chat, access: access)
                let original = bus.link
                let conditions = bus.conditions
                // No yield between loss and restoration. A snapshot-only UI
                // observer could see identical values on both sides.
                switch change {
                case .requiredPhone: bus.presenceAllowed = false; bus.presenceAllowed = true
                case .verification: bus.conditions.authorized = false; bus.conditions = conditions
                case .foreground: screen.foreground = false; screen.foreground = true
                case .settings: screen.overlay = nil; screen.overlay = .settings
                case .unlock: screen.unlocked = false; screen.unlocked = true
                case .policy: bus.passcodeSet = false; bus.passcodeSet = true
                case .owner: bus.link.owner = "replacement"; bus.link = original
                case .sameName: bus.link.selectionID = UUID(); bus.link = original
                case .destination: bus.link.selection = "Elsewhere"; bus.link = original
                case .generation: bus.link.chatGeneration &+= 1; bus.link = original
                case .link: bus.link.status = .reconnecting; bus.link = original
                case .phoneInterrupt: bus.phoneBusy = true; bus.phoneBusy = false
                case .deviceLock:
                    screen.lifecycle.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
                case .scene: screen.lifecycle.post(name: UIScene.willDeactivateNotification, object: nil)
                case .background: screen.lifecycle.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
                }
                XCTAssertTrue(access.revoked, "\(change)")
                XCTAssertFalse(access.permits())
                XCTAssertThrowsError(try intent.consume(approved: true, owner: "owner", session: peer.mux, current: .main))
                XCTAssertTrue(peer.seen.isEmpty)
                let fresh = try screen.approval(chat: chat)
                XCTAssertTrue(fresh.permits())
                peer.mux.close()
            }
        }
    }

    @MainActor func testTrustedPhoneProofAndPasscodeProofRemainIndependent() async throws {
        for chat in [true, false] {
            let screen = Screen()
            let bus = screen.bus
            screen.unlocked = false
            XCTAssertThrowsError(try screen.approval(chat: chat))
            bus.trustedDevicePresent = true
            let phone = try screen.approval(chat: chat)
            bus.trustedDevicePresent = false
            bus.trustedDevicePresent = true
            XCTAssertFalse(phone.permits())
            screen.unlocked = true
            let local = try screen.approval(chat: chat)
            bus.trustedDevicePresent = false
            bus.link.sending = true
            XCTAssertTrue(local.permits())
            bus.presenceAllowed = false
            XCTAssertFalse(local.permits())
            bus.link.sending = false
            XCTAssertThrowsError(try screen.approval(chat: chat))
        }
    }

    @MainActor func testRealPublisherLossDuringWriteHaltsBothKindsOfMultipartTransfer() async throws {
        for chat in [true, false] {
            let screen = Screen()
            let bus = screen.bus
            let peer = LinkTestService()
            let access = try screen.approval(chat: chat)
            let intent = try make(peer.mux, chat: chat, access: access, count: 98_304)
            peer.handle = { [weak peer] request in
                guard let peer else { return }
                if request.path == "/chat/subscribe" {
                    try peer.send(request.stream, status: 200)
                } else if request.kind == 4 {
                    bus.conditions.authorized = false
                    bus.conditions.authorized = true
                    if request.closed { try peer.send(request.stream, status: 403, end: true) }
                }
            }
            do { try await deliver(intent, using: peer.mux); XCTFail() } catch LinkFailure.uncertain {}
            XCTAssertTrue(access.revoked)
            XCTAssertEqual(peer.seen.filter { $0.kind == 4 }.map { $0.body.count }, [16_384])
            XCTAssertFalse(peer.seen.contains { $0.kind == 4 && $0.closed })
            peer.mux.close()
        }
    }
}
#endif
