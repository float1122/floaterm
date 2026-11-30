import AppKit
import WebKit

/// Developer-tools style help for targets the selectors cannot reach: a list of
/// on-screen candidates with click_at pixels (attached when a click or type finds
/// nothing), and browser_inspect for what sits at a point.
extension FloatBrowserControl {
    static let candidateLimit = 80

    // MARK: Not found → candidates

    /// Wraps a click/type completion: a "not found" failure comes back with the
    /// on-screen candidates and a screenshot (only the list while a filled secret
    /// is visible, as with browser_screenshot).
    static func notFoundHelp(_ model: FloatBrowserModel, _ completion: @escaping Completion) -> Completion {
        { result in
            guard case .failure(let error) = result, error.message.contains(Scripts.notFoundMarker) else {
                return completion(result)
            }
            let webView = model.toolWebView
            secretGuard(webView) { guarded in
                let finish = { (imagePath: String?, note: String) in
                    candidates(webView) { list in
                        let text = error.message + "\n\n## 화면 후보 (browser_click_at 에 좌표 그대로)" + note + "\n" + list
                        completion(.failure(.init(message: text, imagePath: imagePath)))
                    }
                }
                guard !guarded.visibleText else { return finish(nil, "\n(비밀 값을 채운 필드가 보여서 스크린샷은 생략)") }
                // The screenshot first: it fixes the pixel scale the list uses.
                screenshot(webView) { shot in finish(try? shot.get().imagePath, "") }
            }
        }
    }

    static func candidates(_ webView: WKWebView, completion: @escaping (String) -> Void) {
        let args: [String: Any] = ["limit": candidateLimit, "secrets": FloatSecretRegistry.shared.maskForms]
        webView.callAsyncJavaScript(Scripts.clickable + Scripts.candidates, arguments: args, in: nil, in: .defaultClient) { result in
            switch result {
            case .failure(let error):
                completion("(후보 목록을 못 만들었어: \(jsErrorText(error)))")
            case .success(let value):
                let info = value as? [String: Any] ?? [:]
                let width = (info["width"] as? NSNumber)?.doubleValue ?? 0
                let items = info["items"] as? [[String: Any]] ?? []
                completion(describeCandidates(items, pixelsPerCSS: pixelsPerCSS(webView, cssWidth: width)))
            }
        }
    }

    /// Screenshot pixels per CSS px of the visual viewport.
    static func pixelsPerCSS(_ webView: WKWebView, cssWidth: Double) -> Double {
        guard cssWidth > 0, webView.bounds.width > 0 else { return 1 }
        let perPoint = (webView as? FloatWebView)?.pixelsPerPoint ?? webView.window?.backingScaleFactor ?? 1
        return Double(webView.bounds.width) / cssWidth * Double(perPoint)
    }

    /// One line per candidate: what it is, where to click (pixels), its box and pointer styles.
    static func describeCandidates(_ items: [[String: Any]], pixelsPerCSS k: Double) -> String {
        guard !items.isEmpty else { return "(화면에 보이는 후보가 없어)" }
        return items.enumerated().map { index, item in
            let number = { (key: String) in ((item[key] as? NSNumber)?.doubleValue ?? 0) * k }
            let x = number("x"), y = number("y"), w = number("w"), h = number("h")
            return "[c\(index + 1)] \(selectorLabel(item)) \"\(item["text"] as? String ?? "")\""
                + " click_at(\(Int(x + w / 2)),\(Int(y + h / 2)))"
                + " box \(Int(x)),\(Int(y)) \(Int(w))x\(Int(h))"
                + " cursor:\(item["cursor"] as? String ?? "?") pointer-events:\(item["pe"] as? String ?? "?")"
                + " (\(item["kind"] as? String ?? "?"))"
        }.joined(separator: "\n")
    }

    static func selectorLabel(_ item: [String: Any]) -> String {
        let id = (item["id"] as? String).map { $0.isEmpty ? "" : "#" + $0 } ?? ""
        let classes = (item["cls"] as? [String] ?? []).map { "." + $0 }.joined()
        return (item["tag"] as? String ?? "?") + id + classes
    }

    // MARK: browser_inspect

