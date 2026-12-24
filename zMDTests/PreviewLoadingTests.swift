import AppKit
import SwiftUI
import XCTest
@testable import zMD

/// Regression tests for the December 2026 Claude Security scan (findings of 2026-12-20) about what
/// the preview loads out of band: remote images (find_01LzhcjwthRZ5XWFqq7TdCUV,
/// find_01KyLYj8RpBaNmjAX9VrN1NN), math and diagrams (find_01VnqYVwKQ1euLw3NMJPz5iK), the rebuild
/// after each of them (find_01LFXiBnvQ91hhtAdc8SJvds) and local images in raw HTML
/// (find_01QfvzWXkswM2Fgiyh1RyJ6j).
nonisolated final class PreviewLoadingTests: XCTestCase {
    /// Changes where the preview gets its images from, for the rest of the test.
    @MainActor
    private func replaceSources(_ change: (inout ImageSources) -> Void) {
        let original = ImageSources.shared
        addTeardownBlock { @MainActor in ImageSources.shared = original }
        change(&ImageSources.shared)
    }

    /// Answers every image request of the preview for the rest of the test.
    @MainActor
    private func serve(_ reply: @escaping @Sendable (URL) -> StubServer.Reply) -> StubServer {
        let server = StubServer(reply)
        replaceSources { $0.remote = .downloads(server.configuration) }
        return server
    }

    /// Keeps every remote image back until the test hands it over.
    @MainActor
    private func holdImages() -> Box<[ImageQueue<URL>.Completion]> {
        let held = Box<[ImageQueue<URL>.Completion]>([])
        replaceSources {
            $0.remote = ImageQueue(maxRunning: 1_000, countLimit: 1_000, byteLimit: 1 << 20) { _, done in
                held.value.append(done)
                return nil
            }
        }
        return held
    }

    @MainActor
    private func preview(_ markdown: String, baseURL: URL? = nil) -> PreviewHost {
        let host = PreviewHost(markdown, baseURL: baseURL)
        addTeardownBlock { @MainActor in host.close() }
        return host
    }

    // MARK: - Limits on a download

    @MainActor
    func testAnEndlessDownloadIsCutOff() {
        // The server never ends the response, and the time limit is a minute away.
        let server = serve { _ in .stream(chunk: Data(count: 1 << 20)) }
        let host = preview("![endless](\(server.url("a.png")))")
        waitOnMain(20) { server.finished == 1 }
        XCTAssertEqual(server.finished, 1, "the transfer was stopped at the size limit")
        host.settle(0.5)
        XCTAssertTrue(host.storage.string.contains("[Image: endless]"))
        XCTAssertEqual(server.requests.count, 1, "and is not tried again")
    }

    @MainActor
    func testRemoteImagesMeetTheSameLimitsAsLocalOnes() {
        let wide = ImageFixture.png.file(ImageFixture.wide), small = ImageFixture.png.file(ImageFixture.small)
        let server = serve { url in .respond(body: url.path.contains("wide") ? wide : small) }
        let host = preview("![wide](\(server.url("wide.png")))\n\ninline ![wide](\(server.url("wide2.png")))\n\n![ok](\(server.url("small.png")))")
        waitOnMain(20) { host.storage.attachments.count == 1 }
        XCTAssertEqual(host.storage.string.components(separatedBy: "[Image: wide]").count - 1, 2, host.storage.string)
        XCTAssertEqual(host.storage.attachments.count, 1)
        host.show("![wide](\(server.url("wide.png")))\n\nedited\n\ninline ![wide](\(server.url("wide2.png")))")
        host.settle(0.5)
        XCTAssertEqual(server.requests.count, 3, "a refused image is not fetched again on a rebuild")
    }

    // MARK: - One request for each image

    /// Opens a document with `count` images and waits for the last one. Then nothing may move: no
    /// request, no rebuild.
    @MainActor
    private func assertSettles(images count: Int, file: Data, _ what: String, line: UInt = #line) {
        let server = serve { _ in .respond(headers: ["Cache-Control": "no-store"], body: file) }
        let host = preview((0..<count).map { "![i\($0)](\(server.url("a.png?\($0)")))" }.joined(separator: "\n\n"))
        waitOnMain(20) { host.storage.attachments.count == count }
        XCTAssertEqual(host.storage.attachments.count, count, "\(what): every image is shown", line: line)
        host.settle(0.5)
        let requests = server.requests.count, rebuilds = host.rebuilds
        host.settle(0.8)
        XCTAssertEqual(server.requests.count, requests, "\(what): requests keep coming", line: line)
        XCTAssertEqual(host.rebuilds, rebuilds, "\(what): rebuilds keep coming", line: line)
        XCTAssertEqual(requests, count, "\(what): one request for each image", line: line)
        XCTAssertLessThanOrEqual(rebuilds, count + 1, "\(what): no more rebuilds than images", line: line)
    }

    @MainActor
    func testMoreImagesThanTheCacheHoldsAreFetchedOnce() {
        assertSettles(images: Cache.imageCountLimit + 30, file: ImageFixture.png.file(ImageFixture.small), "count")
    }

    @MainActor
    func testImagesLargerThanTheCacheAreFetchedOnce() {
        // 20 MB each once decoded.
        assertSettles(images: 7, file: ImageFixture.png.file((5_000, 1_000)), "sum")
        // 116 MB in one image, which the limits still allow.
        assertSettles(images: 1, file: ImageFixture.png.file((5_800, 5_000)), "single")
    }

    // MARK: - One render for each expression

    /// Draws math without a web page, and counts how often it is asked to.
    @MainActor
    private func fakeMath(bytes: Int = 1_000, pixels: (Int, Int) = (40, 20), failing: String? = nil) -> Box<Int> {
        let renders = Box(0)
        replaceSources {
            $0.math = ImageQueue(maxRunning: 1, countLimit: Cache.diagramCountLimit, byteLimit: Cache.diagramByteLimit) { math, done in
                renders.value += 1
                DispatchQueue.main.async {
                    done(math.latex == failing ? nil : LoadedImage(image: fakeBitmap(pixels.0, pixels.1), bytes: bytes))
                }
                return nil
            }
        }
        return renders
    }

    @MainActor
    func testMoreMathThanTheCacheHoldsIsRenderedOnce() {
        let renders = fakeMath(), count = Cache.diagramCountLimit + 100
        let host = preview((0..<count / 20).map { row in (0..<20).map { "$x_{\(row * 20 + $0)}$" }.joined(separator: " and ") }.joined(separator: "\n\n"))
        waitOnMain(20) { host.storage.attachments.count == count }
        XCTAssertEqual(host.storage.attachments.count, count, "every expression is shown")
        let rebuilds = host.rebuilds
        host.settle(0.8)
        XCTAssertEqual(renders.value, count, "one render each")
        XCTAssertEqual(host.rebuilds, rebuilds, "and the preview is idle")

        // Zooming and editing build everything again, from what is there.
        let edited = "one $x_{0}$ and $x_{1}$"
        host.show(edited, zoom: 1.5)
        host.settle(0.3)
        XCTAssertEqual(host.storage.attachments.count, 2)
        XCTAssertEqual(renders.value, count)
    }

    /// Renders of 64 MiB, near the size limit: two of them are more than the shared cache holds, and
    /// five more than one document may keep.
    @MainActor
    func testMathOverTheBudgetStaysSource() {
        let renders = fakeMath(bytes: 8_192 * 2_048 * 4, pixels: (8_192, 2_048), failing: "bad")
        let host = preview((0..<6).map { "$$\nbig_{\($0)}\n$$" }.joined(separator: "\n\n") + "\n\n$$\nbad\n$$\n\nand $bad$")
        waitOnMain(20) { host.storage.attachments.count == 4 && !host.storage.string.contains("Rendering") }
        XCTAssertEqual(host.storage.attachments.count, 4, "what fits is shown")
        for source in ["big_{4}", "big_{5}", "bad"] { XCTAssertTrue(host.storage.string.contains(source), host.storage.string) }
        XCTAssertFalse(host.storage.string.contains("Rendering"), "nothing is left waiting")
        let rebuilds = host.rebuilds
        host.settle(0.8)
        XCTAssertEqual(renders.value, 8, "one render each")
        XCTAssertEqual(host.rebuilds, rebuilds)
    }

    @MainActor
    func testARefusedDiagramShowsItsSource() {
        replaceSources { $0.mermaid = ImageQueue(maxRunning: 1, countLimit: 10, byteLimit: 1_000) { diagram, done in
            done(diagram.code.contains("good") ? LoadedImage(image: fakeBitmap(1_400, 200), bytes: 10) : nil)
            return nil
        } }
        let host = preview("```mermaid\ngraph good\n```\n\n```mermaid\ngraph bad\n```")
        XCTAssertEqual(host.storage.attachments.count, 1)
        XCTAssertEqual(host.storage.attachments.first?.image?.size, NSSize(width: 700, height: 100), "scaled to the column")
        XCTAssertTrue(host.storage.string.contains("graph bad"), host.storage.string)
        XCTAssertFalse(host.storage.string.contains("graph good"), host.storage.string)
    }

    /// Diagrams are pictures, so a change between light and dark needs new ones.
    @MainActor
    func testDiagramsFollowTheAppearance() {
        let asked = Box<[Bool]>([])
        replaceSources { $0.mermaid = ImageQueue(maxRunning: 1, countLimit: 10, byteLimit: 1_000) { diagram, done in
            asked.value.append(diagram.isDark)
            done(LoadedImage(image: fakeBitmap(20, 10), bytes: 1))
            return nil
        } }
        let appearance = NSApp.appearance
        defer { NSApp.appearance = appearance }
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let host = preview("```mermaid\ngraph\n```")
        XCTAssertEqual(asked.value, [true])
        NSApp.appearance = NSAppearance(named: .aqua)
        host.show("```mermaid\ngraph\n```")
        host.settle(0.3)
        XCTAssertEqual(asked.value, [true, false])
    }

    /// Diagrams, formulas, code and raw HTML take their colours from the app's appearance, so the
    /// setting has to change that, and not only the window's.
    @MainActor
    func testTheAppearanceSettingAppliesToTheWholeApp() {
        let settings = SettingsManager.shared, original = settings.colorScheme
        defer { settings.colorScheme = original }
        for (scheme, name) in [(ColorScheme.light, NSAppearance.Name.aqua), (.dark, .darkAqua)] {
            settings.colorScheme = scheme
            XCTAssertEqual(NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), name)
        }
        settings.colorScheme = nil
        XCTAssertNil(NSApp.appearance, "back to the system's")
    }

    /// Two hundred expressions wait for a renderer that is busy. Once the document is closed or
    /// replaced, none of them is left to delay the next one.
    @MainActor
    func testClosingADocumentLeavesNoBacklog() {
        let started = Box<[String]>([])
        let queue = ImageQueue<WebRenderer.Math>(maxRunning: 1, countLimit: 10, byteLimit: 1_000) { math, _ in started.value.append(math.latex); return nil }
        replaceSources { $0.math = queue }
        let host = preview((0..<200).map { "$a_{\($0)}$" }.joined(separator: "\n\n"))
        XCTAssertEqual(queue.wanted, 200)
        host.documentId = UUID()
        host.show("$b$")
        XCTAssertEqual(queue.wanted, 1, "the other document's expressions are gone")
        host.close()
        XCTAssertEqual(queue.wanted, 0)
        XCTAssertEqual(started.value, ["a_{0}"])
    }

    /// An export waits for its math for a while and then goes without. What it asked for must not
    /// stay queued in front of the documents that are opened next.
    @MainActor
    func testAnExportThatStopsWaitingLeavesNoBacklog() {
        let queue = ImageQueue<WebRenderer.Math>(maxRunning: 1, countLimit: 10, byteLimit: 1_000) { _, _ in nil }
        replaceSources { $0.math = queue }
        let wait = ExportManager.shared.mathWait
        defer { ExportManager.shared.mathWait = wait }
        ExportManager.shared.mathWait = 0.2
        let html = Box(""), markdown = (0..<300).map { "$a_{\($0)}$" }.joined(separator: "\n\n"), exports = ExportManager.shared
        DispatchQueue.global().async {
            html.value = exports.exportHTML(markdown, includeStyles: false, forAttributedString: true, baseURL: nil)
        }
        waitOnMain(20) { queue.wanted == 300 }
        XCTAssertEqual(queue.wanted, 300)
        waitOnMain(20) { !html.value.isEmpty && queue.wanted == 0 }
        XCTAssertEqual(queue.wanted, 0)
        XCTAssertTrue(html.value.contains("a_{299}"), "exported as LaTeX")
    }

    /// Formulas are see-through in the preview. An exported document may be read on a dark
    /// background, where their dark glyphs need the white they are drawn for.
    @MainActor
    func testExportedFormulasStandOnWhite() throws {
        // A black square in the middle of nothing.
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for x in 15..<25 { for y in 5..<15 { rep.setColor(NSColor(deviceRed: 0, green: 0, blue: 0, alpha: 1), atX: x, y: y) } }
        let formula = NSImage(size: rep.size)
        formula.addRepresentation(rep)
        replaceSources { $0.math = ImageQueue(maxRunning: 1, countLimit: 10, byteLimit: 1_000) { _, done in
            done(LoadedImage(image: formula, bytes: 1))
            return nil
        } }
        let html = Box(""), exports = ExportManager.shared
        DispatchQueue.global().async {
            html.value = exports.exportHTML("$$\nx\n$$", includeStyles: false, forAttributedString: true, baseURL: nil)
        }
        waitOnMain(20) { !html.value.isEmpty }
        let source = try XCTUnwrap(html.value.components(separatedBy: "src=\"").dropFirst().first?.components(separatedBy: "\"").first)
        let picture = try XCTUnwrap(ImageLimits.dataURIContent(source).flatMap(NSBitmapImageRep.init))
        let corner = try XCTUnwrap(picture.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        XCTAssertEqual(corner.alphaComponent, 1, accuracy: 0.01)
        XCTAssertEqual(corner.redComponent, 1, accuracy: 0.02)
        let middle = try XCTUnwrap(picture.colorAt(x: picture.pixelsWide / 2, y: picture.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        XCTAssertLessThan(middle.redComponent, 0.1, "and the formula is still there")
    }

    // MARK: - What a finished download rebuilds

    /// A steady stream of images rebuilds the preview now and then, not once for each.
    @MainActor
    func testAStreamOfDownloadsRebuildsNowAndThen() {
        let held = holdImages()
        let host = preview((0..<200).map { "![i](https://images.test/\($0).png)" }.joined(separator: "\n\n"))
        XCTAssertEqual(held.value.count, 200)
        for handOver in held.value {
            handOver(LoadedImage(image: fakeBitmap(10, 10), bytes: 400))
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertGreaterThan(host.rebuilds, 1, "images appear while others still load")
        waitOnMain(20) { host.storage.attachments.count == 200 }
        XCTAssertEqual(host.storage.attachments.count, 200)
        XCTAssertLessThan(host.rebuilds, 50, "about one a second")
    }

    /// Images arrive one by one, each after the rebuild for the one before. The parts of the
    /// document that do not depend on them stay the same objects: nothing is imported or
    /// highlighted again.
    @MainActor
    func testFinishedDownloadsLeaveOtherElementsAlone() {
        let held = holdImages()
        let images = (0..<4).map { "![i](https://images.test/\($0).png)" }.joined(separator: "\n\n")
        let host = preview("""
        <div><img src="\(ImageFixture.pixels)"> raw</div>

        ```swift
        let code = 1
        ```

        <div><img src="\(ImageFixture.pixels)"> raw</div>

        \(images)
        """)
        func codeBox() -> NSTextBlock? {
            let at = (host.storage.string as NSString).range(of: "let code").location
            guard at != NSNotFound else { return nil }
            return (host.storage.attribute(.paragraphStyle, at: at, effectiveRange: nil) as? NSParagraphStyle)?.textBlocks.first
        }
        let raw = host.storage.attachments, box = codeBox()
        XCTAssertEqual(raw.count, 2)
        XCTAssertTrue(raw.first === raw.last, "two identical blocks are imported once")
        XCTAssertNotNil(box)
        XCTAssertEqual(held.value.count, 4)
        for (index, handOver) in held.value.enumerated() {
            handOver(LoadedImage(image: fakeBitmap(10, 10), bytes: 400))
            waitOnMain(20) { host.storage.attachments.count == 3 + index }
            XCTAssertEqual(host.storage.attachments.count, 3 + index)
            XCTAssertTrue(zip(raw, host.storage.attachments).allSatisfy(===), "image \(index) imported the raw HTML again")
            XCTAssertTrue(codeBox() === box, "image \(index) highlighted the code again")
        }
    }

    // MARK: - Another document in the same pane

    /// The same text in another folder means other files, whether another document is shown now or
    /// this one was moved there.
    @MainActor
    func testSwitchingDocumentsDropsWhatTheOldOneLoaded() throws {
        try assertOtherFolderIsUsed { $0.documentId = UUID() }
    }

    @MainActor
    func testMovingADocumentLooksUpItsImagesAgain() throws {
        try assertOtherFolderIsUsed { _ in }
    }

    @MainActor
    private func assertOtherFolderIsUsed(_ change: (PreviewHost) -> Void) throws {
        let one = try makeTemporaryFolder(), two = try makeTemporaryFolder()
        for (folder, size) in [(one, (width: 30, height: 20)), (two, (width: 60, height: 20))] {
            try ImageFixture.png.file(size).write(to: folder.appendingPathComponent("a.png"))
        }
        let markdown = "![a](a.png)\n\n<div>raw <img src=\"a.png\"></div>\n\ninline ![a](a.png)"
        let host = preview(markdown, baseURL: one.appendingPathComponent("doc.md"))
        XCTAssertEqual(host.storage.attachments.first?.image?.size.width, 30)
        change(host)
        host.baseURL = two.appendingPathComponent("doc.md")
        host.show(markdown)
        XCTAssertEqual(host.storage.attachments.count, 3)
        XCTAssertEqual(host.storage.attachments.first?.image?.size.width, 60)
        XCTAssertEqual(try XCTUnwrap(host.storage.attachments.last?.image?.size.width) / XCTUnwrap(host.storage.attachments.last?.image?.size.height), 3, accuracy: 0.01)
        // Links open relative to the document that is shown now.
        let coordinator = try XCTUnwrap(host.textView?.delegate as? MarkdownTextView.Coordinator)
        XCTAssertEqual(coordinator.baseURL, host.baseURL)
    }

    /// An image that is added to the folder while the document is open appears on the next edit.
    @MainActor
    func testAMissingImageAppearsOnceItExists() throws {
        let folder = try makeTemporaryFolder()
        let host = preview("inline ![a](a.png) image", baseURL: folder.appendingPathComponent("doc.md"))
        XCTAssertTrue(host.storage.string.contains("[Image: a]"))
        try ImageFixture.png.file(ImageFixture.small).write(to: folder.appendingPathComponent("a.png"))
        host.show("inline ![a](a.png) image\n\nedited")
        host.settle(0.3)
        XCTAssertEqual(host.storage.attachments.count, 1, host.storage.string)
    }

    // MARK: - Local images in raw HTML

    /// The size each picture is laid out at. The column of these previews is 700 points wide.
    @MainActor
    private func pictureSizes(_ host: PreviewHost) -> [NSSize] {
        host.storage.attachments.map { $0.attachmentCell?.cellSize() ?? $0.image?.size ?? .zero }
    }

    @MainActor
    func testRawHTMLPicturesHaveTheSizeTheirTagAsksFor() throws {
        let folder = try makeTemporaryFolder(), document = folder.appendingPathComponent("doc.md")
        try ImageFixture.png.file((600, 300)).write(to: folder.appendingPathComponent("a.png"))
        try ImageFixture.png.file((1400, 700)).write(to: folder.appendingPathComponent("wide.png"))
        try ImageFixture.png.file((1, 4000)).write(to: folder.appendingPathComponent("thin.png"))
        let cases: [(attributes: String, size: NSSize)] = [
            ("src=\"a.png\"", NSSize(width: 600, height: 300)),
            ("src=\"a.png\" width=\"200\"", NSSize(width: 200, height: 100)),
            ("width=\"200px\" src=\"a.png\" alt=\"a > b\"", NSSize(width: 200, height: 100)),
            ("src=\"a.png\" height=\"50\"", NSSize(width: 100, height: 50)),
            ("src=\"a.png\" width=\"200\" height=\"10\"", NSSize(width: 200, height: 10)),
            ("src=\"a.png\" width=\"1400\" height=\"100\"", NSSize(width: 700, height: 50)),
            ("src=\"a.png\" width=\"50%\"", NSSize(width: 350, height: 175)),
            ("src=\"a.png\" width=\"100%\"", NSSize(width: 600, height: 300)),   // of a table cell, perhaps: not enlarged
            ("src=\"a.png\" width=\"3000\"", NSSize(width: 700, height: 350)),
            ("src=\"wide.png\"", NSSize(width: 700, height: 350)),
            ("src=\"thin.png\" width=\"600\"", NSSize(width: 1, height: 4000)),   // millions of points high
            ("src=\"a.png\" width=\"0\" height=\"0\"", NSSize(width: 600, height: 300)),
        ]
        for (attributes, size) in cases {
            let host = preview("<p><img \(attributes)></p>", baseURL: document)
            XCTAssertEqual(pictureSizes(host), [size], attributes)
        }
        // Each keeps its own size, also after one that is left out.
        let host = preview("<div><img src=\"a.png\" width=\"100\"><img src=\"https://example.com/x.png\" width=\"7\"> <img src=\"a.png\" width=\"300\"></div>", baseURL: document)
        XCTAssertEqual(pictureSizes(host), [NSSize(width: 100, height: 50), NSSize(width: 300, height: 150)])
    }

    /// An email's body reaches the preview as finished HTML, often with pictures in it that are
    /// hidden, or that only take up space.
    @MainActor
    func testPicturesInAnEmailHaveTheSizeTheirTagAsksFor() {
        func source(_ width: Int, _ height: Int) -> String { "src=\"data:image/png;base64,\(ImageFixture.png.file((width, height)).base64EncodedString())\"" }
        let body = EmailHTMLSanitizer.sanitize("""
            <div style="display:none">for phones <img \(source(400, 200)) width="40"></div>
            <table><tr><td><img width="150" \(source(600, 300))></td><td><img \(source(600, 300)) height="30"></td></tr></table>
            <img \(source(1, 1)) width="600" height="1">
            """, inlineParts: [:]).html
        let host = PreviewHost(MarkdownParser.htmlToEndMarker + "\n" + body, allowsRemoteContent: false)
        addTeardownBlock { @MainActor in host.close() }
        XCTAssertEqual(pictureSizes(host), [NSSize(width: 150, height: 75), NSSize(width: 60, height: 30), NSSize(width: 600, height: 1)])
    }

    @MainActor
    func testRawHTMLImagesShareOneBudgetPerDocument() throws {
        let folder = try makeTemporaryFolder()
        let small = ImageFixture.png.file(ImageFixture.small)
        try (small + Data(count: 3 << 20)).write(to: folder.appendingPathComponent("a.png"))
        let markdown = (0..<40).map { "<div>block \($0) <img src=\"a.png\"></div>" }.joined(separator: "\n\n")
        let host = preview(markdown, baseURL: folder.appendingPathComponent("doc.md"))
        host.settle(0.1)
        let shown = host.storage.attachments.count
        XCTAssertGreaterThan(shown, 0)
        XCTAssertLessThanOrEqual(shown * (3 << 20), 24 << 20, "\(shown) copies of a 3 MB image")
        XCTAssertEqual(host.storage.string.components(separatedBy: "not shown").count - 1 + shown, 40, "a placeholder for the rest")

        // Zooming empties the element cache; the limit still holds.
        host.show(markdown, zoom: 1.2)
        host.settle(0.1)
        XCTAssertEqual(host.storage.attachments.count, shown)
        // An edit rebuilds one block. What the others hold still counts.
        host.show(markdown.replacingOccurrences(of: "block 39", with: "edited 39", options: .literal), zoom: 1.2)
        host.settle(0.3)
        XCTAssertTrue(host.storage.string.contains("edited 39"))
        XCTAssertEqual(host.storage.attachments.count, shown)
    }
}

/// The queue behind remote images, math and diagrams, and the clock that spaces out rebuilds.
nonisolated final class ImageQueueTests: XCTestCase {
    /// A queue whose work the test finishes by hand.
    @MainActor
    private final class Bench {
        var started: [String] = [], stopped: [String] = []
        var finish: [String: @MainActor (LoadedImage?) -> Void] = [:]
        private(set) var queue: ImageQueue<String>!

        init(maxRunning: Int = 1, canStop: Bool = false, countLimit: Int = 100) {
            queue = ImageQueue(maxRunning: maxRunning, countLimit: countLimit, byteLimit: 1 << 30) { [unowned self] key, done in
                started.append(key)
                finish[key] = done
                return canStop ? { self.stopped.append(key) } : nil
            }
        }
    }

    @MainActor private let image = LoadedImage(image: fakeBitmap(10, 10), bytes: 400)

    @MainActor
    func testCallersOfOneKeyShareOneJob() {
        let bench = Bench(), results = Box<[Bool]>([])
        for _ in 0..<500 { _ = bench.queue.request("a") { results.value.append($0 != nil) } }
        XCTAssertEqual(bench.started, ["a"])
        XCTAssertEqual(bench.queue.wanted, 1)
        bench.finish["a"]?(image)
        XCTAssertEqual(results.value, Array(repeating: true, count: 500))
        // The image is at hand now, and a second result for the same job changes nothing.
        bench.finish["a"]?(nil)
        _ = bench.queue.request("a") { results.value.append($0 != nil) }
        XCTAssertEqual(results.value.count, 501)
        XCTAssertEqual(results.value.last, true)
        XCTAssertEqual(bench.started, ["a"])
    }

    @MainActor
    func testKeysRunInOrderAFewAtATime() {
        let bench = Bench(maxRunning: 2)
        let results = Box<[String]>([])
        for key in ["a", "b", "c", "d"] { _ = bench.queue.request(key) { _ in results.value.append(key) } }
        XCTAssertEqual(bench.started, ["a", "b"])
        bench.finish["b"]?(nil)
        XCTAssertEqual(bench.started, ["a", "b", "c"])
        bench.finish["a"]?(image)
        bench.finish["c"]?(image)
        bench.finish["d"]?(image)
        XCTAssertEqual(results.value, ["b", "a", "c", "d"])
        XCTAssertEqual(bench.queue.wanted, 0)
    }

    @MainActor
    func testCancelledWorkNeverStartsAndNeverReports() {
        let bench = Bench(), reported = Box<[String]>([])
        func ask(_ key: String) -> ImageQueue<String>.Request { bench.queue.request(key) { _ in reported.value.append(key) } }
        let a = ask("a"), b = ask("b"), other = ask("b"), c = ask("c")
        bench.queue.cancel(b)
        bench.queue.cancel(c)
        bench.queue.cancel(a)       // running, and cannot be stopped: its result goes to the cache
        XCTAssertEqual(bench.queue.wanted, 1)
        bench.finish["a"]?(image)
        XCTAssertEqual(bench.started, ["a", "b"], "c was cancelled by its only caller, b still has one")
        bench.queue.cancel(other)
        bench.finish["b"]?(image)
        XCTAssertEqual(reported.value, [])
        _ = ask("a")
        XCTAssertEqual(reported.value, ["a"], "from the cache")
    }

    /// What one caller does with an image may be the end of another caller, whose turn is next.
    @MainActor
    func testACallerCancelledByAnotherOneIsNotCalled() {
        let bench = Bench(), late = Box(0), second = Box<ImageQueue<String>.Request?>(nil)
        _ = bench.queue.request("a") { _ in second.value.map(bench.queue.cancel) }
        second.value = bench.queue.request("a") { _ in late.value += 1 }
        bench.finish["a"]?(image)
        XCTAssertEqual(late.value, 0)
        XCTAssertEqual(bench.queue.wanted, 0)
    }

    @MainActor
    func testARunningJobThatCanBeStoppedMakesRoom() {
        let bench = Bench(canStop: true), reported = Box<[String]>([])
        let a = bench.queue.request("a") { _ in reported.value.append("a") }
        _ = bench.queue.request("b") { _ in reported.value.append("b") }
        let late = bench.finish["a"]
        bench.queue.cancel(a)
        XCTAssertEqual(bench.stopped, ["a"])
        XCTAssertEqual(bench.started, ["a", "b"])
        late?(image)                // what was stopped may still report
        XCTAssertEqual(reported.value, [])
        _ = bench.queue.request("a") { _ in reported.value.append("a again") }
        bench.finish["b"]?(image)
        XCTAssertEqual(bench.started, ["a", "b", "a"], "the late result was not taken for this one")
        bench.finish["a"]?(image)
        XCTAssertEqual(reported.value, ["b", "a again"])
    }

    /// Work that fails at once must not nest one call per key, nor cost time per key waiting.
    @MainActor
    func testManyKeysThatFinishAtOnce() {
        let count = Box(0), start = Date()
        let queue = ImageQueue<Int>(maxRunning: 1, countLimit: 10, byteLimit: 1_000) { key, done in
            if key == 0 { DispatchQueue.main.async { done(nil) } } else { done(nil) }
            return nil
        }
        for key in 0..<100_000 { _ = queue.request(key) { _ in count.value += 1 } }
        waitOnMain(10) { count.value == 100_000 }
        XCTAssertEqual(count.value, 100_000)
        let requests = (0..<100_000).map { key in queue.request(-key) { _ in } }
        requests.forEach(queue.cancel)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testRebuildsArePacedByWhatTheyCost() {
        var pacer = RebuildPacer()
        XCTAssertEqual(pacer.dueAfterLoad(at: 10), 10.1, accuracy: 0.001, "soon after the last one")
        XCTAssertEqual(pacer.dueAfterLoad(at: 10.08), 10.18, accuracy: 0.001)
        for time in stride(from: 10.1, through: 10.95, by: 0.05) { _ = pacer.dueAfterLoad(at: time) }
        XCTAssertEqual(pacer.dueAfterLoad(at: 10.98), 11, accuracy: 0.001, "a stream does not put it off for ever")
        pacer.rebuilt(from: 11, to: 11.5)
        XCTAssertEqual(pacer.dueAfterLoad(at: 11.6), 13.5, accuracy: 0.001, "half a second of work is followed by two of rest")
        XCTAssertEqual(pacer.dueAfterLoad(at: 14), 14, accuracy: 0.001)
    }
}
