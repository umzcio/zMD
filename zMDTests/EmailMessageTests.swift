import XCTest
@testable import zMD

/// `.eml` support: MIME parsing, header decoding, body selection, and the privacy-preserving
/// markdown rendering. Fixtures are synthesized here (no real mail in the repo).
nonisolated final class EmailMessageTests: XCTestCase {
    private func eml(_ s: String) -> Data { Data(s.replacingOccurrences(of: "\n", with: "\r\n").utf8) }

    // MARK: Headers

    func testFoldedAndEncodedHeadersDecode() {
        let m = EmailMessage.parse(eml("""
        From: =?UTF-8?B?Sm9zw6kgR2FyY8OtYQ==?= <jose@example.com>
        To: "Rossmiller, Zach" <zach@example.edu>,
          Ann <ann@example.org>
        Subject: =?ISO-8859-1?Q?Caf=E9_plans?= =?ISO-8859-1?Q?_for_Friday?=
        Date: Tue, 1 Oct 2026 09:30:00 -0600 (MDT)
        Content-Type: text/plain; charset=utf-8

        Body.
        """))
        XCTAssertEqual(m.subject, "Café plans for Friday", "Q-encoding, underscores as spaces, whitespace between encoded words dropped")
        XCTAssertEqual(m.from.first?.name, "José García")
        XCTAssertEqual(m.from.first?.address, "jose@example.com")
        XCTAssertEqual(m.to.map(\.address), ["zach@example.edu", "ann@example.org"], "comma inside quotes must not split")
        XCTAssertEqual(m.to.first?.name, "Rossmiller, Zach")
        XCTAssertNotNil(m.date)
        let utc = Calendar(identifier: .gregorian)
        var comps = utc.dateComponents(in: TimeZone(identifier: "UTC")!, from: m.date!)
        comps.nanosecond = 0
        XCTAssertEqual(comps.hour, 15, "09:30 -0600 is 15:30 UTC")
        XCTAssertEqual(m.textBody?.trimmingCharacters(in: .whitespacesAndNewlines), "Body.")
    }

    func testMissingContentTypeIsPlainTextAndNoBlankLineIsAllHeaders() {
        let m = EmailMessage.parse(eml("Subject: hi\n\nhello"))
        XCTAssertEqual(m.textBody?.trimmingCharacters(in: .whitespacesAndNewlines), "hello")
        let headersOnly = EmailMessage.parse(eml("Subject: only"))
        XCTAssertEqual(headersOnly.subject, "only")
        XCTAssertEqual(headersOnly.textBody ?? "", "")
    }

    // MARK: MIME structure

    private let multipart = """
    From: a@example.com
    Subject: Report
    Content-Type: multipart/mixed; boundary="outer"

    --outer
    Content-Type: multipart/alternative; boundary=inner

    --inner
    Content-Type: text/plain; charset=iso-8859-1
    Content-Transfer-Encoding: quoted-printable

    Plain caf=E9 line one=
     continues. # not a heading
    --inner
    Content-Type: text/html; charset=utf-8

    <html><head><style>p{color:red}</style></head><body><p>Hi <b>there</b></p><img src="cid:logo@x"><img src="https://t.example/pixel.gif"></body></html>
    --inner--
    --outer
    Content-Type: image/png
    Content-ID: <logo@x>
    Content-Disposition: inline; filename="logo.png"
    Content-Transfer-Encoding: base64

    \(ImageFixture.png.file(ImageFixture.small).base64EncodedString())
    --outer
    Content-Type: application/pdf; name="Q3.pdf"
    Content-Disposition: attachment; filename*=utf-8''Q3%20report.pdf
    Content-Transfer-Encoding: base64

    JVBERi0xLjQ=
    --outer--
    """

    func testMultipartSelectsHtmlOverPlainAndCollectsAttachments() throws {
        let m = EmailMessage.parse(eml(multipart))
        XCTAssertEqual(m.textBody, "Plain café line one continues. # not a heading", "QP soft break joins lines; =E9 decodes via the part's charset")
        XCTAssertTrue(m.htmlBody?.contains("<b>there</b>") == true)
        XCTAssertEqual(m.attachments.count, 2)
        let pdf = try XCTUnwrap(m.attachments.first { $0.mimeType == "application/pdf" })
        XCTAssertEqual(pdf.filename, "Q3 report.pdf", "RFC 2231 filename* beats the legacy name=")
        XCTAssertEqual(pdf.data, Data(base64Encoded: "JVBERi0xLjQ="))
        XCTAssertFalse(pdf.isInline)
        // The logo is referenced by cid: so it's an inline resource, not a listed file.
        XCTAssertEqual(m.fileAttachments.map(\.filename), ["Q3 report.pdf"])
    }

    func testRenderingBlocksRemoteImagesInlinesCidAndStripsScripts() {
        let m = EmailMessage.parse(eml(multipart))
        let md = m.markdownRepresentation()
        XCTAssertTrue(md.hasPrefix("---\nSubject: Report\n"), "frontmatter header block first")
        XCTAssertTrue(md.contains("# Report"))
        XCTAssertTrue(md.contains("- Q3 report.pdf ("), "attachment list")
        XCTAssertTrue(md.contains("*1 remote image not loaded.*"))
        XCTAssertFalse(md.contains("https://t.example/pixel.gif"), "tracking pixel URL must not survive")
        XCTAssertTrue(md.contains("src=\"\(ImageFixture.pixels)\""), "cid resolved to a data URI")
        XCTAssertTrue(md.contains("<style>p{color:red}</style>"), "head styles carried into the block")
        XCTAssertFalse(md.contains("<html"), "only body contents are embedded")
        // The generated markdown must parse into the intended elements through the real pipeline.
        let kinds = MarkdownParser.shared.parse(md).map { element -> String in
            switch element {
            case .frontmatter: return "fm"
            case .heading1: return "h1"
            case .paragraph: return "p"
            case .list: return "list"
            case .horizontalRule: return "hr"
            case .htmlBlock: return "html"
            default: return "other"
            }
        }
        XCTAssertEqual(kinds, ["fm", "h1", "p", "list", "p", "hr", "html"], "\(kinds)")

        // Body is the LAST thing in the document.
        let bodyStart = md.range(of: "<div class=\"email-body\">")!.lowerBound
        XCTAssertNil(md[bodyStart...].range(of: "\n# "), "nothing markdown may follow the HTML block")
    }

    func testPlainTextBodyIsLiteralAndAutolinked() {
        let m = EmailMessage.parse(eml("""
        Subject: s
        Content-Type: text/plain; charset=utf-8

        # not a heading
        *not emphasis* <b>not bold</b>
        see https://example.com/x.
        """))
        let md = m.markdownRepresentation()
        XCTAssertTrue(md.contains("# not a heading"), "literal inside the pre-wrap div")
        XCTAssertTrue(md.contains("&lt;b&gt;not bold&lt;/b&gt;"), "HTML in plain text is escaped")
        XCTAssertTrue(md.contains("<a href=\"https://example.com/x\">https://example.com/x</a>"), "trailing period excluded from the link")
        let parsed = MarkdownParser.shared.parse(md)
        XCTAssertFalse(parsed.contains { if case .heading1(let t) = $0 { return t.contains("not a heading") } else { return false } },
                       "the literal '#' line must not become a heading element")
    }

    func testSanitizerRemovesHandlersJavascriptAndCssRemoteUrls() {
        let r = EmailHTMLSanitizer.sanitize(
            #"<div onclick="x()" style="background:url(https://t.example/a.png)"><a href="javascript:alert(1)">x</a><script>bad()</script><iframe src="https://e"></iframe><p background="https://t.example/b.png">ok</p></div>"#,
            inlineParts: [:])
        XCTAssertFalse(r.html.contains("onclick"))
        XCTAssertFalse(r.html.contains("javascript:"))
        XCTAssertFalse(r.html.contains("<script"))
        XCTAssertFalse(r.html.contains("<iframe"))
        XCTAssertFalse(r.html.contains("t.example"), "every remote reference gone: \(r.html)")
        XCTAssertTrue(r.html.contains("<p>ok</p>") || r.html.contains("<p >ok</p>"))
        XCTAssertEqual(r.blockedRemoteImages, 0, "css/background removals are not counted as blocked <img>s")
    }

    func testForwardedMessageAndUnterminatedMultipart() {
        let m = EmailMessage.parse(eml("""
        Subject: Fwd
        Content-Type: multipart/mixed; boundary=b

        --b
        Content-Type: text/plain

        see attached
        --b
        Content-Type: message/rfc822

        Subject: inner
        Content-Type: text/plain

        inner body
        """))
        XCTAssertEqual(m.textBody?.trimmingCharacters(in: .whitespacesAndNewlines), "see attached")
        XCTAssertEqual(m.attachments.count, 1, "truncated final part is kept, not dropped")
        XCTAssertEqual(m.attachments.first?.mimeType, "message/rfc822")
        XCTAssertEqual(m.attachments.first?.filename, "Forwarded message.eml")
    }

    func testMalformedInputNeverCrashes() {
        for junk in ["", "\r\n\r\n", "Content-Type: multipart/mixed; boundary=\n\n--\n", "=?bogus?B?!!!?=", String(repeating: "--x", count: 500)] {
            _ = EmailMessage.parse(Data(junk.utf8)).markdownRepresentation()
        }
    }

    // MARK: Document integration — an opened .eml must be impossible to overwrite

    @MainActor
    func testOpenedEmailIsReadOnlyAndNeverWrittenBack() throws {
        let manager = DocumentManager.shared
        let saved = (manager.openDocuments, manager.selectedDocumentId, manager.autoSaveEnabled)
        defer {
            manager.openDocuments = saved.0
            manager.selectedDocumentId = saved.1
            manager.autoSaveEnabled = saved.2
        }
        manager.autoSaveEnabled = true
        manager.openDocuments = []

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zmd-eml-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("note.eml")
        let original = "From: a@example.com\r\nSubject: Keep me\r\nContent-Type: text/plain\r\n\r\nhello\r\n"
        try original.write(to: url, atomically: true, encoding: .utf8)

        manager.loadDocument(from: url)
        let doc = try XCTUnwrap(manager.openDocuments.first { $0.url == url })
        XCTAssertEqual(doc.kind, .email)
        XCTAssertTrue(doc.isReadOnly)
        XCTAssertEqual(doc.detectedEncoding, "Email")
        XCTAssertTrue(doc.content.contains("# Keep me"), "content is the rendered markdown")

        // Edits are refused outright (no dirty flag, no auto-save timer).
        manager.updateContent(for: doc.id, newContent: "# overwritten")
        XCTAssertEqual(manager.openDocuments.first { $0.id == doc.id }?.content, doc.content)
        XCTAssertFalse(manager.openDocuments.first { $0.id == doc.id }?.isDirty ?? true)

        // Explicit save is a no-op that reports failure.
        manager.saveDocument(id: doc.id)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original, "the .eml on disk must be byte-identical")

        // Checkbox toggling goes through updateContent and is therefore refused too.
        XCTAssertFalse(manager.toggleTaskItem(documentId: doc.id, ordinal: 0, renderedChecked: false, renderedText: "x"))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original)

        // Reload re-renders rather than re-reading as text.
        manager.reloadDocument(doc)
        XCTAssertTrue(manager.openDocuments.first { $0.id == doc.id }?.content.contains("# Keep me") == true)
        XCTAssertEqual(manager.openDocuments.first { $0.id == doc.id }?.kind, .email, "kind survives reload")
    }
}

