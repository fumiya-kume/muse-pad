import Foundation

/// A fresh origin per presentation. Only the exact virtual files of that
/// presentation can be resolved. No file URL or system path is ever served.
struct WidgetPage {
    static let scheme = "muse-panel"
    let origin: String
    let layout: CardLayout
    let site: WidgetSite
    let home: URL

    init(_ site: WidgetSite, layout: CardLayout) {
        let label = "p" + UUID().uuidString.lowercased()
        origin = label
        home = URL(string: Self.scheme + "://" + label + "/index.html")!
        self.layout = layout
        self.site = site
    }

    func file(_ url: URL) -> String? {
        guard url.scheme == Self.scheme, url.host == origin, url.port == nil,
              url.user == nil, url.password == nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = parts.percentEncodedPath
        let folded = path.lowercased()
        guard path.first == "/", !folded.contains("%2f"), !folded.contains("%5c"),
              !folded.contains("%2e"), !folded.contains("%25"),
              let name = String(path.dropFirst()).removingPercentEncoding,
              WidgetSite.safePath(name), site.files[name] != nil else { return nil }
        return name
    }

    func resource(_ url: URL, main: Bool) -> (Data, String)? {
        guard let name = file(url), let data = site.files[name] else { return nil }
        if main {
            guard url == home else { return nil }
            return (document(data), "text/html")
        }
        let ext = (name as NSString).pathExtension.lowercased()
        let types = ["css": "text/css", "js": "text/javascript", "mjs": "text/javascript",
                     "json": "application/json", "txt": "text/plain", "csv": "text/csv",
                     "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png",
                     "webp": "image/webp", "gif": "image/gif", "svg": "image/svg+xml",
                     "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf"]
        guard let type = types[ext] else { return nil }
        // Display thumbnails preserve alpha and use PNG even if the original
        // JPEG, GIF or WebP path is referenced by author CSS or JavaScript.
        if type.hasPrefix("image/"), data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) {
            return (data, "image/png")
        }
        return (data, type)
    }

    static let policy = [
        "default-src 'none'", "base-uri 'none'", "form-action 'none'", "object-src 'none'",
        "frame-src 'none'", "child-src 'none'", "worker-src 'none'", "media-src 'none'",
        "connect-src 'none'", "manifest-src 'none'", "script-src 'unsafe-inline' muse-panel:",
        "style-src 'unsafe-inline' muse-panel:", "img-src muse-panel:", "font-src muse-panel: data:"
    ].joined(separator: "; ")

    static let rules = """
    [
      {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^muse-panel://"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^data:font/"},"action":{"type":"ignore-previous-rules"}}
    ]
    """

    private func document(_ bytes: Data) -> Data {
        // The policy is also delivered in the response. Place it first even when
        // author markup omits the head or includes its own viewport.
        let supplied = String(decoding: bytes, as: UTF8.self)
        let page = supplied.replacingOccurrences(
            of: #"(?is)<!doctype\b[^>]*>|<meta\b[^>]*>|<base\b[^>]*>|<link\b(?![^>]*\bstylesheet\b)[^>]*>"#,
            with: "", options: .regularExpression)
        let frame = """
        <!DOCTYPE html><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(Self.policy)">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <meta name="referrer" content="no-referrer">
        <meta name="viewport" content="width=\(CardLayout.width), initial-scale=1, maximum-scale=1, user-scalable=no">
        <style>
        :root{color-scheme:dark;font-family:-apple-system,system-ui,sans-serif;color:white}
        html,body{margin:0;width:100%;height:100%;overflow:hidden!important}
        *{pointer-events:none!important;user-select:none!important;-webkit-user-select:none!important}
        ::-webkit-scrollbar{display:none}
        @media(prefers-reduced-motion: reduce){*{animation:none!important;transition:none!important}}
        </style>
        """
        return Data((frame + page).utf8)
    }

    // JavaScript only obtains an isolated data reader. No ordinary network request,
    // browser session, device action, filesystem object or owner capability is exposed.
    static let bootstrap = """
    (() => {
      const define = Object.defineProperty;
      const close = (object, name, value) => {
        try { define(object, name, { value, writable:false, configurable:false }); } catch (_) {}
      };
      const read = window.webkit.messageHandlers.museRead;
      const location = window.location.href;
      const decode = window.atob.bind(window);
      const makeURL = URL, reply = Response, bytes = Uint8Array;
      for (const key of ['RTCPeerConnection','webkitRTCPeerConnection','RTCDataChannel',
         'WebSocket','WebTransport','Worker','SharedWorker','ServiceWorker','EventSource',
         'XMLHttpRequest','BroadcastChannel','Notification','MediaStream','Audio','AudioContext',
         'webkitAudioContext','OfflineAudioContext','speechSynthesis','SpeechRecognition',
         'webkitSpeechRecognition','PaymentRequest','open','showOpenFilePicker','showSaveFilePicker']) {
        close(window, key, undefined);
      }
      for (const key of ['sendBeacon','mediaDevices','getUserMedia','webkitGetUserMedia',
         'geolocation','serviceWorker','credentials','permissions','clipboard','share','bluetooth',
         'serial','usb','presentation','wakeLock','gpu','requestMediaKeySystemAccess']) {
        close(Navigator.prototype, key, undefined);
        close(navigator, key, undefined);
      }
      close(window, 'fetch', async (source, options = {}) => {
        if ((options.method || source?.method || 'GET').toUpperCase() !== 'GET' ||
            options.body || options.headers || options.credentials === 'include') {
          throw new TypeError('Only public GET data is available');
        }
        const url = new makeURL(source?.url || String(source), location);
        const item = await read.postMessage(url.href);
        const binary = decode(item.body);
        const buffer = new bytes(binary.length);
        for (let i = 0; i < binary.length; i++) buffer[i] = binary.charCodeAt(i);
        return new reply(buffer, {status:200, headers:{'Content-Type':item.type}});
      });
      document.addEventListener('submit', event => event.preventDefault(), true);
    })();
    """
}
