import AppKit
import WebKit

// Temporary: which ways of photographing content larger than a hidden web view are complete on
// this version of macOS? The content is a transparent box with a blue far corner.
final class Probe: NSObject, WKNavigationDelegate {
    let view: WKWebView
    var loaded = false

    init(size: NSSize = NSSize(width: 800, height: 600), awake: Bool = true, transparent: Bool = true) {
        let configuration = WKWebViewConfiguration()
        if awake, #available(macOS 14.0, *) { configuration.preferences.inactiveSchedulingPolicy = .none }
        view = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: configuration)
        super.init()
        view.navigationDelegate = self
        if transparent { view.setValue(false, forKey: "drawsBackground") }
        view.loadHTMLString("""
            <!DOCTYPE html><html><head><style>html, body { background: transparent; } body { margin: 0; width: 800px; }</style></head><body></body></html>
            """, baseURL: nil)
        wait { self.loaded }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true }

    @discardableResult
    func wait(_ seconds: TimeInterval = 5, _ done: () -> Bool) -> Double {
        let start = Date()
        while !done(), Date().timeIntervalSince(start) < seconds { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        return Date().timeIntervalSince(start)
    }

    func evaluate(_ script: String) -> String {
        var result = "?", done = false
        view.evaluateJavaScript(script) { value, error in result = value.map { "\($0)" } ?? "\(String(describing: error))"; done = true }
        wait { done }
        return result
    }

    func box(_ w: Int, _ h: Int) {
        _ = evaluate("""
            document.body.innerHTML = '<div id="box" style="position: relative; width: \(w)px; height: \(h)px"><div style="position: absolute; right: 0; bottom: 0; width: 20px; height: 20px; background: blue"></div></div>'; 0
            """)
    }

    func verdict(_ image: CGImage?) -> String {
        guard let image else { return "none" }
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard let corner = bitmap.colorAt(x: bitmap.pixelsWide - 4, y: bitmap.pixelsHigh - 4), let middle = bitmap.colorAt(x: 4, y: 4) else { return "none" }
        let ok = corner.blueComponent > 0.8 && corner.redComponent < 0.3 && corner.alphaComponent > 0.9
        return (ok ? "OK" : "CUT") + (middle.alphaComponent < 0.05 ? "" : " opaque") + " \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)"
    }

    func photo(_ w: Int, _ h: Int) -> String {
        let configuration = WKSnapshotConfiguration()
        configuration.rect = CGRect(x: 0, y: 0, width: w, height: h)
        var image: NSImage?, done = false
        view.takeSnapshot(with: configuration) { picture, _ in image = picture; done = true }
        wait { done }
        return verdict(image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
    }

    func grow(_ w: Int, _ h: Int) { view.setFrameSize(NSSize(width: max(800, w), height: max(600, h))) }
    func shrink() { view.setFrameSize(NSSize(width: 800, height: 600)); _ = evaluate("0"); wait(0.1) { false } }
    var pageSize: String { evaluate("innerWidth + 'x' + innerHeight") }

    func pdf(_ w: Int, _ h: Int) -> String {
        let configuration = WKPDFConfiguration()
        configuration.rect = CGRect(x: 0, y: 0, width: w, height: h)
        if #available(macOS 14.0, *) { configuration.allowTransparentBackground = true }
        var data: Data?, done = false
        view.createPDF(configuration: configuration) { data = try? $0.get(); done = true }
        wait { done }
        guard let data, let document = CGDataProvider(data: data as CFData).flatMap(CGPDFDocument.init), let page = document.page(at: document.numberOfPages) else { return "none" }
        let box = page.getBoxRect(.mediaBox)
        let context = CGContext(data: nil, width: Int(box.width), height: Int(box.height), bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.drawPDFPage(page)
        return verdict(context.makeImage()) + " pages \(document.numberOfPages)"
    }
}

setvbuf(stdout, nil, _IONBF, 0)
_ = NSApplication.shared
NSApp.setActivationPolicy(.prohibited)
let webKit = Bundle(for: WKWebView.self).object(forInfoDictionaryKey: "CFBundleVersion") ?? "?"
print("PROBE macOS \(ProcessInfo.processInfo.operatingSystemVersionString), WebKit \(webKit), screens \(NSScreen.screens.map { "\($0.frame.size) @\($0.backingScaleFactor)" })")

for (awake, transparent) in [(true, true), (false, true), (true, false)] {
    let probe = Probe(awake: awake, transparent: transparent)
    print("PROBE == awake \(awake), transparent \(transparent)")
    for (w, h) in [(300, 200), (1200, 100), (100, 1500), (80, 3000), (80, 20000)] {
        probe.box(w, h)
        probe.shrink()
        var line = "PROBE \(w)x\(h): as is \(probe.photo(w, h))"
        probe.grow(w, h)
        line += " | grown, at once \(probe.photo(w, h))"
        line += " | second try \(probe.photo(w, h))"
        probe.shrink()
        probe.grow(w, h)
        let said = probe.pageSize
        line += " | after one question (\(said)) \(probe.photo(w, h))"
        probe.shrink()
        probe.grow(w, h)
        let target = "\(max(800, w))x\(max(600, h))"
        var size = ""
        let waited = probe.wait(3) { size = probe.pageSize; return size == target }
        line += " | until the page knows (\(size), \(Int(waited * 1000)) ms) \(probe.photo(w, h))"
        probe.shrink()
        probe.grow(w, h)
        probe.wait(0.5) { false }
        line += " | after 500 ms \(probe.photo(w, h))"
        probe.shrink()
        line += " | pdf \(probe.pdf(w, h))"
        // The far corner moved into view.
        _ = probe.evaluate("document.getElementById('box').style.margin = '\(min(0, 600 - h))px 0 0 \(min(0, 800 - w))px'; 0")
        line += " | shifted \(probe.photo(min(800, w), min(600, h)))"
        print(line)
    }
}
for (w, h) in [(1200, 100), (80, 3000), (80, 20000)] {
    let probe = Probe(size: NSSize(width: max(800, w), height: max(600, h)))
    probe.box(w, h)
    var line = "PROBE == a view made for \(w)x\(h): \(probe.photo(w, h))"
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    let windowed = Probe()
    window.contentView?.addSubview(windowed.view)
    windowed.box(w, h)
    windowed.grow(w, h)
    line += " | grown in a window that is never shown \(windowed.photo(w, h))"
    print(line)
}
