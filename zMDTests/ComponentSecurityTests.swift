import XCTest
@testable import zMD

/// Regression tests for the third Claude Security scan (December 2026) that cover components
/// outside the markdown and email pipelines: the WebRenderer bookkeeping, the code-block
/// syntax highlighter, and folder search / the folder tree.
nonisolated final class ComponentSecurityTests: XCTestCase {

    // MARK: - WebRenderer: request ids and the active-completion slot

    func testActiveRenderHandsOutTheCompletionOnlyForItsOwnId() {
        var slot = ActiveRender<String>()
        XCTAssertNil(slot.take(id: 1), "nothing active")
        slot.start(id: 7, callback: "seven")
        XCTAssertNil(slot.take(id: 6), "a stale id must not complete the active request")
        XCTAssertEqual(slot.id, 7)
        XCTAssertEqual(slot.take(id: 7), "seven")
        XCTAssertNil(slot.id)
        XCTAssertNil(slot.take(id: 7), "a completion is handed out once")
        slot.start(id: 8, callback: "eight")
        XCTAssertEqual(slot.take(id: nil), "eight", "nil (process termination) takes whatever is active")
    }

    func testCompletionThatStartsTheNextItemKeepsItsSlot() {
        // The completion of item 1 synchronously starts item 2 (processNext…Render). The slot
        // is taken before the call, so item 2's entry survives — the old code cleared the slot
        // after the call and wiped it, stalling rendering for the session.
        var slot = ActiveRender<Int>()
        let first = slot.take(id: nil)
        XCTAssertNil(first)
        slot.start(id: 1, callback: 1)
        let taken = slot.take(id: 1)
        XCTAssertEqual(taken, 1)
        slot.start(id: 2, callback: 2)   // what the taken completion does when it runs
        XCTAssertEqual(slot.id, 2)
        // A late result for item 1 (after a watchdog timeout) has no effect on item 2.
        XCTAssertNil(slot.take(id: 1))
        XCTAssertEqual(slot.id, 2)
        XCTAssertEqual(slot.take(id: 2), 2)
    }

    func testRenderMessageDecoding() {
        XCTAssertEqual(RenderMessage.decode(#"{"id":3,"data":"data:image/png;base64,AA=="}"#)?.id, 3)
        let rect = RenderMessage.decode(#"{"id":4,"x":1,"y":2,"w":30.5,"h":12}"#)
        XCTAssertEqual(rect?.w, 30.5)
        XCTAssertNil(rect?.error)
        XCTAssertEqual(RenderMessage.decode(#"{"id":5,"error":"boom"}"#)?.error, "boom")
        // Results without an id (the old wire format) are never matched to a request.
        XCTAssertNil(RenderMessage.decode("ERROR:boom"))
        XCTAssertNil(RenderMessage.decode("data:image/png;base64,AA=="))
        XCTAssertNil(RenderMessage.decode(#"{"x":1,"y":2,"w":3,"h":4}"#))
    }

    func testSnapshotRectIsBounded() {
        XCTAssertEqual(RenderBounds.snapshotRect(x: 2, y: 3, width: 300, height: 40),
                       CGRect(x: 2, y: 3, width: 301, height: 40))
        XCTAssertNotNil(RenderBounds.snapshotRect(x: 0, y: 0, width: 1500, height: 300))
        // Hundreds of em on a side (KaTeX rules/kerns) — refused, not snapshotted.
        XCTAssertNil(RenderBounds.snapshotRect(x: 0, y: 0, width: 5000, height: 10))
        XCTAssertNil(RenderBounds.snapshotRect(x: 0, y: 0, width: 10, height: 5000))
        XCTAssertNil(RenderBounds.snapshotRect(x: 0, y: 0, width: 3000, height: 3000))
        XCTAssertNil(RenderBounds.snapshotRect(x: 0, y: 0, width: 0, height: 10))
        XCTAssertNil(RenderBounds.snapshotRect(x: 0, y: 0, width: .infinity, height: 10))
        XCTAssertNil(RenderBounds.snapshotRect(x: .nan, y: 0, width: 10, height: 10))
    }

    /// Two pixels per point, or fewer for a picture that would be too large.
    func testDiagramScaleIsBounded() throws {
        XCTAssertEqual(RenderBounds.diagramScale(width: 768, height: 565), 2)
        XCTAssertEqual(try XCTUnwrap(RenderBounds.diagramScale(width: 100, height: 10_000)), 0.8192, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(RenderBounds.diagramScale(width: 8000, height: 8000)), 0.512, accuracy: 0.0001, "its area")
        // An unreadable miniature is refused, and so is what has no size.
        XCTAssertNil(RenderBounds.diagramScale(width: 100, height: 100_000))
        for (width, height) in [(0, 10), (10, 0), (-5, 10), (.nan, 10), (10, .infinity)] as [(Double, Double)] {
            XCTAssertNil(RenderBounds.diagramScale(width: width, height: height), "\(width) x \(height)")
        }
    }

    private func bitmapImage(pixelsWide: Int, pixelsHigh: Int, pointSize: NSSize) -> NSImage {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = pointSize
        let image = NSImage(size: pointSize)
        image.addRepresentation(rep)
        return image
    }

    func testResultBitmapsAreBounded() {
        XCTAssertTrue(RenderBounds.acceptsBitmap(pixelsWide: 3000, pixelsHigh: 600))
        XCTAssertFalse(RenderBounds.acceptsBitmap(pixelsWide: 100_000, pixelsHigh: 10))
        XCTAssertFalse(RenderBounds.acceptsBitmap(pixelsWide: 8000, pixelsHigh: 8000))
        XCTAssertFalse(RenderBounds.acceptsBitmap(pixelsWide: 0, pixelsHigh: 10))
        XCTAssertFalse(RenderBounds.acceptsBitmap(pixelsWide: Int.max, pixelsHigh: Int.max))
        XCTAssertTrue(RenderBounds.acceptsBitmap(bitmapImage(pixelsWide: 400, pixelsHigh: 100,
                                                             pointSize: NSSize(width: 200, height: 50))))
        XCTAssertFalse(RenderBounds.acceptsBitmap(NSImage(size: NSSize(width: 200, height: 50))),
                       "an image with no representations is not a render result")
    }

    func testCacheCostCountsPixelsNotPoints() {
        // A 2x snapshot: 200x50 points, 400x100 pixels, 4 bytes each.
        let retina = bitmapImage(pixelsWide: 400, pixelsHigh: 100, pointSize: NSSize(width: 200, height: 50))
        XCTAssertEqual(RenderBounds.byteCost(of: retina), 400 * 100 * 4)
        // No pixel information: assume 2x.
        XCTAssertEqual(RenderBounds.byteCost(of: NSImage(size: NSSize(width: 200, height: 50))), 200 * 50 * 16)
        XCTAssertEqual(RenderBounds.byteCost(of: NSImage(size: .zero)), 1)
    }

    // MARK: - SyntaxHighlighter

    private static let languages: [String?] = [
        "swift", "python", "js", "c", "java", "bash", "tree", "sql", "json", "html", nil, "unknown",
    ]

    /// Units that, repeated on one line, defeat the old patterns: a digit run before a letter,
    /// unterminated comment / string / `${` openers, words with no colon (tree labels).
    private static let hostileUnits = [
        "1", "1.", "/*", "\"", "'", "${", "<!--", "\"\"\"", "word ", "1.2", "a\\", "<a ",
    ]

    @MainActor
    func testHugeCodeLinesHighlightInBoundedTime() {
        for unit in Self.hostileUnits {
            let line = String(repeating: unit, count: 500_000 / unit.utf8.count + 1) + "z"
            for language in Self.languages {
                let start = Date()
                let result = SyntaxHighlighter.shared.highlight(code: line, language: language)
                XCTAssertEqual(result.length, (line as NSString).length)
                XCTAssertLessThan(Date().timeIntervalSince(start), 2,
                                  "\(language ?? "nil") / \(unit.debugDescription) took too long")
            }
        }
    }

    @MainActor
    func testLinesAtTheCapStayFast() {
        let cap = SyntaxHighlighter.maxHighlightedLineLength
        let start = Date()
        for unit in Self.hostileUnits {
            let line = String(repeating: unit, count: (cap - 1) / unit.utf8.count) + "z"
            XCTAssertLessThanOrEqual((line as NSString).length, cap)
            for language in Self.languages {
                _ = SyntaxHighlighter.shared.highlight(code: line, language: language)
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 30, "adversarial lines under the cap must stay cheap")
    }

    @MainActor
    func testOrdinaryCodeIsStillHighlighted() {
        func color(_ s: NSAttributedString, at text: String) -> NSColor? {
            let range = (s.string as NSString).range(of: text)
            guard range.location != NSNotFound else { return nil }
            return s.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
        }
        let swift = SyntaxHighlighter.shared.highlight(code: "let x = 3.14 + 42", language: "swift")
        XCTAssertEqual(color(swift, at: "3.14"), NSColor.systemOrange)
        XCTAssertEqual(color(swift, at: "42"), NSColor.systemOrange)
        XCTAssertEqual(color(swift, at: "let"), NSColor.systemPurple)
        let bash = SyntaxHighlighter.shared.highlight(code: "echo ${HOME}", language: "bash")
        XCTAssertEqual(color(bash, at: "${HOME}"), NSColor.systemTeal)
        let json = SyntaxHighlighter.shared.highlight(code: "\"a\": -1.5", language: "json")
        XCTAssertEqual(color(json, at: "-1.5"), NSColor.systemOrange)
        let tree = SyntaxHighlighter.shared.highlight(code: "├── lib 1.0.6 and 2.3.x", language: "tree")
        XCTAssertNotEqual(color(tree, at: "1.0.6"), NSColor.textColor)
        XCTAssertNotEqual(color(tree, at: "2.3.x"), NSColor.textColor)
    }

    // MARK: - Folder search and tree

    private func makeFolder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zmd-folder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeFIFO(_ url: URL) throws {
        guard mkfifo(url.path, 0o644) == 0 else {
            throw XCTSkip("mkfifo failed (errno \(errno))")
        }
    }

    func testFolderSearchSkipsFIFOsWithoutBlocking() throws {
        let dir = try makeFolder()
        let fifo = dir.appendingPathComponent("pipe.md")
        try makeFIFO(fifo)
        let link = dir.appendingPathComponent("link-to-pipe.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fifo)
        let real = dir.appendingPathComponent("real.md")
        try "a needle here\n".write(to: real, atomically: true, encoding: .utf8)

        XCTAssertFalse(FolderSearch.isRegularFile(fifo))
        XCTAssertFalse(FolderSearch.isRegularFile(link))
        XCTAssertTrue(FolderSearch.isRegularFile(real))

        // Run off the test thread: if a read blocks, the expectation times out and the test
        // fails instead of hanging the whole run.
        let done = expectation(description: "search returns")
        let box = ResultBox()
        DispatchQueue.global().async {
            box.names = FolderSearch.search(query: "needle", in: [fifo, link, real]).map(\.url.lastPathComponent)
            box.fifoText = FolderSearch.readText(fifo)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(box.names, ["real.md"])
        XCTAssertNil(box.fifoText)
    }

    func testFolderTreeListsOnlyRegularFiles() throws {
        let dir = try makeFolder()
        let fifo = dir.appendingPathComponent("pipe.md")
        try makeFIFO(fifo)
        let real = dir.appendingPathComponent("real.md")
        try "# hi\n".write(to: real, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("alias.md"), withDestinationURL: real)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("pipe-alias.md"), withDestinationURL: fifo)

        let names = FolderManager.buildTree(at: dir, relativeTo: dir).map(\.name).sorted()
        XCTAssertEqual(names, ["alias.md", "real.md"])
    }
}

nonisolated private final class ResultBox: @unchecked Sendable {
    var names: [String]?
    var fifoText: String?
}
