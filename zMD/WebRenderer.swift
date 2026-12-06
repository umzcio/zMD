import AppKit
import WebKit
import CryptoKit

/// No-op stub — replaces the debug-trace logging used to diagnose the headless-WebView
/// requestAnimationFrame issue. Kept (vs deleted) so the call sites remain greppable; @inline
/// makes the optimizer remove the calls in Release.
@inline(__always) nonisolated func _zmdNoop(_ msg: String) { _ = msg }

/// Headless WKWebView-based renderer for Mermaid diagrams and KaTeX math
@MainActor
class WebRenderer: NSObject {
    static let shared = WebRenderer()

    private var mermaidWebView: WKWebView?
    private var katexWebView: WKWebView?
    private var mermaidReady = false
    private var katexReady = false
    private var imageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        // Use the shared Cache constants — this cache previously hardcoded countLimit=100, the
        // exact thrash value Cache.diagramCountLimit was raised to 2000 to fix.
        cache.countLimit = Cache.diagramCountLimit
        cache.totalCostLimit = Cache.diagramByteLimit
        return cache
    }()

    /// Estimated in-memory byte cost of a rendered image, so the cache's totalCostLimit is
    /// actually enforced (setObject without a cost leaves the byte cap inert). Counted in
    /// pixels, not points: a 2x snapshot holds four times what its point size suggests.
    private static func imageCost(_ image: NSImage) -> Int {
        RenderBounds.byteCost(of: image)
    }
    private var pendingMermaid: [(String, (NSImage?) -> Void)] = []
    private var pendingKatex: [(String, Bool, Bool, (NSImage?) -> Void)] = []

    // Render queues to prevent concurrent requests from overwriting completions
    private var mermaidRenderQueue: [(code: String, key: String, completion: (NSImage?) -> Void)] = []
    private var isMermaidRendering = false
    private var katexRenderQueue: [(latex: String, displayMode: Bool, isDark: Bool, key: String, completion: (NSImage?) -> Void)] = []
    private var isKatexRendering = false

    private override init() {
        super.init()
    }

    // MARK: - Cache

    private func cacheKey(for input: String, prefix: String) -> String {
        let hash = SHA256.hash(data: Data(input.utf8))
        return prefix + hash.compactMap { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Mermaid

    func renderMermaid(_ code: String, completion: @escaping (NSImage?) -> Void) {
        let key = cacheKey(for: code, prefix: "mermaid-")
        if let cached = imageCache.object(forKey: key as NSString) {
            completion(cached)
            return
        }

        if !mermaidReady {
            pendingMermaid.append((code, completion))
            setupMermaidWebView()
            return
        }

        executeMermaidRender(code: code, key: key, completion: completion)
    }

    private func setupMermaidWebView() {
        guard mermaidWebView == nil else { return }

        let config = WKWebViewConfiguration()
        let userContentController = WKUserContentController()
        userContentController.add(self, name: "mermaidReady")
        userContentController.add(self, name: "mermaidResult")
        config.userContentController = userContentController

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        webView.navigationDelegate = self
        mermaidWebView = webView

        let html = """
        <!DOCTYPE html>
        <html><head>
        <script src="\(CDN.mermaidJS)" integrity="\(CDN.mermaidJSIntegrity)" crossorigin="anonymous"></script>
        <style>
            body { background: white; margin: 0; padding: 16px; }
            .container { font-family: -apple-system, sans-serif; }
        </style>
        </head><body>
        <script>
            // L5: post mermaidReady from window.onload (which fires even when the CDN <script>
            // fails to load — offline or SRI mismatch), and guard mermaid.initialize. Previously
            // a top-level `mermaid.initialize(...)` threw ReferenceError when the script failed,
            // aborting this block before postMessage, so mermaidReady never posted and the Swift
            // pendingMermaid queue grew unbounded with "Rendering diagram..." stuck forever.
            // When mermaid is undefined, renderMermaid's await below throws and is caught, posting
            // an ERROR result so the queued item completes (as nil) instead of hanging.
            window.onload = function() {
                try {
                    if (typeof mermaid !== 'undefined') {
                        mermaid.initialize({ startOnLoad: false, theme: 'default' });
                    }
                } catch (e) {}
                window.webkit.messageHandlers.mermaidReady.postMessage('ready');
            };

            // Every result carries the request id Swift passed in, so a late result (after the
            // watchdog gave up on it) can never complete another item. Each render gets its own
            // container and Mermaid element id, so overlapping renders never read each other's
            // SVG. The canvas is capped at MAX_DIM per side and MAX_AREA pixels whatever size the
            // diagram lays out at: a larger diagram is scaled down, an absurd one is refused.
            const MAX_DIM = \(Int(RenderBounds.maxCanvasDimension));
            const MAX_AREA = \(Int(RenderBounds.maxCanvasArea));
            const MIN_SCALE = \(RenderBounds.minCanvasScale);
            async function renderMermaid(id, code) {
                const container = document.createElement('div');
                container.className = 'container';
                document.body.appendChild(container);
                const finish = function(msg) {
                    container.remove();
                    msg.id = id;
                    window.webkit.messageHandlers.mermaidResult.postMessage(JSON.stringify(msg));
                };
                try {
                    const { svg } = await mermaid.render('diagram-' + id, code);
                    container.innerHTML = svg;

                    // Wait for rendering
                    await new Promise(r => setTimeout(r, 100));

                    // Convert SVG to canvas to get PNG
                    const svgEl = container.querySelector('svg');
                    if (!svgEl) { finish({ error: 'no svg' }); return; }

                    const bbox = svgEl.getBoundingClientRect();
                    const w = bbox.width, h = bbox.height;
                    if (!(isFinite(w) && isFinite(h) && w > 0 && h > 0)) { finish({ error: 'empty' }); return; }
                    const scale = Math.min(2, MAX_DIM / w, MAX_DIM / h, Math.sqrt(MAX_AREA / (w * h)));
                    if (!(scale >= MIN_SCALE)) { finish({ error: 'too large' }); return; }
                    const canvas = document.createElement('canvas');
                    canvas.width = Math.max(1, Math.floor(w * scale));
                    canvas.height = Math.max(1, Math.floor(h * scale));
                    const ctx = canvas.getContext('2d');
                    ctx.scale(scale, scale);

                    const svgData = new XMLSerializer().serializeToString(svgEl);
                    const svgBlob = new Blob([svgData], { type: 'image/svg+xml;charset=utf-8' });
                    const url = URL.createObjectURL(svgBlob);
                    const img = new Image();
                    img.onload = function() {
                        ctx.drawImage(img, 0, 0);
                        URL.revokeObjectURL(url);
                        finish({ data: canvas.toDataURL('image/png') });
                    };
                    img.onerror = function() {
                        URL.revokeObjectURL(url);
                        finish({ error: 'image' });
                    };
                    img.src = url;
                } catch(e) {
                    finish({ error: String(e && e.message) });
                }
            }
        </script>
        </body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    private func executeMermaidRender(code: String, key: String, completion: @escaping (NSImage?) -> Void) {
        mermaidRenderQueue.append((code: code, key: key, completion: completion))
        processNextMermaidRender()
    }

    /// `text` as a JavaScript string literal (`"…"`), for splicing into `evaluateJavaScript`.
    /// JSON string syntax is a subset of JavaScript string syntax, and the serializer escapes
    /// per code unit — quotes, backslashes and control characters can never end the literal,
    /// whatever combining marks sit next to them. U+2028/U+2029 are escaped as well for
    /// engines that predate ES2019's JSON superset.
    nonisolated static func javaScriptStringLiteral(_ text: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return json
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028", options: .literal)
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029", options: .literal)
    }

    private func processNextMermaidRender() {
        guard !isMermaidRendering, !mermaidRenderQueue.isEmpty else { return }
        guard let webView = mermaidWebView else {
            // Drain queue with nil
            let queue = mermaidRenderQueue
            mermaidRenderQueue = []
            queue.forEach { $0.completion(nil) }
            return
        }

        isMermaidRendering = true
        let item = mermaidRenderQueue.removeFirst()

        // Document text reaches JavaScript as a JSON string literal, never hand-escaped into a
        // template literal. The old `replacingOccurrences` escaping matched by grapheme, so a
        // `${` followed by a combining mark stayed raw and opened a live substitution that ran
        // attacker code in this web view (security finding, 2026-11).
        guard let codeLiteral = Self.javaScriptStringLiteral(item.code) else {
            item.completion(nil)
            isMermaidRendering = false
            processNextMermaidRender()
            return
        }

        let id = makeRenderID()
        activeMermaid.start(id: id) { [weak self] image in
            if let image = image {
                self?.imageCache.setObject(image, forKey: item.key as NSString, cost: Self.imageCost(image))
            }
            item.completion(image)
            self?.isMermaidRendering = false
            self?.processNextMermaidRender()
        }
        startWatchdog(for: .mermaid, id: id)

        // L1: prefix with `void` so the statement result is `undefined`. renderMermaid is an async
        // JS function; without `void`, the call evaluates to a Promise that WKWebView cannot
        // serialize, so this completion fires with WKError 5 on EVERY render while the JS keeps
        // running and posts its result later via the mermaidResult handler. That advanced the queue
        // early, overwrote the active completion with the next item's closure, and delivered one
        // diagram's PNG to the wrong item — poisoning the SHA256 image cache for the session. With
        // `void`, this completion only fires on a genuine JS error.
        webView.evaluateJavaScript("void renderMermaid(\(id), \(codeLiteral))") { [weak self] _, error in
            if error != nil {
                // Genuine error: fail this request (only if it is still the active one) and
                // advance the queue. A late mermaidResult for it then carries a stale id.
                self?.takeCompletion(for: .mermaid, id: id)?(nil)
            }
        }
    }

    /// The request whose result the Mermaid page is expected to post next.
    private var activeMermaid = ActiveRender<(NSImage?) -> Void>()
    private var lastRenderID = 0

    private func makeRenderID() -> Int {
        lastRenderID &+= 1
        return lastRenderID
    }

    /// Takes the completion of the active request on `pipeline`, but only when `id` is that
    /// request's id (nil takes whatever is active: process termination). The slot and the
    /// watchdog are cleared BEFORE the caller invokes the completion. The completion starts the
    /// next queued item synchronously and stores that item's completion in the same slot, so
    /// clearing the slot afterwards (as this code used to) wiped it, and rendering stalled for
    /// the rest of the session.
    private func takeCompletion(for pipeline: RenderPipeline, id: Int?) -> ((NSImage?) -> Void)? {
        let taken: ((NSImage?) -> Void)?
        switch pipeline {
        case .mermaid: taken = activeMermaid.take(id: id)
        case .katex: taken = activeKatex.take(id: id)
        }
        if taken != nil { cancelWatchdog(for: pipeline) }
        return taken
    }

    // MARK: - Render watchdog

    /// A render whose result never posts back (wedged content process, an img.onload that never
    /// fires) previously left isMermaidRendering/isKatexRendering stuck true forever — every
    /// subsequent render queued behind it and the session's diagrams/math were dead with no
    /// error. The watchdog fails the active item after a generous timeout and advances the queue.
    private static let renderWatchdogTimeout: TimeInterval = 15

    private enum RenderPipeline { case mermaid, katex }

    private var mermaidWatchdogTimer: Timer?
    private var katexWatchdogTimer: Timer?

    private func startWatchdog(for pipeline: RenderPipeline, id: Int) {
        // `self?.method()` rather than `guard let self` inside the Task — the guard-let form is
        // rejected as "reference to captured var 'self'" by the older Swift toolchain CI builds
        // with.
        let timer = Timer.scheduledTimer(withTimeInterval: Self.renderWatchdogTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.watchdogFired(for: pipeline, id: id)
            }
        }
        switch pipeline {
        case .mermaid:
            mermaidWatchdogTimer?.invalidate()
            mermaidWatchdogTimer = timer
        case .katex:
            katexWatchdogTimer?.invalidate()
            katexWatchdogTimer = timer
        }
    }

    /// Consuming the active completion fails the item, resets the isRendering flag, and
    /// advances the queue. A late result for the timed-out item carries its own id, which is
    /// no longer the active one, so it is dropped instead of completing the next item.
    private func watchdogFired(for pipeline: RenderPipeline, id: Int) {
        takeCompletion(for: pipeline, id: id)?(nil)
    }

    private func cancelWatchdog(for pipeline: RenderPipeline) {
        switch pipeline {
        case .mermaid:
            mermaidWatchdogTimer?.invalidate()
            mermaidWatchdogTimer = nil
        case .katex:
            katexWatchdogTimer?.invalidate()
            katexWatchdogTimer = nil
        }
    }

    /// The headless content process died (WebKit kills background/occluded processes under
    /// memory pressure, and it can simply crash). Fail everything in flight VISIBLY and tear the
    /// web view down — the next render request rebuilds it from scratch. Without this handler the
    /// in-flight completion never ran and the pipeline hung for the rest of the session.
    fileprivate func handleWebContentProcessTermination(_ webView: WKWebView) {
        if webView === mermaidWebView {
            cancelWatchdog(for: .mermaid)
            mermaidReady = false
            mermaidWebView = nil   // must be nil BEFORE draining so processNext drains, not evaluates
            let pending = pendingMermaid
            pendingMermaid = []
            pending.forEach { $0.1(nil) }
            if let cb = takeCompletion(for: .mermaid, id: nil) {
                cb(nil)            // resets isMermaidRendering, advances (and drains) the queue
            } else {
                processNextMermaidRender()
            }
        } else if webView === katexWebView {
            cancelWatchdog(for: .katex)
            katexReady = false
            katexWebView = nil
            let pending = pendingKatex
            pendingKatex = []
            pending.forEach { $0.3(nil) }
            if let cb = takeCompletion(for: .katex, id: nil) {
                cb(nil)
            } else {
                processNextKatexRender()
            }
        }
    }

    // MARK: - KaTeX

    func renderMath(_ latex: String, displayMode: Bool, forceLightTheme: Bool = false, completion: @escaping (NSImage?) -> Void) {
        // Detect appearance at render time so dark-mode users get light-on-transparent math.
        // Cache key includes appearance so flipping themes triggers a re-render rather than
        // serving stale-color images. `forceLightTheme: true` is used by exports (PDF/RTF/print
        // on a white page) — without it, dark-mode renders produce near-invisible glyphs in PDF.
        let isDark = forceLightTheme
            ? false
            : NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let key = cacheKey(for: latex + (displayMode ? "-display" : "-inline") + (isDark ? "-dk" : "-lt"), prefix: "math-")
        if let cached = imageCache.object(forKey: key as NSString) {
            _zmdNoop("[WebRenderer] renderMath cache HIT for: \(latex)")
            completion(cached)
            return
        }

        if !katexReady {
            _zmdNoop("[WebRenderer] renderMath QUEUED (KaTeX not ready) for: \(latex)")
            pendingKatex.append((latex, displayMode, forceLightTheme, completion))
            setupKatexWebView()
            return
        }

        _zmdNoop("[WebRenderer] renderMath EXECUTING for: \(latex)")
        executeKatexRender(latex: latex, displayMode: displayMode, isDark: isDark, key: key, completion: completion)
    }

    private func setupKatexWebView() {
        guard katexWebView == nil else { return }
        _zmdNoop("[WebRenderer] setupKatexWebView called")

        let config = WKWebViewConfiguration()
        let userContentController = WKUserContentController()
        userContentController.add(self, name: "katexReady")
        userContentController.add(self, name: "katexResult")
        config.userContentController = userContentController

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 400), configuration: config)
        webView.navigationDelegate = self
        configureTransparentBackground(for: webView)
        katexWebView = webView

        // Why takeSnapshot instead of canvas/toDataURL: the previous implementation rendered
        // KaTeX into a container, wrapped container.outerHTML in <svg><foreignObject>, drew the
        // SVG onto a canvas, and called toDataURL. That path silently fails in WebKit because
        // (a) the foreignObject doesn't inherit the page's <link>'d KaTeX CSS, and (b) drawing
        // SVG with foreignObject onto a canvas taints the canvas, so toDataURL throws — the
        // throw escapes the JS try/catch, no message ever posts back, and the Swift placeholder
        // stays on screen forever. Instead: JS just renders KaTeX (with proper CSS applied) and
        // posts back the container's bounding rect. Swift uses WKWebView.takeSnapshot to capture
        // that rect, which respects all loaded CSS and works reliably.
        let html = """
        <!DOCTYPE html>
        <html><head>
        <link rel="stylesheet" href="\(CDN.katexCSS)" integrity="\(CDN.katexCSSIntegrity)" crossorigin="anonymous">
        <script src="\(CDN.katexJS)" integrity="\(CDN.katexJSIntegrity)" crossorigin="anonymous"></script>
        <style>
            html, body { background: transparent; margin: 0; padding: 0; }
            /* color is set per-render via JS based on the user's current macOS appearance */
            .container { display: inline-block; padding: 1px 2px; font-size: 14px; }
        </style>
        </head><body>
        <script>
            window.onload = function() {
                window.webkit.messageHandlers.katexReady.postMessage('ready');
            };

            // Results carry the request id (see renderMermaid). Only one container exists at a
            // time: a new render removes the old one, so a superseded render measures nothing.
            // maxSize caps user-specified sizes (rules, kerns, …) in em; Swift also refuses to
            // snapshot a rect beyond RenderBounds whatever the layout came to.
            function renderMath(id, latex, displayMode, isDark) {
                const post = function(msg) {
                    msg.id = id;
                    window.webkit.messageHandlers.katexResult.postMessage(JSON.stringify(msg));
                };
                try {
                    document.querySelectorAll('.container').forEach(function(e) { e.remove(); });
                    const container = document.createElement('div');
                    container.className = 'container';
                    document.body.appendChild(container);
                    container.style.color = isDark ? '#e8e8e8' : '#1a1a1a';
                    katex.render(latex, container, {
                        displayMode: displayMode,
                        throwOnError: false,
                        maxSize: \(RenderBounds.katexMaxSizeEm),
                        maxExpand: \(RenderBounds.katexMaxExpand)
                    });
                    // setTimeout instead of requestAnimationFrame — RAF callbacks don't fire in
                    // headless WKWebViews (no display loop). 16ms is enough for layout/font-metric
                    // calculations to settle.
                    setTimeout(function() {
                        if (!container.isConnected) { post({ error: 'superseded' }); return; }
                        const r = container.getBoundingClientRect();
                        post({ x: r.left, y: r.top, w: r.width, h: r.height });
                    }, 16);
                } catch(e) {
                    post({ error: String(e && e.message) });
                }
            }
        </script>
        </body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    private func configureTransparentBackground(for webView: WKWebView) {
        // Make snapshots transparent. `underPageBackgroundColor` is public; the older
        // `drawsBackground` switch is private, so only touch it if the selector exists.
        if #available(macOS 12.0, *) {
            webView.underPageBackgroundColor = .clear
        }

        if webView.responds(to: NSSelectorFromString("setDrawsBackground:")) {
            webView.setValue(false, forKey: "drawsBackground")
        }
    }

    private func executeKatexRender(latex: String, displayMode: Bool, isDark: Bool, key: String, completion: @escaping (NSImage?) -> Void) {
        katexRenderQueue.append((latex: latex, displayMode: displayMode, isDark: isDark, key: key, completion: completion))
        processNextKatexRender()
    }

    private func processNextKatexRender() {
        guard !isKatexRendering, !katexRenderQueue.isEmpty else { return }
        guard let webView = katexWebView else {
            let queue = katexRenderQueue
            katexRenderQueue = []
            queue.forEach { $0.completion(nil) }
            return
        }

        isKatexRendering = true
        let item = katexRenderQueue.removeFirst()

        guard let latexLiteral = Self.javaScriptStringLiteral(item.latex) else {
            item.completion(nil)
            isKatexRendering = false
            processNextKatexRender()
            return
        }

        let id = makeRenderID()
        activeKatex.start(id: id) { [weak self] image in
            if let image = image {
                self?.imageCache.setObject(image, forKey: item.key as NSString, cost: Self.imageCost(image))
            }
            item.completion(image)
            self?.isKatexRendering = false
            self?.processNextKatexRender()
        }
        startWatchdog(for: .katex, id: id)

        // Pass the isDark flag through to JS so the rendered glyph color matches the user's
        // current appearance. Light text on dark themes (and vice versa) — the WebView is
        // transparent so the text-color in the snapshot is what actually shows over the
        // surrounding NSTextView.
        webView.evaluateJavaScript("void renderMath(\(id), \(latexLiteral), \(item.displayMode), \(item.isDark))") { [weak self] _, error in
            if error != nil {
                self?.takeCompletion(for: .katex, id: id)?(nil)
            }
        }
    }

    /// The request whose result the KaTeX page is expected to post next.
    private var activeKatex = ActiveRender<(NSImage?) -> Void>()

    // MARK: - Base64 Decode Helper

    private func imageFromBase64DataURL(_ dataURL: String) -> NSImage? {
        guard dataURL.hasPrefix("data:image/png;base64,") else { return nil }
        let base64 = String(dataURL.dropFirst("data:image/png;base64,".count))
        guard let data = Data(base64Encoded: base64) else { return nil }
        return NSImage(data: data)
    }
}

// MARK: - WKScriptMessageHandler

extension WebRenderer: WKScriptMessageHandler {
    nonisolated func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        Task { @MainActor in
            handleMessage(name: message.name, body: message.body)
        }
    }

    private func handleMessage(name: String, body: Any) {
        guard let bodyString = body as? String else { return }

        switch name {
        case "mermaidReady":
            mermaidReady = true
            // Process pending renders
            let pending = pendingMermaid
            pendingMermaid = []
            for (code, completion) in pending {
                renderMermaid(code, completion: completion)
            }

        case "mermaidResult":
            guard let message = RenderMessage.decode(bodyString), activeMermaid.id == message.id else { return }
            var image: NSImage?
            if message.error == nil, let data = message.data, let decoded = imageFromBase64DataURL(data),
               RenderBounds.acceptsBitmap(decoded) {
                image = decoded
            }
            takeCompletion(for: .mermaid, id: message.id)?(image)

        case "katexReady":
            _zmdNoop("[WebRenderer] katexReady — flushing \(pendingKatex.count) pending render(s)")
            katexReady = true
            let pending = pendingKatex
            pendingKatex = []
            for (latex, displayMode, forceLightTheme, completion) in pending {
                renderMath(latex, displayMode: displayMode, forceLightTheme: forceLightTheme, completion: completion)
            }

        case "katexResult":
            guard let message = RenderMessage.decode(bodyString), activeKatex.id == message.id else { return }
            guard message.error == nil,
                  let x = message.x, let y = message.y, let w = message.w, let h = message.h,
                  let rect = RenderBounds.snapshotRect(x: x, y: y, width: w, height: h),
                  let webView = katexWebView else {
                takeCompletion(for: .katex, id: message.id)?(nil)
                return
            }
            // The watchdog keeps running until the snapshot comes back, and the completion is
            // taken by id then, so a snapshot that outlives its request completes nothing.
            let snapshotConfig = WKSnapshotConfiguration()
            snapshotConfig.rect = rect
            let id = message.id
            webView.takeSnapshot(with: snapshotConfig) { [weak self] image, _ in
                let accepted = image.flatMap { RenderBounds.acceptsBitmap($0) ? $0 : nil }
                self?.takeCompletion(for: .katex, id: id)?(accepted)
            }

        default:
            break
        }
    }
}

