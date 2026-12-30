#if os(iOS)
import Foundation
import UIKit
import WebKit

/// The selection for the next call and the current call can differ. A change
/// to either requires a new sharing decision, never delivery to a new chat.
struct BrowserRecipient: Equatable {
    let owner: String?
    let verified: Bool
    let ready: Bool
    let destination: LinkDestination
    let activeChat: String?
    let activeChatID: UUID?
    let chatGeneration: UInt64

    init(_ link: RoomLinkState) {
        owner = link.owner
        verified = link.registrationVerified
        ready = verified && link.status == .ready && link.chatStorage == .ready
        destination = LinkDestination(name: link.selection, id: link.selectionID)
        activeChat = link.activeChat
        activeChatID = link.activeChatID
        chatGeneration = link.chatGeneration
    }
}

/// An immutable payload and the conditions for its one transport write. Keep
/// the view weak so revocation never extends the lifetime of a closed page.
@MainActor final class BrowserDelivery {
    private weak var browser: MuseBrowser?
    private weak var web: WKWebView?
    private weak var window: UIWindow?
    private let recipient: BrowserRecipient
    private let permission: UInt64
    private let request: UUID
    private let lease: UUID
    private let document: UUID
    private let address: URL
    private let requiresControl: Bool
    private let review: UUID?
    private let deadline: ContinuousClock.Instant
    private var valid = true
    private var checked = false

    init(browser: MuseBrowser, page: WKWebView, request: UUID, name: String,
         recipient: BrowserRecipient, permission: UInt64, lease: UUID,
         deadline: ContinuousClock.Instant) throws {
        guard let window = page.window, let url = page.url, browser.delivery == nil else {
            throw RoomFailure("Browser result unavailable")
        }
        if name == "browser.scroll" {
            review = nil
        } else {
            guard let targets = browser.latest, targets.ticket == request.uuidString,
                  targets.document == browser.document, targets.lease == lease else {
                throw RoomFailure("Page review no longer available")
            }
            review = targets.approval
        }
        self.browser = browser
        self.web = page
        self.window = window
        self.recipient = recipient
        self.permission = permission
        self.request = request
        self.lease = lease
        self.document = browser.document
        self.address = url
        self.requiresControl = name != "browser.read"
        self.deadline = deadline
    }

    func reply(_ payload: RoomCommand.Object) throws -> RoomReply {
        browser?.delivery = request
        guard authorized() else {
            retire()
            throw RoomFailure("Browser permission changed")
        }
        return RoomReply(payload, authorized: { self.authorized() },
                         revalidate: { await self.refresh() },
                         retire: { self.retire() })
    }

    /// Also evaluated synchronously between transport fragments. A failed
    /// check is terminal for this reply even if permission is later restored.
    private func authorized() -> Bool {
        guard valid, !Task.isCancelled, ContinuousClock.now < deadline,
              let browser, let bus = browser.bus, let web, let window,
              browser.delivery == request, browser.web === web, web.window === window,
              browser.visible, browser.canShare, !browser.editing,
              browser.decision == nil, !bus.browserDecisionVisible,
              !browser.requestsPaused, browser.access.sharing, browser.access.lease == lease,
              browser.access.expiration(deciding: false) == .none,
              !requiresControl || browser.controlled, browser.document == document,
              browser.location == address, web.url == address, !web.isLoading,
              !browser.loading, web.fullscreenState.rawValue == 0,
              browser.owner == recipient.owner, BrowserRecipient(bus.link) == recipient,
              bus.chatPermissionRevision == permission else {
            valid = false
            return false
        }
        if let review {
            guard let targets = browser.latest, targets.approval == review,
                  targets.ticket == request.uuidString, targets.document == document,
                  targets.lease == lease, targets.validity.current() else {
                valid = false
                return false
            }
        }
        return true
    }

    private func refresh() async -> Bool {
        guard authorized(), let web else { return false }
        // Never fetch fresh text, labels, paths or targets into an old reply.
        // The isolated world confirms only the page and its original ticket.
        let job = ["kind": review == nil ? "position" : "review", "ticket": request.uuidString]
        do {
            _ = try await BrowserPage.perform(job, in: web)
            checked = authorized()
            return checked
        } catch {
            valid = false
            return false
        }
    }

    private func retire() {
        guard let browser, browser.delivery == request else { valid = false; return }
        if let review, browser.latest?.approval == review, !checked || !authorized() {
            browser.latest = nil
        }
        valid = false
        browser.delivery = nil
    }
}
#endif
