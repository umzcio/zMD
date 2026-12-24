import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Bridges Main Actor WebRenderer results back to a waiting export worker. The lock protects both
/// the image slots and timeout state; the unchecked conformance is limited to that invariant.
private final class MathRenderResults: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var images: [NSImage?]
    nonisolated(unsafe) private var missing: Int
    nonisolated(unsafe) private var acceptsResults = true
    /// Main thread only.
    nonisolated(unsafe) var requests: [ImageQueue<WebRenderer.Math>.Request]

    nonisolated init(count: Int) {
        images = Array(repeating: nil, count: count)
        missing = count
        requests = []
    }

    /// Returns true for the last result.
    @MainActor
    func store(_ image: NSImage?, at index: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if acceptsResults {
            images[index] = image
        }
        missing -= 1
        return missing == 0
    }

    nonisolated func finish() -> [NSImage?] {
        lock.lock()
        defer { lock.unlock() }
        acceptsResults = false
        return images
    }
}

class ExportManager {
    static let shared = ExportManager()
    private let parser = MarkdownParser.shared
    private let alertManager = AlertManager.shared
    /// How long an export waits for its math to be rendered.
    nonisolated(unsafe) var mathWait: TimeInterval = 5
    private let docxExportQueue = DispatchQueue(label: "zMD.docxExport", qos: .userInitiated)

    private init() {}

    private func exportFileName(_ fileName: String, extension newExtension: String) -> String {
        let baseName = (fileName as NSString).deletingPathExtension
        let stem = baseName.isEmpty ? fileName : baseName
        return "\(stem).\(newExtension)"
    }

    /// Asks where to export to. The folder is settled now, so nothing that takes its place while
    /// the export is prepared can redirect it.
    private func chooseDestination(_ fileName: String, extension newExtension: String, title: String, export: @escaping (FileDestination) -> Void) {
        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [UTType(filenameExtension: newExtension)].compactMap { $0 }
        savePanel.nameFieldStringValue = exportFileName(fileName, extension: newExtension)
        savePanel.title = title

        alertManager.runSavePanel(savePanel) { url in
            guard let url else { return }
            do {
                export(try FileDestination(entry: url))
            } catch {
                self.alertManager.showExportError(newExtension.uppercased(), error: error)
            }
        }
    }

    /// One math expression as the parser found it: an inline `.math` token or a display block.
    nonisolated struct MathKey: Hashable, Sendable {
        let latex: String
        let display: Bool
    }

    /// The HTML that PDF, RTF and HTML export start from.
    ///
    /// Everything that depends on the destination is decided while `MarkdownParser` generates
    /// the HTML, never by rewriting text afterwards. Math is whatever the parser recognizes (the
    /// preview's rule) and becomes a PNG `<img>`, or escaped LaTeX if it does not render. For
    /// `NSAttributedString`'s importer (`forAttributedString`), scripts and stylesheets are left
    /// out, remote images are dropped (the importer fetches synchronously), and local images go
    /// through `MarkdownParser.resolveLocalImage`, the preview's rule, so an export can never
    /// embed a file the preview did not show.
    ///
    /// This replaced a markdown pre-pass that cut math out with a multi-line regex and several
    /// regex passes over the finished HTML. Those passes could not tell markup from text: they
    /// deleted an email's html-to-end marker, ended a math `<script>` early, and corrupted
    /// attributes into live markup (Claude Security findings, 2026-12).
    ///
    /// `mathImages` stands in for rendering (tests); missing entries fall back to escaped LaTeX.
    nonisolated func exportHTML(_ markdown: String, includeStyles: Bool, forAttributedString: Bool, baseURL: URL?,
                                mathImages: [MathKey: String]? = nil) -> String {
        let images = mathImages ?? renderMathImages(collectMath(markdown))
        var rendering = MarkdownParser.HTMLRendering()
        rendering.math = { latex, display in
            images[MathKey(latex: latex, display: display)] ?? self.parser.escapeHTML(latex)
        }
        if forAttributedString {
            rendering.omitScripts = true
            rendering.imageSource = { Self.attributedStringImageSource($0, baseURL: baseURL) }
        }
        return parser.toHTML(markdown, includeStyles: includeStyles, rendering: rendering)
    }

    /// Every distinct math expression in `markdown`, in document order, found by the parser
    /// itself so it can never disagree with what `exportHTML` replaces.
    nonisolated func collectMath(_ markdown: String) -> [MathKey] {
        var found: [MathKey] = []
        var seen = Set<MathKey>()
        var rendering = MarkdownParser.HTMLRendering()
        rendering.math = { latex, display in
            let key = MathKey(latex: latex, display: display)
            if seen.insert(key).inserted { found.append(key) }
            return ""
        }
        _ = parser.toHTMLBody(markdown, rendering: rendering)
        return found
    }