    /// What is at a point (screenshot pixels) or at a target's center: the element
    /// chain under it, whether the target is covered, and listener hints.
    static func inspect(model: FloatBrowserModel, args: [String: Any], completion: @escaping Completion) {
        let webView = model.toolWebView
        var params = target(args)
        let body: String
        if let x = (args["x"] as? NSNumber)?.doubleValue, let y = (args["y"] as? NSNumber)?.doubleValue {
            guard let view = webView as? FloatWebView, let point = view.viewPoint(screenshotX: x, y: y) else {
                return completion(.failure(.init(message: "좌표가 페이지 밖이야. browser_screenshot 결과의 픽셀 좌표를 써.")))
            }
            params["vx"] = point.x
            params["vy"] = point.y
            params["viewWidth"] = view.bounds.width
            body = Scripts.inspect
        } else {
            body = Scripts.locate + Scripts.inspect
        }
        params["secrets"] = FloatSecretRegistry.shared.maskForms
        webView.callAsyncJavaScript(body, arguments: params, in: nil, in: .defaultClient) { result in
            switch result {
            case .failure(let error):
                completion(.failure(.init(message: jsErrorText(error))))
            case .success(let value):
                let info = value as? [String: Any] ?? [:]
                // Listener hints live on page objects (React props), so read them in the page world.
                webView.callAsyncJavaScript(Scripts.listenerProbe, arguments: [:], in: nil, in: .page) { probe in
                    let hints = (try? probe.get()) as? [Any] ?? []
                    let k = pixelsPerCSS(webView, cssWidth: (info["width"] as? NSNumber)?.doubleValue ?? 0)
                    completion(.success(.init(text: describeInspection(info, hints: hints, pixelsPerCSS: k))))
                }
            }
        }
    }

    static func describeInspection(_ info: [String: Any], hints: [Any], pixelsPerCSS k: Double) -> String {
        let x = ((info["x"] as? NSNumber)?.doubleValue ?? 0) * k
        let y = ((info["y"] as? NSNumber)?.doubleValue ?? 0) * k
        var lines = ["지점: click_at(\(Int(x)),\(Int(y))) (스크린샷 픽셀)"]
        let chain = info["chain"] as? [[String: Any]] ?? []
        if let covered = info["covered"] as? Bool {
            let top = chain.first.map { selectorLabel($0) + " \"\($0["text"] as? String ?? "")\"" } ?? "(없음)"
            lines.append(covered ? "가려짐: 예 — 그 지점 맨 위는 \(top)" : "가려짐: 아니오 (대상이 맨 위)")
        }
        if info["frame"] as? Bool == true {
            lines.append("iframe: 이 지점은 iframe 안이야. 안쪽 요소는 못 보지만 browser_click_at 은 닿아.")
        }
        lines.append("요소 체인 (맨 위 → 부모):")
        for (index, item) in chain.enumerated() {
            let hint = index < hints.count ? hints[index] as? [String: Any] : nil
            var listeners: [String] = []
            if item["onclickAttr"] as? Bool == true || hint?["prop"] as? Bool == true { listeners.append("onclick") }
            if hint?["react"] as? Bool == true { listeners.append("React onClick") }
            lines.append("  \(index) \(selectorLabel(item)) \"\(item["text"] as? String ?? "")\""
                + " cursor:\(item["cursor"] as? String ?? "?") pointer-events:\(item["pe"] as? String ?? "?")"
                + (listeners.isEmpty ? "" : " 리스너: " + listeners.joined(separator: ", ")))
        }
        if chain.isEmpty { lines.append("  (그 지점에 요소가 없어)") }
        lines.append("리스너는 onclick 과 React onClick 만 보여. addEventListener 로 붙인 건 페이지에서 알 수 없어서 cursor:pointer 가 힌트야.")
        return lines.joined(separator: "\n")
    }
}

extension FloatBrowserControl.Scripts {
    /// The text the locate script throws when nothing matches.
    static let notFoundMarker = "not found: no element matches"

