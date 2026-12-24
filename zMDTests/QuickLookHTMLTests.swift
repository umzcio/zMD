import XCTest
@testable import zMD

/// Tests for the Quick Look extension's pure helpers. `QuickLookHTML.swift` is compiled directly
/// into this test bundle (an .appex cannot host XCTest), and is exercised against the real
/// `MarkdownParser.toHTML` output from the app module — the same composition
/// `PreviewProvider.providePreview` performs.
nonisolated final class QuickLookHTMLTests: XCTestCase {
    // MARK: - makeOfflineSafe

    func testStripsCDNScriptsAndLinksFromMermaidAndMathDocument() {
        let markdown = """
        # Title

        Inline $x^2$ math.

        ```mermaid
        graph TD; A-->B;
        ```

        $$
        a < b
        $$
        """
        let raw = MarkdownParser.shared.toHTML(markdown, includeStyles: true)
        // Guard the premise: if the parser stops emitting these, the test below proves nothing.
        XCTAssertTrue(raw.contains(CDN.mermaidJS))
        XCTAssertTrue(raw.contains(CDN.katexCSS))
        XCTAssertTrue(raw.contains("<script"))

        let safe = QuickLookHTML.makeOfflineSafe(raw)
        XCTAssertFalse(safe.lowercased().contains("<script"))
        XCTAssertFalse(safe.lowercased().contains("</script"))
        XCTAssertFalse(safe.lowercased().contains("<link"))
        XCTAssertFalse(safe.contains("cdn.jsdelivr.net"))
        // Content survives.
        XCTAssertTrue(safe.contains("<h1>Title</h1>"))
        XCTAssertTrue(safe.contains("<pre class=\"mermaid\">"))
        XCTAssertTrue(safe.contains("A--&gt;B"))
        XCTAssertTrue(safe.contains("$x^2$"))
    }

    func testDisplayMathSourceIsKeptAsEscapedText() {
        let raw = MarkdownParser.shared.toHTML("$$\na < b </script> \\& c\n$$", includeStyles: false)
        let safe = QuickLookHTML.makeOfflineSafe(raw)
        XCTAssertFalse(safe.lowercased().contains("<script"))
        XCTAssertTrue(
            safe.contains("<pre class=\"math-source\"><code>a &lt; b &lt;/script&gt; \\&amp; c</code></pre>"),
            "LaTeX should be shown as escaped source, got: \(safe)"
        )
    }

    func testScriptTextInUserContentStaysVisibleAndInert() {
        let markdown = "Text <script>alert(1)</script> here\n\n```html\n<script src=\"x.js\"></script>\n```"
        let safe = QuickLookHTML.makeOfflineSafe(MarkdownParser.shared.toHTML(markdown))
        XCTAssertFalse(safe.lowercased().contains("<script"))
        XCTAssertTrue(safe.contains("&lt;script src="), "escaped code sample must not be stripped")
    }

    func testInjectsDarkModeStylesAndCSPInsideHead() throws {
        let safe = QuickLookHTML.makeOfflineSafe(MarkdownParser.shared.toHTML("hello"))
        let headEnd = try XCTUnwrap(safe.range(of: "</head>"))
        let head = safe[..<headEnd.lowerBound]
        XCTAssertTrue(head.contains("prefers-color-scheme: dark"))
        XCTAssertTrue(head.contains("Content-Security-Policy"))
        XCTAssertTrue(head.contains("default-src 'none'"))
        // Our overrides must come after the parser's stylesheet to win the cascade.
        let parserStyle = try XCTUnwrap(safe.range(of: "@page"))
        let injected = try XCTUnwrap(safe.range(of: "prefers-color-scheme"))
        XCTAssertLessThan(parserStyle.lowerBound, injected.lowerBound)
        XCTAssertTrue(safe.contains("<p>hello</p>"))
    }

    func testParserStylesheetStillLacksDarkMode() {
        // The dark-mode injection exists because toHTML's sheet has none. If the parser gains
        // its own, revisit QuickLookHTML.headInjection instead of stacking two dark themes.
        XCTAssertFalse(MarkdownParser.shared.toHTML("x").contains("prefers-color-scheme"))
    }

    func testHeadlessFragmentStillGetsStyles() {
        let safe = QuickLookHTML.makeOfflineSafe("<p>bare</p>")
        XCTAssertTrue(safe.contains("prefers-color-scheme"))
        XCTAssertTrue(safe.hasSuffix("<p>bare</p>"))
    }

    // MARK: - decode

    func testDecodesUTF8AndStripsBOM() {
        XCTAssertEqual(QuickLookHTML.decode(Data("héllo — ✓".utf8)), "héllo — ✓")
        XCTAssertEqual(QuickLookHTML.decode(Data([0xEF, 0xBB, 0xBF]) + Data("# Hi".utf8)), "# Hi")
    }

    func testDecodesUTF16WithBOMBothEndians() {
        let little = Data([0xFF, 0xFE]) + "# Hé".data(using: .utf16LittleEndian)!
        let big = Data([0xFE, 0xFF]) + "# Hé".data(using: .utf16BigEndian)!
        XCTAssertEqual(QuickLookHTML.decode(little), "# Hé")
        XCTAssertEqual(QuickLookHTML.decode(big), "# Hé")
    }

    func testFallsBackToWindows1252ForInvalidUTF8() {
        // 0x93/0x94 are curly quotes in CP1252 and invalid as UTF-8 lead bytes; 0xE9 is é.
        let data = Data([0x93, 0x63, 0x61, 0x66, 0xE9, 0x94])
        XCTAssertEqual(QuickLookHTML.decode(data), "\u{201C}caf\u{E9}\u{201D}")
    }

    func testBytesUndefinedInCP1252StillDecode() {
        // 0x81 is unassigned in CP1252; must not produce an empty preview.
        XCTAssertFalse(QuickLookHTML.decode(Data([0x41, 0x81, 0xE9])).isEmpty)
    }

    func testTruncatedUTF8TailDoesNotFallBackToCP1252() {
        let full = Data("abc✓".utf8)          // ✓ = E2 9C 93
        let cut = full.dropLast()              // E2 9C — incomplete scalar
        XCTAssertEqual(QuickLookHTML.decode(cut, truncated: true), "abc")
        // Same bytes claimed complete are genuinely not UTF-8 → CP1252 mojibake, not a crash.
        XCTAssertNotEqual(QuickLookHTML.decode(cut, truncated: false), "abc")
    }

    func testEmptyData() {
        XCTAssertEqual(QuickLookHTML.decode(Data()), "")
        XCTAssertEqual(QuickLookHTML.decode(Data(), truncated: true), "")
    }

    // MARK: - readPrefix

    func testReadPrefixCapsAndReportsTruncation() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("zmd-ql-\(UUID().uuidString).md")
        try Data(repeating: 0x61, count: 100).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let capped = try QuickLookHTML.readPrefix(of: url, maxBytes: 40)
        XCTAssertEqual(capped.data.count, 40)
        XCTAssertTrue(capped.truncated)

        let exact = try QuickLookHTML.readPrefix(of: url, maxBytes: 100)
        XCTAssertEqual(exact.data.count, 100)
        XCTAssertFalse(exact.truncated)

        let whole = try QuickLookHTML.readPrefix(of: url)
        XCTAssertEqual(whole.data.count, 100)
        XCTAssertFalse(whole.truncated)
    }

    func testReadPrefixThrowsForMissingFile() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("zmd-ql-missing-\(UUID().uuidString).md")
        XCTAssertThrowsError(try QuickLookHTML.readPrefix(of: url))
    }

    /// find_01Jyr83eztwZX6WyaYEeXUbH: opening a FIFO named like a document parked the preview's
    /// thread for good.
    func testReadPrefixRefusesWhatIsNotAFileWithoutBlocking() throws {
        let dir = try makeTemporaryFolder()
        let fifo = dir.appendingPathComponent("pipe.md")
        try makeFIFO(at: fifo)
        var items = [fifo, dir]
        for (name, target) in [("pipe-link.eml", fifo.path), ("zero.msg", "/dev/zero"), ("folder-link.md", dir.path)] {
            let link = dir.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)
            items.append(link)
        }
        let done = expectation(description: "every read returns"), refused = Box<[String]>([])
        let rescue = releaseBlockedReaders(of: fifo, after: 4)
        defer { rescue.cancel() }
        DispatchQueue.global().async { [items] in
            for item in items where (try? QuickLookHTML.readPrefix(of: item, maxBytes: 1000)) == nil {
                refused.value.append(item.lastPathComponent)
            }
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
        XCTAssertEqual(refused.value, items.map(\.lastPathComponent))
    }

    // MARK: - Display-math rewrite is linear (security finding, 2026-12)

    /// The pre-2026-12 implementation (whole-string replaceSubrange per carrier), kept as the
    /// reference the one-pass rewrite must match byte for byte.
    private static func referenceReplaceDisplayMath(in text: String) -> String {
        let pattern = #"<script\s+type="math/tex[^"]*"\s*>(.*?)</script\s*>"#
        let regex = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
        var result = text
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches.reversed() {
            guard let whole = Range(match.range, in: result),
                  let body = Range(match.range(at: 1), in: result) else { continue }
            let latex = result[body].replacingOccurrences(of: "<\\/", with: "</", options: .literal)
            result.replaceSubrange(whole, with: "<pre class=\"math-source\"><code>\(QuickLookHTML.escapeHTML(latex))</code></pre>")
        }
        return result
    }

    func testDisplayMathRewriteMatchesThePreviousOutput() {
        let markdown = """
        # Ünïcode 🎉 title

        $$
        a < b \\& </script> é 😀
        $$

        Text with $inline$ math and émoji 😀 between.

        $$x^2$$

        $$ \\frac{1}{2} > 0 $$
        """
        let html = MarkdownParser.shared.toHTML(markdown, includeStyles: true)
        XCTAssertEqual(QuickLookHTML.replaceDisplayMathScripts(in: html), Self.referenceReplaceDisplayMath(in: html))
        let safe = QuickLookHTML.makeOfflineSafe(html)
        XCTAssertFalse(safe.lowercased().contains("<script"))
        XCTAssertTrue(safe.contains("a &lt; b \\&amp; &lt;/script&gt; é 😀"))
        XCTAssertEqual(QuickLookHTML.replaceDisplayMathScripts(in: "no carriers"), "no carriers")
    }

    private func carriers(_ count: Int, body: String) -> String {
        let one = "<div class=\"math-display\"><script type=\"math/tex; mode=display\">\(body)</script></div>\n"
        return "<html><head></head><body>\n" + String(repeating: one, count: count) + "</body></html>"
    }

    private func timeOfflineSafe(_ html: String) -> TimeInterval {
        let start = Date()
        let out = QuickLookHTML.makeOfflineSafe(html)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertFalse(out.contains("<script"))
        return elapsed
    }

    func testDisplayMathRewriteIsLinearInBlockCount() {
        for body in ["x_1 + y <\\/b>", "é ∑ 😀 <\\/b>"] {
            let small = carriers(20_000, body: body)
            let large = carriers(40_000, body: body)
            let smallTime = timeOfflineSafe(small)
            let largeTime = timeOfflineSafe(large)
            // Quadratic: 40k carriers in ~3 MB of HTML took minutes. Linear: well under a second.
            XCTAssertLessThan(largeTime, 10, "display-math rewrite must be linear")
            XCTAssertLessThan(largeTime, smallTime * 4 + 1, "doubling the carriers must not quadruple the time")
            let out = QuickLookHTML.makeOfflineSafe(carriers(3, body: body))
            XCTAssertEqual(out.components(separatedBy: "<pre class=\"math-source\"><code>").count - 1, 3)
            XCTAssertTrue(out.contains("&lt;/b&gt;</code></pre>"))
        }
    }

    func testManyOneLineDisplayMathBlocksPreviewQuickly() {
        let markdown = String(repeating: "$$a_1$$\n", count: 30_000)
        let start = Date()
        let html = QuickLookHTML.makeOfflineSafe(MarkdownParser.shared.toHTML(markdown, includeStyles: true))
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        XCTAssertFalse(html.contains("<script"))
    }

    func testPlainSourceFallbackIsEscapedAndScriptFree() {
        let page = QuickLookHTML.makeOfflineSafe(QuickLookHTML.plainSourceHTML("<script>alert(1)</script> & $$x$$"))
        XCTAssertFalse(page.contains("<script"))
        XCTAssertTrue(page.contains("&lt;script&gt;alert(1)&lt;/script&gt; &amp; $$x$$"))
        XCTAssertTrue(page.contains("Content-Security-Policy"))
    }
}
