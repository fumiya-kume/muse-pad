#if os(iOS)
import Foundation
import WebKit

/// Run only in the displayed main frame, in a private content world. There are
/// no script-message handlers, injected page privileges or page-provided scripts.
/// Arguments are structured data, never executable source.
@MainActor enum BrowserPage {
    static let world = WKContentWorld.world(name: "MusePad.Reader")

    /// Remember element identity, never its value. A "Show" button can change
    /// a password field into an otherwise unremarkable text input before the
    /// first read. Capture old attributes even if the change lasts one turn.
    static func installPrivacyGuard(in controller: WKUserContentController) {
        let guardSource = #"""
        (() => {
            const protectedInputs = new WeakSet();
            const marked = text => /password|passcode|passkey|one[\s_-]*time|\bpwd\b|otp|暗証|パスワード|パスコード|確認コード|\#(BrowserPrivacy.chineseMarker)/iu.test(String(text || "").normalize("NFKC"));
            const track = records => {
                for (const change of records) {
                    const element = change.target;
                    if (element.matches("input,textarea") && (marked(change.oldValue) ||
                        marked(element.getAttribute(change.attributeName)))) protectedInputs.add(element);
                }
            };
            const observer = new MutationObserver(track);
            observer.observe(document, {
                subtree:true, attributes:true, attributeOldValue:true,
                attributeFilter:["type","autocomplete","name","id","placeholder","aria-label","title"]
            });
            globalThis.musePadPrivateInput = element => {
                track(observer.takeRecords());
                return protectedInputs.has(element);
            };
            // A scripted click can look like a link to the navigation
            // delegate. Require the same one-use activation in this world.
            let opening;
            const remember = (link, remote) => {
                if (link?.href) opening = {href:link.href, remote, end:performance.now() + 1500};
            };
            document.addEventListener("click", event => {
                if (!event.isTrusted) return;
                remember(event.composedPath().find(node => node instanceof HTMLAnchorElement), false);
            }, true);
            globalThis.musePadApprovedLink = link => remember(link, true);
            globalThis.musePadConsumeLink = (address, remote) => {
                const action = opening;
                opening = undefined;
                return !!action && action.remote === remote && action.href === address && performance.now() <= action.end;
            };
        })();
        """#
        controller.addUserScript(WKUserScript(source: guardSource, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: world))
    }

    static func consumeChildLink(_ address: URL, remote: Bool, in web: WKWebView) async -> Bool {
        let result = try? await web.callAsyncJavaScript(
            "return document.visibilityState === 'visible' && globalThis.musePadConsumeLink(address, remote)",
            arguments: ["address": address.absoluteString, "remote": remote], in: nil, contentWorld: world)
        return result as? Bool == true
    }

    static func perform(_ job: [String: Any], in web: WKWebView) async throws -> [String: Any] {
        guard !Task.isCancelled else { throw RoomFailure("Browser operation canceled") }
        let value: Any?
        do {
            value = try await web.callAsyncJavaScript(program, arguments: ["job": job], in: nil, contentWorld: world)
        } catch {
            throw RoomFailure("Page unavailable or changed")
        }
        guard let result = value as? [String: Any], result["ok"] as? Bool == true else {
            throw RoomFailure("Page changed or target unavailable. Read again")
        }
        return result
    }

    static let program = #"""
    const denied = { ok: false };
    const body = document.body;
    if (!body || document.visibilityState !== "visible") return denied;
    const state = globalThis.musePadPage;
    const sameDocument = () => state && state.document === document && state.body === body &&
        state.page === location.href && state.ticket === job.ticket && document.body === body &&
        document.visibilityState === "visible";
    // This check releases the exact text already reviewed. It does not confer
    // permission to activate any target or return newly rendered content.
    if (job.kind === "review") return {ok:!!sameDocument() && !state.consumed};
    const dimensions = () => ({
        y: Math.max(0, Math.round(window.scrollY)),
        height: Math.round(Math.max(body.scrollHeight,document.documentElement.scrollHeight)),
        view: Math.round(window.innerHeight)
    });
    // scrollTo can return before the native scroll view commits its final
    // offset. Issue the movement once. A frame callback only marks readiness:
    // sampling itself requires another authorized, read-only native probe.
    const nextFrame = receipt => {
        receipt.rendered = false;
        requestAnimationFrame(() => { receipt.rendered = true; });
    };
    const matches = (a,b) => !!a && a.y === b.y && a.height === b.height && a.view === b.view;
    if (job.kind === "scroll") {
        const {y, height, view} = dimensions();
        const step = Math.round(view * 0.8);
        const steps = {up:y - step, down:y + step, top:0, bottom:height};
        if (!Object.hasOwn(steps, job.direction) || view < 1 || height < 1 ||
            !job.ticket || globalThis.musePadScroll?.ticket === job.ticket) return denied;
        const receipt = {document,body,page:location.href,ticket:job.ticket,stable:0};
        globalThis.musePadScroll = receipt;
        window.scrollTo({top:steps[job.direction],behavior:"instant"});
        nextFrame(receipt);
        return {ok:true};
    }
    if (job.kind === "settle" || job.kind === "position") {
        const receipt = globalThis.musePadScroll;
        if (!receipt || receipt.document !== document || receipt.body !== body ||
            receipt.page !== location.href || receipt.ticket !== job.ticket) return denied;
        // Delivery checks compare against the frozen result. Neither this
        // check nor another settle probe can replace a prepared position.
        if (job.kind === "position") return {ok:matches(receipt.position,dimensions())};
        if (receipt.position) return denied;
        if (!receipt.rendered) return {ok:true,settled:false};
        const current = dimensions();
        if (current.view < 1 || current.height < 1) return denied;
        receipt.stable = matches(receipt.last,current) ? receipt.stable + 1 : 1;
        receipt.last = current;
        if (receipt.stable < 3) {
            nextFrame(receipt);
            return {ok:true,settled:false};
        }
        receipt.position = Object.freeze(current);
        return {ok:true,settled:true,...current};
    }
    const plain = s => String(s || "").normalize("NFKC").replace(/\s+/gu, " ").trim();
    const sensitive = s => /pass[\s_-]*(word|code|key)|\bpwd\b|secret|auth|token|bearer|cookie|session|log[\s_-]*in|sign[\s_-]*in|verification|verify|one[\s_-]*time|otp|\b(pin|cvv|cvc|ssn|2fa|mfa|totp)\b|security[\s_-]*code|credit[\s_-]*card|card[\s_-]*number|birth[\s_-]*date|password|パス(ワード|キー|コード)|暗証|認証|確認コード|ワンタイム|ログイン|サインイン|秘密|トークン|口座|クレジット|カード番号|セキュリティコード|生年月日|電話番号|住所|氏名|メールアドレス|\#(BrowserPrivacy.chineseMarker)|@|\d[\d ().+\-]{2,}\d|[A-Za-z0-9_\-]{24,}|(https?:\/\/|www\.)\S+/iu.test(plain(s));
    const hints = el => ["name","id","placeholder","aria-label","autocomplete","title"].map(k => el.getAttribute(k) || "").join(" ");
    if (typeof globalThis.musePadPrivateInput !== "function") return denied;
    const privateInput = el => {
        if (globalThis.musePadPrivateInput(el)) return true;
        const ac = (el.getAttribute("autocomplete") || "").toLowerCase();
        const associated = Array.from(el.labels || [], label => label.innerText || "").join(" ");
        const referenced = ["aria-labelledby","aria-describedby"].flatMap(name =>
            (el.getAttribute(name) || "").split(/\s+/u).map(id => document.getElementById(id)?.textContent || "")).join(" ");
        const semantic = [hints(el), associated, referenced].join(" ");
        const mask = getComputedStyle(el).webkitTextSecurity;
        return !["","off","on"].includes(ac) ||
            !["text","search","textarea","button","submit"].includes(el.type) ||
            (mask && mask !== "none") || sensitive(semantic) ||
            /(?:^|[^a-z])(?:pw|pwd|pin)(?:[^a-z]|$)|passwd|credential|verification|暗号|秘密鍵/iu.test(semantic) ||
            /mail|tel|phone|address|name|contact|card|code|account|payment|billing|social|iban|bank|postal|zip|tax|wallet|user|personal|recipient|birth|date|名前|番号|連絡先|姓|名義|支払|送付|本人|受取|郵便|振込|鍵|カード/iu.test(plain(semantic));
    };
    const forbidden = "script,style,noscript,template,object,iframe,video,audio,canvas,svg,textarea,input,select,option,[hidden],[inert],[aria-hidden='true'],[contenteditable],[role='textbox'],[data-private],[data-sensitive]";
    const guardedForms = new Set();
    const guardedBlocks = new Set();
    // Compare potential echoes inside this isolated call only. A page may
    // copy a revealed field into its title, ordinary prose or a link. No
    // private value is attached to the ticket or returned across WebKit.
    const privateText = new Set();
    const canonical = text => plain(text).toLowerCase();
    const echoes = text => {
        if (!privateText.size || !text) return false;
        const candidate = canonical(text);
        for (const value of privateText) if (candidate.includes(value)) return true;
        return false;
    };
    for (const field of document.querySelectorAll("input,textarea,select")) {
        if (field.type === "hidden" && !globalThis.musePadPrivateInput(field)) continue;
        if (privateInput(field)) {
            if (field.matches("input,textarea")) {
                const value = canonical(field.value);
                if (value.length > 8192 || privateText.size > 64) return denied;
                if (value) privateText.add(value);
            }
            if (field.form) guardedForms.add(field.form);
            for (const label of field.labels || []) guardedBlocks.add(label);
            const block = field.closest("fieldset,section,article,[role=dialog]");
            if (block) guardedBlocks.add(block);
        }
    }
    const forbiddenContext = el => {
        if (el.closest(forbidden)) return true;
        for (let p = el; p; p = p.parentElement) {
            if (guardedBlocks.has(p) || guardedForms.has(p)) return true;
            if (sensitive([p.id, p.getAttribute("class"), p.getAttribute("aria-label")].join(" "))) return true;
        }
        return false;
    };
    const shown = (el, rect) => {
        if (!el || !el.isConnected || !rect || rect.width < 1 || rect.height < 1 ||
            rect.right <= 0 || rect.bottom + window.scrollY <= 0 || rect.left >= window.innerWidth) return false;
        for (let p = el; p; p = p.parentElement) {
            const c = getComputedStyle(p);
            if (c.display === "none" || c.visibility !== "visible" || +c.opacity < 0.04 ||
                c.contentVisibility === "hidden" || c.clipPath !== "none" || c.clip !== "auto" ||
                c.filter !== "none" || (c.webkitTextSecurity && c.webkitTextSecurity !== "none")) return false;
            if (p !== body && p !== document.documentElement && /(hidden|clip)/.test(c.overflowX + c.overflowY)) {
                const b = p.getBoundingClientRect();
                if (rect.right <= b.left || rect.left >= b.right || rect.top >= b.bottom || rect.bottom <= b.top) return false;
            }
        }
        return true;
    };
    const onScreen = r => r.bottom > 0 && r.top < window.innerHeight && r.left < window.innerWidth && r.right > 0;
    const publicLink = (raw, mayUpgrade = false) => {
        try {
            const u = new URL(raw, document.baseURI);
            if (mayUpgrade && u.protocol === "http:") u.protocol = "https:";
            if (u.protocol !== "https:" || u.username || u.password || echoes(decodeURIComponent(u.href))) return "";
            const path = decodeURIComponent(u.pathname);
            return u.origin + (sensitive(path) || /[%@=\d]/u.test(path) ? "/" : u.pathname);
        } catch { return ""; }
    };
    const visibleText = node => {
        const p = node.parentElement;
        if (!p || forbiddenContext(p)) return "";
        const c = getComputedStyle(p);
        if (parseFloat(c.fontSize) < 2 || c.color === "rgba(0, 0, 0, 0)" ||
            c.webkitTextFillColor === "rgba(0, 0, 0, 0)") return "";
        const range = document.createRange();
        range.selectNodeContents(node);
        const r = range.getBoundingClientRect();
        if (!shown(p, r)) return "";
        const text = String(node.nodeValue || "").replace(/\s+/gu, " ").trim();
        return sensitive(text) || echoes(text) ? "" : text;
    };
    const describe = el => {
        const tag = el.localName;
        const input = tag === "input" || tag === "textarea";
        if (el.matches(":disabled,[readonly],[aria-disabled=true],[download],[hidden],[inert],[aria-hidden=true],[data-private],[data-sensitive]") ||
            getComputedStyle(el).pointerEvents === "none" || forbiddenContext(input ? el.parentElement : el) ||
            (el.form && guardedForms.has(el.form)) || (input && privateInput(el))) return null;
        const r = el.getBoundingClientRect();
        if (!shown(el, r)) return null;
        let label = "";
        const gather = root => {
            const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
            for (let n = walker.nextNode(); n && label.length < 512; n = walker.nextNode()) {
                const piece = visibleText(n);
                if (piece) label += " " + piece;
            }
        };
        if (!input) gather(el);
        if (input && el.labels) for (const name of el.labels) gather(name);
        label = label.trim() || el.getAttribute("placeholder") || el.getAttribute("aria-label") || "";
        if (!plain(label) || sensitive(label) || echoes(label) || sensitive(hints(el))) return null;
        if (input && /mail|tel|phone|address|name|contact|card|code|account|payment|billing|bank|zip|user|personal|recipient|birth|名前|番号|連絡先|支払|郵便|カード/iu.test(label)) return null;
        const info = {tag, label, on_screen:onScreen(r)};
        if (tag === "a") {
            info.href = publicLink(el.href, true);
            if (!info.href || sensitive(decodeURIComponent(el.pathname))) return null;
        }
        if (input || tag === "button") info.type = el.type;
        return info;
    };
    // Retain exact navigation semantics only in the isolated content world.
    // Redacted hrefs are for display and cannot prove two destinations equal.
    const binding = el => {
        const form = el.form || null;
        const fields = [document.baseURI, el.href, el.target, el.formAction, el.formMethod,
            el.formTarget, el.formEnctype, form?.action, form?.method, form?.target, form?.enctype];
        if (fields.some(x => x != null && typeof x !== "string")) return null;
        if (el.href && !publicLink(el.href, true)) return null;
        if ([el.formAction,form?.action].some(url => url && !publicLink(url))) return null;
        return {form, destination:JSON.stringify(fields)};
    };
    // An isolated, noninteractive clock can tick without revising a button.
    // Unknown mutations, any changed action context, and any new element fail
    // closed. Timer text is never added to an already reviewed response.
    const watch = next => {
        const roots = new Set();
        for (const {el} of next.targets) {
            roots.add(el);
            if (el.form) roots.add(el.form);
            for (const label of el.labels || []) roots.add(label);
            const context = el.closest("form,fieldset,dialog,section,article,li,tr,details,[role=group],[role=dialog]");
            if (context) roots.add(context);
            if (el.parentElement && el.parentElement !== body) roots.add(el.parentElement);
            for (const attr of ["aria-labelledby","aria-describedby","aria-controls"]) {
                for (const name of (el.getAttribute(attr) || "").split(/\s+/u)) {
                    const external = name && document.getElementById(name);
                    if (external) roots.add(external);
                }
            }
        }
        const clockOnly = change => {
            const node = change.target.nodeType === Node.TEXT_NODE ? change.target.parentElement : change.target;
            if (!node?.isConnected || node.nodeType !== Node.ELEMENT_NODE) return false;
            const clock = node.closest("time,[role=timer]");
            if (!clock || clock.closest("a,button,form,label,fieldset,summary,[contenteditable],[tabindex]") ||
                clock.querySelector("a,button,input,select,textarea,[tabindex],[contenteditable]")) return false;
            for (const root of roots) if (root.contains(clock) || clock.contains(root)) return false;
            if (change.type === "attributes") {
                return ["datetime","aria-valuenow","aria-valuetext"].includes(change.attributeName);
            }
            if (change.type === "characterData") return true;
            return change.type === "childList" &&
                [...change.addedNodes,...change.removedNodes].every(n => n.nodeType === Node.TEXT_NODE);
        };
        next.inspect = changes => {
            if (changes.some(change => !clockOnly(change))) {
                next.dirty = true;
                next.observer.disconnect();
            }
        };
        next.observer = new MutationObserver(next.inspect);
        next.observer.observe(document,{subtree:true,childList:true,characterData:true,attributes:true});
    };
    if (job.kind === "read") {
        if (state) state.observer.disconnect();
        const rows = [], lines = [];
        // Suppress the complete semantic group when a private label and its
        // adjacent value were placed in different text nodes.
        const groups = body.querySelectorAll("p,label,li,tr,dl,pre,blockquote,button,[role=group]");
        if (groups.length > 20000) return denied;
        for (const group of groups) {
            if (sensitive(group.innerText) || echoes(group.innerText)) guardedBlocks.add(group);
        }
        const walker = document.createTreeWalker(body, NodeFilter.SHOW_TEXT);
        let total = 0, visited = 0;
        for (let n = walker.nextNode(); n; n = walker.nextNode()) {
            if (++visited > 40000) return denied;
            if (!n.nodeValue.trim()) continue;
            const text = visibleText(n);
            if (text) {
                total += text.length;
                if (total > 750000) return denied;
                lines.push(text);
            }
        }
        for (const el of body.querySelectorAll("a[href],button,input,textarea")) {
            if (++visited > 40000) return denied;
            const info = describe(el);
            if (info) rows.push({el, info});
        }
        const targets = rows.sort((a,b) => Number(b.info.on_screen)-Number(a.info.on_screen)).slice(0,80);
        for (const row of targets) row.binding = binding(row.el);
        const next = {document,body,page:location.href,ticket:job.ticket,targets,dirty:false,consumed:false};
        watch(next);
        globalThis.musePadPage = next;
        const hideAddress = echoes(decodeURIComponent(location.href));
        const title = sensitive(document.title) || echoes(document.title) ? "" : document.title;
        privateText.clear();
        return {ok:true, lines, hideAddress, title,
            items:targets.map(row => row.info), scroll:dimensions()};
    }
    if (!sameDocument() || state.consumed || !Number.isInteger(job.id)) return denied;
    const target = state.targets[job.id - 1];
    if (!target?.binding) return denied;
    const el = target.el;
    const unchanged = () => {
        state.inspect(state.observer.takeRecords());
        if (state.dirty || !sameDocument() || !el.isConnected || el.ownerDocument !== document) return false;
        const info = describe(el), actual = binding(el);
        return !!info && !!actual && JSON.stringify(info) === JSON.stringify(target.info) &&
            actual.form === target.binding.form && actual.destination === target.binding.destination;
    };
    if (!unchanged()) return denied;
    if (job.kind === "check") return {ok:true};
    state.consumed = true;
    try {
        if (job.kind === "click") {
            if (el.form && /^(submit|image)$/.test(el.type) &&
                Array.from(el.form.elements).some(x => x.type !== "hidden" && privateInput(x))) return denied;
            if (el.localName === "a") globalThis.musePadApprovedLink(el);
            el.click();
            return {ok:true};
        }
        if (job.kind !== "type" || !["text","search","textarea"].includes(el.type) ||
            !["input","textarea"].includes(el.localName) || typeof job.text !== "string" ||
            sensitive(job.text) || privateInput(el)) return denied;
        const form = el.form;
        const maySend = () => !form || !Array.from(form.elements).some(x =>
            x.type !== "hidden" && !["button","submit"].includes(x.type) && (x !== el || privateInput(x)));
        if (job.submit && !maySend()) return denied;
        el.value = job.text;
        el.dispatchEvent(new InputEvent("input",{bubbles:true,inputType:"insertReplacementText"}));
        if (!unchanged()) return {ok:true,interrupted:true};
        el.dispatchEvent(new Event("change",{bubbles:true}));
        if (job.submit) {
            // Input handlers can replace a field or redirect its form before
            // the change event returns. Never send to the revised destination.
            if (!unchanged() || !maySend()) return {ok:true,interrupted:true};
            if (form) HTMLFormElement.prototype.requestSubmit.call(form);
            else {
                const enter = {key:"Enter", code:"Enter", bubbles:true, cancelable:true};
                el.dispatchEvent(new KeyboardEvent("keydown", enter));
                if (unchanged()) el.dispatchEvent(new KeyboardEvent("keyup", enter));
            }
        }
        return {ok:true};
    } finally {
        state.observer.disconnect();
    }
    """#
}
#endif