    /// On-screen candidates: controls, script-bound clickables, then short text
    /// leaves. Field values are never listed. Needs `clickable` first.
    static let candidates = """
    const masks = typeof secrets === 'undefined' ? [] : (secrets || []);
    const scrub = s => masks.reduce((t, x) => x ? t.split(x).join('•••') : t, String(s));
    const vv = window.visualViewport;
    const scale = vv ? vv.scale : 1, ox = vv ? vv.offsetLeft : 0, oy = vv ? vv.offsetTop : 0;
    const vw = window.innerWidth, vh = window.innerHeight;
    const shown = n => ['INPUT', 'TEXTAREA', 'SELECT'].includes(n.tagName)
      ? (n.getAttribute('aria-label') || n.placeholder || n.name || '')
      : (n.getAttribute('aria-label') || n.innerText || n.title || n.alt || '');
    const describe = (n, kind) => {
      const r = n.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0 || r.bottom < 0 || r.right < 0 || r.top > vh || r.left > vw) return null;
      const st = getComputedStyle(n);
      if (st.visibility === 'hidden' || st.display === 'none') return null;
      const cls = (typeof n.className === 'string' ? n.className : '').trim().split(/\\s+/).filter(Boolean).slice(0, 2);
      return { kind, tag: n.tagName.toLowerCase(), id: n.id || '', cls,
        text: scrub(shown(n)).trim().replace(/\\s+/g, ' ').slice(0, 40),
        x: (r.left - ox) * scale, y: (r.top - oy) * scale, w: r.width * scale, h: r.height * scale,
        cursor: st.cursor, pe: st.pointerEvents };
    };
    const items = []; const seen = new Set();
    const add = (n, kind) => {
      if (seen.has(n) || items.length >= limit) return;
      seen.add(n);
      const d = describe(n, kind);
      if (d) items.push(d);
    };
    document.querySelectorAll(interactiveSelector).forEach(n => add(n, 'control'));
    extraClickables().forEach(n => add(n, 'clickable'));
    const all = document.body ? document.body.getElementsByTagName('*') : [];
    for (let i = 0; i < all.length && i < 8000 && items.length < limit; i++) {
      const n = all[i];
      if (n.children.length || seen.has(n)) continue;
      const t = (n.innerText || '').trim();
      if (t.length >= 1 && t.length <= 40) add(n, 'text');
    }
    return { width: vw, items };
    """

    /// The element chain at a target's center (after `locate`) or at view point
    /// (vx, vy). Marks the chain for `listenerProbe`.
    static let inspect = """
    const masks = typeof secrets === 'undefined' ? [] : (secrets || []);
    const scrub = s => masks.reduce((t, x) => x ? t.split(x).join('•••') : t, String(s));
    const vv = window.visualViewport;
    const s = vv ? vv.scale : 1, ox = vv ? vv.offsetLeft : 0, oy = vv ? vv.offsetTop : 0;
    const target = typeof el === 'undefined' ? null : el;
    let cx, cy;
    if (target) { const r = target.getBoundingClientRect(); cx = r.left + r.width / 2; cy = r.top + r.height / 2; }
    else { const css = window.innerWidth / viewWidth; cx = vx * css / s + ox; cy = vy * css / s + oy; }
    document.querySelectorAll('[data-floatinspect]').forEach(n => n.removeAttribute('data-floatinspect'));
    const top = document.elementFromPoint(cx, cy);
    const chain = [];
    for (let n = top; n && n !== document.documentElement && chain.length < 8; n = n.parentElement) {
      const st = getComputedStyle(n);
      const cls = (typeof n.className === 'string' ? n.className : '').trim().split(/\\s+/).filter(Boolean).slice(0, 2);
      const isField = ['INPUT', 'TEXTAREA', 'SELECT'].includes(n.tagName);
      n.setAttribute('data-floatinspect', String(chain.length));
      chain.push({ tag: n.tagName.toLowerCase(), id: n.id || '', cls,
        text: isField ? '' : scrub(n.innerText || n.getAttribute('aria-label') || '').trim().replace(/\\s+/g, ' ').slice(0, 40),
        cursor: st.cursor, pe: st.pointerEvents, onclickAttr: n.hasAttribute('onclick') });
    }
    return { x: (cx - ox) * s, y: (cy - oy) * s, width: window.innerWidth, chain,
      covered: target ? !(top && (top === target || target.contains(top))) : null,
      frame: !!top && top.tagName === 'IFRAME' };
    """

    /// Runs in the page world: React keeps handlers on page-side props.
    static let listenerProbe = """
    const out = [];
    document.querySelectorAll('[data-floatinspect]').forEach(n => {
      const i = Number(n.getAttribute('data-floatinspect'));
      const key = Object.keys(n).find(k => k.startsWith('__reactProps$'));
      const props = key ? n[key] : null;
      out[i] = { react: !!(props && (props.onClick || props.onMouseDown || props.onPointerDown)), prop: typeof n.onclick === 'function' };
      n.removeAttribute('data-floatinspect');
    });
    return Array.from(out, v => v || {});
    """
}
