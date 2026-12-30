import Foundation

/// Sample from a one-second foreground timer. A renderer has to miss three
/// consecutive ten-second windows before a visible surface can be retired.
struct RendererHealth {
    typealias Time = ContinuousClock.Instant
    enum Action: Equatable { case idle, ask(UUID), stalled }

    private var lastTick: Time?
    private var next: Time?
    private var unanswered = Set<UUID>()

    mutating func reset() { self = RendererHealth() }

    mutating func tick(eligible: Bool, now: Time) -> Action {
        guard eligible else { reset(); return .idle }
        // Sleep, suspension or an overloaded main actor are not evidence
        // that the web content process stopped working.
        if let previous = lastTick, now < previous || now > previous.advanced(by: .seconds(5)) {
            reset()
        }
        lastTick = now
        if let next, now < next { return .idle }
        if unanswered.count == 3 {
            reset()
            return .stalled
        }
        let ticket = UUID()
        unanswered.insert(ticket)
        next = now.advanced(by: .seconds(10))
        return .ask(ticket)
    }

    mutating func responded(_ ticket: UUID) {
        // Even a late reply shows progress, but only in the same uninterrupted
        // visible interval. Tickets from a former page or interval are inert.
        if unanswered.contains(ticket) { unanswered.removeAll() }
    }
}

#if os(iOS)
import WebKit
import UIKit

extension RendererHealth {
    typealias Probe = @MainActor (WKWebView, @escaping @MainActor () -> Void) -> Void

    @MainActor static func probe(_ page: WKWebView, answered: @escaping @MainActor () -> Void) {
        // No page globals, DOM, permissions, history, form values or network.
        // A completed evaluation (including a script error) proves liveness.
        page.evaluateJavaScript("1", in: nil, in: .defaultClient) { _ in answered() }
    }

    @MainActor static func visible(_ page: WKWebView) -> Bool {
        guard let window = page.window, !window.isHidden,
              window.windowScene?.activationState == .foregroundActive,
              UIApplication.shared.isProtectedDataAvailable,
              page.bounds.width > 0, page.bounds.height > 0 else { return false }
        var region = page.convert(page.bounds, to: window).intersection(window.bounds)
        var ancestor: UIView? = page
        while let view = ancestor {
            if view.isHidden || view.alpha <= 0.01 { return false }
            if view.clipsToBounds { region = region.intersection(view.convert(view.bounds, to: window)) }
            ancestor = view.superview
        }
        return !region.isNull && !region.isEmpty
    }
}
#endif