// MARK: - WKNavigationDelegate

extension WebRenderer: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        _zmdNoop("[WebRenderer] WKNav didFail: \(error)")
    }
    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        _zmdNoop("[WebRenderer] WKNav didFailProvisional: \(error)")
    }
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        _zmdNoop("[WebRenderer] WKNav didFinish")
    }
    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        _zmdNoop("[WebRenderer] WKNav didStartProvisional")
    }
    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in
            self.handleWebContentProcessTermination(webView)
        }
    }
}

// MARK: - Notification

extension Notification.Name {
    static let diagramRendered = Notification.Name("diagramRendered")
}

// MARK: - Render bookkeeping (pure, unit-tested)

/// The single in-flight request of one render pipeline: its id and completion. `take(id:)` hands
/// the completion out once, and only for the matching id, so a result that arrives after its
/// request timed out (and another took its place) is ignored.
nonisolated struct ActiveRender<Callback> {
    private(set) var id: Int?
    private var callback: Callback?

    mutating func start(id: Int, callback: Callback) {
        self.id = id
        self.callback = callback
    }

    /// The completion if `id` names the active request (nil matches any), clearing the slot.
    mutating func take(id: Int?) -> Callback? {
        guard let active = self.id, id == nil || id == active, let callback else { return nil }
        self.id = nil
        self.callback = nil
        return callback
    }
}

