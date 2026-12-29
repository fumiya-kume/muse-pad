#if os(iOS)
import Foundation
import WebKit

extension MuseBrowser: WKNavigationDelegate, WKUIDelegate {
    private func refused(_ view: WKWebView) {
        guard view === web else { return }
        message = cabinText("This destination or download was blocked.",
                            "この移動先またはダウンロードをブロックしました。")
    }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard view === web, bus?.conditions.foreground == true, bus?.browserVisible == true,
              let url = action.request.url, !action.shouldPerformDownload,
              BrowserAddress.permits(url, from: requested == url ? nil : view.url) else {
            decisionHandler(.cancel)
            if action.targetFrame?.isMainFrame != false { refused(view) }
            return
        }
        // A user-activated link, including a child-window link, remains inside
        // this view's history. Never send a request to UIApplication.open.
        if action.targetFrame == nil || (action.navigationType == .linkActivated && action.targetFrame?.isMainFrame == true) {
            guard action.navigationType == .linkActivated, action.sourceFrame.isMainFrame,
                  action.request.httpMethod == "GET" else {
                decisionHandler(.cancel)
                refused(view)
                return
            }
            decisionHandler(.cancel)
            navigate(url)
            return
        }
        if action.targetFrame?.isMainFrame == true {
            requested = nil
            if decision != nil {
                decisionHandler(.cancel)
                pageChanged()
                return
            }
            if !controlled, access.sharing { takeBack(stop: true) }
        }
        decisionHandler(.allow)
    }

    func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let disposition = (response.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased()
        guard view === web, bus?.conditions.foreground == true,
              BrowserAddress.permits(response.response.url), response.canShowMIMEType,
              disposition?.contains("attachment") != true else {
            decisionHandler(.cancel)
            if response.isForMainFrame { refused(view) }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ view: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard view === web else { return }
        pageChanged()
        loading = true
        progress = 0
        message = nil
    }

    func webView(_ view: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard view === web else { return }
        pageChanged()
        if !BrowserAddress.permits(view.url) {
            view.stopLoading()
            refused(view)
        }
    }

    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
        guard view === web else { return }
        location = view.url
        loading = false
        requested = nil
    }

    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(view, error)
    }
    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(view, error)
    }

    private func failed(_ view: WKWebView, _ error: Error) {
        guard view === web else { return }
        loading = view.isLoading
        if (error as? URLError)?.code == .cancelled || (error as NSError).code == 102 { return }
        pageChanged()
        requested = nil
        loading = false
        message = cabinText("This page couldn’t load. Check your connection or enter another address.",
                            "ページを開けません。接続を確認するか、別のアドレスを入力してください。")
    }

    func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
        guard view === web else { return }
        takeBack(stop: true)
        pageChanged()
        loading = false
        message = cabinText("The page stopped. Open it again to continue.",
                            "ページが停止しました。再度開いてください。")
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }

    func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }
}
#endif