// MARK: - Outlook .msg

/// Builds a minimal, valid OLE2 compound file in memory so the .msg path can be tested without
/// shipping real mail. All streams go in the mini stream (every test stream is < 4096 bytes).
nonisolated struct TestCompoundFileBuilder {
    struct Node { let name: String; let isStorage: Bool; let data: Data; let children: [Node] }

    static func build(root children: [Node]) -> Data {
        // Directory entries, with child/left/right links. Siblings are chained as a degenerate
        // red-black tree (each node's "right" is the next sibling), which readers must accept.
        var entries: [(name: String, type: UInt8, child: Int32, right: Int32, start: UInt32, size: UInt32)] = []
        var mini = Data()
        var miniChains: [[UInt32]] = []   // per stream: its mini-sector indexes (contiguous)

        func add(_ node: Node) -> Int32 {
            let id = Int32(entries.count)
            if node.isStorage {
                entries.append((node.name, 1, -1, -1, 0, 0))
                var prev: Int32 = -1
                var first: Int32 = -1
                for c in node.children {
                    let cid = add(c)
                    if first < 0 { first = cid } else { entries[Int(prev)].right = cid }
                    prev = cid
                }
                entries[Int(id)].child = first
            } else {
                let startSector = UInt32(mini.count / 64)
                var padded = node.data
                while padded.count % 64 != 0 { padded.append(0) }
                mini.append(padded)
                let count = padded.count / 64
                miniChains.append((0..<count).map { startSector + UInt32($0) })
                entries.append((node.name, 2, -1, -1, startSector, UInt32(node.data.count)))
            }
            return id
        }
        entries.append(("Root Entry", 5, -1, -1, 0, 0))
        var prev: Int32 = -1
        var first: Int32 = -1
        for c in children {
            let cid = add(c)
            if first < 0 { first = cid } else { entries[Int(prev)].right = cid }
            prev = cid
        }
        entries[0].child = first

        // Mini FAT: chain each stream's sectors, end with 0xFFFFFFFE.
        var miniFat = [UInt32](repeating: 0xFFFF_FFFF, count: max(1, mini.count / 64))
        for chain in miniChains {
            for (i, s) in chain.enumerated() { miniFat[Int(s)] = i + 1 < chain.count ? chain[i + 1] : 0xFFFF_FFFE }
        }

        // Regular sectors: [0] FAT, [1...] directory, then mini FAT, then mini stream.
        let sector = 512
        func sectors(for byteCount: Int) -> Int { max(1, (byteCount + sector - 1) / sector) }
        var directory = Data()
        for e in entries {
            var d = Data(count: 128)
            let name = Data((e.name + "\0").utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
            d.replaceSubrange(0..<name.count, with: name)
            d.replaceSubrange(64..<66, with: le16(UInt16(name.count)))
            d[66] = e.type
            d[67] = 1 // black
            d.replaceSubrange(68..<72, with: le32(0xFFFF_FFFF))          // left: none
            d.replaceSubrange(72..<76, with: le32(UInt32(bitPattern: e.right)))
            d.replaceSubrange(76..<80, with: le32(UInt32(bitPattern: e.child)))
            d.replaceSubrange(116..<120, with: le32(e.start))
            d.replaceSubrange(120..<124, with: le32(e.size))
            directory.append(d)
        }
        let dirSectors = sectors(for: directory.count)
        let miniFatData = Data(miniFat.flatMap { le32($0) })
        let miniFatSectors = sectors(for: miniFatData.count)
        let miniStreamSectors = sectors(for: max(1, mini.count))
        // Root entry's stream is the mini stream.
        let rootStart = UInt32(1 + dirSectors + miniFatSectors)
        directory.replaceSubrange(116..<120, with: le32(rootStart))
        directory.replaceSubrange(120..<124, with: le32(UInt32(mini.count)))

        // FAT (one sector = 128 entries).
        var fat = [UInt32](repeating: 0xFFFF_FFFF, count: 128)
        fat[0] = 0xFFFF_FFFD   // FAT sector marker
        func chain(_ from: Int, _ count: Int) { for i in 0..<count { fat[from + i] = i + 1 < count ? UInt32(from + i + 1) : 0xFFFF_FFFE } }
        chain(1, dirSectors)
        chain(1 + dirSectors, miniFatSectors)
        chain(Int(rootStart), miniStreamSectors)

        var header = Data(count: 512)
        header.replaceSubrange(0..<8, with: Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]))
        header.replaceSubrange(24..<26, with: le16(0x003E))   // minor version
        header.replaceSubrange(26..<28, with: le16(0x0003))   // major version 3
        header.replaceSubrange(28..<30, with: le16(0xFFFE))   // byte order
        header.replaceSubrange(30..<32, with: le16(9))        // 512-byte sectors
        header.replaceSubrange(32..<34, with: le16(6))        // 64-byte mini sectors
        header.replaceSubrange(44..<48, with: le32(1))        // FAT sector count
        header.replaceSubrange(48..<52, with: le32(1))        // first directory sector
        header.replaceSubrange(56..<60, with: le32(4096))     // mini stream cutoff
        header.replaceSubrange(60..<64, with: le32(UInt32(1 + dirSectors)))   // first mini FAT sector
        header.replaceSubrange(64..<68, with: le32(UInt32(miniFatSectors)))
        header.replaceSubrange(68..<72, with: le32(0xFFFF_FFFE))              // no DIFAT chain
        header.replaceSubrange(76..<80, with: le32(0))                        // DIFAT[0] = FAT sector 0
        for i in 1..<109 { header.replaceSubrange((76 + i * 4)..<(80 + i * 4), with: le32(0xFFFF_FFFF)) }

        var file = header
        file.append(Data(fat.flatMap { le32($0) }))
        func pad(_ d: Data, to count: Int) -> Data { var x = d; while x.count < count * sector { x.append(0) }; return x }
        file.append(pad(directory, to: dirSectors))
        file.append(pad(miniFatData, to: miniFatSectors))
        file.append(pad(mini, to: miniStreamSectors))
        return file
    }

    static func le16(_ v: UInt16) -> Data { Data([UInt8(v & 0xFF), UInt8(v >> 8)]) }
    static func le32(_ v: UInt32) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]) }

    // MARK: MAPI helpers

    static func unicode(_ id: UInt16, _ s: String) -> Node {
        Node(name: String(format: "__substg1.0_%04X001F", id), isStorage: false,
             data: Data(s.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }), children: [])
    }
    static func binary(_ id: UInt16, _ d: Data) -> Node {
        Node(name: String(format: "__substg1.0_%04X0102", id), isStorage: false, data: d, children: [])
    }
    /// `__properties_version1.0` with the given fixed props; `topLevel` chooses the 32- vs 8-byte header.
    static func properties(topLevel: Bool, int32: [UInt16: Int32] = [:], bool: [UInt16: Bool] = [:], filetime: [UInt16: UInt64] = [:]) -> Node {
        var d = Data(count: topLevel ? 32 : 8)
        func entry(_ id: UInt16, _ type: UInt16, _ value: UInt64) {
            d.append(le32(UInt32(id) << 16 | UInt32(type))); d.append(le32(0))
            d.append(le32(UInt32(value & 0xFFFF_FFFF))); d.append(le32(UInt32(value >> 32)))
        }
        for (k, v) in int32 { entry(k, 0x0003, UInt64(UInt32(bitPattern: v))) }
        for (k, v) in bool { entry(k, 0x000B, v ? 1 : 0) }
        for (k, v) in filetime { entry(k, 0x0040, v) }
        return Node(name: "__properties_version1.0", isStorage: false, data: d, children: [])
    }
}

