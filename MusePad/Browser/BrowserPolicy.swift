import Foundation
import CoreFoundation

/// Address entry and every subsequent WebKit navigation use the same boundary.
/// A WebKit request is never turned back into a search, or handed to another app.
enum BrowserAddress {
    static let home = URL(string: "https://muse.ai/")!

    /// Keep the address the owner tapped even if the page redirects while
    /// they type. Decoding can turn data into delimiters such as /, & or #.
    struct Edit {
        let location: URL?

        var display: String {
            guard let location else { return "" }
            return location.absoluteString.removingPercentEncoding ?? location.absoluteString
        }

        func destination(_ input: String) -> URL? {
            if let location, input.utf8.elementsEqual(display.utf8) {
                // Recheck the original spelling with the typed URL policy.
                return BrowserAddress.parse(location.absoluteString)
            }
            return BrowserAddress.destination(input)
        }
    }

    static func destination(_ input: String?) -> URL? {
        guard let input else { return home }
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return home }
        guard acceptable(value) else { return nil }
        let lower = value.lowercased()
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
            return parse(value)
        }
        if value.hasPrefix("/") {
            guard !value.hasPrefix("//") else { return nil }
            return parse("https://muse.ai" + value)
        }
        let first = value.prefix { !"/?#".contains($0) }
        let host = first.prefix { $0 != ":" }
        if host.contains("."), first.rangeOfCharacter(from: .whitespacesAndNewlines) == nil {
            return parse("https://" + value)
        }
        guard !value.contains("://"),
              value.range(of: #"^[a-zA-Z][a-zA-Z0-9+.\-]*\s*:"#, options: .regularExpression) == nil,
              !value.contains("@"), !value.hasPrefix(".") else { return nil }
        var search = URLComponents(string: "https://www.google.com/search")
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=#?")
        guard let query = value.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        search?.percentEncodedQuery = "q=" + query
        return search?.url
    }

    /// Only a typed address or an activated main-frame link can be rewritten.
    /// Never repeat a form submission or a server redirect on a new transport.
    static func secureDestination(_ url: URL?) -> URL? {
        guard let url, url.baseURL == nil else { return nil }
        if permits(url) { return url }
        guard url.scheme?.lowercased() == "http",
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = "https"
        if parts.port == 80 { parts.port = nil }
        guard let upgraded = parts.url, permits(upgraded) else { return nil }
        return upgraded
    }

    /// Applied even when there is no previous URL. Navigation failures,
    /// redirects, history loads and responses never opt into cleartext.
    static func permits(_ url: URL?, from _: URL? = nil) -> Bool {
        guard let url, acceptable(url.absoluteString), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.baseURL == nil,
              let host = url.host?.lowercased(), validHost(host),
              url.port.map({ (1...65535).contains($0) }) ?? true,
              let decoded = url.absoluteString.removingPercentEncoding,
              acceptable(decoded) else { return false }
        return true
    }

    private static func acceptable(_ value: String) -> Bool {
        value.utf8.count <= 8192 && !value.contains("\\") &&
        value.rangeOfCharacter(from: .controlCharacters) == nil &&
        value.range(of: #"[\u202a-\u202e\u2066-\u2069]"#, options: .regularExpression) == nil
    }

    private static func parse(_ value: String) -> URL? {
        guard let start = value.range(of: "://")?.upperBound else { return nil }
        let authority = value[start...].prefix { !"/?#".contains($0) }
        guard !authority.isEmpty, !authority.contains("@"), !authority.contains("%"),
              !authority.hasSuffix(":"), authority.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !value.contains("%") || value.removingPercentEncoding != nil,
              let url = URL(string: value) else { return nil }
        return secureDestination(url)
    }

    private static func validHost(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count >= 2, let suffix = labels.last,
              !["local", "localhost", "internal", "lan", "home", "arpa", "onion"].contains(String(suffix)),
              suffix.utf8.contains(where: { (97...122).contains($0) }),
              !suffix.hasPrefix("0x") else { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && !label.hasPrefix("-") && !label.hasSuffix("-") &&
            label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }
}

/// Only ordinary link activations can become a fresh secure GET.
/// Forms, subframes, automatic windows and redirects never get that privilege.
enum BrowserNavigationPlan: Equatable {
    case deny, proceed, open(URL), child(URL)

    init(url: URL?, activated: Bool, method: String?, mainSource: Bool, mainTarget: Bool?, download: Bool) {
        guard !download else { self = .deny; return }
        if mainTarget == nil || (activated && mainTarget == true) {
            guard activated, mainSource, method == "GET",
                  let target = BrowserAddress.secureDestination(url) else { self = .deny; return }
            self = mainTarget == nil ? .child(target) : .open(target)
        } else {
            self = BrowserAddress.permits(url) ? .proceed : .deny
        }
    }
}

/// The active page is outside this stack. Entries are the root followed
/// by the hidden children we can return to, in opening order.
struct BrowserParents<Page> {
    private(set) var pages: [Page] = []
    var previous: Page? { pages.last }

    mutating func push(_ page: Page) -> Page? {
        pages.append(page)
        return pages.count > 3 ? pages.remove(at: 1) : nil
    }

    mutating func pop() -> Page? { pages.popLast() }
}

/// Several processes can disappear together under memory pressure. There is
/// only one outstanding recovery for this browser, regardless of page count.
struct BrowserRecovery {
    typealias Time = ContinuousClock.Instant
    private(set) var due: Time?
    private var stableSince: Time?
    private var nextDelay = 2

    mutating func stopped(now: Time = .now) {
        guard due == nil else { return }
        if let stableSince, now >= stableSince.advanced(by: .seconds(1800)) { nextDelay = 2 }
        stableSince = nil
        due = now.advanced(by: .seconds(nextDelay))
        nextDelay = min(600, nextDelay * 2)
    }

    mutating func loaded(now: Time = .now) {
        if due == nil, stableSince == nil { stableSince = now }
    }

    mutating func cancel() { due = nil }

    mutating func destination(now: Time = .now) -> URL? {
        guard let due, now >= due else { return nil }
        self.due = nil
        // Do not replay the previous URL, history, form data or JavaScript.
        return BrowserAddress.home
    }
}

/// A second, native pass over the already filtered, isolated-world output.
/// Never copy an arbitrary page dictionary into a command response.
enum BrowserPrivacy {
    // Fixed source shared by the isolated reader, its attribute history and
    // the native export filter. A page can use either script in any locale.
    static let chineseMarker = #"密[码碼]|口令|通行[码碼]|通行密[钥鑰]|密[钥鑰]|私[钥鑰]|[验驗][证證][码碼]|[认認][证證][码碼]|[确確][认認][码碼]|校[验驗][码碼]|安全[码碼]|[动動][态態][码碼]|一次性|[简簡][讯訊][码碼]|令牌|憑證|凭证|登入|登[录錄]|[账帳][户戶号號]|身[份分][证證]|信用卡|[银銀]行卡|卡[号號]|出生日期|[电電][话話]|手[机機]|住址|地址|姓名|[邮郵]箱|[电電]子[邮郵]件|[电電]子信箱|[个個]人[资資]料|[个個]人信息"#
    private static let privateMarker = try! NSRegularExpression(pattern:
        #"(?i)(?:pass[\s_-]*(?:word|code|key)|\bpwd\b|secret|access[\s_-]*key|api[\s_-]*key|token|bearer|auth(?:orization|entication)?\b|cookies?|\bsession\b|log[\s_-]*in|sign[\s_-]*in|verif(?:y|ication)|one[\s_-]*time|\b(?:otp|pin|cvv|cvc|ssn|2fa|mfa|totp)\b|security[\s_-]*code|credit[\s_-]*card|card[\s_-]*number|personal[\s_-]*(?:details|data)|birth[\s_-]*date|address\s*[:=]|\bcode\s*[:=]|パス(?:ワード|コード|キー)|暗証|認証|確認コード|ワンタイム|ログイン|サインイン|秘密|トークン|口座|クレジット|カード番号|セキュリティコード|生年月日|電話番号|住所|氏名|メールアドレス|\#(chineseMarker)|@[\p{L}\d.\-]+|[\p{Nd}][\p{Nd} ().+\-]{2,}[\p{Nd}]|[A-Za-z0-9_\-]{24,}|(?:https?://|www\.)\S+)"#)
    private static let spaces = try! NSRegularExpression(pattern: #"\s+"#)

    static func sensitive(_ input: String) -> Bool {
        let normalized = input.precomposedStringWithCompatibilityMapping
        return privateMarker.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) != nil
    }

    static func line(_ input: String) -> String {
        guard !sensitive(input) else { return "" }
        let cleaned = spaces.stringByReplacingMatches(in: input,
            range: NSRange(input.startIndex..., in: input), withTemplate: " ")
        return cleaned.components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Keep public routes readable, dropping query strings, fragments, opaque
    /// path components and all path detail on account or authentication routes.
    static func address(_ url: URL?) -> String {
        guard let url, BrowserAddress.permits(url), let host = url.host, !sensitive(host.hasPrefix("www.") ? String(host.dropFirst(4)) : host),
              let scheme = url.scheme else { return "" }
        let origin = scheme.lowercased() + "://" + host.lowercased() + (url.port.map { ":\($0)" } ?? "")
        let path = url.path
        guard !sensitive(path), path.count <= 120,
              path.range(of: #"(?i)(?:account|profile|callback|reset|confirm|invite|user|billing|private|mail|order|checkout|credential|key|verify|code|%|@|=|\d)"#, options: .regularExpression) == nil,
              path.split(separator: "/").allSatisfy({ $0.count <= 22 }) else { return origin + "/" }
        return origin + (path.isEmpty ? "/" : path)
    }

    static func items(_ input: [[String: Any]]) -> [[String: Any]] {
        var result = [[String: Any]]()
        for (offset, raw) in input.prefix(80).enumerated() {
            guard let tag = raw["tag"] as? String, ["a", "button", "input", "textarea"].contains(tag),
                  let label = raw["label"] as? String, let onScreen = raw["on_screen"] as? Bool else { return [] }
            let name = line(label)
            guard !name.isEmpty else { return [] }
            var row: [String: Any] = ["id": offset + 1, "tag": tag, "label": String(name.prefix(80)), "on_screen": onScreen]
            if let type = raw["type"] as? String, ["text", "search", "submit", "button"].contains(type) {
                row["type"] = type
            }
            if tag == "a", let href = raw["href"] as? String {
                let path = address(BrowserAddress.secureDestination(URL(string: href)))
                if !path.isEmpty { row["href"] = String(path.prefix(160)) }
            }
            // Even innocuous-looking inputs can hold autofill or owner data.
            result.append(row)
        }
        return result
    }
}

struct BrowserExcerpt: Equatable {
    let start, limit: Int

    init(_ parameters: [String: Any], compact: Bool = false) throws {
        let requested = try Self.integer(parameters["from"], fallback: 0)
        let length = try Self.integer(parameters["max_chars"], fallback: 3000)
        guard requested >= 0 else { throw RoomFailure("Invalid excerpt offset") }
        start = requested
        limit = compact ? 1200 : min(8000, max(200, length))
    }

    private static func integer(_ item: Any?, fallback: Int) throws -> Int {
        guard let item else { return fallback }
        guard let n = item as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let value = Int(n.stringValue) else { throw RoomFailure("Integer required") }
        return value
    }

    static func target(_ item: Any?) throws -> Int {
        let id = try integer(item, fallback: 0)
        guard (1...80).contains(id) else { throw RoomFailure("Unknown item") }
        return id
    }

    func fields(_ lines: [String]) -> [String: Any] {
        let text = lines.map(BrowserPrivacy.line).filter { !$0.isEmpty }.joined(separator: "\n")
        let count = text.count
        let from = min(count, start)
        return ["text": String(text.dropFirst(from).prefix(limit)), "text_length": count, "text_from": from]
    }
}

/// Long-lived owner and controller lifetimes are independent of any one page.
/// A lease invalidates every pending decision on takeover, teardown or re-grant.
struct BrowserAccess {
    enum Controller: String { case person, muse }
    enum Expiry: Equatable { case none, takeBack, close }
    typealias Time = ContinuousClock.Instant
    private(set) var controller = Controller.person
    private(set) var sharing = false
    private(set) var allowsChanges = false
    private(set) var playing = false
    private(set) var lease = UUID()
    private var lastUse: Time
    private var lastMuse: Time?

    init(now: Time = .now) { lastUse = now }

    mutating func share(control: Bool, now: Time = .now) {
        lease = UUID()
        sharing = true
        allowsChanges = control
        controller = .person
        lastUse = now
        lastMuse = nil
    }

    /// Permission alone never freezes the page. The first operation starts
    /// the controller timer without invalidating that operation's read ticket.
    mutating func beginControl(now: Time = .now) -> Bool {
        guard sharing, allowsChanges else { return false }
        controller = .muse
        activity(muse: true, now: now)
        return true
    }

    mutating func takeBack(stopSharing: Bool, now: Time = .now) {
        lease = UUID()
        controller = .person
        if stopSharing {
            sharing = false
            allowsChanges = false
        }
        lastMuse = nil
        if stopSharing { lastUse = now }
    }

    /// Playback protects the viewing session, never the remote controller.
    /// A fresh 15-minute interval starts when playback actually stops.
    mutating func playback(_ active: Bool, now: Time = .now) {
        guard active != playing else { return }
        playing = active
        lastUse = now
    }

    mutating func activity(muse: Bool = false, now: Time = .now) {
        lastUse = now
        if muse && controller == .muse { lastMuse = now }
    }

    func expiration(now: Time = .now, deciding: Bool) -> Expiry {
        if !playing, !deciding, now >= lastUse.advanced(by: .seconds(900)) { return .close }
        if let lastMuse, now >= lastMuse.advanced(by: .seconds(45)) { return .takeBack }
        return .none
    }
}

/// A delayed timer must never extend a browser decision or the time allowed
/// to deliver that reviewed excerpt. The transport has its own longer limit.
struct BrowserReviewWindow {
    let expires: Date
    let limit: ContinuousClock.Instant

    init(date: Date = .now, now: ContinuousClock.Instant = .now) {
        expires = date.addingTimeInterval(35)
        limit = now.advanced(by: .seconds(35))
    }

    func current(date: Date = .now, now: ContinuousClock.Instant = .now) -> Bool {
        date < expires && now < limit
    }

    func remaining(date: Date = .now, now: ContinuousClock.Instant = .now) -> Int {
        guard current(date: date, now: now) else { return 0 }
        let parts = now.duration(to: limit).components
        let secondsLeft = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        return Int(min(35, secondsLeft, expires.timeIntervalSince(date)).rounded(.up))
    }
}