    /// For the attributed-string importer, which decodes every image on the main thread: a
    /// `data:` image or a file `MarkdownParser.resolveLocalImage` accepts, if `DocumentImage`
    /// accepts its content. Remote images are dropped (the importer would fetch them
    /// synchronously). Without the absolute URL, `<img src="images/foo.png">` resolved against
    /// the process working directory (M15).
    nonisolated static func attributedStringImageSource(_ source: String, baseURL: URL?) -> String? {
        let lower = source.lowercased()
        if lower.hasPrefix("data:") {
            return ImageLimits.dataURIContent(source).flatMap(DocumentImage.init) == nil ? nil : source
        }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return nil }
        guard let file = MarkdownParser.resolveLocalImage(source, documentURL: baseURL),
              DocumentImage(contentsOf: file) != nil else { return nil }
        return file.absoluteString
    }

    /// Render each expression to a PNG `<img>` tag. Forces light-theme glyphs so they stay
    /// readable on the white PDF/RTF page. Expressions that fail to render are absent.
    private nonisolated func renderMathImages(_ math: [MathKey]) -> [MathKey: String] {
        guard !math.isEmpty else { return [:] }

        let renderResults = MathRenderResults(count: math.count)
        let isComplete = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            for (i, hit) in math.enumerated() {
                let render = WebRenderer.Math(latex: hit.latex, displayMode: hit.display, isDark: false)
                renderResults.requests.append(ImageSources.shared.math.request(render) { loaded in
                    if renderResults.store(loaded?.image, at: i) { isComplete.signal() }
                })
            }
        }

        _ = isComplete.wait(timeout: .now() + mathWait)
        let renderedImagesSnapshot = renderResults.finish()
        // What is not there by now is exported as LaTeX. Left in the queue, it would delay the
        // math of every document that is opened next.
        DispatchQueue.main.async {
            renderResults.requests.forEach(ImageSources.shared.math.cancel)
            renderResults.requests = []
        }

        var tags: [MathKey: String] = [:]
        for (i, hit) in math.enumerated() {
            guard let img = renderedImagesSnapshot[i] else { continue }
            let targetHeight: CGFloat = hit.display ? 22 : 14
            let aspect = img.size.height > 0 ? img.size.width / img.size.height : 1
            let targetWidth = targetHeight * aspect
            guard let resized = resizeImage(img, to: NSSize(width: targetWidth, height: targetHeight)),
                  let png = resized.tiffRepresentation
                    .flatMap({ NSBitmapImageRep(data: $0) })
                    .flatMap({ $0.representation(using: .png, properties: [:]) }) else { continue }
            let b64 = png.base64EncodedString()
            let style = hit.display ? "display:block; margin:0.4em auto;" : "vertical-align:middle;"
            tags[hit] = "<img src=\"data:image/png;base64,\(b64)\" width=\"\(Int(targetWidth))\" height=\"\(Int(targetHeight))\" style=\"\(style)\" alt=\"\(parser.escapeHTML(hit.latex))\">"
        }
        return tags
    }

    /// Render an NSImage at exactly `size` (in points), letting AppKit downsample. The renderer's
    /// images are transparent; these are white behind the dark glyphs, for readers with a dark page.
    private nonisolated func resizeImage(_ image: NSImage, to size: NSSize) -> NSImage? {
        let newImage = NSImage(size: size)
        newImage.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        image.draw(in: NSRect(origin: .zero, size: size),
                   from: NSRect(origin: .zero, size: image.size),
                   operation: .sourceOver,
                   fraction: 1.0)
        newImage.unlockFocus()
        return newImage
    }

    // MARK: - PDF Export
    func exportToPDF(content: String, fileName: String, baseURL: URL? = nil) {
        chooseDestination(fileName, extension: "pdf", title: "Export as PDF") { destination in
            // Build the HTML on a background queue: math rendering dispatches WebRenderer calls to
            // main and waits for them, which would deadlock on main. Then hop back to main for
            // the PDF/CGContext work.
            DispatchQueue.global(qos: .userInitiated).async {
                let html = self.exportHTML(content, includeStyles: true, forAttributedString: true, baseURL: baseURL)

                DispatchQueue.main.async {
                do {
                    guard let htmlData = html.data(using: .utf8) else {
                        self.alertManager.showExportError("PDF", reason: "Failed to encode HTML content")
                        return
                    }

                    // Convert HTML to attributed string
                    let options: [NSAttributedString.DocumentReadingOptionKey: Any] = [
                        .documentType: NSAttributedString.DocumentType.html,
                        .characterEncoding: String.Encoding.utf8.rawValue
                    ]

                    guard let attributedString = NSAttributedString(html: htmlData, options: options, documentAttributes: nil) else {
                        self.alertManager.showExportError("PDF", reason: "Failed to create styled content")
                        return
                    }

                    // Create PDF context
                    let pageSize = CGSize(width: 8.5 * 72, height: 11 * 72) // Letter size
                    let pageRect = CGRect(origin: .zero, size: pageSize)
                    let printInfo = NSPrintInfo()
                    printInfo.paperSize = pageSize
                    printInfo.leftMargin = 54 // 0.75 inches
                    printInfo.rightMargin = 54
                    printInfo.topMargin = 54
                    printInfo.bottomMargin = 54

                    // Calculate text bounds
                    let textRect = NSRect(
                        x: printInfo.leftMargin,
                        y: printInfo.topMargin,
                        width: pageSize.width - printInfo.leftMargin - printInfo.rightMargin,
                        height: pageSize.height - printInfo.topMargin - printInfo.bottomMargin
                    )

                    let pdfData = NSMutableData()
                    guard let consumer = CGDataConsumer(data: pdfData as CFMutableData) else {
                        self.alertManager.showExportError("PDF", reason: "Failed to create PDF data consumer")
                        return
                    }

                    var mediaBox = pageRect
                    guard let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
                        self.alertManager.showExportError("PDF", reason: "Failed to create PDF context")
                        return
                    }

                    let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
                    let previousContext = NSGraphicsContext.current
                    NSGraphicsContext.current = nsContext
                    defer { NSGraphicsContext.current = previousContext }

                    // Calculate total height needed
                    let layoutManager = NSLayoutManager()
                    let textContainer = NSTextContainer(size: CGSize(width: textRect.width, height: .greatestFiniteMagnitude))
                    let textStorage = NSTextStorage(attributedString: attributedString)

                    layoutManager.addTextContainer(textContainer)
                    textStorage.addLayoutManager(layoutManager)

                    let glyphRange = layoutManager.glyphRange(for: textContainer)
                    _ = layoutManager.usedRect(for: textContainer)

                    // Page by glyph range, not by clipping. Walk line fragments to compute the
                    // glyph range that fits on each page, then `drawGlyphs(forGlyphRange:at:)`
                    // to draw ONLY those glyphs. This avoids the clipping race where
                    // NSAttributedString.draw renders into a wider rect and we relied on the
                    // clip to hide the overflow — which sometimes painted the top of the next
                    // line on the bottom of the current page (cut-then-repeat).
                    let pageHeight = textRect.height
                    var pageStartGlyph = layoutManager.glyphIndexForCharacter(at: 0)
                    var pageStartY: CGFloat = 0
                    let totalGlyphs = NSMaxRange(glyphRange)

                    while pageStartGlyph < totalGlyphs {
                        // Find largest glyph range whose lines all end ≤ pageStartY + pageHeight.
                        let pageBottom = pageStartY + pageHeight
                        var pageEndGlyph = pageStartGlyph
                        var pageEndY = pageStartY
                        var glyph = pageStartGlyph
                        while glyph < totalGlyphs {
                            var lineRange = NSRange()
                            let frag = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &lineRange)
                            if frag.maxY > pageBottom { break }
                            pageEndGlyph = NSMaxRange(lineRange)
                            pageEndY = frag.maxY
                            glyph = NSMaxRange(lineRange)
                        }
                        // If a single line is taller than pageHeight, force advance one line so
                        // we make progress (still better than infinite loop).
                        if pageEndGlyph == pageStartGlyph {
                            var lineRange = NSRange()
                            let frag = layoutManager.lineFragmentRect(forGlyphAt: pageStartGlyph, effectiveRange: &lineRange)
                            pageEndGlyph = NSMaxRange(lineRange)
                            pageEndY = frag.maxY
                        }

                        let pageGlyphRange = NSRange(location: pageStartGlyph, length: pageEndGlyph - pageStartGlyph)

                        context.beginPage(mediaBox: &mediaBox)
                        context.saveGState()
                        // Flip CTM so our top-down coords match NSGraphicsContext(flipped: true).
                        context.translateBy(x: 0, y: pageSize.height)
                        context.scaleBy(x: 1, y: -1)

                        // Anchor glyphs so the top of pageStartY lands at textRect.minY on the page.
                        let origin = NSPoint(x: textRect.minX, y: textRect.minY - pageStartY)
                        layoutManager.drawBackground(forGlyphRange: pageGlyphRange, at: origin)
                        layoutManager.drawGlyphs(forGlyphRange: pageGlyphRange, at: origin)

                        context.restoreGState()
                        context.endPage()

                        pageStartGlyph = pageEndGlyph
                        pageStartY = pageEndY
                    }

                    context.closePDF()

                    try destination.replace { try pdfData.write(to: $0) }
                    ToastManager.shared.show("Exported as PDF", style: .success)
                } catch {
                    self.alertManager.showExportError("PDF", error: error)
                }
                }
            }
        }
    }

    // MARK: - HTML Export
    func exportToHTML(content: String, fileName: String, includeStyles: Bool = true) {
        chooseDestination(fileName, extension: "html", title: includeStyles ? "Export as HTML" : "Export as HTML (without styles)") { destination in
            DispatchQueue.global(qos: .userInitiated).async {
                let html = self.exportHTML(content, includeStyles: includeStyles, forAttributedString: false, baseURL: nil)

                do {
                    try destination.replace { try html.write(to: $0, atomically: false, encoding: .utf8) }
                    DispatchQueue.main.async {
                        ToastManager.shared.show("Exported as HTML", style: .success)
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.alertManager.showExportError("HTML", error: error)
                    }
                }
            }
        }
    }

    // MARK: - Word/RTF Export
    func exportToWord(content: String, fileName: String, baseURL: URL? = nil) {
        chooseDestination(fileName, extension: "rtf", title: "Export as RTF (Word Compatible)") { destination in
            // Pre-render math on a background queue so the semaphore wait doesn't deadlock
            // with WebRenderer dispatching back to main. Then RTF gen on main.
            DispatchQueue.global(qos: .userInitiated).async {
                let html = self.exportHTML(content, includeStyles: true, forAttributedString: true, baseURL: baseURL)

                DispatchQueue.main.async {
                    guard let data = html.data(using: .utf8) else {
                        self.alertManager.showExportError("RTF", reason: "Failed to encode HTML content")
                        return
                    }

                    guard let attributedString = NSAttributedString(
                        html: data,
                        options: [
                            .documentType: NSAttributedString.DocumentType.html,
                            .characterEncoding: String.Encoding.utf8.rawValue
                        ],
                        documentAttributes: nil
                    ) else {
                        self.alertManager.showExportError("RTF", reason: "Failed to create styled content")
                        return
                    }

                    do {
                        let rtfData = try attributedString.data(
                            from: NSRange(location: 0, length: attributedString.length),
                            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
                        )
                        try destination.replace { try rtfData.write(to: $0) }
                        ToastManager.shared.show("Exported as RTF", style: .success)
                    } catch {
                        self.alertManager.showExportError("RTF", error: error)
                    }
                }
            }
        }
    }

    // MARK: - DOCX Export (Custom Generator)
    func exportToDOCX(content: String, fileName: String, baseURL: URL? = nil) {
        chooseDestination(fileName, extension: "docx", title: "Export as Word Document (DOCX)") { destination in
            self.docxExportQueue.async {
                do {
                    try self.createCustomDOCX(content: content, destination: destination, fileName: fileName, baseURL: baseURL)
                    DispatchQueue.main.async {
                        ToastManager.shared.show("Exported as Word", style: .success)
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.alertManager.showExportError("DOCX", error: error)
                    }
                }
            }
        }
    }

    // Property to track hyperlinks and images during document generation
    // Accessed only by work submitted to `docxExportQueue`. The queue is serial, so one export
    // exclusively owns this relationship/counter state from reset through archive creation.
    nonisolated(unsafe) private var hyperlinkRelationships: [(id: String, url: String)] = []
    nonisolated(unsafe) private var imageRelationships: [(id: String, fileName: String, data: Data, ext: String)] = []
    // Static relationships occupy rId1..rIdN (numbering, styles, settings, header, footer).
    // L14: derived from `staticDOCXRelationshipCount` instead of a hardcoded literal so adding a
    // new static relationship in `word/_rels/document.xml.rels` only needs that constant updated;
    // hyperlink/image counters auto-shift to avoid collision.
    private nonisolated static let staticDOCXRelationshipCount = 5
    nonisolated(unsafe) private var nextHyperlinkId = staticDOCXRelationshipCount + 1
    nonisolated(unsafe) private var nextImageId = 1
    nonisolated(unsafe) private var numberedListCount = 0
    nonisolated(unsafe) private var numberedListStarts: [Int] = []

    private nonisolated func createCustomDOCX(content: String, destination: FileDestination, fileName: String? = nil, baseURL: URL? = nil) throws {
        // The per-export accumulators above live on the shared singleton and are safe ONLY
        // because every caller funnels through the serial docxExportQueue. A second entry point
        // that skips the queue would interleave relationship IDs across documents (the rId
        // corruption class this code already had to fix once) — assert the invariant instead of
        // trusting convention.
        dispatchPrecondition(condition: .onQueue(docxExportQueue))
        // Reset hyperlink and image tracking for new document
        hyperlinkRelationships = []
        imageRelationships = []
        nextHyperlinkId = Self.staticDOCXRelationshipCount + 1
        nextImageId = 1

        // Create temporary directory for DOCX structure
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        // Create DOCX directory structure
        let wordDir = tempDir.appendingPathComponent("word")
        let relsDir = tempDir.appendingPathComponent("_rels")
        let wordRelsDir = wordDir.appendingPathComponent("_rels")

        try FileManager.default.createDirectory(at: wordDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: relsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wordRelsDir, withIntermediateDirectories: true)

        // Generate document.xml content
        let documentXML = generateDocumentXML(markdown: content, baseURL: baseURL)
        try documentXML.write(to: wordDir.appendingPathComponent("document.xml"), atomically: true, encoding: .utf8)

        // Copy embedded images to word/media/
        if !imageRelationships.isEmpty {
            let mediaDir = wordDir.appendingPathComponent("media")
            try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
            for img in imageRelationships {
                try img.data.write(to: mediaDir.appendingPathComponent(img.fileName))
            }
        }

        // Create [Content_Types].xml
        var contentTypesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
            <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
            <Default Extension="xml" ContentType="application/xml"/>
        """
        // Add image content types
        let imageExts = Set(imageRelationships.map { $0.ext })
        for ext in imageExts {
            let contentType: String
            switch ext {
            case "png": contentType = "image/png"
            case "jpg", "jpeg": contentType = "image/jpeg"
            case "gif": contentType = "image/gif"
            case "tiff", "tif": contentType = "image/tiff"
            case "bmp": contentType = "image/bmp"
            default: contentType = "image/png"
            }
            contentTypesXML += "\n    <Default Extension=\"\(ext)\" ContentType=\"\(contentType)\"/>"
        }
        contentTypesXML += """

            <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
            <Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/>
            <Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>
            <Override PartName="/word/settings.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.settings+xml"/>
            <Override PartName="/word/header1.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.header+xml"/>
            <Override PartName="/word/footer1.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.footer+xml"/>
        </Types>
        """
        try contentTypesXML.write(to: tempDir.appendingPathComponent("[Content_Types].xml"), atomically: true, encoding: .utf8)

        // Create _rels/.rels
        let mainRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
            <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
        </Relationships>
        """
        try mainRels.write(to: relsDir.appendingPathComponent(".rels"), atomically: true, encoding: .utf8)

        // Create word/_rels/document.xml.rels
        var documentRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
            <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering" Target="numbering.xml"/>
            <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
            <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/settings" Target="settings.xml"/>
            <Relationship Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/header" Target="header1.xml"/>
            <Relationship Id="rId5" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/footer" Target="footer1.xml"/>
        """

        for hyperlink in hyperlinkRelationships {
            documentRels += "\n    <Relationship Id=\"\(hyperlink.id)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink\" Target=\"\(xmlEscape(hyperlink.url))\" TargetMode=\"External\"/>"
        }

        for img in imageRelationships {
            documentRels += "\n    <Relationship Id=\"\(img.id)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/image\" Target=\"media/\(img.fileName)\"/>"
        }

        documentRels += "\n</Relationships>"
        try documentRels.write(to: wordRelsDir.appendingPathComponent("document.xml.rels"), atomically: true, encoding: .utf8)

        // Create word/header1.xml
        let docTitle = xmlEscape(fileName.map { ($0 as NSString).deletingPathExtension } ?? "Document")
        let headerXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:hdr xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
            <w:p>
                <w:pPr><w:jc w:val="right"/></w:pPr>
                <w:r>
                    <w:rPr><w:i/><w:iCs/><w:color w:val="888888"/><w:sz w:val="16"/><w:szCs w:val="16"/></w:rPr>
                    <w:t>\(docTitle)</w:t>
                </w:r>
            </w:p>
        </w:hdr>
        """
        try headerXML.write(to: wordDir.appendingPathComponent("header1.xml"), atomically: true, encoding: .utf8)

        // Create word/footer1.xml with page numbers
        let footerXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:ftr xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
            <w:p>
                <w:pPr><w:jc w:val="center"/></w:pPr>
                <w:r>
                    <w:rPr><w:color w:val="888888"/><w:sz w:val="16"/><w:szCs w:val="16"/></w:rPr>
                    <w:t xml:space="preserve">Page </w:t>
                </w:r>
                <w:r>
                    <w:rPr><w:color w:val="888888"/><w:sz w:val="16"/><w:szCs w:val="16"/></w:rPr>
                    <w:fldChar w:fldCharType="begin"/>
                </w:r>
                <w:r>
                    <w:rPr><w:color w:val="888888"/><w:sz w:val="16"/><w:szCs w:val="16"/></w:rPr>
                    <w:instrText>PAGE</w:instrText>
                </w:r>
                <w:r>
                    <w:rPr><w:color w:val="888888"/><w:sz w:val="16"/><w:szCs w:val="16"/></w:rPr>
                    <w:fldChar w:fldCharType="separate"/>
                </w:r>
                <w:r>
                    <w:rPr><w:color w:val="888888"/><w:sz w:val="16"/><w:szCs w:val="16"/></w:rPr>
                    <w:t>1</w:t>
                </w:r>
                <w:r>
                    <w:rPr><w:color w:val="888888"/><w:sz w:val="16"/><w:szCs w:val="16"/></w:rPr>
                    <w:fldChar w:fldCharType="end"/>
                </w:r>
            </w:p>
        </w:ftr>
        """
        try footerXML.write(to: wordDir.appendingPathComponent("footer1.xml"), atomically: true, encoding: .utf8)

        // Create word/settings.xml
        let settingsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:settings xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:m="http://schemas.openxmlformats.org/officeDocument/2006/math" xmlns:o="urn:schemas-microsoft-com:office:office">
            <w:defaultTabStop w:val="720"/>
            <w:characterSpacingControl w:val="doNotCompress"/>
            <w:compat>
                <w:compatSetting w:name="compatibilityMode" w:uri="http://schemas.microsoft.com/office/word" w:val="15"/>
            </w:compat>
            <m:mathPr>
                <m:mathFont m:val="Cambria Math"/>
            </m:mathPr>
        </w:settings>
        """
        try settingsXML.write(to: wordDir.appendingPathComponent("settings.xml"), atomically: true, encoding: .utf8)

        // Create word/numbering.xml
        // numId 1 = bullets (abstractNum 0), numId 2 = base numbered (abstractNum 1)
        // numIds 3+ = separate numbered lists, each restarting at 1
        var numberingXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:numbering xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
            <w:abstractNum w:abstractNumId="0">
                <w:multiLevelType w:val="hybridMultilevel"/>
                <w:lvl w:ilvl="0">
                    <w:start w:val="1"/>
                    <w:numFmt w:val="bullet"/>
                    <w:lvlText w:val="\u{2022}"/>
                    <w:lvlJc w:val="left"/>
                    <w:pPr>
                        <w:ind w:left="720" w:hanging="360"/>
                    </w:pPr>
                </w:lvl>
                <w:lvl w:ilvl="1">
                    <w:start w:val="1"/>
                    <w:numFmt w:val="bullet"/>
                    <w:lvlText w:val="\u{25CB}"/>
                    <w:lvlJc w:val="left"/>
                    <w:pPr>
                        <w:ind w:left="1440" w:hanging="360"/>
                    </w:pPr>
                </w:lvl>
                <w:lvl w:ilvl="2">
                    <w:start w:val="1"/>
                    <w:numFmt w:val="bullet"/>
                    <w:lvlText w:val="\u{25AA}"/>
                    <w:lvlJc w:val="left"/>
                    <w:pPr>
                        <w:ind w:left="2160" w:hanging="360"/>
                    </w:pPr>
                </w:lvl>
            </w:abstractNum>
            <w:abstractNum w:abstractNumId="1">
                <w:multiLevelType w:val="hybridMultilevel"/>
                <w:lvl w:ilvl="0">
                    <w:start w:val="1"/>
                    <w:numFmt w:val="decimal"/>
                    <w:lvlText w:val="%1."/>
                    <w:lvlJc w:val="left"/>
                    <w:pPr>
                        <w:ind w:left="720" w:hanging="360"/>
                    </w:pPr>
                </w:lvl>
                <w:lvl w:ilvl="1">
                    <w:start w:val="1"/>
                    <w:numFmt w:val="lowerLetter"/>
                    <w:lvlText w:val="%2."/>
                    <w:lvlJc w:val="left"/>
                    <w:pPr>
                        <w:ind w:left="1440" w:hanging="360"/>
                    </w:pPr>
                </w:lvl>
                <w:lvl w:ilvl="2">
                    <w:start w:val="1"/>
                    <w:numFmt w:val="lowerRoman"/>
                    <w:lvlText w:val="%3."/>
                    <w:lvlJc w:val="left"/>
                    <w:pPr>
                        <w:ind w:left="2160" w:hanging="360"/>
                    </w:pPr>
                </w:lvl>
            </w:abstractNum>
            <w:num w:numId="1">
                <w:abstractNumId w:val="0"/>
            </w:num>
            <w:num w:numId="2">
                <w:abstractNumId w:val="1"/>
            </w:num>
        """
        // Add a <w:num> for each separate numbered list, with restart override honoring the
        // source's leading integer (so a list opening with `4.` actually starts at 4 in Word).
        for listIdx in 1...max(numberedListCount, 1) {
            let numId = 2 + listIdx
            let start = (listIdx <= numberedListStarts.count) ? numberedListStarts[listIdx - 1] : 1
            numberingXML += "\n    <w:num w:numId=\"\(numId)\"><w:abstractNumId w:val=\"1\"/><w:lvlOverride w:ilvl=\"0\"><w:startOverride w:val=\"\(start)\"/></w:lvlOverride></w:num>"
        }
        numberingXML += "\n</w:numbering>"
        try numberingXML.write(to: wordDir.appendingPathComponent("numbering.xml"), atomically: true, encoding: .utf8)

        // Create word/styles.xml
        let stylesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
            <w:docDefaults>
                <w:rPrDefault>
                    <w:rPr>
                        <w:rFonts w:ascii="Arial" w:hAnsi="Arial" w:eastAsia="Arial" w:cs="Arial"/>
                        <w:sz w:val="22"/>
                        <w:szCs w:val="22"/>
                        <w:lang w:val="en-US"/>
                    </w:rPr>
                </w:rPrDefault>
                <w:pPrDefault/>
            </w:docDefaults>
            <w:style w:type="paragraph" w:default="1" w:styleId="Normal">
                <w:name w:val="Normal"/>
                <w:qFormat/>
            </w:style>
            <w:style w:type="paragraph" w:styleId="Heading1">
                <w:name w:val="heading 1"/>
                <w:uiPriority w:val="9"/>
                <w:qFormat/>
                <w:pPr>
                    <w:spacing w:before="360" w:after="200"/>
                    <w:outlineLvl w:val="0"/>
                </w:pPr>
                <w:rPr>
                    <w:b/>
                    <w:bCs/>
                    <w:color w:val="6D2040"/>
                    <w:sz w:val="32"/>
                    <w:szCs w:val="32"/>
                </w:rPr>
            </w:style>
            <w:style w:type="paragraph" w:styleId="Heading2">
                <w:name w:val="heading 2"/>
                <w:uiPriority w:val="9"/>
                <w:qFormat/>
                <w:pPr>
                    <w:spacing w:before="280" w:after="160"/>
                    <w:outlineLvl w:val="1"/>
                </w:pPr>
                <w:rPr>
                    <w:b/>
                    <w:bCs/>
                    <w:color w:val="8C3A5A"/>
                    <w:sz w:val="26"/>
                    <w:szCs w:val="26"/>
                </w:rPr>
            </w:style>
            <w:style w:type="paragraph" w:styleId="Heading3">
                <w:name w:val="heading 3"/>
                <w:uiPriority w:val="9"/>
                <w:qFormat/>
                <w:pPr>
                    <w:spacing w:before="200" w:after="120"/>
                    <w:outlineLvl w:val="2"/>
                </w:pPr>
                <w:rPr>
                    <w:b/>
                    <w:bCs/>
                    <w:color w:val="A05070"/>
                    <w:sz w:val="22"/>
                    <w:szCs w:val="22"/>
                </w:rPr>
            </w:style>
            <w:style w:type="paragraph" w:styleId="Heading4">
                <w:name w:val="heading 4"/>
                <w:uiPriority w:val="9"/>
                <w:qFormat/>
                <w:pPr>
                    <w:outlineLvl w:val="3"/>
                </w:pPr>
                <w:rPr>
                    <w:i/>
                    <w:iCs/>
                    <w:color w:val="6D2040"/>
                </w:rPr>
            </w:style>
            <w:style w:type="character" w:default="1" w:styleId="DefaultParagraphFont">
                <w:name w:val="Default Paragraph Font"/>
                <w:uiPriority w:val="1"/>
                <w:semiHidden/>
            </w:style>
            <w:style w:type="table" w:default="1" w:styleId="TableNormal">
                <w:name w:val="Normal Table"/>
                <w:uiPriority w:val="99"/>
                <w:semiHidden/>
                <w:tblPr>
                    <w:tblInd w:w="0" w:type="dxa"/>
                    <w:tblCellMar>
                        <w:top w:w="0" w:type="dxa"/>
                        <w:left w:w="108" w:type="dxa"/>
                        <w:bottom w:w="0" w:type="dxa"/>
                        <w:right w:w="108" w:type="dxa"/>
                    </w:tblCellMar>
                </w:tblPr>
            </w:style>
            <w:style w:type="paragraph" w:styleId="ListParagraph">
                <w:name w:val="List Paragraph"/>
                <w:qFormat/>
                <w:pPr>
                    <w:spacing w:before="20" w:after="80"/>
                    <w:ind w:left="720"/>
                </w:pPr>
            </w:style>
            <w:style w:type="character" w:styleId="Hyperlink">
                <w:name w:val="Hyperlink"/>
                <w:uiPriority w:val="99"/>
                <w:rPr>
                    <w:color w:val="0563C1"/>
                    <w:u w:val="single"/>
                </w:rPr>
            </w:style>
            <w:style w:type="paragraph" w:styleId="Code">
                <w:name w:val="Code"/>
                <w:basedOn w:val="Normal"/>
                <w:pPr>
                    <w:spacing w:after="0"/>
                    <w:shd w:val="clear" w:color="auto" w:fill="F5F5F5"/>
                </w:pPr>
                <w:rPr>
                    <w:rFonts w:ascii="Courier New" w:hAnsi="Courier New"/>
                    <w:sz w:val="18"/>
                    <w:szCs w:val="18"/>
                </w:rPr>
            </w:style>
        </w:styles>
        """
        try stylesXML.write(to: wordDir.appendingPathComponent("styles.xml"), atomically: true, encoding: .utf8)

        // Create ZIP archive
        try createZipArchive(sourceURL: tempDir, destination: destination)
    }

    // MARK: - DOCX Document XML Generation

    nonisolated func generateDocumentXML(markdown: String, baseURL: URL? = nil) -> String {
        // Consumes the unified MarkdownParser element tree so DOCX export is bit-for-bit
        // consistent with preview/HTML/RTF/print. The previous line-based generator diverged:
        // H5/H6 lost, no frontmatter/mermaid/math/HTML block handling, ambiguous fence detection,
        // table separator regex accepted data rows.
        var xml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:v="urn:schemas-microsoft-com:vml" xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture">
            <w:body>
        """

        let elements = MarkdownParser.shared.parse(markdown)
        var currentNumberedNumId = 2
        numberedListCount = 0
        numberedListStarts = []

        for element in elements {
            switch element {
            case .heading1(let text): xml += createHeadingParagraph(text: text, level: 1)
            case .heading2(let text): xml += createHeadingParagraph(text: text, level: 2)
            case .heading3(let text): xml += createHeadingParagraph(text: text, level: 3)
            case .heading4(let text): xml += createHeadingParagraph(text: text, level: 4)
            case .heading5(let text): xml += createHeadingParagraph(text: text, level: 5)
            case .heading6(let text): xml += createHeadingParagraph(text: text, level: 6)

            case .paragraph(let text): xml += createNormalParagraph(text: text)

            case .frontmatter(let lines):
                // Render YAML frontmatter as a small shaded table-like block of key:value paragraphs.
                // Plain text, like the preview and the HTML export: frontmatter is data, and for an
                // email it is the sender's headers — link syntax there must not become a live
                // hyperlink in the .docx (security finding, 2026-11).
                for line in lines where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    xml += createPlainParagraph(text: line)
                }

            case .list(let items):
                // Assign a fresh numId each time we encounter an ordered-prefix run, and
                // remember the run's first item's startNumber so the generated numbering.xml
                // includes a matching <w:startOverride>. Without this, an ordered list opening
                // with `4.` always rendered as `1.` in DOCX.
                var inNumbered = false
                for item in items {
                    if item.isOrdered && !inNumbered {
                        numberedListCount += 1
                        currentNumberedNumId = 2 + numberedListCount
                        numberedListStarts.append(item.startNumber ?? 1)
                        inNumbered = true
                    } else if !item.isOrdered && inNumbered {
                        inNumbered = false
                    }
                    let numId = item.isOrdered ? currentNumberedNumId : 1
                    let level = min(item.level, 2)
                    xml += createListParagraph(text: item.text, numId: numId, level: level)
                }

            case .codeBlock(let code, _):
                for line in code.components(separatedBy: "\n") {
                    xml += createCodeParagraph(text: line)
                }

            case .mermaidBlock(let code):
                // DOCX has no diagram renderer — emit as a code block so content is at least present.
                for line in (["[Mermaid diagram]"] + code.components(separatedBy: "\n")) {
                    xml += createCodeParagraph(text: line)
                }

            case .displayMath(let latex):
                for line in (["[Math]"] + latex.components(separatedBy: "\n")) {
                    xml += createCodeParagraph(text: line)
                }

            case .table(let rows):
                // Same limit as the preview: generateTableXML writes a cell for every row ×
                // widest-row slot, so an oversized table becomes one paragraph per row.
                if TableLimits.fitsGrid(rows) {
                    xml += generateTableXML(rows: rows)
                } else {
                    for row in rows { xml += createNormalParagraph(text: row.joined(separator: " | ")) }
                }

            case .image(let alt, let path):
                xml += createImageParagraph(path: path, alt: alt, baseURL: baseURL)

            case .horizontalRule:
                xml += createHorizontalRule()

            case .blockquote(let text):
                xml += createBlockquoteParagraph(text: text)

            case .alert(let kind, let text):
                xml += createAlertParagraphs(kind: kind, text: text)

            case .htmlBlock(let html):
                // Fallback: emit the raw HTML source as plain text so nothing disappears silently.
                // Never through the inline tokenizer: for an email this is the untrusted body, and
                // markdown-looking text in it became hyperlinks to any target.
                xml += createPlainParagraph(text: html)
            }
        }

        xml += """
                <w:sectPr>
                    <w:headerReference w:type="default" r:id="rId4"/>
                    <w:footerReference w:type="default" r:id="rId5"/>
                    <w:pgSz w:w="12240" w:h="15840"/>
                    <w:pgMar w:top="1440" w:right="1440" w:bottom="1440" w:left="1440" w:header="720" w:footer="720"/>
                </w:sectPr>
            </w:body>
        </w:document>
        """

        return xml
    }

    /// Emit a full `<w:tbl>` block from parsed rows. First row is treated as the header.
    private nonisolated func generateTableXML(rows: [[String]]) -> String {
        guard !rows.isEmpty else { return "" }
        let columnCount = rows.map { $0.count }.max() ?? 1
        // Page width: 12240 - 1440 left - 1440 right = 9360 DXA
        let tableWidth = 9360
        let columnWidth = tableWidth / columnCount

        var xml = "<w:tbl>"
        xml += "<w:tblPr>"
        xml += "<w:tblW w:w=\"\(tableWidth)\" w:type=\"dxa\"/>"
        xml += "<w:tblBorders>"
        xml += "<w:top w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"auto\"/>"
        xml += "<w:left w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"auto\"/>"
        xml += "<w:bottom w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"auto\"/>"
        xml += "<w:right w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"auto\"/>"
        xml += "<w:insideH w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"auto\"/>"
        xml += "<w:insideV w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"auto\"/>"
        xml += "</w:tblBorders>"
        xml += "<w:tblCellMar>"
        xml += "<w:left w:w=\"10\" w:type=\"dxa\"/>"
        xml += "<w:right w:w=\"10\" w:type=\"dxa\"/>"
        xml += "</w:tblCellMar>"
        xml += "<w:tblLook w:val=\"0000\" w:firstRow=\"0\" w:lastRow=\"0\" w:firstColumn=\"0\" w:lastColumn=\"0\" w:noHBand=\"0\" w:noVBand=\"0\"/>"
        xml += "</w:tblPr>"
        xml += "<w:tblGrid>"
        for _ in 0..<columnCount {
            xml += "<w:gridCol w:w=\"\(columnWidth)\"/>"
        }
        xml += "</w:tblGrid>"

        for (rowIndex, cells) in rows.enumerated() {
            let isHeader = rowIndex == 0
            xml += "<w:tr>"
            for colIndex in 0..<columnCount {
                let cellText = colIndex < cells.count ? cells[colIndex] : ""
                xml += "<w:tc>"
                xml += "<w:tcPr>"
                xml += "<w:tcW w:w=\"\(columnWidth)\" w:type=\"dxa\"/>"
                xml += "<w:tcBorders>"
                xml += "<w:top w:val=\"single\" w:sz=\"1\" w:space=\"0\" w:color=\"AAAAAA\"/>"
                xml += "<w:left w:val=\"single\" w:sz=\"1\" w:space=\"0\" w:color=\"AAAAAA\"/>"
                xml += "<w:bottom w:val=\"single\" w:sz=\"1\" w:space=\"0\" w:color=\"AAAAAA\"/>"
                xml += "<w:right w:val=\"single\" w:sz=\"1\" w:space=\"0\" w:color=\"AAAAAA\"/>"
                xml += "</w:tcBorders>"
                if isHeader {
                    xml += "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"6D2040\"/>"
                } else if rowIndex % 2 == 0 {
                    xml += "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"E0E0E0\"/>"
                }
                xml += "<w:tcMar>"
                xml += "<w:top w:w=\"60\" w:type=\"dxa\"/>"
                xml += "<w:left w:w=\"100\" w:type=\"dxa\"/>"
                xml += "<w:bottom w:w=\"60\" w:type=\"dxa\"/>"
                xml += "<w:right w:w=\"100\" w:type=\"dxa\"/>"
                xml += "</w:tcMar>"
                xml += "</w:tcPr>"
                xml += "<w:p>"
                if isHeader {
                    xml += createHeaderCellRun(text: cellText)
                } else {
                    xml += createRunsForFormattedText(cellText)
                }
                xml += "</w:p>"
                xml += "</w:tc>"
            }
            xml += "</w:tr>"
        }
        xml += "</w:tbl>"
        xml += "<w:p><w:pPr><w:spacing w:before=\"120\"/></w:pPr></w:p>"
        return xml
    }

    // MARK: - DOCX Paragraph Helpers

    private nonisolated func createHeadingParagraph(text: String, level: Int) -> String {
        return """
        <w:p><w:pPr><w:pStyle w:val="Heading\(level)"/></w:pPr>\(createRunsForFormattedText(text))</w:p>
        """
    }

    private nonisolated func createNormalParagraph(text: String) -> String {
        return """
        <w:p><w:pPr><w:spacing w:after="160"/></w:pPr>\(createRunsForFormattedText(text))</w:p>
        """
    }

    /// A paragraph of literal text: no inline markdown, so no links, images or formatting.
    private nonisolated func createPlainParagraph(text: String) -> String {
        return """
        <w:p><w:pPr><w:spacing w:after="160"/></w:pPr>\(createSimpleRun(text: text))</w:p>
        """
    }

    private nonisolated func createListParagraph(text: String, numId: Int, level: Int = 0) -> String {
        return """
        <w:p><w:pPr><w:pStyle w:val="ListParagraph"/><w:numPr><w:ilvl w:val="\(level)"/><w:numId w:val="\(numId)"/></w:numPr></w:pPr>\(createRunsForFormattedText(text))</w:p>
        """
    }

    private nonisolated func createCodeParagraph(text: String) -> String {
        return """
        <w:p><w:pPr><w:pStyle w:val="Code"/></w:pPr><w:r><w:t xml:space="preserve">\(xmlEscape(text))</w:t></w:r></w:p>
        """
    }

    private nonisolated func createBlockquoteParagraph(text: String) -> String {
        return """
        <w:p><w:pPr><w:pBdr><w:left w:val="single" w:sz="12" w:space="8" w:color="CCCCCC"/></w:pBdr><w:spacing w:after="120"/><w:ind w:left="360"/></w:pPr>\(createRunsForFormattedText(text, extraRunProperties: "<w:i/><w:color w:val=\"555555\"/>"))</w:p>
        """
    }

    /// GitHub-style alert: a bold, kind-colored title paragraph followed by the body paragraphs,
    /// all sharing a left border in the kind's color (Word draws adjacent same-border
    /// paragraphs as one continuous bar).
    private nonisolated func createAlertParagraphs(kind: MarkdownParser.AlertKind, text: String) -> String {
        // Child order inside w:pPr is fixed by the schema (CT_PPr is a sequence): keepNext,
        // then pBdr, then spacing, then ind. Word tolerates disorder; strict OOXML consumers
        // (validators, converters) reject it or drop elements — e.g. losing keepNext would let
        // the title orphan from its body at a page break.
        let border = "<w:pBdr><w:left w:val=\"single\" w:sz=\"12\" w:space=\"8\" w:color=\"\(kind.hexColor)\"/></w:pBdr>"
        let indent = "<w:ind w:left=\"360\"/>"
        var xml = """
        <w:p><w:pPr><w:keepNext/>\(border)<w:spacing w:after="60"/>\(indent)</w:pPr><w:r><w:rPr><w:b/><w:color w:val="\(kind.hexColor)"/></w:rPr><w:t>\(kind.title)</w:t></w:r></w:p>
        """
        for paragraph in MarkdownParser.alertParagraphs(text) {
            xml += """
            <w:p><w:pPr>\(border)<w:spacing w:after="120"/>\(indent)</w:pPr>\(createRunsForFormattedText(paragraph))</w:p>
            """
        }
        return xml
    }

    private nonisolated func createHorizontalRule() -> String {
        return """
        <w:p><w:pPr><w:pBdr><w:bottom w:val="single" w:sz="6" w:space="1" w:color="CCCCCC"/></w:pBdr><w:spacing w:before="200" w:after="200"/></w:pPr></w:p>
        """
    }

    private nonisolated func createImageParagraph(path: String, alt: String, baseURL: URL?) -> String {
        // Same rule as the preview (H17: relative paths resolve against the document, not the
        // process working directory; percent-encoded spellings are tried too).
        let resolvedURL = MarkdownParser.resolveLocalImage(path, documentURL: baseURL)

        guard let imageURL = resolvedURL,
              let source = DocumentImage(contentsOf: imageURL),
              let image = source.makeImage() else {
            // Fallback: show alt text as placeholder
            return createNormalParagraph(text: "[\(alt.isEmpty ? path : alt)]")
        }

        // The formats Word reads go in as they are; anything else is converted.
        let ext = imageURL.pathExtension.lowercased()
        let isKept = source.raster != nil && ["png", "jpg", "jpeg", "gif", "tiff", "tif", "bmp"].contains(ext)
        let safeExt = isKept ? ext : "png"
        guard let finalData = isKept ? source.data : source.pngData() else {
            return createNormalParagraph(text: "[\(alt.isEmpty ? path : alt)]")
        }

        // Register image
        let rId = "rId\(nextHyperlinkId)"
        nextHyperlinkId += 1
        let imgFileName = "image\(nextImageId).\(safeExt)"
        nextImageId += 1
        imageRelationships.append((id: rId, fileName: imgFileName, data: finalData, ext: safeExt))

        // Calculate dimensions in EMU (1 inch = 914400 EMU, 96 DPI assumed)
        // A vector image states no pixels.
        let rep = image.representations.first
        let pixelWidth = rep.flatMap { $0.pixelsWide > 0 ? $0.pixelsWide : nil } ?? Int(min(image.size.width, 100_000))
        let pixelHeight = rep.flatMap { $0.pixelsHigh > 0 ? $0.pixelsHigh : nil } ?? Int(min(image.size.height, 100_000))

        // Max width = page width - margins = 6.5 inches = 5943600 EMU
        let maxWidthEMU: Int = 5943600
        var widthEMU = pixelWidth * 9525
        var heightEMU = pixelHeight * 9525

        if widthEMU > maxWidthEMU {
            let scale = Double(maxWidthEMU) / Double(widthEMU)
            widthEMU = maxWidthEMU
            heightEMU = Int(Double(heightEMU) * scale)
        }

        let docPrId = nextImageId - 1

        return """
        <w:p><w:pPr><w:jc w:val="center"/><w:spacing w:before="120" w:after="120"/></w:pPr><w:r><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent cx="\(widthEMU)" cy="\(heightEMU)"/><wp:docPr id="\(docPrId)" name="\(xmlEscape(alt.isEmpty ? imgFileName : alt))"/><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:pic><pic:nvPicPr><pic:cNvPr id="0" name="\(xmlEscape(imgFileName))"/><pic:cNvPicPr/></pic:nvPicPr><pic:blipFill><a:blip r:embed="\(rId)"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill><pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="\(widthEMU)" cy="\(heightEMU)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>
        """
    }

    private nonisolated func createHeaderCellRun(text: String) -> String {
        return createRunsForFormattedText(text, extraRunProperties: "<w:b/><w:bCs/><w:color w:val=\"FFFFFF\"/>")
    }

    nonisolated static func safeDOCXHyperlinkURL(_ url: String) -> String? {
        let safeURL = MarkdownParser.sanitizeURLScheme(url)
        if safeURL == "#" || safeURL.hasPrefix("#") { return nil }
        return safeURL
    }

    private nonisolated func createRunsForFormattedText(_ text: String, extraRunProperties: String = "", allowLinks: Bool = true) -> String {
        var result = ""

        let content: String
        if let taskMarker = taskListMarker(in: text) {
            result += createSimpleRun(text: taskMarker.checked ? "\u{2611} " : "\u{2610} ", extraRunProperties: extraRunProperties)
            content = taskMarker.remaining
        } else {
            content = text
        }

        for token in InlineMarkdown.tokenize(content) {
            switch token {
            case .text(let text):
                result += createSimpleRun(text: text, extraRunProperties: extraRunProperties)
            case .lineBreak:
                result += createLineBreakRun(extraRunProperties: extraRunProperties)
            case .code(let text):
                result += createCodeRun(text: text, extraRunProperties: extraRunProperties)
            case .math(let text):
                result += createSimpleRun(text: "$\(text)$", extraRunProperties: extraRunProperties)
            case .strong(let text):
                result += createRunsForFormattedText(text, extraRunProperties: extraRunProperties + "<w:b/>", allowLinks: allowLinks)
            case .emphasis(let text):
                result += createRunsForFormattedText(text, extraRunProperties: extraRunProperties + "<w:i/>", allowLinks: allowLinks)
            case .strikethrough(let text):
                result += createRunsForFormattedText(text, extraRunProperties: extraRunProperties + "<w:strike/>", allowLinks: allowLinks)
            case .highlight(let text):
                result += createRunsForFormattedText(text, extraRunProperties: extraRunProperties + "<w:highlight w:val=\"yellow\"/>", allowLinks: allowLinks)
            case .image(let alt, let source):
                result += createSimpleRun(text: "[Image: \(alt.isEmpty ? source : alt)]", extraRunProperties: extraRunProperties)
            case .link(let label, let destination):
                if allowLinks {
                    result += createLinkRun(text: label, url: destination, extraRunProperties: extraRunProperties)
                } else {
                    result += createRunsForFormattedText(label, extraRunProperties: extraRunProperties, allowLinks: false)
                }
            }
        }

        return result
    }

    private nonisolated func taskListMarker(in text: String) -> (checked: Bool, remaining: String)? {
        guard let regex = try? NSRegularExpression(pattern: #"^\s*\[([ xX])\]\s+"#),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let markerRange = Range(match.range(at: 1), in: text),
              let fullRange = Range(match.range(at: 0), in: text) else {
            return nil
        }
        return (String(text[markerRange]).lowercased() == "x", String(text[fullRange.upperBound...]))
    }

    private nonisolated func runProperties(_ properties: String) -> String {
        properties.isEmpty ? "" : "<w:rPr>\(properties)</w:rPr>"
    }

    private nonisolated func createSimpleRun(text: String, extraRunProperties: String = "") -> String {
        guard !text.isEmpty else { return "" }
        return """
            <w:r>
                \(runProperties(extraRunProperties))
                <w:t xml:space="preserve">\(xmlEscape(text))</w:t>
            </w:r>
        """
    }

    private nonisolated func createLineBreakRun(extraRunProperties: String = "") -> String {
        return """
            <w:r>
                \(runProperties(extraRunProperties))
                <w:br/>
            </w:r>
        """
    }

    private nonisolated func createFormattedRun(text: String, properties: String, extraRunProperties: String = "") -> String {
        return """
            <w:r>
                <w:rPr>
                    \(extraRunProperties)
                    \(properties)
                </w:rPr>
                <w:t>\(xmlEscape(text))</w:t>
            </w:r>
        """
    }

    private nonisolated func createCodeRun(text: String, extraRunProperties: String = "") -> String {
        return """
            <w:r>
                <w:rPr>
                    \(extraRunProperties)
                    <w:rFonts w:ascii="Courier New" w:hAnsi="Courier New"/>
                    <w:shd w:val="clear" w:color="auto" w:fill="F5F5F5"/>
                </w:rPr>
                <w:t>\(xmlEscape(text))</w:t>
            </w:r>
        """
    }

    private nonisolated func createLinkRun(text: String, url: String, extraRunProperties: String = "") -> String {
        guard let safeURL = Self.safeDOCXHyperlinkURL(url) else {
            return createRunsForFormattedText(text, extraRunProperties: extraRunProperties, allowLinks: false)
        }

        // Generate unique relationship ID for this hyperlink
        let rId = "rId\(nextHyperlinkId)"
        nextHyperlinkId += 1

        // Track this hyperlink for the relationships file
        hyperlinkRelationships.append((id: rId, url: safeURL))
        let linkRunProperties = extraRunProperties + "<w:color w:val=\"0563C1\"/><w:u w:val=\"single\"/>"

        return """
            <w:hyperlink r:id="\(rId)" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
                \(createRunsForFormattedText(text, extraRunProperties: linkRunProperties, allowLinks: false))
            </w:hyperlink>
        """
    }

    private nonisolated func xmlEscape(_ text: String) -> String {
        // M12: XML 1.0 forbids most C0 controls. A markdown file containing U+0008 (or any
        // C0 except tab/LF/CR) produces malformed document.xml that Word/LibreOffice refuse
        // to open. Also drop U+FFFE/U+FFFF which are non-characters per Unicode.
        let scrubbed = String(text.unicodeScalars.filter { scalar in
            let v = scalar.value
            if v == 0x09 || v == 0x0A || v == 0x0D { return true }    // allowed C0
            if v < 0x20 { return false }                              // strip rest of C0
            if v == 0xFFFE || v == 0xFFFF { return false }            // non-characters
            return true
        })
        return scrubbed
            .replacingOccurrences(of: "&", with: "&amp;", options: .literal)
            .replacingOccurrences(of: "<", with: "&lt;", options: .literal)
            .replacingOccurrences(of: ">", with: "&gt;", options: .literal)
            .replacingOccurrences(of: "\"", with: "&quot;", options: .literal)
            .replacingOccurrences(of: "'", with: "&apos;", options: .literal)
    }

    private nonisolated func createZipArchive(sourceURL: URL, destination: FileDestination) throws {
        // Create ZIP in temp directory first (sandbox-safe), then move it
        let tempZip = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: tempZip) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = sourceURL
        process.arguments = ["-r", "-X", tempZip.path, "."]

        try process.run()

        // L16: bound the wait so a stalled `/usr/bin/zip` (rare, but possible on full disks
        // or APFS hiccups) doesn't wedge the main thread forever. Poll on a background queue;
        // if the process is still alive after 30s, terminate and bail with a recognizable error.
        let timeoutSec: TimeInterval = 30
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            process.waitUntilExit()
            group.leave()
        }
        let waitResult = group.wait(timeout: .now() + timeoutSec)
        if waitResult == .timedOut {
            process.terminate()
            // Give it a moment to actually exit after SIGTERM, then SIGKILL if still alive.
            _ = group.wait(timeout: .now() + 2)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            throw NSError(domain: "ExportManager", code: 2, userInfo: [NSLocalizedDescriptionKey: "ZIP creation timed out after \(Int(timeoutSec))s"])
        }

        guard process.terminationStatus == 0 else {
            throw NSError(domain: "ExportManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create ZIP archive"])
        }

        try destination.replace { try FileManager.default.moveItem(at: tempZip, to: $0) }
    }

}