nonisolated final class OutlookMessageTests: XCTestCase {
    typealias B = TestCompoundFileBuilder

    /// 2026-10-01 12:00:00 UTC as a FILETIME (100ns ticks since 1601).
    private let filetime: UInt64 = (UInt64(1_790_856_000) + 11_644_473_600) * 10_000_000

    func testParsesHeadersRecipientsBodyAndAttachmentFromACompoundFile() throws {
        let png = ImageFixture.png.file(ImageFixture.small)
        let file = B.build(root: [
            B.properties(topLevel: true, int32: [0x3FDE: 1252], filetime: [0x0039: filetime]),
            B.unicode(0x0037, "Budget — final"),
            B.unicode(0x0C1A, "Ann Example"),
            B.unicode(0x0C1E, "EX"),
            B.unicode(0x0C1F, "/O=EXCHANGE/OU=…/CN=ANN"),          // X.500, must be ignored
            B.unicode(0x5D0A, "ann@example.edu"),                  // the SMTP fallback real exports use
            B.unicode(0x1000, "Plain body line 1\r\nline 2"),
            B.binary(0x1013, Data("<html><body><p>Hi <b>Zach</b></p><img src=\"cid:logo\"></body></html>".utf8)),
            B.Node(name: "__recip_version1.0_#00000000", isStorage: true, data: Data(), children: [
                B.properties(topLevel: false, int32: [0x0C15: 1]),
                B.unicode(0x3001, "Zach"), B.unicode(0x39FE, "zach@example.edu"),
            ]),
            B.Node(name: "__recip_version1.0_#00000001", isStorage: true, data: Data(), children: [
                B.properties(topLevel: false, int32: [0x0C15: 2]),
                B.unicode(0x3001, "Cc Person"), B.unicode(0x39FE, "cc@example.edu"),
            ]),
            B.Node(name: "__attach_version1.0_#00000000", isStorage: true, data: Data(), children: [
                B.properties(topLevel: false, int32: [0x3705: 1], bool: [0x7FFE: true]),
                B.unicode(0x3707, "logo.png"), B.unicode(0x370E, "image/png"), B.unicode(0x3712, "logo"),
                B.binary(0x3701, png),
            ]),
            B.Node(name: "__attach_version1.0_#00000001", isStorage: true, data: Data(), children: [
                B.properties(topLevel: false, int32: [0x3705: 1]),
                B.unicode(0x3707, "Q4 budget.xlsx"), B.binary(0x3701, Data([1, 2, 3, 4, 5])),
            ]),
        ])

        let m = try XCTUnwrap(OutlookMessage.parse(file))
        XCTAssertEqual(m.subject, "Budget — final")
        XCTAssertEqual(m.from.first?.name, "Ann Example")
        XCTAssertEqual(m.from.first?.address, "ann@example.edu", "X.500 address skipped, SMTP fallback used")
        XCTAssertEqual(m.to.map(\.address), ["zach@example.edu"])
        XCTAssertEqual(m.cc.map(\.address), ["cc@example.edu"])
        XCTAssertEqual(try XCTUnwrap(m.date).timeIntervalSince1970, 1_790_856_000, accuracy: 1)
        XCTAssertEqual(m.textBody, "Plain body line 1\r\nline 2")
        XCTAssertTrue(m.htmlBody?.contains("<b>Zach</b>") == true, "PR_HTML decoded in the message code page")
        XCTAssertEqual(m.attachments.count, 2)
        XCTAssertEqual(m.fileAttachments.map(\.filename), ["Q4 budget.xlsx"], "cid-referenced hidden logo is inline, not listed")
        XCTAssertEqual(m.attachments.first { $0.contentId == "logo" }?.data, png)

        let md = m.markdownRepresentation()
        XCTAssertTrue(md.contains("src=\"data:image/png;base64,\(png.base64EncodedString())\""), "cid: resolved from the attachment")
        XCTAssertTrue(md.contains("- Q4 budget.xlsx ("))
    }

    func testNonCompoundDataIsRejectedNotCrashed() {
        XCTAssertNil(OutlookMessage.parse(Data("From: a@b\r\n\r\nnot a msg".utf8)))
        XCTAssertNil(OutlookMessage.parse(Data()))
        XCTAssertNil(OutlookMessage.parse(Data(repeating: 0xD0, count: 600)))
        XCTAssertNil(CompoundFile(data: Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) + Data(count: 600)), "valid magic but garbage structure")
    }

    // MARK: Compressed RTF

    func testDictionaryIsExactly207BytesWithCRLFAtOffset168() {
        let d = CompressedRTF.initialDictionary
        XCTAssertEqual(d.count, 207)
        XCTAssertEqual(d[168], 0x0D); XCTAssertEqual(d[169], 0x0A)
        XCTAssertEqual(String(bytes: d[52..<60], encoding: .ascii), "\\froman ")
        XCTAssertEqual(String(bytes: d[133..<140], encoding: .ascii), "Courier")
        XCTAssertEqual(String(bytes: d[194..<207], encoding: .ascii), "\\b\\i\\u\\tab\\tx")
    }

    /// Hand-assembled LZFu stream: a back-reference into the dictionary, literals, a
    /// back-reference into freshly written output, then the end marker.
    func testLZFuDecompressesReferencesIntoTheDictionaryAndIntoOutput() throws {
        var payload: [UInt8] = []
        // Control 0b0000_0101: token 0 = ref, token 1 = literal, token 2 = ref, then literals.
        // Token 0: offset 0, length 6 → "{\rtf1"  ⇒ word = (0 << 4) | (6 - 2)
        // Token 1: literal "X"
        // Token 2: offset 207, length 3 → the "{\r" just written (output-region reference).
        payload += [0b0000_0101]
        payload += [0x00, 0x04]
        payload += [UInt8(ascii: "X")]
        payload += [UInt8(207 >> 4), UInt8((207 & 0xF) << 4 | 1)]
        payload += Array("ab}".utf8)
        // Second control byte: bit0 = ref → end marker (offset == write position).
        let writePos = 207 + 6 + 1 + 3 + 3
        payload += [0b0000_0001, UInt8(writePos >> 4), UInt8((writePos & 0xF) << 4)]
        var data = Data()
        data.append(B.le32(UInt32(payload.count + 12)))            // compressed size (excludes this field)
        data.append(B.le32(13))                                     // raw size
        data.append(Data("LZFu".utf8))
        data.append(B.le32(0))                                      // crc (not checked)
        data.append(Data(payload))
        let out = try XCTUnwrap(CompressedRTF.decompress(data))
        XCTAssertEqual(String(data: out, encoding: .ascii), "{\\rtf1X{\\rab}")
    }

    func testMELAPassesRawRTFThroughAndJunkIsRejected() throws {
        let rtf = "{\\rtf1 hi}"
        var data = Data(); data.append(B.le32(UInt32(rtf.utf8.count + 12))); data.append(B.le32(UInt32(rtf.utf8.count)))
        data.append(Data("MELA".utf8)); data.append(B.le32(0)); data.append(Data(rtf.utf8))
        XCTAssertEqual(String(data: try XCTUnwrap(CompressedRTF.decompress(data)), encoding: .ascii), rtf)
        XCTAssertNil(CompressedRTF.decompress(Data("not compressed rtf at all".utf8)))
    }

    // MARK: RTF de-encapsulation

    func testFromHtmlRTFDecapsulatesToTheOriginalHTML() {
        let rtf = #"{\rtf1\ansi\ansicpg1252\fromhtml1 \deff0{\fonttbl{\f0\fswiss Arial;}}{\colortbl\red0\green0\blue0;}"# +
            #"{\*\htmltag243 <html>}{\*\htmltag2 <body>}{\*\htmltag64 <p class="x">}\htmlrtf \pard\plain\f0\fs20 \htmlrtf0 "# +
            #"Caf\'e9 \u8212? costs {\*\htmltag84 <b>}5\htmlrtf \b \htmlrtf0 0\htmlrtf \b0 \htmlrtf0 {\*\htmltag92 </b>}"# +
            #"{\*\htmltag72 </p>}\htmlrtf \par \htmlrtf0 {\*\mhtmltag0 ignored}{\*\htmltag3 </body>}{\*\htmltag251 </html>}}"#
        let doc = RTFDocument(rtf: Data(rtf.utf8), defaultEncoding: .windowsCP1252)
        XCTAssertTrue(doc.isEncapsulatedHTML)
        let html = doc.decapsulatedHTML()
        XCTAssertEqual(html, "<html><body><p class=\"x\">Café — costs <b>50</b></p></body></html>")
    }

    func testPlainRTFBecomesTextWithParagraphsAndSkipsTables() {
        let rtf = #"{\rtf1\ansi\deff0{\fonttbl{\f0 Arial;}}{\colortbl;\red0\green0\blue0;}{\*\generator Riched20;}\pard First\'e9 line\par Second\tab tabbed\line third}"#
        let doc = RTFDocument(rtf: Data(rtf.utf8), defaultEncoding: .windowsCP1252)
        XCTAssertFalse(doc.isEncapsulatedHTML)
        XCTAssertEqual(doc.plainText(), "Firsté line\nSecond\ttabbed\nthird")
    }

    // MARK: Document integration

    @MainActor
    func testOpenedMsgIsReadOnlyEmailDocument() throws {
        let manager = DocumentManager.shared
        let saved = (manager.openDocuments, manager.selectedDocumentId)
        defer { manager.openDocuments = saved.0; manager.selectedDocumentId = saved.1 }
        manager.openDocuments = []
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zmd-msg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("note.msg")
        let file = B.build(root: [B.properties(topLevel: true), B.unicode(0x0037, "Msg subject"), B.unicode(0x1000, "body")])
        try file.write(to: url)
        manager.loadDocument(from: url)
        let doc = try XCTUnwrap(manager.openDocuments.first { $0.url == url })
        XCTAssertEqual(doc.kind, .email)
        XCTAssertTrue(doc.content.contains("# Msg subject"))
        manager.updateContent(for: doc.id, newContent: "x")
        XCTAssertEqual(try Data(contentsOf: url), file, "the .msg must never be written")
    }
}

// MARK: - Code-review regressions (v2.10.0)

