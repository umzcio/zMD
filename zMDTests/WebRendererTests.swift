import AppKit
import WebKit
import XCTest
@testable import zMD

/// What formulas and diagrams look like once they are pictures. The renderer's own pages run in
/// real web views; only KaTeX and Mermaid are replaced, by stand-ins that need no network.
nonisolated final class WebRendererTests: XCTestCase {
    /// How long a web view may take to start on a busy machine.
    private static let patience: TimeInterval = 30

    @MainActor
    private func render<Key>(_ key: Key, on queue: ImageQueue<Key>, within seconds: TimeInterval = patience) -> (finished: Bool, image: NSImage?) {
        let result = Box<(finished: Bool, image: NSImage?)>((false, nil))
        _ = queue.request(key) { result.value = (true, $0?.image) }
        waitOnMain(seconds) { result.value.finished }
        return result.value
    }

    /// `image` drawn on nothing, to read its pixels.
    @MainActor
    private func bitmap(_ image: NSImage) throws -> NSBitmapImageRep {
        let (width, height) = (Int(image.size.width), Int(image.size.height))
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        return rep
    }

    @MainActor
    private func pixels(_ image: NSImage) throws -> [NSColor] {
        let bitmap = try bitmap(image)
        return (0..<bitmap.pixelsHigh).flatMap { y in (0..<bitmap.pixelsWide).compactMap { x in bitmap.colorAt(x: x, y: y) } }
    }

    private enum Paint: Equatable { case nothing, black, darkGray, white, red, blue, other(NSColor?) }

    /// What `image` shows `x` points from its left and `y` from its top, or, if negative, from the
    /// other side.
    @MainActor
    private func paint(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) -> Paint {
        let color = bitmap.colorAt(x: x < 0 ? bitmap.pixelsWide + x : x, y: y < 0 ? bitmap.pixelsHigh + y : y)
        guard let color else { return .other(nil) }
        func matches(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> Bool {
            color.alphaComponent > 0.98 && abs(color.redComponent - red) < 0.15 && abs(color.greenComponent - green) < 0.15 && abs(color.blueComponent - blue) < 0.15
        }
        if color.alphaComponent < 0.02 { return .nothing }
        if matches(0, 0, 0) { return .black }
        if matches(0.2, 0.2, 0.2) { return .darkGray }
        if matches(1, 1, 1) { return .white }
        if matches(1, 0, 0) { return .red }
        if matches(0, 0, 1) { return .blue }
        return .other(color)
    }

    // MARK: - Formulas

    /// Writes the source, in large letters.
    private static let plainKaTeX = """
        <script>window.katex = { render: function(latex, element) {
            element.style.fontSize = '40px';
            element.textContent = latex;
        } };</script>
        """

    @MainActor
    func testFormulasAreTransparentAroundTheirGlyphs() throws {
        let renderer = WebRenderer(katexLibrary: Self.plainKaTeX)
        for isDark in [true, false] {
            let image = try XCTUnwrap(render(.init(latex: "MMM", displayMode: true, isDark: isDark), on: renderer.math).image)
            let colors = try pixels(image)
            XCTAssertEqual(try XCTUnwrap(colors.first).alphaComponent, 0, accuracy: 0.01, "dark \(isDark): the corner")
            let glyphs = colors.filter { $0.alphaComponent > 0.95 }
            XCTAssertGreaterThan(glyphs.count, 100, "dark \(isDark)")
            XCTAssertLessThan(glyphs.count, colors.count / 2, "dark \(isDark)")
            for color in glyphs { XCTAssertEqual(color.redComponent, isDark ? 0.91 : 0.1, accuracy: 0.12, "dark \(isDark)") }
        }
    }

    /// Serves one font to a web view: after a while, or never.
    @MainActor
    private final class FontServer: NSObject, WKURLSchemeHandler {
        static let scheme = "zmd-test"
        private let delay: TimeInterval?
        private var stopped = Set<ObjectIdentifier>()
        private(set) var requests = 0

        init(delay: TimeInterval?) { self.delay = delay }

        /// Writes the source in a font that has to be fetched, and that shows nothing until it is there.
        var katex: String {
            """
            <style>@font-face { font-family: Late; font-display: block; src: url(\(Self.scheme)://fonts/late.ttf); }</style>
            <script>window.katex = { render: function(latex, element) {
                element.style.font = '40px Late, sans-serif';
                element.textContent = latex;
            } };</script>
            """
        }

        func configuration() -> WKWebViewConfiguration {
            let configuration = WKWebViewConfiguration()
            configuration.setURLSchemeHandler(self, forURLScheme: Self.scheme)
            return configuration
        }

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            requests += 1
            guard let delay, let url = task.request.url,
                  let font = try? Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")),
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Access-Control-Allow-Origin": "*", "Content-Type": "font/ttf"]) else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, !self.stopped.contains(ObjectIdentifier(task)) else { return }
                task.didReceive(response)
                task.didReceive(font)
                task.didFinish()
            }
        }

        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) { stopped.insert(ObjectIdentifier(task)) }
    }

    @MainActor
    private func visiblePixels(_ image: NSImage) throws -> Int { try pixels(image).filter { $0.alphaComponent > 0.5 && $0.redComponent < 0.5 }.count }

    /// A formula is kept as a picture, so what is missing when it is taken stays missing.
    @MainActor
    func testFormulasWaitForTheirFonts() throws {
        let server = FontServer(delay: 1)
        let renderer = WebRenderer(katexLibrary: server.katex, configuration: server.configuration)
        let image = try XCTUnwrap(render(.init(latex: "MMM", displayMode: true, isDark: false), on: renderer.math).image)
        XCTAssertEqual(server.requests, 1)
        XCTAssertGreaterThan(try visiblePixels(image), 100)
    }

    /// Without its fonts a formula is drawn in another one, a few seconds late.
    @MainActor
    func testAFontThatNeverComesDoesNotHoldUpFormulas() throws {
        let server = FontServer(delay: nil)
        let renderer = WebRenderer(katexLibrary: server.katex, configuration: server.configuration)
        let image = try XCTUnwrap(render(.init(latex: "MMM", displayMode: true, isDark: false), on: renderer.math).image)
        XCTAssertEqual(server.requests, 1)
        XCTAssertGreaterThan(try visiblePixels(image), 100)
        let start = Date()
        XCTAssertNotNil(render(.init(latex: "again", displayMode: true, isDark: false), on: renderer.math).image)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "only the first one waits")
    }

    /// Scroll bars that take up room on the page, as they do on a Mac with a mouse.
    private static let classicScrollBars = "<style>::-webkit-scrollbar { width: 15px; height: 15px; }</style>"

    /// Draws a box as large as the source says, with a blue square in its far corner, or writes the
    /// source if that is no size.
    private static let boxKaTeX = """
        \(classicScrollBars)
        <script>window.katex = { render: function(latex, element) {
            const size = latex.match(/^(\\d+)x(\\d+)$/);
            if (!size) { element.textContent = latex; return; }
            element.innerHTML = '<div style="position: relative; width: ' + size[1] + 'px; height: ' + size[2] + 'px">'
                + '<div style="position: absolute; right: 0; bottom: 0; width: 20px; height: 20px; background: blue"></div></div>';
        } };</script>
        """

    /// The page that draws formulas is smaller than some of them.
    @MainActor
    func testLargeFormulasAreComplete() throws {
        let renderer = WebRenderer(katexLibrary: Self.boxKaTeX)
        func formula(_ latex: String) throws -> NSImage {
            try XCTUnwrap(render(.init(latex: latex, displayMode: true, isDark: false), on: renderer.math).image, latex)
        }
        let words = String(repeating: "word ", count: 300)
        let wrapped = try formula(words)
        for (width, height) in [(1200, 100), (100, 1500), (1200, 900)] {
            let image = try formula("\(width)x\(height)")
            XCTAssertEqual(image.size.width, CGFloat(width), accuracy: 8)
            XCTAssertEqual(image.size.height, CGFloat(height), accuracy: 8)
            XCTAssertEqual(paint(try bitmap(image), -12, -10), .blue, "\(width) x \(height)")
        }
        XCTAssertEqual(try formula(words + " ").size, wrapped.size, "the page is as wide as before")
    }

    // MARK: - Diagrams

    /// Like Mermaid, as far as zMD depends on it: labels are HTML, a diagram is fitted to the width
    /// of the page unless it says otherwise, and it can choose its own theme.
    ///
    /// The source is JSON. The picture has a square in the color of the theme, a red label next to
    /// it and a blue square in the far corner, each 20 points wide.
    private static let mermaid = """
        \(classicScrollBars)
        <script>window.mermaid = {
            initialize: function(config) { this.config = { theme: config.theme }; },
            render: async function(id, code) {
                const { width = 80, height = 40, fitted = true, theme } = JSON.parse(code);
                if (theme) this.config.theme = theme;
                return { svg: '<svg xmlns="http://www.w3.org/2000/svg" id="' + id + '" viewBox="0 0 ' + width + ' ' + height + '" '
                    + (fitted ? 'width="100%" style="max-width: ' + width + 'px"' : 'width="' + width + '" height="' + height + '"') + '>'
                    + '<rect width="20" height="20" fill="' + (this.config.theme === 'dark' ? 'white' : 'black') + '"/>'
                    + '<foreignObject x="20" width="20" height="20">'
                    + '<div xmlns="http://www.w3.org/1999/xhtml" style="height: 20px; background: red"></div></foreignObject>'
                    + '<rect x="' + (width - 20) + '" y="' + (height - 20) + '" width="20" height="20" fill="blue"/></svg>' };
            },
            mermaidAPI: { getConfig: function() {
                const theme = window.mermaid.config.theme;
                return { theme: theme, themeVariables: { background: theme === 'dark' ? '#333' : 'white' } };
            } }
        };</script>
        """

    @MainActor
    private func diagram(_ code: String, isDark: Bool = false, on renderer: WebRenderer) throws -> NSImage {
        try XCTUnwrap(render(.init(code: code, isDark: isDark), on: renderer.mermaid).image, code)
    }

    /// Flowcharts, class and state diagrams write their labels as HTML.
    @MainActor
    func testDiagramsWithLabelsRender() throws {
        let image = try diagram("{}", on: WebRenderer(mermaidLibrary: Self.mermaid))
        XCTAssertEqual(image.size, NSSize(width: 160, height: 80), "twice its layout, as before")
        let bitmap = try bitmap(image)
        XCTAssertEqual(paint(bitmap, 20, 20), .black)
        XCTAssertEqual(paint(bitmap, 60, 20), .red, "the label")
        XCTAssertEqual(paint(bitmap, -20, -20), .blue)
        XCTAssertEqual(paint(bitmap, 20, 60), .nothing)
    }

    /// The page that draws diagrams is smaller than most of them.
    @MainActor
    func testLargeDiagramsAreComplete() throws {
        let renderer = WebRenderer(mermaidLibrary: Self.mermaid)
        for height in [40, 3000, 50, 1500] {
            let image = try diagram(#"{"height": \#(height)}"#, on: renderer)
            XCTAssertEqual(image.size, NSSize(width: 160, height: 2 * height))
            XCTAssertEqual(paint(try bitmap(image), 60, 20), .red, "\(height): the top")
            XCTAssertEqual(paint(try bitmap(image), -20, -20), .blue, "\(height): the bottom")
        }
        let image = try diagram(#"{"width": 3000, "fitted": false}"#, on: renderer)
        XCTAssertEqual(image.size, NSSize(width: 6000, height: 80))
        XCTAssertEqual(paint(try bitmap(image), -20, -20), .blue, "the right end")
    }

    @MainActor
    func testHugeDiagramsAreScaledDown() throws {
        let renderer = WebRenderer(mermaidLibrary: Self.mermaid)
        let image = try diagram(#"{"height": 20000}"#, on: renderer)
        XCTAssertEqual(image.size.height, RenderBounds.maxDiagramDimension, accuracy: 2)
        XCTAssertEqual(image.size.width, 80 * RenderBounds.maxDiagramDimension / 20000, accuracy: 2)
        XCTAssertEqual(paint(try bitmap(image), -4, -4), .blue)
        XCTAssertNil(render(.init(code: #"{"height": 100000}"#, isDark: false), on: renderer.mermaid).image, "nobody could read it")
    }

    /// A diagram that needs a larger page must not change what the next one is fitted to.
    @MainActor
    func testALargeDiagramLeavesTheNextOneAlone() throws {
        let renderer = WebRenderer(mermaidLibrary: Self.mermaid)
        let first = try diagram(#"{"width": 2000, "height": 400}"#, on: renderer)
        XCTAssertLessThan(first.size.width, 1601, "fitted to the page")
        _ = try diagram(#"{"width": 1500, "height": 1400, "fitted": false}"#, on: renderer)
        XCTAssertEqual(try diagram(#"{"width": 2000, "height": 400, "again": true}"#, on: renderer).size, first.size)
    }

    @MainActor
    func testDiagramsThatCannotBeDrawnFailAtOnce() throws {
        let renderer = WebRenderer(mermaidLibrary: Self.mermaid)
        _ = try diagram("{}", on: renderer)
        for code in ["not a diagram", #"{"width": 0, "height": 0}"#] {
            let start = Date()
            let result = render(.init(code: code, isDark: false), on: renderer.mermaid)
            XCTAssertTrue(result.finished, code)
            XCTAssertNil(result.image, code)
            XCTAssertLessThan(Date().timeIntervalSince(start), 5, "\(code): and not when the watchdog gives up")
        }
    }

    @MainActor
    func testDiagramsAreDrawnForTheirBackground() throws {
        let renderer = WebRenderer(mermaidLibrary: Self.mermaid)
        for (round, isDark) in [true, false, true].enumerated() {
            let bitmap = try bitmap(diagram(#"{"round": \#(round)}"#, isDark: isDark, on: renderer))
            XCTAssertEqual(paint(bitmap, 20, 20), isDark ? .white : .black, "round \(round)")
            XCTAssertEqual(paint(bitmap, 20, 60), .nothing, "round \(round)")
        }
    }

    /// Dark lines on a dark page, or light ones on a light page, cannot be seen.
    @MainActor
    func testADiagramWithTheOppositeThemeBringsItsBackground() throws {
        let renderer = WebRenderer(mermaidLibrary: Self.mermaid)
        for (theme, isDark, background) in [("default", true, Paint.white), ("dark", false, .darkGray), ("dark", true, .nothing), ("forest", false, .nothing)] {
            let bitmap = try bitmap(diagram(#"{"theme": "\#(theme)"}"#, isDark: isDark, on: renderer))
            XCTAssertEqual(paint(bitmap, 20, 60), background, "\(theme) on a \(isDark ? "dark" : "light") page")
            XCTAssertEqual(paint(bitmap, 20, 20), theme == "dark" ? .white : .black)
        }
    }
}
