#if os(iOS)
import Foundation
import WebKit

/// Run only in the displayed main frame, in a private content world. There are
/// no script-message handlers, injected page privileges or page-provided scripts.
/// Arguments are structured data, never executable source.
@MainActor enum BrowserPage {
    static let world = WKContentWorld.world(name: "MusePad.Reader")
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
    const plain = s => String(s || "").normalize("NFKC").replace(/\s+/gu, " ").trim();
    const sensitive = s => /pass[\s_-]*(word|code|key)|\bpwd\b|secret|auth|token|bearer|cookie|session|log[\s_-]*in|sign[\s_-]*in|verification|verify|one[\s_-]*time|otp|\b(pin|cvv|cvc|ssn|2fa|mfa|totp)\b|security[\s_-]*code|credit[\s_-]*card|card[\s_-]*number|birth[\s_-]*date|password|パス(ワード|キー|コード)|暗証|認証|確認コード|ワンタイム|ログイン|サインイン|秘密|トークン|口座|クレジット|カード番号|セキュリティコード|生年月日|電話番号|住所|氏名|メールアドレス|@|\d[\d ().+\-]{2,}\d|[A-Za-z0-9_\-]{24,}|(https?:\/\/|www\.)\S+/iu.test(plain(s));
    const hints = el => ["name","id","placeholder","aria-label","autocomplete","title"].map(k => el.getAttribute(k) || "").join(" ");
    const privateInput = el => {
        const ac = (el.getAttribute("autocomplete") || "").toLowerCase();
        const associated = Array.from(el.labels || [], label => label.innerText || "").join(" ");
        const semantic = hints(el) + " " + associated;
        return !["","off","on"].includes(ac) ||
            !["text","search","textarea","button","submit"].includes(el.type) ||
            sensitive(semantic) ||
            /mail|tel|phone|address|name|contact|card|code|account|payment|billing|social|iban|bank|postal|zip|tax|wallet|user|personal|recipient|birth|date|名前|番号|連絡先|姓|名義|支払|送付|本人|受取|郵便|振込|鍵|カード/iu.test(plain(semantic));
    };
    const forbidden = "script,style,noscript,template,object,iframe,video,audio,canvas,svg,textarea,input,select,option,[hidden],[inert],[aria-hidden='true'],[contenteditable],[role='textbox'],[data-private],[data-sensitive]";
    const guardedForms = new Set();
    const guardedBlocks = new Set();
    for (const field of document.querySelectorAll("input,textarea,select")) {
        if (field.type === "hidden") continue;
        if (privateInput(field)) {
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
    const publicLink = raw => {
        try {
            const u = new URL(raw, document.baseURI);
            if (!/^https?:$/.test(u.protocol) || u.username || u.password ||
                (location.protocol === "https:" && u.protocol !== "https:")) return "";
            const path = decodeURIComponent(u.pathname);
            return u.origin + (sensitive(path) || /[%@=\d]/u.test(path) ? "/" : u.pathname);
        } catch { return ""; }
    };
    const dimensions = () => ({
        y: Math.max(0, Math.round(window.scrollY)),
        height: Math.round(Math.max(body.scrollHeight,document.documentElement.scrollHeight)),
        view: Math.round(window.innerHeight)
    });
    if (job.kind === "scroll") {
        const {y, height, view} = dimensions();
        const steps = {up:y - view * 0.8, down:y + view * 0.8, top:0, bottom:height};
        if (!Object.hasOwn(steps, job.direction)) return denied;
        window.scrollTo({top:steps[job.direction],behavior:"instant"});
        return {ok:true, ...dimensions()};
    }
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
        return sensitive(text) ? "" : text;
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
        if (!plain(label) || sensitive(label) || sensitive(hints(el))) return null;
        if (input && /mail|tel|phone|address|name|contact|card|code|account|payment|billing|bank|zip|user|personal|recipient|birth|名前|番号|連絡先|支払|郵便|カード/iu.test(label)) return null;
        const info = {tag, label, on_screen:onScreen(r)};
        if (tag === "a") {
            info.href = publicLink(el.href);
            if (!info.href || sensitive(decodeURIComponent(el.pathname))) return null;
        }
        if (input || tag === "button") info.type = el.type;
        return info;
    };
    const valid = () => {
        if (!state || state.document !== document || state.page !== location.href ||
            state.ticket !== job.ticket || state.dirty) return false;
        if (state.observer.takeRecords().length) state.dirty = true;
        return !state.dirty;
    };
    if (job.kind === "check") return {ok:!!valid()};
    if (job.kind === "read") {
        if (state) state.observer.disconnect();
        const rows = [], lines = [];
        // Suppress the complete semantic group when a private label and its
        // adjacent value were placed in different text nodes.
        const groups = body.querySelectorAll("p,label,li,tr,dl,pre,blockquote,button,[role=group]");
        if (groups.length > 20000) return denied;
        for (const group of groups) {
            if (sensitive(group.innerText)) guardedBlocks.add(group);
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
        const next = {document,page:location.href,ticket:job.ticket,targets,dirty:false};
        next.observer = new MutationObserver(() => { next.dirty = true; next.observer.disconnect(); });
        next.observer.observe(document,{subtree:true,childList:true,characterData:true,attributes:true});
        globalThis.musePadPage = next;
        return {ok:true, lines, title:sensitive(document.title) ? "" : document.title,
            items:targets.map(row => row.info), scroll:dimensions()};
    }
    if (!valid() || !Number.isInteger(job.id)) return denied;
    const target = state.targets[job.id - 1];
    if (!target || !target.el.isConnected || target.el.ownerDocument !== document) return denied;
    const el = target.el, info = describe(el);
    if (!info || JSON.stringify(info) !== JSON.stringify(target.info) || !valid()) return denied;
    state.dirty = true;
    state.observer.disconnect();
    if (job.kind === "click") {
        if (el.form && /^(submit|image)$/.test(el.type) &&
            Array.from(el.form.elements).some(x => x.type !== "hidden" && privateInput(x))) return denied;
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
    el.dispatchEvent(new Event("change",{bubbles:true}));
    if (job.submit) {
        if (!el.isConnected || el.form !== form || privateInput(el) || !maySend()) return denied;
        // Use one implicit submission path. Never synthesize Enter AND submit a form.
        if (form) HTMLFormElement.prototype.requestSubmit.call(form);
        else {
            const enter = {key:"Enter", code:"Enter", bubbles:true, cancelable:true};
            el.dispatchEvent(new KeyboardEvent("keydown", enter));
            el.dispatchEvent(new KeyboardEvent("keyup", enter));
        }
    }
    return {ok:true};
    """#
}
#endif