nonisolated final class EmailReviewRegressionTests: XCTestCase {
    typealias B = TestCompoundFileBuilder

    private func eml(_ s: String) -> Data { Data(s.replacingOccurrences(of: "\n", with: "\r\n").utf8) }

    func testDuplicateContentIDsDoNotTrap() {
        let png = ImageFixture.png.file(ImageFixture.small).base64EncodedString()
        let m = EmailMessage.parse(eml("""
        From: a@example.com
        Subject: dup
        Content-Type: multipart/related; boundary="r"

        --r
        Content-Type: text/html

        <p>x</p><img src="cid:logo">
        --r
        Content-Type: image/png
        Content-ID: <logo>
        Content-Transfer-Encoding: base64

        \(png)
        --r
        Content-Type: image/png
        Content-ID: <logo>
        Content-Transfer-Encoding: base64

        \(png)
        --r--
        """))
        XCTAssertEqual(m.attachments.count, 2)
        let (html, _) = m.renderedBodyHTML()
        XCTAssertTrue(html.contains("data:image/png;base64,"), "first duplicate wins and still resolves")
    }

    func testCSSImportIsStrippedLikeRemoteURL() {
        let r = EmailHTMLSanitizer.sanitize("""
        <html><head><style>@import "https://tracker.example/p.css"; @import url(https://t.example/x.css); p { color: red }</style></head>
        <body><p style="background:url(https://t.example/b.png)">hi</p></body></html>
        """, inlineParts: [:])
        XCTAssertFalse(r.html.contains("@import"))
        XCTAssertFalse(r.html.lowercased().contains("https://"))
        XCTAssertTrue(r.html.contains("color: red"), "the rest of the stylesheet survives")
    }

    func testRawUTF8HeadersDecodeAndLatin1StillFallsBack() {
        let utf8 = EmailMessage.parse(eml("Subject: Café plans — ok\nFrom: a@example.com\n\nbody"))
        XCTAssertEqual(utf8.subject, "Café plans — ok")
        var latin = Data("Subject: Caf".utf8); latin.append(0xE9); latin.append(Data(" plans\r\n\r\nbody".utf8))
        XCTAssertEqual(EmailMessage.parse(latin).subject, "Café plans")
        XCTAssertEqual(EmailMessage.parse(eml("Subject: =?utf-8?Q?Caf=C3=A9?=\n\nb")).subject, "Café", "encoded words unaffected")
    }

    func testBoundaryThatPrefixesANestedBoundaryDoesNotSplitTheInnerPart() {
        let m = EmailMessage.parse(eml("""
        Subject: nested
        Content-Type: multipart/mixed; boundary="part"

        --part
        Content-Type: multipart/alternative; boundary="part1"

        --part1
        Content-Type: text/plain

        plain
        --part1
        Content-Type: text/html

        <p>HTML BODY</p>
        --part1--
        --part
        Content-Type: application/pdf; name="a.pdf"
        Content-Disposition: attachment; filename="a.pdf"

        %PDF
        --part--
        """))
        XCTAssertEqual(m.htmlBody?.contains("HTML BODY"), true)
        XCTAssertEqual(m.textBody, "plain")
        XCTAssertEqual(m.fileAttachments.map(\.filename), ["a.pdf"])
    }

    func testLaterHTMLOutsideAnAlternativeIsAppendedNotSubstituted() {
        let m = EmailMessage.parse(eml("""
        Subject: mixed
        Content-Type: multipart/mixed; boundary="m"

        --m
        Content-Type: multipart/alternative; boundary="a"

        --a
        Content-Type: text/plain

        plain
        --a
        Content-Type: text/html

        <p>MAIN</p>
        --a--
        --m
        Content-Type: text/html

        <p>TRAILING FRAGMENT</p>
        --m--
        """))
        let html = m.htmlBody ?? ""
        XCTAssertTrue(html.contains("MAIN"), "the alternative's HTML must not be replaced by a trailing leaf")
        XCTAssertTrue(html.contains("TRAILING FRAGMENT"))
        XCTAssertLessThan(html.range(of: "MAIN")!.lowerBound, html.range(of: "TRAILING")!.lowerBound)
    }

    func testAlternativeStillPrefersTheLastHTMLAndKeepsPlainFallback() {
        let m = EmailMessage.parse(eml("""
        Subject: alt
        Content-Type: multipart/alternative; boundary="a"

        --a
        Content-Type: text/plain

        plain
        --a
        Content-Type: text/html

        <p>FIRST</p>
        --a
        Content-Type: text/html

        <p>SECOND</p>
        --a--
        """))
        XCTAssertEqual(m.htmlBody?.contains("SECOND"), true)
        XCTAssertEqual(m.htmlBody?.contains("FIRST"), false)
        XCTAssertEqual(m.textBody, "plain")
    }

    func testCodepageOutOfRangeIsRejectedNotTrapped() {
        XCTAssertNil(Charsets.encoding(forCodepage: -1))
        XCTAssertNil(Charsets.encoding(forCodepage: Int32.min))
        XCTAssertNil(Charsets.encoding(forCodepage: 99_999_999_999))
        XCTAssertEqual(Charsets.encoding(forCodepage: 1252), .windowsCP1252)
        let doc = RTFDocument(rtf: Data(#"{\rtf1\ansi\ansicpg99999999999 hi}"#.utf8), defaultEncoding: .windowsCP1252)
        XCTAssertEqual(doc.plainText(), "hi")
    }

    func testLoopingFATAndMiniFATAreBoundedByFileSize() {
        var file = B.build(root: [B.properties(topLevel: true), B.unicode(0x0037, "s"), B.unicode(0x1000, "b")])
        // Sector 0 is the FAT: entry for the directory sector (1) points back to itself.
        file.replaceSubrange((512 + 4)..<(512 + 8), with: B.le32(1))
        // Mini FAT lives at sector 2: make the first mini stream loop on itself as well.
        file.replaceSubrange(1024..<1028, with: B.le32(0))
        let start = Date()
        let cf = CompoundFile(data: file)
        let root = cf.map { MAPIPropertySet(file: $0, storage: $0.root, isTopLevel: true) }
        _ = root?.string(0x0037, ansi: .windowsCP1252)
        _ = OutlookMessage.parse(file)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "a 2 KB file must not expand into gigabytes before the guard trips")
    }

    func testTruncationNoticeNeverAppliesToCompoundFiles() {
        XCTAssertGreaterThan(QuickLookHTML.maxCompoundFileBytes, QuickLookHTML.maxInputBytes,
                             "a .msg must be read whole, under a cap larger than the prefix cap used for text")
    }
}

// MARK: - Security findings (Claude Security, zApps-v3 project, 2026-11)

nonisolated final class EmailSecurityTests: XCTestCase {
    private func eml(_ s: String) -> Data { Data(s.replacingOccurrences(of: "\n", with: "\r\n", options: .literal).utf8) }
    private func sanitize(_ html: String, _ parts: [String: EmailMessage.Attachment] = [:]) -> EmailHTMLSanitizer.Result {
        EmailHTMLSanitizer.sanitize(html, inlineParts: parts)
    }
    /// True when `host` appears inside any tag of `html` (as an attribute or tag text) rather than
    /// as escaped body text.
    private func referencesInMarkup(_ html: String, _ host: String) -> Bool {
        html.range(of: "<[^>]*\(host)", options: .regularExpression) != nil
    }

    // MARK: Sanitizer bypasses

    func testSanitizerAllowlistDefeatsKnownRemoteLoadBypasses() {
        let cases = [
            "<lin<link>k rel=stylesheet href=http://evil.example/a.css>",
            "<img src=\"\(ImageFixture.pixels)\" srcset=\"http://evil.example/s 2x\">",
            "<picture><source srcset=\"http://evil.example/p\"><img src=\"\(ImageFixture.pixels)\"></picture>",
            "<input type=image src=\"http://evil.example/i\">",
            "<video poster=\"http://evil.example/v\"></video>",
            "<svg><image href=\"http://evil.example/svg\"/></svg>",
            "<image src=\"http://evil.example/alias\">",
            "<p style=\"background:u\\72 l(http://evil.example/esc)\">x</p>",
            "<p style=\"background:&#117;rl(http://evil.example/ent)\">x</p>",
            "<p style=\"background:image-set('http://evil.example/is' 1x)\">x</p>",
            "<p style=\"background:url (http://evil.example/sp)\">x</p>",
            "<style>p{background:url(http://evil.example/st)} @import 'http://evil.example/imp';</style>",
            "<style>p{background:u/**/rl(http://evil.example/cm)}</style>",
            "<body background=\"http://evil.example/bg\"><table background=\"http://evil.example/tb\"><tr><td>x</td></tr></table>",
            "<img src=\"//evil.example/proto\">",
            "<embed src=\"http://evil.example/e\"><object data=\"http://evil.example/o\"></object><iframe src=\"http://evil.example/f\"></iframe>",
            "<meta http-equiv=refresh content=\"0;url=http://evil.example/r\"><base href=\"http://evil.example/\">",
            "<a href=\"http://ok.example\" ping=\"http://evil.example/ping\">x</a>",
            "<div><!-- <img src=http://evil.example/c> --></div>",
        ]
        for html in cases {
            let out = sanitize(html).html
            XCTAssertFalse(referencesInMarkup(out, "evil\\.example"), "\(html)\n→ \(out)")
            XCTAssertFalse(out.lowercased().contains("url("), out)
        }
    }

    func testInlineImageMimeTypeCannotInjectAttributes() {
        let pixels = ImageFixture.png.file(ImageFixture.small)
        let evil = EmailMessage.Attachment(filename: "a.png", mimeType: "image/png\" srcset=\"http://evil.example/x 1x", data: pixels, contentId: "x", isInline: true)
        let svg = EmailMessage.Attachment(filename: "a.svg", mimeType: "image/svg+xml", data: pixels, contentId: "s", isInline: true)
        let png = EmailMessage.Attachment(filename: "a.png", mimeType: "IMAGE/PNG", data: pixels, contentId: "g", isInline: true)
        let out = sanitize("<img src=cid:x><img src=cid:s><img src=\"cid:g\" alt=\"logo\">", ["x": evil, "s": svg, "g": png]).html
        XCTAssertFalse(out.contains("srcset"), out)
        XCTAssertFalse(out.contains("svg"), out)
        XCTAssertTrue(out.contains("<img src=\"\(ImageFixture.pixels)\" alt=\"logo\">"), out)
    }

    func testSanitizerKeepsOnlySafeLinksAndAttributes() {
        let out = sanitize("""
        <a href="java&#115;cript:alert(1)">a</a><a href="jav&#x09;ascript:x">b</a><a href="javascript&colon;x">c</a>\
        <a href="https://ok.example/?a=1&amp;b=2" onclick="x()">d</a><a href="file:///Applications/Calculator.app">e</a>\
        <p title='a" onclick="b' class=k data-x=1>q</p>
        """).html
        XCTAssertEqual(out, """
        <a>a</a><a>b</a><a>c</a><a href="https://ok.example/?a=1&amp;b=2">d</a><a>e</a><p title="a&quot; onclick=&quot;b" class="k">q</p>
        """)
    }

    func testSanitizerPreservesTextAndBalancesTags() {
        XCTAssertEqual(sanitize("<div style=\"white-space: pre-wrap\">line1\n   line2\tx &nbsp;&amp; &lt;b&gt;</div>").html,
                       "<div style=\"white-space: pre-wrap\">line1\n   line2\tx &nbsp;&amp; &lt;b&gt;</div>")
        XCTAssertEqual(sanitize("<div><p>unclosed <b>bold").html, "<div><p>unclosed <b>bold</b></p></div>")
        XCTAssertEqual(sanitize("</div></div>text<p>x</div>y").html, "text<p>xy</p>")
        XCTAssertEqual(sanitize("<scr<script>x</script>ipt>alert(1)</script>").html, "xipt&gt;alert(1)")
    }

    // MARK: Body stays one HTML block

    func testEmailBodyWithStrayClosingTagsStaysOneHTMLBlock() {
        let m = EmailMessage.parse(eml("""
        Subject: hi
        Content-Type: text/html

        <div>hello</div><!-- </div> --></div></div>
        ![x](https://evil.example/beacon.png)
        ```mermaid
        graph TD;A-->B
        ```
        $$
        x
        $$
        [link](https://evil.example)
        """))
        let elements = MarkdownParser.shared.parse(m.markdownRepresentation())
        guard let bodyIndex = elements.lastIndex(where: { if case .horizontalRule = $0 { return true }; return false }) else {
            return XCTFail("\(elements)")
        }
        let after = elements[(bodyIndex + 1)...]
        XCTAssertEqual(after.count, 1, "\(Array(after))")
        guard case .htmlBlock = after.first else { return XCTFail("\(Array(after))") }
        XCTAssertFalse(elements.contains { if case .image = $0 { return true }; if case .mermaidBlock = $0 { return true }; return false })
    }

    // MARK: MIME nesting

    func testDeeplyNestedMultipartParsesOnASmallStack() {
        var body = "Subject: nest\r\nContent-Type: multipart/mixed; boundary=b0\r\n\r\n"
        for level in 1...100_000 {
            body += "--b\(level - 1)\r\nContent-Type: multipart/mixed; boundary=b\(level)\r\n\r\n"
        }
        body += "--b100000\r\nContent-Type: text/plain\r\n\r\ndeep\r\n"
        let data = Data(body.utf8)
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var subject: String?
        let thread = Thread {
            subject = EmailMessage.parse(data).subject
            done.signal()
        }
        thread.stackSize = 512 * 1024
        let start = Date()
        thread.start()
        XCTAssertEqual(done.wait(timeout: .now() + 60), .success)
        XCTAssertEqual(subject, "nest")
        XCTAssertLessThan(Date().timeIntervalSince(start), 30)
    }

    func testNormalNestingStillFindsTheBody() {
        let m = EmailMessage.parse(eml("""
        Subject: s
        Content-Type: multipart/mixed; boundary=a

        --a
        Content-Type: multipart/related; boundary=b

        --b
        Content-Type: multipart/alternative; boundary=c

        --c
        Content-Type: text/plain

        plain
        --c
        Content-Type: text/html

        <p>rich</p>
        --c--
        --b--
        --a--
        """))
        XCTAssertEqual(m.htmlBody?.trimmingCharacters(in: .whitespacesAndNewlines), "<p>rich</p>")
        XCTAssertEqual(m.textBody?.trimmingCharacters(in: .whitespacesAndNewlines), "plain")
    }

    // MARK: Compound file (.msg)

    private typealias B = TestCompoundFileBuilder

    private func sampleMessage(recipients: Int = 1) -> Data {
        var children: [B.Node] = [B.properties(topLevel: true), B.unicode(0x0037, "Subject line"), B.unicode(0x1000, "Body text")]
        for r in 0..<recipients {
            children.append(B.Node(name: String(format: "__recip_version1.0_#%08X", r), isStorage: true, data: Data(),
                                   children: [B.properties(topLevel: false), B.unicode(0x3001, "Recipient \(r)")]))
        }
        return B.build(root: children)
    }

    private func patch(_ data: inout Data, at offset: Int, _ value: UInt32) {
        data.replaceSubrange(offset..<(offset + 4), with: B.le32(value))
    }

    func testCompoundFileRejectsAFATCountLargerThanTheFile() {
        var data = sampleMessage()
        patch(&data, at: 44, 0x00FF_FFFF)
        let start = Date()
        XCTAssertNil(OutlookMessage.parse(data))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testCompoundFileStopsASelfReferencingDIFATChain() {
        var data = sampleMessage()
        let sectorCount = data.count / 512 - 1
        // Append a DIFAT sector whose 127 entries all name FAT sector 0 and whose next-DIFAT
        // pointer names itself; claim as many FAT sectors as the file has.
        var difat = Data()
        for _ in 0..<127 { difat.append(B.le32(0)) }
        difat.append(B.le32(UInt32(sectorCount)))
        data.append(difat)
        patch(&data, at: 44, UInt32(sectorCount + 1))
        patch(&data, at: 68, UInt32(sectorCount))
        patch(&data, at: 72, 1)
        let start = Date()
        let m = OutlookMessage.parse(data)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertEqual(m?.subject, "Subject line")
    }

    func testSharedRecipientSubtreeIsReadOnce() throws {
        var data = sampleMessage(recipients: 40)
        // Directory entries live in sector 1 (offset 1024). Point every recipient storage's child
        // at the first recipient's children.
        var storages: [Int] = []
        var offset = 1024
        while offset + 128 <= data.count, data[offset + 66] != 0 || storages.isEmpty {
            if data[offset + 66] == 1 { storages.append(offset) }
            offset += 128
        }
        XCTAssertEqual(storages.count, 40)
        let sharedChild = data.subdata(in: (storages[0] + 76)..<(storages[0] + 80))
        for s in storages { data.replaceSubrange((s + 76)..<(s + 80), with: sharedChild) }
        let m = try XCTUnwrap(OutlookMessage.parse(data))
        XCTAssertEqual(m.to.filter { $0.name != nil }.count, 1, "the shared subtree belongs to one storage only")
    }

    func testLoopingMiniStreamChainReturnsAtMostOnePass() throws {
        var data = sampleMessage()
        // Find the body stream (0x1000) entry, make its mini chain loop on itself and claim 4000 bytes.
        let name = Data("__substg1.0_1000001F".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        var entry = 1024
        while entry + 128 <= data.count, data.subdata(in: entry..<(entry + name.count)) != name { entry += 128 }
        let start = Int(data.le32(at: entry + 116))
        let miniFatSector = Int(data.le32(at: 60))
        patch(&data, at: (miniFatSector + 1) * 512 + start * 4, UInt32(start))
        patch(&data, at: entry + 120, 4000)
        let m = try XCTUnwrap(OutlookMessage.parse(data))
        XCTAssertLessThanOrEqual(m.textBody?.utf16.count ?? 0, 32, "one 64-byte mini sector at most")
    }

    // MARK: Quick Look cap

    func testQuickLookCapsRenderedEmailMarkdown() {
        let big = String(repeating: "a", count: QuickLookHTML.maxRenderedMarkdownBytes + 10)
        let capped = QuickLookHTML.cappedMarkdown(big)
        XCTAssertTrue(capped.truncated)
        XCTAssertEqual(capped.markdown.utf8.count, QuickLookHTML.maxRenderedMarkdownBytes)
        XCTAssertFalse(QuickLookHTML.cappedMarkdown("small").truncated)
    }

    func testEscapeMarkdownInlineWorksPerScalar() {
        XCTAssertEqual(EmailMessage.escapeMarkdownInline("[\u{0301}x](y)\r\nz"), "\\[\u{0301}x\\](y)  z")
    }
}

// MARK: - Security findings, second scan (Claude Security, zApps-v3 project, 2026-11-21)

nonisolated final class EmailSecurityRescanTests: XCTestCase {
    private func sanitize(_ html: String, _ parts: [String: EmailMessage.Attachment] = [:], budget: Int = EmailHTMLSanitizer.defaultInlineImageBudget) -> String {
        EmailHTMLSanitizer.sanitize(html, inlineParts: parts, inlineImageBudget: budget).html
    }
    private func noEvil(_ out: String, _ input: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(out.range(of: "evil.example", options: .literal), "\(input)\n→ \(out)", file: file, line: line)
    }

    func testStyleBlockCannotReassembleAnEndTag() {
        for neighbour in ["", "\u{0600}", "\u{0301}", "\u{200D}"] {
            let input = "<style>p{color:red}\(neighbour)</sty@import 'x';le>\(neighbour)<img src=http://evil.example/a></style><p>after</p>"
            let out = sanitize(input)
            noEvil(out, input)
            XCTAssertFalse(out.contains("<style>"), out)
            XCTAssertNil(EmailHTMLSanitizer.cleanStylesheet("p{}\(neighbour)<b>"))
        }
    }

    func testCommentDelimitersInsideStringsDoNotHideFetches() {
        let inputs = [
            "<p style='content:\"/*\";background:url(http://evil.example/a);x:\"*/\"'>x</p>",
            "<style>a{content:\"/*\"} b{background:url(http://evil.example/b)} c{content:\"*/\"}</style><p>y</p>",
            "<style>p{color:red} q{background:url(http://evil.example/unclosed</style>",
            "<style>a{content:'/*'} @import 'http://evil.example/i'; b{content:'*/'}</style>",
            "<style>@imp@import 'a';ort 'http://evil.example/re';</style>",
            "<p style=\"background:url(http://evil.example/n\">z</p>",
            "<p style=\"content:'unterminated; background:url(http://evil.example/s)\">z</p>",
        ]
        for input in inputs { noEvil(sanitize(input), input) }
        XCTAssertEqual(sanitize("<style>@font-face{src:url(http://evil.example/f)} p{color:blue}</style><p>k</p>"),
                       "<style>@font-face{src:none} p{color:blue}</style>\n<p>k</p>")
        XCTAssertEqual(sanitize("<p style=\"color:red; background:url('http://evil.example/c'); font-weight:bold\">w</p>"),
                       "<p style=\"color:red; font-weight:bold\">w</p>")
    }

    func testSanitizerIsLinearOnHostileShapes() {
        let shapes = [
            String(repeating: "<b>", count: 300_000) + String(repeating: "</i>", count: 300_000),
            String(repeating: "<span>", count: 200_000) + String(repeating: "</span>", count: 200_000),
            "<p style=\"" + String(repeating: "/*", count: 300_000) + "\">x</p>",
            "<style>" + String(repeating: "url(", count: 300_000) + "</style>",
            "<style>" + String(repeating: "/*a", count: 300_000) + "</style>",
        ]
        for html in shapes {
            let start = Date()
            _ = sanitize(html)
            XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        }
    }

    func testRepeatedCidReferencesStayWithinTheBudget() {
        let small = ImageFixture.png.file(ImageFixture.small)
        let part = EmailMessage.Attachment(filename: "a.png", mimeType: "image/png", data: small + Data(count: 300_000 - small.count),
                                           contentId: "p", isInline: true)
        let out = sanitize(String(repeating: "<img src=cid:p>", count: 20_000), ["p": part], budget: 1_000_000)
        XCTAssertEqual(out.components(separatedBy: "data:image/png").count - 1, 2, "two 400 KB encodings fit a 1 MB budget")
        XCTAssertLessThan(out.utf8.count, 1_100_000)
        XCTAssertEqual(out.components(separatedBy: "inline image not shown").count - 1, 1)
    }

    func testSizeZeroStreamsWalkNoSectors() throws {
        var data = TestCompoundFileBuilder.build(root: [TestCompoundFileBuilder.properties(topLevel: true)]
            + (0..<30).map { r in
                TestCompoundFileBuilder.Node(name: String(format: "__recip_version1.0_#%08X", r), isStorage: true, data: Data(),
                                             children: [TestCompoundFileBuilder.unicode(0x3001, "Recipient \(r)")])
            })
        // Every stream takes the regular-sector path and starts at the directory chain, with size 0.
        data.replaceSubrange(56..<60, with: TestCompoundFileBuilder.le32(0))
        var entry = 1024
        var patched = 0
        while entry + 128 <= data.count, data[entry + 66] != 0 || entry == 1024 {
            if data[entry + 66] == 2 {
                data.replaceSubrange((entry + 116)..<(entry + 120), with: TestCompoundFileBuilder.le32(1))
                data.replaceSubrange((entry + 120)..<(entry + 124), with: TestCompoundFileBuilder.le32(0))
                patched += 1
            }
            entry += 128
        }
        XCTAssertGreaterThan(patched, 30)
        let file = try XCTUnwrap(CompoundFile(data: data))
        for e in file.entries where e.type == 2 { XCTAssertEqual(file.read(e)?.count, 0) }
        XCTAssertEqual(file.bytesWalked, 0, "a size-0 stream must not walk its chain")
    }
}

// MARK: - Security findings, third scan (Claude Security, zApps-v3 project, 2026-12-05)

nonisolated final class EmailSecurityRound3Tests: XCTestCase {
    private func eml(_ s: String) -> Data { Data(s.replacingOccurrences(of: "\n", with: "\r\n", options: .literal).utf8) }
    private func sanitize(_ html: String) -> String { EmailHTMLSanitizer.sanitize(html, inlineParts: [:]).html }
    private func count(_ needle: String, in haystack: String) -> Int { haystack.components(separatedBy: needle).count - 1 }

    /// Integer values of `name="…"` attributes in sanitizer output (which always quotes).
    private func values(of name: String, in html: String) -> [Int] {
        html.components(separatedBy: " \(name)=\"").dropFirst().compactMap { Int($0.prefix { $0 != "\"" }) }
    }

    // MARK: Table geometry (find_01VpmYHdEpgsscFtgxqXYvyK)

    func testTableSpanAndSizeAttributesAreBoundedNumbers() {
        let out = sanitize(#"<table cellpadding="99999" cellspacing="4" width="100000" border="1"><tr>"# +
            #"<td rowspan="65534" colspan="1000">a</td><td colspan="3" width=" 50% " height="20px">b</td>"# +
            #"<td rowspan="0" colspan="x" height="1e9">c</td><td colspan="abc" colspan="50">d</td>"# +
            #"</tr></table><img src="\#(ImageFixture.pixels)" width="99999" height="12"><font size="+1">e</font>"#)
        for gone in ["65534", "1000", "99999", "100000", "rowspan=\"0\"", "colspan=\"x\"", "1e9", "abc", "colspan=\"50\""] {
            XCTAssertNil(out.range(of: gone, options: .literal), "\(gone) in \(out)")
        }
        for kept in [#"cellspacing="4""#, #"border="1""#, #"colspan="3""#, #"width="50%""#, #"height="20""#, #"height="12""#, #"size="+1""#] {
            XCTAssertNotNil(out.range(of: kept, options: .literal), "\(kept) missing from \(out)")
        }
        XCTAssertEqual(EmailHTMLSanitizer.boundedAttributeValue("width", "101%"), nil)
        XCTAssertEqual(EmailHTMLSanitizer.boundedAttributeValue("width", "600.5px"), "600")
        XCTAssertEqual(EmailHTMLSanitizer.boundedAttributeValue("start", "-3"), "-3")
        XCTAssertEqual(EmailHTMLSanitizer.boundedAttributeValue("colspan", "+3"), nil)
        XCTAssertEqual(EmailHTMLSanitizer.boundedAttributeValue("title", "anything"), "anything")
    }

    func testDeclaredTableGridIsBoundedWhateverTheSpans() {
        // One row of 2,000 cells × colspan 50 is 100,000 columns; 20,000 rows below it make
        // the grid 2 × 10^9 cells from ~150 KB of HTML.
        let html = "<table><tr>" + String(repeating: "<td colspan=50>x</td>", count: 2_000) + "</tr>"
            + String(repeating: "<tr><td>y</td></tr>", count: 20_000) + "</table>"
        let start = Date()
        let out = sanitize(html)
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        let rows = count("<tr>", in: out)
        let firstRow = out.components(separatedBy: "</tr>")[0]
        let columns = count("<td", in: firstRow) + values(of: "colspan", in: firstRow).reduce(0) { $0 + $1 - 1 }
        XCTAssertLessThanOrEqual(rows * columns, EmailHTMLSanitizer.maxTableCells)
        XCTAssertEqual(out.filter { $0 == "x" }.count, 2_000, "cells over the budget are unwrapped, their text kept")
        XCTAssertEqual(out.filter { $0 == "y" }.count, 20_000)
        XCTAssertGreaterThan(rows, 1)
    }

    func testStackedRowspansCountTowardTheBudget() {
        let html = "<table>" + String(repeating: "<tr><td rowspan=50 colspan=50>x</td></tr>", count: 20_000) + "</table>"
        let start = Date()
        let out = sanitize(html)
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        let spanned = count("rowspan=\"50\"", in: out)
        XCTAssertGreaterThan(spanned, 0)
        XCTAssertLessThan(spanned, 20_000, "spans dropped once the budget is spent")
        XCTAssertEqual(out.filter { $0 == "x" }.count, 20_000, "no text lost")
    }

    func testOrdinaryTablesKeepTheirSpans() {
        let row = "<tr><td colspan=2 width=120>a</td><td rowspan=3>b</td></tr>"
        let out = sanitize("<table width=\"100%\" cellpadding=4>" + String(repeating: row, count: 500) + "</table>")
        XCTAssertEqual(count("colspan=\"2\"", in: out), 500)
        XCTAssertEqual(count("rowspan=\"3\"", in: out), 500)
        XCTAssertEqual(count("<tr>", in: out), 500)
    }

    // MARK: Multipart boundary (find_011pyLWMFB5NAg2KwADfYaQv)

    func testLineBreakingBoundaryIsNotUsedToSplit() {
        // Decoded boundary: ("x\n--" × K) + "y". Every body line "--x" matched almost all of it,
        // so each line start compared ~4K bytes.
        let boundary = String(repeating: "x%0A--", count: 5_000) + "y"
        let message = "Subject: s\nContent-Type: multipart/mixed; boundary*=utf-8''\(boundary)\n\n"
            + String(repeating: "--x\n", count: 100_000)
        let start = Date()
        let entity = MIMEEntity.parse(Data(message.utf8))   // LF line ends, as the boundary has
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertEqual(entity.contentType.boundary?.contains("\n"), true, "the hostile boundary was decoded")
        XCTAssertTrue(entity.parts.isEmpty, "treated as an opaque leaf")
        XCTAssertFalse(MIMEEntity.isUsableBoundary("a\rb"))
        XCTAssertFalse(MIMEEntity.isUsableBoundary(String(repeating: "b", count: MIMEEntity.maxBoundaryLength + 1)))
        XCTAssertFalse(MIMEEntity.isUsableBoundary(""))
    }

    func testOrdinaryBoundariesStillSplit() {
        let boundary = String(repeating: "=_Part_", count: 10)   // 70 characters
        let entity = MIMEEntity.parse(eml("""
        Content-Type: multipart/mixed; boundary="\(boundary)"

        --\(boundary)
        Content-Type: text/plain

        one
        --\(boundary)
        Content-Type: text/plain

        two
        --\(boundary)--
        """))
        XCTAssertEqual(entity.parts.count, 2)
    }

    // MARK: Compressed RTF limits (find_015oxXX8DPH6yeMkNojaojj9)

    /// LZFu stream of `groups` control bytes, each followed by eight 17-byte back-references.
    private func expandingStream(groups: Int, rawSize: UInt32) -> Data {
        var payload: [UInt8] = []
        payload.reserveCapacity(groups * 17)
        var writePos = CompressedRTF.initialDictionary.count
        for _ in 0..<groups {
            payload.append(0xFF)
            for _ in 0..<8 {
                let offset = (writePos + 1) % 4096          // never the end marker
                let word = offset << 4 | 0x0F                // length 17
                payload += [UInt8(word >> 8), UInt8(word & 0xFF)]
                writePos += 17
            }
        }
        var data = Data()
        data.append(TestCompoundFileBuilder.le32(UInt32(payload.count + 12)))
        data.append(TestCompoundFileBuilder.le32(rawSize))
        data.append(Data("LZFu".utf8))
        data.append(TestCompoundFileBuilder.le32(0))
        data.append(Data(payload))
        return data
    }

    func testDecompressionIsCappedWhateverRawSizeClaims() throws {
        for rawSize: UInt32 in [0, 0xFFFF_FFFF] {
            let stream = expandingStream(groups: 2_000, rawSize: rawSize)   // 34 KB → 272 KB
            let capped = try XCTUnwrap(CompressedRTF.decompress(stream, limit: 100_000))
            XCTAssertEqual(capped.count, 100_000)
            let full = try XCTUnwrap(CompressedRTF.decompress(stream))
            XCTAssertEqual(full.count, 2_000 * 8 * 17, "a real stream is never cut")
            XCTAssertLessThanOrEqual(full.count, (stream.count - 16) * 8)
        }
        XCTAssertLessThanOrEqual(CompressedRTF.maxDecompressedBytes, 16 * 1024 * 1024)
    }

    func testDeepGroupNestingAndEscapeBlowupAreBounded() {
        let depth = 300_000
        let nested = "{\\rtf1 " + String(repeating: "{", count: depth) + "deep" + String(repeating: "}", count: depth) + " after}"
        let start = Date()
        XCTAssertEqual(RTFDocument(rtf: Data(nested.utf8), defaultEncoding: .windowsCP1252).plainText(), "deep after")
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)

        let quotes = "{\\rtf1\\fromhtml1 " + String(repeating: "\"", count: 50_000) + "}"
        let doc = RTFDocument(rtf: Data(quotes.utf8), defaultEncoding: .windowsCP1252, outputLimit: 100_000)
        let html = doc.decapsulatedHTML()
        XCTAssertLessThanOrEqual(html.utf8.count, 100_000)
        XCTAssertGreaterThan(html.utf8.count, 99_000, "what fits is kept")
        let text = RTFDocument(rtf: Data(("{\\rtf1 " + String(repeating: "é", count: 60_000) + "}").utf8),
                               defaultEncoding: .utf8, outputLimit: 100_001).plainText()
        XCTAssertLessThanOrEqual(text.utf8.count, 100_001)
        XCTAssertTrue(text.unicodeScalars.allSatisfy { $0 == "é" }, "cut on a scalar boundary")
    }

    // MARK: Header escapes vs grapheme clusters (find_01CtJe2iY2LtR8KjBTnughPp)

    private static let metacharacters = "\\`*_[]<>#|~$"

    /// Reads `s` the way the inline tokenizer does, per Character: a Character that is exactly a
    /// backslash escapes the next one. Fails on any metacharacter left live.
    private func assertNoLiveMetacharacters(_ s: String, file: StaticString = #filePath, line: UInt = #line) {
        let characters = Array(s)
        var i = 0
        while i < characters.count {
            if characters[i] == "\\" { i += 2; continue }
            let live = characters[i].unicodeScalars.contains { Self.metacharacters.unicodeScalars.contains($0) }
            XCTAssertFalse(live, "live \(characters[i].unicodeScalars.map { String($0.value, radix: 16) }) in \(s.debugDescription)", file: file, line: line)
            i += 1
        }
    }

    func testEscapesStayWholeCharactersBesideFusingScalars() {
        let neighbours = ["\u{0600}", "\u{110BD}", "\u{0D4E}", "\u{0301}", "\u{200D}", "\u{1F469}\u{200D}", "\u{1F1FA}"]
        for neighbour in neighbours {
            for meta in Self.metacharacters.unicodeScalars {
                let input = "a\(neighbour)\(meta)x\(neighbour)\(meta)\(meta)](http://evil.example)"
                assertNoLiveMetacharacters(EmailMessage.escapeMarkdownInline(input))
            }
        }
        XCTAssertEqual(EmailMessage.escapeMarkdownInline("[x]"), "\\[x\\]", "no joiner when none is needed")
    }

    func testSubjectAndAttachmentNamesCannotFormLinks() {
        let lure = "\u{0600}[click](http://evil.example)"
        let message = EmailMessage.parse(eml("""
        Subject: \(lure)
        Content-Type: multipart/mixed; boundary=b

        --b
        Content-Type: text/plain

        body
        --b
        Content-Type: application/octet-stream
        Content-Disposition: attachment; filename="\(lure).txt"

        AAAA
        --b--
        """))
        XCTAssertEqual(message.subject, lure)
        let lines = message.markdownRepresentation().components(separatedBy: "\n")
        let heading = lines.first { $0.hasPrefix("# ") }
        let attachment = lines.first { $0.hasPrefix("- ") && $0.contains("click") }
        XCTAssertNotNil(heading)
        XCTAssertNotNil(attachment)
        assertNoLiveMetacharacters(String(heading?.dropFirst(2) ?? ""))
        assertNoLiveMetacharacters(String(attachment?.dropFirst(2) ?? ""))
    }

    // MARK: Quotes in text nodes (find_01DsgdTZvxEQD9NT8bGo5MBc, part 2)

    func testTextNodesCarryNoLiteralQuotes() {
        let out = sanitize(#"<p><img src="\#(ImageFixture.pixels)" alt="x src=">" srcset=http://evil.example/a style=x "q"</p>"#)
        XCTAssertNil(out.range(of: "evil.example\"", options: .literal))
        // Every quote in the output is an attribute delimiter: outside tags there are none.
        var inTag = false
        for scalar in out.unicodeScalars {
            if scalar == "<" { inTag = true } else if scalar == ">" { inTag = false }
            else if scalar == "\"" { XCTAssertTrue(inTag, out) }
        }
        XCTAssertTrue(out.contains("&quot;q&quot;"), out)
    }
}

// MARK: - Security findings, fourth scan (Claude Security, zApps-v3 project, 2026-12-06)

nonisolated final class EmailSecurityRound4Tests: XCTestCase {
    /// One `<table>` as WebKit allocates it: a grid per row group, each as many rows as its
    /// rowspans reach (a rowspan is not cut at the end of its group) and as wide as the table.
    private struct Grid {
        private var columns = 0
        private var declaredColumns = 0
        private var finishedRows = 0            // of the row groups before this one
        private var rows = 0
        private var reach = 0
        private var takenUntil: [Int: Int] = [:]   // column → the row where it is free again
        private var column = 0

        var slots: Int { (finishedRows + max(rows, reach)) * columns }

        mutating func startGroup() {
            finishedRows += max(rows, reach)
            (rows, reach, column, takenUntil) = (0, 0, 0, [:])
        }
        mutating func startRow() { rows += 1; column = 0 }
        mutating func addCell(colspan: Int, rowspan: Int) {
            while let free = takenUntil[column], free > rows { column += 1 }
            if rowspan > 1 { for c in column..<(column + colspan) { takenUntil[c] = rows + rowspan } }
            column += colspan
            columns = max(columns, column)
            reach = max(reach, rows + rowspan - 1)
        }
        mutating func addColumns(_ span: Int) {
            declaredColumns += span
            columns = max(columns, declaredColumns)
        }
    }

    /// Grid slots of every table in `html`, from its explicit structure (sanitizer output is
    /// fully explicit: every element is closed). Row groups are counted separately, including the
    /// implied one around rows written straight into the table, which any other table part ends.
    /// Fails the test when the structure has anything an HTML parser would place differently: a
    /// cell outside a row, a row outside its table or section, a table or other element directly
    /// in table context.
    private func gridSlots(_ html: String, file: StaticString = #filePath, line: UInt = #line) -> Int {
        let contexts: Set<String> = ["table", "tbody", "thead", "tfoot", "tr", "colgroup"]
        let sections: Set<String> = ["tbody", "thead", "tfoot"]
        let voids: Set<String> = ["br", "col", "hr", "img", "wbr"]
        var stack: [String] = []
        var tables: [Grid] = []
        var total = 0
        var tokenizer = HTMLTokenizer(html)
        while let token = tokenizer.next() {
            switch token {
            case .startTag(let name, let attributes, _):
                func span(_ key: String) -> Int { attributes.first { $0.name == key }.flatMap { Int($0.value) } ?? 1 }
                let parent = stack.last ?? "body"
                switch name {
                case "td", "th":
                    XCTAssertEqual(parent, "tr", "cell outside a row", file: file, line: line)
                    tables[tables.count - 1].addCell(colspan: span("colspan"), rowspan: span("rowspan"))
                case "tr":
                    XCTAssertTrue(parent == "table" || sections.contains(parent), "row in \(parent)", file: file, line: line)
                    tables[tables.count - 1].startRow()
                case "tbody", "thead", "tfoot", "caption", "colgroup":
                    XCTAssertEqual(parent, "table", "\(name) in \(parent)", file: file, line: line)
                    tables[tables.count - 1].startGroup()
                    if name == "colgroup" { tables[tables.count - 1].addColumns(span("span")) }
                case "table":
                    XCTAssertFalse(contexts.contains(parent) || parent == "caption", "table in \(parent)", file: file, line: line)
                    tables.append(Grid())
                case "col":
                    if parent == "table" { tables[tables.count - 1].startGroup() }
                    tables[tables.count - 1].addColumns(span("span"))
                default:
                    XCTAssertFalse(contexts.contains(parent), "\(name) in \(parent)", file: file, line: line)
                }
                if !voids.contains(name) { stack.append(name) }
            case .endTag(let name):
                XCTAssertEqual(stack.last, name, "output is not explicitly balanced", file: file, line: line)
                if !stack.isEmpty { stack.removeLast() }
                if sections.contains(name) { tables[tables.count - 1].startGroup() }
                if name == "table", let done = tables.popLast() { total += done.slots }
            default:
                break
            }
        }
        return total
    }

    private func sanitize(_ html: String) -> String {
        EmailHTMLSanitizer.sanitize(html, inlineParts: [:]).html
    }

    /// find_017QX94qqusY5rSgtVFBRuDP: a rowspan's reach was one maximum for the whole table, but
    /// each row group is allocated its own, so many one-row groups cost up to `maxSpan` times
    /// their charge.
    func testRowspansAreChargedToEveryRowGroup() {
        let wide = "<table><tr>" + String(repeating: "<td>c</td>", count: 50) + "</tr>"
        let cell = "<td rowspan=50>x</td>"
        let shapes = [
            wide + String(repeating: "<tbody><tr>\(cell)</tr></tbody>", count: 4_000) + "</table>",
            wide + String(repeating: "<thead><tr>\(cell)", count: 4_000) + "</table>",                  // sections end implicitly
            wide + String(repeating: "<tfoot>\(cell)", count: 4_000) + "</table>",                      // implied rows
            wide + String(repeating: "<tr>\(cell)</tr><tbody></tbody>", count: 4_000) + "</table>",     // implied sections
            wide + String(repeating: "<tr>\(cell)</tr><col>", count: 45) + "</table>",
            wide + String(repeating: "<tr>\(cell)</tr><caption>c</caption>", count: 4_000) + "</table>",
            wide + String(repeating: "<tr>\(cell)</tr><colgroup></colgroup>", count: 45) + "</table>",
            String(repeating: "<table><tr><td colspan=50 rowspan=50>x</td></tr></table>", count: 4_000),
        ]
        for (index, html) in shapes.enumerated() {
            let out = sanitize(html)
            XCTAssertLessThanOrEqual(gridSlots(out), EmailHTMLSanitizer.maxTableCells, "shape \(index)")
            XCTAssertTrue(out.contains("rowspan=\"50\""), "spans within the budget are kept (shape \(index))")
            XCTAssertTrue(out.contains(">x</td>"), "content is kept (shape \(index))")
        }
        // An ordinary report: a header, spanned groups, a footer. Nothing is given up.
        let report = "<table><thead><tr><th>a</th><th>b</th></tr></thead>"
            + String(repeating: "<tbody><tr><td rowspan=\"3\">g</td><td>1</td></tr><tr><td>2</td></tr><tr><td>3</td></tr></tbody>", count: 200)
            + "<tfoot><tr><td colspan=\"2\">sum</td></tr></tfoot></table>"
        XCTAssertEqual(sanitize(report), report)
        XCTAssertEqual(gridSlots(report), (1 + 200 * 3 + 1) * 2)
    }

    func testImpliedRowsAndSectionsAreChargedToTheBudget() {
        let wide = "<table><tr>" + String(repeating: "<td>c</td>", count: 3_000) + "</tr>"
        let shapes = [
            wide + String(repeating: "<td>x</td></tr>", count: 3_000) + "</table>",          // cells after </tr>
            wide + String(repeating: "<tbody><td>x</td>", count: 3_000) + "</table>",        // implied rows per section
            wide + String(repeating: "<thead><tr><td>x</td></thead>", count: 3_000) + "</table>",
            "<table><tr><td>a</td>" + String(repeating: "<table><tr><td>x</td></tr></table>", count: 3_000) + "</tr></table>",
            "<table>" + String(repeating: "<td>x</td>", count: 3_000) + "</table>",           // cells straight in table
            "<table><caption><table><tr>" + String(repeating: "<td>x</td>", count: 3_000) + "</tr></table></caption></table>",
            "<div><table><tr><td><div>" + String(repeating: "</div><td>x", count: 3_000) + "</table></div>",
        ]
        for html in shapes {
            let slots = gridSlots(sanitize(html))
            XCTAssertLessThanOrEqual(slots, EmailHTMLSanitizer.maxTableCells)
        }
    }

    func testEndTagsDoNotReachOutOfATable() {
        // `</td>` and `</div>` inside an inner table are ignored by a parser; closing the outer
        // cell here would charge the inner table's rows to the outer one.
        let html = "<div><table><tr><td><table><tr><td>a</td></div></td></tr></table></td></tr></table>"
        let out = sanitize(html)
        _ = gridSlots(out)
        XCTAssertTrue(out.contains("<table><tr><td><table><tr><td>a</td></tr></table></td></tr></table>"), out)
    }

    func testOrdinaryTablesAreUnchanged() {
        let html = "<table><thead><tr><th>A</th><th>B</th></tr></thead><tbody><tr><td>1</td><td>2</td></tr></tbody></table>"
        XCTAssertEqual(sanitize(html), html)
        // Missing end tags are filled in where a parser would imply them.
        XCTAssertEqual(sanitize("<table><tr><td>1<td>2<tr><td>3</table>"),
                       "<table><tr><td>1</td><td>2</td></tr><tr><td>3</td></tr></table>")
    }

    func testCSSCannotMakeTablesOutOfOtherElements() {
        let html = """
        <style>.r { color: red; DISPLAY : table-row !important } .c{display:inline table}</style>
        <div style="display: table"><p style="display:table-cell;color:blue">x</p>\
        <span style="display:var(--t)">y</span><b style="display: inherit">z</b><i style="display:block">w</i></div>
        """
        let out = sanitize(html)
        var squashed = out.lowercased()
        squashed.unicodeScalars.removeAll { CharacterSet.whitespacesAndNewlines.contains($0) }
        XCTAssertFalse(squashed.contains("display:table"), out)
        XCTAssertFalse(squashed.contains("display:inline-table"), out)
        XCTAssertFalse(squashed.contains("display:inlinetable"), out)
        XCTAssertFalse(squashed.contains("display:var"), out)
        XCTAssertFalse(squashed.contains("display:inherit"), out)
        XCTAssertTrue(squashed.contains("display:block!important"), out)
        XCTAssertTrue(out.contains("color:blue") || out.contains("color: blue"), out)
        XCTAssertTrue(squashed.contains("display:block"), out)
        XCTAssertEqual(CSSText.restrictingDisplay("a{display:flex}b{display:grid;displayed:table}"),
                       "a{display:flex}b{display:block;displayed:table}")
    }

    /// Every `display` or `all` declaration a CSS parser would read in `css`, as (property, value)
    /// with spaces removed. A declaration starts at the beginning or after `{`, `;` or `}`.
    /// Comments are whitespace, as in a CSS tokenizer: a declaration after one is still read,
    /// so a `display` value hidden behind a comment in sanitizer output fails here
    /// (security finding, 2026-12).
    private func parsedDisplayDeclarations(_ css: String) -> [(String, String)] {
        var found: [(String, String)] = []
        let s = Array(css.lowercased().unicodeScalars)
        var i = 0
        var atStart = true
        while i < s.count {
            let c = s[i]
            if c == "/", i + 1 < s.count, s[i + 1] == "*" {
                var j = i + 2
                while j < s.count, !(s[j] == "*" && j + 1 < s.count && s[j + 1] == "/") { j += 1 }
                i = min(j + 2, s.count)
                continue
            }
            if c == "\"" || c == "'" {
                var j = i + 1
                while j < s.count, s[j] != c { j += 1 }
                i = min(j + 1, s.count)
                continue
            }
            if c == "{" || c == ";" || c == "}" { atStart = true; i += 1; continue }
            if CharacterSet.whitespacesAndNewlines.contains(c) { i += 1; continue }
            if atStart {
                var j = i
                while j < s.count, s[j] != ":", s[j] != ";", s[j] != "{", s[j] != "}" { j += 1 }
                let name = String(String.UnicodeScalarView(s[i..<j])).trimmingCharacters(in: .whitespaces)
                if j < s.count, s[j] == ":", name == "display" || name == "all" {
                    var k = j + 1
                    while k < s.count, s[k] != ";", s[k] != "}" { k += 1 }
                    var value = String(String.UnicodeScalarView(s[(j + 1)..<k]))
                    value.unicodeScalars.removeAll { CharacterSet.whitespacesAndNewlines.contains($0) }
                    found.append((name, value.replacingOccurrences(of: "!important", with: "", options: .literal)))
                }
            }
            atStart = false
            i += 1
        }
        return found
    }

    /// The CSS in sanitizer output: `<style>` bodies and `style` attribute values.
    private func emittedCSS(_ html: String) -> [String] {
        var css: [String] = []
        var tokenizer = HTMLTokenizer(html)
        var inStyle = false
        while let token = tokenizer.next() {
            switch token {
            case .startTag(let name, let attributes, _):
                inStyle = name == "style"
                css += attributes.filter { $0.name == "style" }.map(\.value)
            case .text(let text) where inStyle:
                css.append(text)
            case .endTag:
                inStyle = false
            default:
                break
            }
        }
        return css
    }

    private func assertNoTableDisplay(_ html: String, file: StaticString = #filePath, line: UInt = #line) {
        let out = sanitize(html)
        for css in emittedCSS(out) {
            for (property, value) in parsedDisplayDeclarations(css) {
                if property == "display" {
                    XCTAssertTrue(CSSText.allowedDisplayValues.contains(value), "display:\(value) in \(out)", file: file, line: line)
                } else {
                    XCTAssertTrue(CSSText.allowedAllValues.contains(value), "all:\(value) in \(out)", file: file, line: line)
                }
            }
        }
    }

    func testDisplayContentsCannotMergeTableParts() {
        let rows = String(repeating: "<tr class=\"m\" style=\"display: contents\"><td>x</td></tr>", count: 50)
            + String(repeating: "<tr><td>y</td></tr>", count: 50)
        let inputs = [
            "<table>\(rows)</table>",
            "<style>.m { DISPLAY : Contents !important } tr{display:contents}</style><table>\(rows)</table>",
            "<table style=\"display:contents\"><tr><td>a</td></tr></table><table style=\"display:contents\"><tr><td>b</td></tr></table>",
            "<table><tbody style=\"display:contents\"><tr><td>a</td></tr></tbody></table>",
        ]
        for html in inputs {
            assertNoTableDisplay(html)
            XCTAssertFalse(sanitize(html).lowercased().contains("contents"), sanitize(html))
        }
    }

    func testAllShorthandCannotInheritTableDisplay() {
        let inputs = [
            "<table><tr><td><div style=\"all: inherit\">x</div></td></tr></table>",
            "<style>div { color: red; ALL:inherit !important } p{all:revert-layer}</style><div>x</div>",
            "<div style=\"all:unset\">kept</div>",
        ]
        for html in inputs { assertNoTableDisplay(html) }
        XCTAssertTrue(sanitize(inputs[2]).contains("all:unset"), sanitize(inputs[2]))
    }

    func testDisplayAfterABlockIsRestricted() {
        let values = ["table", "TABLE-ROW", "table-cell !important", " inline-table ", "contents"]
        for value in values {
            let sheets = [
                "@media print {} display: \(value)",
                "div { @media print { a { color: red } } display:\(value) }",
                "div { span { color: red } DISPLAY:\(value); }",
                "div { span { } \n\t display :\(value) }",
                "@font-face{font-family:x}div{display:\(value)}",
            ]
            for css in sheets {
                assertNoTableDisplay("<style>\(css)</style><div>x</div>")
                assertNoTableDisplay("<div style=\"\(css)\">x</div>")
            }
        }
        // A style attribute never needs braces or at-rules: it is dropped rather than judged.
        XCTAssertFalse(sanitize("<div style=\"@media x {} display: table; color: red\">x</div>").contains("style="))
        // A value that runs into a block cannot be judged, so the stylesheet goes.
        XCTAssertNil(CSSText.restrictingDisplay("display:hover { display: table }"))
        XCTAssertEqual(CSSText.restrictingDisplay("@media x{}display:table;a{all:inherit}"),
                       "@media x{}display:block;a{all:initial}")
    }

    func testStrippingCannotFormACommentThatHidesADisplayValue() {
        // `; //*c*/` + `*j*/` used to strip to `; /*j*/ display: table`: the `/` before the
        // removed comment joined the `*` after it into a comment the scanner read through and
        // WebKit read as whitespace, so the `display: table` after it was applied
        // unrestricted (security finding, 2026-12).
        let styleInput = "color: red; //*c*/*j*/ display: table"
        let sheetInput = "p{color:red} /@import x;*j*/ display: table"
        for html in ["<p style=\"\(styleInput)\">x</p>", "<style>\(sheetInput)</style><p>x</p>"] {
            let out = sanitize(html)
            for css in emittedCSS(out) {
                XCTAssertFalse(CSSText.containsStartComment(css), "\(css) in \(out)")
                for (property, value) in parsedDisplayDeclarations(css) {
                    XCTAssertTrue(property == "display" ? CSSText.allowedDisplayValues.contains(value)
                                                        : CSSText.allowedAllValues.contains(value),
                                  "\(property):\(value) in \(out)")
                }
            }
        }
    }

    func testRestrictingDisplayReadsCommentsLikeATokenizer() {
        // A comment is whitespace, not a declaration boundary: the declaration after one is
        // still restricted, although the previous non-space scalar is the comment's `/`.
        XCTAssertEqual(CSSText.restrictingDisplay("; /*c*/ display: table"), ";   display:block")
        XCTAssertEqual(CSSText.restrictingDisplay("; /*c*/ all: inherit"), ";   all:initial")
        XCTAssertEqual(CSSText.restrictingDisplay("a{display:flex}b{ /*c*/ display: table }"),
                       "a{display:flex}b{   display:block}")
        // A value that runs into a block still cannot be judged.
        XCTAssertNil(CSSText.restrictingDisplay("; /*c*/ display: table {"))
    }

    func testStrippingAndImportRemovalLeaveSeparators() {
        // Deleting text without a separator used to join a `/` before it to a `*` after it
        // into a new `/*` (security finding, 2026-12).
        XCTAssertEqual(CSSText.strippingComments("x//*c*/*y"), "x/ *y")
        XCTAssertEqual(CSSText.strippingComments("/*a*/b"), " b")
        XCTAssertEqual(CSSText.neutralizingFetches("a; /@import x;*b", functions: []), "a; / *b")
    }

    func testContainsStartCommentSkipsStrings() {
        XCTAssertFalse(CSSText.containsStartComment("content:'/*' x:\"*/\""))
        XCTAssertTrue(CSSText.containsStartComment("a /*b*/ c"))
        XCTAssertFalse(CSSText.containsStartComment("a/b*c"))
    }

    func testTableStructureStaysLinear() {
        let html = "<table>" + String(repeating: "<tr><td><div>", count: 200) + String(repeating: "</span><td>x", count: 100_000)
        let start = Date()
        _ = sanitize(html)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }
}