/// A message posted by the Mermaid or KaTeX page: the request id plus a PNG data URL (Mermaid),
/// a rect to snapshot (KaTeX) or an error.
nonisolated struct RenderMessage: Decodable, Equatable {
    let id: Int
    var data: String?
    var error: String?
    var x: Double?
    var y: Double?
    var w: Double?
    var h: Double?

    static func decode(_ body: String) -> RenderMessage? {
        guard let data = body.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RenderMessage.self, from: data)
    }
}

/// Upper bounds on what one math or diagram render may allocate. The layout comes from the
/// document, so without these a few hundred em of rules or a huge diagram asked WebKit for a
/// snapshot or canvas of any size (security finding, 2026-12).
nonisolated enum RenderBounds {
    /// KaTeX: user-specified sizes are capped at this many em, macro expansion at this count.
    static let katexMaxSizeEm = 20
    static let katexMaxExpand = 1000
    /// KaTeX snapshot rect, in points.
    static let maxSnapshotDimension: Double = 4096
    static let maxSnapshotArea: Double = 2048 * 2048
    /// Mermaid canvas, in pixels. Larger diagrams are scaled down to fit; one that would need a
    /// scale below `minCanvasScale` is refused.
    static let maxCanvasDimension: Double = 8192
    static let maxCanvasArea: Double = 4096 * 4096
    static let minCanvasScale = 0.1
    /// Any decoded result bitmap, in pixels. A 2x snapshot of the largest rect, or the largest
    /// Mermaid canvas, is about 4096 x 4096 pixels; this leaves room for a 3x display.
    static let maxBitmapDimension = 8192 + 2
    static let maxBitmapArea = 4096 * 4096 * 2

    /// The snapshot rect for a KaTeX layout, or nil when it is empty, not finite, or too large.
    static func snapshotRect(x: Double, y: Double, width: Double, height: Double) -> CGRect? {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
              width > 0, height > 0,
              width <= maxSnapshotDimension, height <= maxSnapshotDimension,
              width * height <= maxSnapshotArea else { return nil }
        return CGRect(x: x, y: y, width: width + 1, height: height)
    }

    static func acceptsBitmap(pixelsWide: Int, pixelsHigh: Int) -> Bool {
        guard pixelsWide > 0, pixelsHigh > 0,
              pixelsWide <= maxBitmapDimension, pixelsHigh <= maxBitmapDimension else { return false }
        return pixelsWide * pixelsHigh <= maxBitmapArea
    }

    /// Bytes `image` occupies decoded: the largest representation's pixels x 4, or, when no
    /// representation reports pixels, the point size at 2x (x 4 pixels per point, x 4 bytes).
    static func byteCost(of image: NSImage) -> Int {
        let pixels = image.representations
            .map { rep -> Int in
                guard rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return 0 }
                return rep.pixelsWide.multipliedReportingOverflow(by: rep.pixelsHigh).partialValue
            }
            .max() ?? 0
        if pixels > 0 { return max(1, pixels.multipliedReportingOverflow(by: 4).partialValue) }
        let points = Double(image.size.width) * Double(image.size.height)
        guard points.isFinite, points > 0 else { return 1 }
        return Int(min(points * 16, Double(Int.max / 2)))
    }

    static func acceptsBitmap(_ image: NSImage) -> Bool {
        let reps = image.representations
        guard !reps.isEmpty else { return false }
        return reps.allSatisfy { rep in
            // Some representations report no pixel counts; fall back to the point size at 2x.
            let w = rep.pixelsWide > 0 ? rep.pixelsWide : Int(min(rep.size.width * 2, 1e9))
            let h = rep.pixelsHigh > 0 ? rep.pixelsHigh : Int(min(rep.size.height * 2, 1e9))
            return acceptsBitmap(pixelsWide: w, pixelsHigh: h)
        }
    }
}
