import Foundation

/// Network availability and the ability to read a registration are independent.
enum LinkVaultAccess: Equatable { case checking, ready, locked, corrupt }
enum LinkVaultIssue: Error { case corrupt }

enum LinkReset: UInt8 {
    case remove = 0, revoked = 1, recover = 2, pairAgain = 3

    var preservesDestinations: Bool { self == .pairAgain || self == .revoked }

    static func decode(_ data: Data) throws -> Self {
        guard data.count == 1, let byte = data.first, let action = Self(rawValue: byte)
        else { throw LinkVaultIssue.corrupt }
        return action
    }
}

enum LinkRegistrationRequest: Equatable {
    case token(String)
    case pairAgain
    case remove
    case recover
}

struct LinkRegistrationReview: Identifiable, Equatable {
    enum Effect: Equatable {
        case unchanged, firstToken, correctToken, renew, pairAgain, replaceAccount, removeAccount, recover

        var requiresConfirmation: Bool { self != .firstToken && self != .unchanged }
        var erasesData: Bool { self == .pairAgain || self == .replaceAccount || self == .removeAccount || self == .recover }
    }
    let id = UUID()
    let effect: Effect
}

/// The alert carries only an opaque, one-use decision and its visible effect.
/// Full token comparison and the original target remain in transient memory.
@MainActor final class LinkRegistrationGate {
    enum Binding: Equatable {
        case unavailable
        case corrupt(owner: String?)
        case local(UUID, sdk: String?, renew: Bool)
        case linked(UUID, owner: String, sdk: String)
    }

    private struct Pending {
        let binding: Binding
        let request: LinkRegistrationRequest
        let review: LinkRegistrationReview
    }

    private var pending: Pending?
    private var authorizing: UUID?

    static func effect(_ request: LinkRegistrationRequest, binding: Binding) throws -> LinkRegistrationReview.Effect {
        switch (binding, request) {
        case (.corrupt, .recover): return .recover
        case (.linked, .pairAgain): return .pairAgain
        case (.linked, .remove), (.local(_, _, true), .remove): return .removeAccount
        case let (.linked(_, _, previous), .token(value)):
            guard LinkRules.acceptSDK(value) == value else { throw LinkFailure.invalid }
            return previous == value ? .unchanged : .replaceAccount
        case let (.local(_, previous, renew), .token(value)):
            guard LinkRules.acceptSDK(value) == value else { throw LinkFailure.invalid }
            if renew { return .renew }
            if previous == value { return .unchanged }
            return previous == nil ? .firstToken : .correctToken
        default: throw LinkFailure.locked
        }
    }

    func review(_ request: LinkRegistrationRequest, current: () throws -> Binding,
                verify: () async -> Bool) async throws -> LinkRegistrationReview {
        guard authorizing == nil else { throw LinkFailure.busy }
        pending = nil
        let original = try current()
        let effect = try Self.effect(request, binding: original)
        let id = UUID()
        authorizing = id
        defer { if authorizing == id { authorizing = nil } }
        if effect.erasesData {
            guard await verify() else { throw LinkFailure.refused }
        }
        try Task.checkCancellation()
        guard authorizing == id, try current() == original else { throw LinkFailure.closed }
        let review = LinkRegistrationReview(effect: effect)
        pending = Pending(binding: original, request: request, review: review)
        return review
    }

    func cancel(_ review: LinkRegistrationReview) {
        if pending?.review == review { pending = nil }
    }

    /// A temporary system verification sheet may dismiss the foreground.
    /// It cannot leave a previously displayed destructive alert authorized.
    func dismiss() { pending = nil }

    func invalidate() {
        authorizing = nil
        pending = nil
    }

    func consume(_ review: LinkRegistrationReview, for request: LinkRegistrationRequest,
                 approved: Bool, current: () throws -> Binding) throws -> LinkRegistrationReview.Effect {
        guard let choice = pending, choice.review == review else { throw LinkFailure.refused }
        pending = nil
        try Task.checkCancellation()
        guard choice.request == request, !review.effect.requiresConfirmation || approved,
              try current() == choice.binding else { throw LinkFailure.refused }
        return review.effect
    }
}
