#if os(iOS)
import Foundation
import WebKit

extension MuseBrowser: WKNavigationDelegate, WKUIDelegate {
    private func refused(_ view: WKWebView) {
        guard view === web else { return }
        message = cabinText("This destination or download was blocked.",
                            "この移動先またはダウンロードをブロックしました。",
                  "已阻止访问此目标或下载文件。", "已阻擋前往此位置或下載檔案。")
    }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard view === web, bus?.conditions.foreground == true, bus?.browserVisible == true else {
            decisionHandler(.cancel)
            return
        }
        let plan = BrowserNavigationPlan(url: action.request.url, activated: action.navigationType == .linkActivated,
                                         method: action.request.httpMethod, mainSource: action.sourceFrame.isMainFrame,
                                         mainTarget: action.targetFrame?.isMainFrame, download: action.shouldPerformDownload)
        if plan == .deny {
            decisionHandler(.cancel)
            if action.targetFrame?.isMainFrame != false { refused(view) }
            return
        }
        if case .child(let target) = plan, let address = action.request.url {
            decisionHandler(.cancel)
            openChild(target, original: address, from: view)
            return
        }
        if action.targetFrame?.isMainFrame != false {
            if decision != nil {
                decisionHandler(.cancel)
                pageChanged()
                return
            }
            if !controlled, access.sharing, requested != action.request.url { endSessionSharing() }
            requested = nil
        }
        if case .open(let target) = plan {
            decisionHandler(.cancel)
            navigate(target)
            return
        }
        decisionHandler(.allow)
    }

    private func openChild(_ target: URL, original: URL, from view: WKWebView) {
        guard childRequest == nil, !editing, decision == nil, visible else { return }
        let request = UUID()
        let revision = document
        let lease = access.lease
        let remote = controlled
        childRequest = request
        Task { @MainActor [weak self, weak view] in
            guard let view else { return }
            let activated = await BrowserPage.consumeChildLink(original, remote: remote, in: view)
            guard let self, self.childRequest == request else { return }
            self.childRequest = nil
            guard self.web === view, self.document == revision, self.access.lease == lease,
                  self.controlled == remote, !remote || (self.canShare && self.access.allowsChanges),
                  self.visible, self.decision == nil else { return }
            guard activated else { self.refused(view); return }
            if self.pushChild(over: view) != nil { self.navigate(target) }
        }
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard web === webView, childVisible, decision == nil, !editing else { return }
        popChild()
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
        pageLoaded()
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
        message = cabinText("Couldn’t open this page over HTTPS. Check the address or connection. MusePad won’t retry over HTTP.",
                            "HTTPSで開けませんでした。アドレスと接続を確認してください。HTTPでは再試行しません。",
                  "无法通过 HTTPS 打开此页。请检查网址或连接。MusePad 不会通过 HTTP 重试。", "無法透過 HTTPS 開啟此頁。請檢查網址或連線。MusePad 不會透過 HTTP 重試。")
    }

    func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
        pageStopped(view)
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
