import AppKit
import WebKit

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

    nonisolated struct Diagram: Hashable {
        let code: String
        /// Light lines and labels for a dark background.
        let isDark: Bool
    }

    nonisolated struct Math: Hashable {
        let latex: String
        let displayMode: Bool
        /// Light glyphs for a dark background. Exports ask for dark ones: their page is white.
        let isDark: Bool
    }

    /// Diagrams by their source. Each page renders one thing at a time, and a render that has
    /// started runs to its end (or into the watchdog).
    private(set) lazy var mermaid = ImageQueue<Diagram>(maxRunning: 1, countLimit: Cache.diagramCountLimit,
                                                        byteLimit: Cache.diagramByteLimit) { [weak self] diagram, done in
        self?.renderMermaid(diagram, completion: done)
        return nil
    }
    private(set) lazy var math = ImageQueue<Math>(maxRunning: 1, countLimit: Cache.diagramCountLimit,
                                                  byteLimit: Cache.diagramByteLimit) { [weak self] math, done in
        self?.renderMath(math, completion: done)
        return nil
    }

    private typealias Completion = @MainActor (LoadedImage?) -> Void
    /// The render that waits for its page to load.
    private var waitingMermaid: (diagram: Diagram, completion: Completion)?
    private var waitingMath: (math: Math, completion: Completion)?

    /// The markup that loads each page's library, and the configuration of the web views.
    private let mermaidLibrary: String
    private let katexLibrary: String
    private let configuration: () -> WKWebViewConfiguration

    private static let mermaidFromCDN = """
        <script src="\(CDN.mermaidJS)" integrity="\(CDN.mermaidJSIntegrity)" crossorigin="anonymous"></script>
        """
    private static let katexFromCDN = """
        <link rel="stylesheet" href="\(CDN.katexCSS)" integrity="\(CDN.katexCSSIntegrity)" crossorigin="anonymous">
        <script src="\(CDN.katexJS)" integrity="\(CDN.katexJSIntegrity)" crossorigin="anonymous"></script>
        """

    /// `nil` loads the library from the CDN. Tests bring stand-ins, which need no network.
    init(mermaidLibrary: String? = nil, katexLibrary: String? = nil,
         configuration: @escaping () -> WKWebViewConfiguration = { WKWebViewConfiguration() }) {
        self.mermaidLibrary = mermaidLibrary ?? Self.mermaidFromCDN
        self.katexLibrary = katexLibrary ?? Self.katexFromCDN
        self.configuration = configuration
        super.init()
    }

    private func pageConfiguration(messages: String...) -> WKWebViewConfiguration {
        let config = configuration()
        let userContentController = WKUserContentController()
        messages.forEach { userContentController.add(self, name: $0) }
        config.userContentController = userContentController
        // These pages are never in a window. By default WebKit suspends such a page after about
        // three seconds, and a render that was waiting for a font or a timer ended in the watchdog.
        if #available(macOS 14.0, *) { config.preferences.inactiveSchedulingPolicy = .none }
        return config
    }

    // MARK: - Mermaid

    private func renderMermaid(_ diagram: Diagram, completion: @escaping Completion) {
        guard mermaidReady, let webView = mermaidWebView else {
            waitingMermaid = (diagram, completion)
            setupMermaidWebView()
            return
        }

        // Document text reaches JavaScript as a JSON string literal, never hand-escaped into a
        // template literal. The old `replacingOccurrences` escaping matched by grapheme, so a
        // `${` followed by a combining mark stayed raw and opened a live substitution that ran
        // attacker code in this web view (security finding, 2026-11).
        guard let codeLiteral = Self.javaScriptStringLiteral(diagram.code) else { return completion(nil) }
        let id = makeRenderID()
        activeMermaid.start(id: id, callback: completion)
        startWatchdog(for: .mermaid, id: id)

        // L1: prefix with `void` so the statement result is `undefined`. renderMermaid is an async
        // JS function; without `void`, the call evaluates to a Promise that WKWebView cannot
        // serialize, so this completion fires with WKError 5 on EVERY render while the JS keeps
        // running and posts its result later via the mermaidResult handler. That advanced the queue
        // early, overwrote the active completion with the next item's closure, and delivered one
        // diagram's PNG to the wrong item. With `void`, this completion only fires on a genuine
        // JS error.
        webView.evaluateJavaScript("void renderMermaid(\(id), \(codeLiteral), \(diagram.isDark))") { [weak self] _, error in
            if error != nil {
                // Genuine error: fail this request (only if it is still the active one). A late
                // mermaidResult for it then carries a stale id.
                self?.takeCompletion(for: .mermaid, id: id)?(nil)
            }
        }
    }

    private func setupMermaidWebView() {
        guard mermaidWebView == nil else { return }

        let config = pageConfiguration(messages: "mermaidReady", "mermaidResult")
        let webView = WKWebView(frame: NSRect(origin: .zero, size: Self.pageSize), configuration: config)
        webView.navigationDelegate = self
        configureTransparentBackground(for: webView)
        mermaidWebView = webView

        let html = """
        <!DOCTYPE html>
        <html><head>
        \(mermaidLibrary)
        <style>
            html, body { background: transparent; }
            /* On a Mac with a mouse, scroll bars would cover the edge of a photo. */
            html { overflow: hidden; }
            /* Diagrams are fitted to this width, not to the view: see photograph(_:of:). */
            body { margin: 0; padding: 16px; width: \(Int(Self.pageSize.width) - 32)px; }
            .container { font-family: -apple-system, sans-serif; }
        </style>
        </head><body>
        <script>
            // L5: post mermaidReady from window.onload, which fires even when the CDN <script>
            // fails to load (offline or SRI mismatch). When mermaid is undefined, renderMermaid
            // throws and catches a ReferenceError, posting an ERROR result so the queued item
            // completes (as nil) instead of hanging.
            window.onload = function() {
                window.webkit.messageHandlers.mermaidReady.postMessage('ready');
            };

            // Every result carries the request id Swift passed in, so a late result (after the
            // watchdog gave up on it) can never complete another item. The page shows one diagram
            // at a time, for Swift to photograph, and a render that comes too late leaves it alone.
            let current = 0;
            async function renderMermaid(id, code, isDark) {
                const post = function(msg) {
                    msg.id = id;
                    window.webkit.messageHandlers.mermaidResult.postMessage(JSON.stringify(msg));
                };
                current = id;
                try {
                    const theme = isDark ? 'dark' : 'default';
                    mermaid.initialize({ startOnLoad: false, theme: theme });
                    const { svg } = await mermaid.render('diagram-' + id, code);
                    if (current !== id) { post({ error: 'superseded' }); return; }
                    const container = document.createElement('div');
                    container.className = 'container';
                    container.innerHTML = svg;
                    document.body.replaceChildren(container);

                    // A diagram that chose its own theme is made for the background of that theme.
                    // If that is a light one and the page is dark, or the other way round, the
                    // diagram brings it along: nobody could read its lines and labels otherwise.
                    const own = mermaid.mermaidAPI.getConfig();
                    if (own.theme !== theme) {
                        container.style.backgroundColor = own.themeVariables.background;
                        const [r, g, b] = getComputedStyle(container).backgroundColor.match(/[0-9.]+/g);
                        const isMadeForDark = 0.299 * r + 0.587 * g + 0.114 * b < 128;
                        if (isMadeForDark === isDark) container.style.backgroundColor = '';
                    }

                    // Wait for rendering
                    await new Promise(r => setTimeout(r, 100));
                    if (!container.isConnected) { post({ error: 'superseded' }); return; }
                    const svgEl = container.querySelector('svg');
                    if (!svgEl) { post({ error: 'no svg' }); return; }
                    const r = svgEl.getBoundingClientRect();
                    post({ x: r.left, y: r.top, w: r.width, h: r.height });
                } catch(e) {
                    post({ error: String(e && e.message) });
                }
            }
        </script>
        </body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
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

    /// The request whose result the Mermaid page is expected to post next.
    private var activeMermaid = ActiveRender<Completion>()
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
    private func takeCompletion(for pipeline: RenderPipeline, id: Int?) -> Completion? {
        let taken: Completion?
        switch pipeline {
        case .mermaid: taken = activeMermaid.take(id: id)
        case .katex: taken = activeKatex.take(id: id)
        }
        if taken != nil { cancelWatchdog(for: pipeline) }
        return taken
    }

    // MARK: - Render watchdog

    /// A render whose result never posts back (wedged content process, an img.onload that never
    /// fires) previously blocked its page forever — every subsequent render queued behind it and
    /// the session's diagrams/math were dead with no error. The watchdog fails the active item
    /// after a generous timeout, which starts the next one.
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

    /// Consuming the active completion fails the item and advances the queue. A late result for
    /// the timed-out item carries its own id, which is no longer the active one, so it is dropped
    /// instead of completing the next item.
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
    /// memory pressure, and it can simply crash). Tear the web view down and fail the render it
    /// was working on VISIBLY; the next one in the queue loads the page again. Without this handler
    /// the in-flight completion never ran and the pipeline hung for the rest of the session.
    fileprivate func handleWebContentProcessTermination(_ webView: WKWebView) {
        // The completion starts the next render, so the old page has to be gone by then.
        let interrupted: Completion?
        if webView === mermaidWebView {
            mermaidReady = false
            mermaidWebView = nil
            interrupted = waitingMermaid?.completion ?? takeCompletion(for: .mermaid, id: nil)
            waitingMermaid = nil
        } else if webView === katexWebView {
            katexReady = false
            katexWebView = nil
            interrupted = waitingMath?.completion ?? takeCompletion(for: .katex, id: nil)
            waitingMath = nil
        } else {
            return
        }
        interrupted?(nil)
    }

    // MARK: - KaTeX

    private func renderMath(_ math: Math, completion: @escaping Completion) {
        guard katexReady, let webView = katexWebView else {
            waitingMath = (math, completion)
            setupKatexWebView()
            return
        }
        guard let latexLiteral = Self.javaScriptStringLiteral(math.latex) else { return completion(nil) }
        let id = makeRenderID()
        activeKatex.start(id: id, callback: completion)
        startWatchdog(for: .katex, id: id)

        // Pass the isDark flag through to JS so the rendered glyph color matches the user's
        // current appearance. Light text on dark themes (and vice versa) — the WebView is
        // transparent so the text-color in the snapshot is what actually shows over the
        // surrounding NSTextView.
        webView.evaluateJavaScript("void renderMath(\(id), \(latexLiteral), \(math.displayMode), \(math.isDark))") { [weak self] _, error in
            if error != nil {
                self?.takeCompletion(for: .katex, id: id)?(nil)
            }
        }
    }

    private func setupKatexWebView() {
        guard katexWebView == nil else { return }

        let config = pageConfiguration(messages: "katexReady", "katexResult")
        let webView = WKWebView(frame: NSRect(origin: .zero, size: Self.pageSize), configuration: config)
        webView.navigationDelegate = self
        configureTransparentBackground(for: webView)
        katexWebView = webView

        let html = """
        <!DOCTYPE html>
        <html><head>
        \(katexLibrary)
        <style>
            html, body { background: transparent; margin: 0; padding: 0; }
            /* No scroll bars, as for diagrams. */
            html { overflow: hidden; }
            /* Formulas wrap at this width, not at that of the view: see photograph(_:of:). */
            body { width: \(Int(Self.pageSize.width))px; }
            /* color is set per-render via JS based on the user's current macOS appearance */
            .container { display: inline-block; padding: 1px 2px; font-size: 14px; }
        </style>
        </head><body>
        <script>
            window.onload = function() {
                window.webkit.messageHandlers.katexReady.postMessage('ready');
            };

            // A formula is kept as a picture, so a glyph whose font is still on its way would be
            // missing from it for good. Each font is waited for once, for a few seconds: after
            // that WebKit draws its glyphs in another one.
            const fontWaits = new Map();
            function fontsArrived() {
                const waits = [];
                document.fonts.forEach(function(font) {
                    if (font.status !== 'loading') return;
                    if (!fontWaits.has(font)) {
                        const patience = new Promise(function(resolve) { setTimeout(resolve, \(Self.fontPatience)); });
                        fontWaits.set(font, Promise.race([font.loaded, patience]).catch(function() {}));
                    }
                    waits.push(fontWaits.get(font));
                });
                return Promise.all(waits);
            }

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
                    // Laying out the formula is what starts the download of its fonts.
                    container.getBoundingClientRect();
                    // setTimeout instead of requestAnimationFrame — RAF callbacks don't fire in
                    // headless WKWebViews (no display loop). 16ms is enough for layout/font-metric
                    // calculations to settle.
                    fontsArrived().then(function() { setTimeout(function() {
                        if (!container.isConnected) { post({ error: 'superseded' }); return; }
                        const r = container.getBoundingClientRect();
                        post({ x: r.left, y: r.top, w: r.width, h: r.height });
                    }, 16); });
                } catch(e) {
                    post({ error: String(e && e.message) });
                }
            }
        </script>
        </body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    /// Milliseconds. Longer than WebKit hides text whose font is loading (3 seconds), and well
    /// within the watchdog's time.
    private static let fontPatience = 5_000

    private func configureTransparentBackground(for webView: WKWebView) {
        // Make snapshots transparent. `underPageBackgroundColor` is public; the older
        // `drawsBackground` switch is private, so only touch it if the selector exists. Its setter
        // starts with an underscore: a check for `setDrawsBackground:` never found it, and every
        // formula stood in a white box.
        if #available(macOS 12.0, *) {
            webView.underPageBackgroundColor = .clear
        }

        if webView.responds(to: NSSelectorFromString("_setDrawsBackground:")) {
            webView.setValue(false, forKey: "drawsBackground")
        }
    }

    /// The request whose result the KaTeX page is expected to post next.
    private var activeKatex = ActiveRender<Completion>()

    // MARK: - Taking the picture

    /// The size of the pages. Their content is laid out for this width, however large the view gets.
    private static let pageSize = NSSize(width: 800, height: 600)

    /// A picture of `rect` in the page, with as many pixels per point as the screen has unless
    /// `pixelsPerPoint` says otherwise. WebKit leaves out what lies outside the view, so the view
    /// grows to hold it all.
    ///
    /// Why not a canvas: WebKit does not let a page read one back (`toDataURL` throws) after an SVG
    /// with HTML in it was drawn there. KaTeX writes HTML, and so do most diagrams for their labels.
    private func photograph(_ rect: CGRect, of webView: WKWebView, pixelsPerPoint: Double? = nil, completion: @escaping @MainActor (NSImage?) -> Void) {
        webView.setFrameSize(NSSize(width: max(Self.pageSize.width, rect.maxX.rounded(.up)),
                                    height: max(Self.pageSize.height, rect.maxY.rounded(.up))))
        let configuration = WKSnapshotConfiguration()
        configuration.rect = rect
        if let pixelsPerPoint {
            // Asked for in points of the screen, which have one or two pixels each.
            configuration.snapshotWidth = NSNumber(value: rect.width * pixelsPerPoint / (NSScreen.main?.backingScaleFactor ?? 2))
        }
        webView.takeSnapshot(with: configuration) { image, _ in completion(image) }
    }

    /// The picture as a PNG file, which takes far less memory than the bitmap. Its size in points
    /// is its size in pixels.
    private static func compressed(_ image: NSImage) -> LoadedImage? {
        image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            .flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
            .flatMap { DocumentImage($0)?.loaded() }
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
            guard let waiting = waitingMermaid else { return }
            waitingMermaid = nil
            renderMermaid(waiting.diagram, completion: waiting.completion)

        case "mermaidResult":
            guard let message = RenderMessage.decode(bodyString), activeMermaid.id == message.id else { return }
            let id = message.id
            guard let rect = message.rect, let webView = mermaidWebView,
                  let scale = RenderBounds.diagramScale(width: rect.width, height: rect.height) else {
                takeCompletion(for: .mermaid, id: id)?(nil)
                return
            }
            // The watchdog keeps running until the picture comes back, and the completion is
            // taken by id then, so a picture that outlives its request completes nothing.
            photograph(rect, of: webView, pixelsPerPoint: scale) { [weak self] image in
                self?.takeCompletion(for: .mermaid, id: id)?(image.flatMap(Self.compressed))
            }

        case "katexReady":
            katexReady = true
            guard let waiting = waitingMath else { return }
            waitingMath = nil
            renderMath(waiting.math, completion: waiting.completion)

        case "katexResult":
            guard let message = RenderMessage.decode(bodyString), activeKatex.id == message.id else { return }
            let id = message.id
            guard let layout = message.rect, let webView = katexWebView,
                  let rect = RenderBounds.snapshotRect(x: layout.minX, y: layout.minY, width: layout.width, height: layout.height) else {
                takeCompletion(for: .katex, id: id)?(nil)
                return
            }
            photograph(rect, of: webView) { [weak self] image in
                let accepted = image.flatMap {
                    RenderBounds.acceptsBitmap($0) ? LoadedImage(image: $0, bytes: RenderBounds.byteCost(of: $0)) : nil
                }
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

/// A message posted by the Mermaid or KaTeX page: the request id plus the rect to photograph or an
/// error.
nonisolated struct RenderMessage: Decodable, Equatable {
    let id: Int
    var error: String?
    var x: Double?
    var y: Double?
    var w: Double?
    var h: Double?

    var rect: CGRect? {
        guard error == nil, let x, let y, let w, let h else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    static func decode(_ body: String) -> RenderMessage? {
        guard let data = body.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RenderMessage.self, from: data)
    }
}

/// Upper bounds on what one math or diagram render may allocate. The layout comes from the
/// document, so without these a few hundred em of rules or a huge diagram asked WebKit for a
/// picture of any size (security finding, 2026-12).
nonisolated enum RenderBounds {
    /// KaTeX: user-specified sizes are capped at this many em, macro expansion at this count.
    static let katexMaxSizeEm = 20
    static let katexMaxExpand = 1000
    /// KaTeX snapshot rect, in points.
    static let maxSnapshotDimension: Double = 4096
    static let maxSnapshotArea: Double = 2048 * 2048
    /// The picture of a diagram, in pixels. Larger diagrams are scaled down to fit.
    static let maxDiagramDimension: Double = 8192
    static let maxDiagramArea: Double = 4096 * 4096
    static let minDiagramScale = 0.1

    /// Pixels per point for the picture of a diagram with this layout: two, or fewer to fit. Nil when
    /// the layout is empty or not finite, or when the picture would be too small to read.
    static func diagramScale(width: Double, height: Double) -> Double? {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let scale = min(2, maxDiagramDimension / width, maxDiagramDimension / height, (maxDiagramArea / (width * height)).squareRoot())
        return scale >= minDiagramScale ? scale : nil
    }

    /// The snapshot rect for a KaTeX layout, or nil when it is empty, not finite, or too large.
    static func snapshotRect(x: Double, y: Double, width: Double, height: Double) -> CGRect? {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
              width > 0, height > 0,
              width <= maxSnapshotDimension, height <= maxSnapshotDimension,
              width * height <= maxSnapshotArea else { return nil }
        return CGRect(x: x, y: y, width: width + 1, height: height)
    }

    /// Any decoded result bitmap, in pixels: the limit every image file has to meet too.
    static func acceptsBitmap(pixelsWide: Int, pixelsHigh: Int) -> Bool {
        ImageLimits.acceptsBitmap(pixelsWide: pixelsWide, pixelsHigh: pixelsHigh)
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
