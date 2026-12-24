import AppKit
import XCTest
@testable import zMD

/// Regression tests for the December 2026 Claude Security scan (findings of 2026-12-20) about
/// images that declare a huge bitmap (find_01WcbxuTjLqNqrSuCuZfLq84). Every image here is a small,
/// valid file; the refused ones are 9,000 pixels wide, over the 8,194-pixel limit for a side.
nonisolated final class ImageLimitTests: XCTestCase {
    private func count(_ needle: String, in haystack: String) -> Int { haystack.components(separatedBy: needle).count - 1 }

    // MARK: - Email and raw HTML

    /// An email that shows `image` twice: as a `cid:` part and as a literal `data:` image.
    private func email(showing image: Data, as mimeType: String) -> String {
        let encoded = image.base64EncodedString()
        let message = """
        From: a@example.com
        Subject: s
        MIME-Version: 1.0
        Content-Type: multipart/related; boundary="b"

        --b
        Content-Type: text/html

        <p>text</p><img src="cid:i" alt="part"><img src="data:\(mimeType);base64,\(encoded)" alt="literal">
        --b
        Content-Type: \(mimeType)
        Content-ID: <i>
        Content-Transfer-Encoding: base64

        \(encoded)
        --b--
        """
        return EmailMessage.parse(Data(message.replacingOccurrences(of: "\n", with: "\r\n", options: .literal).utf8)).renderedBodyHTML().html
    }

    func testEmailShowsOnlyImagesWithinTheLimits() {
        for format in ImageFixture.allCases {
            let small = format.file(ImageFixture.small)
            let shown = email(showing: small, as: format.mimeType)
            for alt in ["part", "literal"] {
                XCTAssertTrue(shown.contains("<img src=\"\(ImageFixture.dataURI(small, format.mimeType))\" alt=\"\(alt)\">"), "\(format) \(alt): \(shown)")
            }
            let refused = email(showing: format.file(ImageFixture.wide), as: format.mimeType)
            XCTAssertFalse(refused.contains("<img"), "\(format): \(refused.prefix(300))")
            XCTAssertTrue(refused.contains("inline image not shown"), "\(format): \(refused.prefix(300))")
            XCTAssertTrue(refused.contains("image not loaded"), "\(format): \(refused.prefix(300))")
        }
    }

    /// What an image is comes from its bytes, never from the label in the message.
    func testInlineImagesAreJudgedByTheirContent() {
        let jpeg = ImageFixture.jpeg.file(ImageFixture.small)
        XCTAssertTrue(email(showing: jpeg, as: "image/png").contains("src=\"\(ImageFixture.dataURI(jpeg, "image/jpeg"))\""))
        let refused: [String: Data] = [
            "an SVG": Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"9\" height=\"9\"/>".utf8),
            "HTML": Data("<html><body><img src=x></body></html>".utf8),
            "a raster format that is not on the list": ImageFixture.encode([ImageFixture.small], type: "public.jpeg-2000"),
            "a header and nothing else": ImageFixture.png.file(ImageFixture.small).prefix(12),
            "a second page over the limit": ImageFixture.tiff.file(ImageFixture.small, ImageFixture.wide),
            "a second frame over the limit": ImageFixture.gif.file(ImageFixture.small, ImageFixture.wide),
        ]
        for (what, data) in refused {
            XCTAssertFalse(email(showing: data, as: "image/png").contains("<img"), what)
        }
    }

    func testLiteralDataImagesShareTheMessageBudget() {
        let image = ImageFixture.bmp.file((100, 100))
        let encoded = (image.count + 2) / 3 * 4
        let tag = "<img src=\"\(ImageFixture.dataURI(image, "image/bmp"))\">"
        let part = EmailMessage.Attachment(filename: "a.bmp", mimeType: "image/bmp", data: image, contentId: "p", isInline: true)
        let out = EmailHTMLSanitizer.sanitize(String(repeating: tag + "<img src=\"cid:p\">", count: 10), inlineParts: ["p": part],
                                              inlineImageBudget: encoded * 5 + 10).html
        XCTAssertEqual(count("<img", in: out), 5, "literal and cid: images are charged to one budget")
    }

    func testRawHTMLShowsOnlyImagesWithinTheLimits() throws {
        let folder = try makeTemporaryFolder()
        for format in ImageFixture.allCases {
            let small = format.file(ImageFixture.small), wide = format.file(ImageFixture.wide)
            try small.write(to: folder.appendingPathComponent("small.\(format)"))
            try wide.write(to: folder.appendingPathComponent("wide.\(format)"))
            let out = PreviewHTMLBlock.prepare("""
            <div><img src="wide.\(format)"><img src="\(ImageFixture.dataURI(wide, format.mimeType))"><img src="small.\(format)"></div>
            """, documentURL: folder.appendingPathComponent("doc.md"))
            XCTAssertEqual(count("<img", in: out), 1, "\(format): \(out.prefix(300))")
            XCTAssertTrue(out.contains("src=\"\(ImageFixture.dataURI(small, format.mimeType))\""), "\(format)")
            XCTAssertEqual(count("not loaded", in: out) + count("not shown", in: out), 2, "\(format): a placeholder for each")
        }
    }

    // MARK: - Preview

    @MainActor
    func testPreviewShowsAPlaceholderForAnOversizedImage() throws {
        let folder = try makeTemporaryFolder()
        try ImageFixture.png.file(ImageFixture.small).write(to: folder.appendingPathComponent("small.png"))
        try ImageFixture.png.file(ImageFixture.wide).write(to: folder.appendingPathComponent("wide.png"))
        let storage = previewStorage("""
        ![block](wide.png)

        a line with ![inline](wide.png) in it

        ![fits](small.png)

        a line with ![fits too](small.png) in it
        """, baseURL: folder.appendingPathComponent("doc.md"))
        XCTAssertTrue(storage.string.contains("[Image: block]"), storage.string)
        XCTAssertTrue(storage.string.contains("[Image: inline]"), storage.string)
        XCTAssertFalse(storage.string.contains("fits"), storage.string)
        XCTAssertEqual(storage.attachments.count, 2)
    }

    /// The second file has the first one's length and date, so only reading it would show the
    /// difference.
    @MainActor
    func testARefusedImageIsReadAgainOnlyWhenTheFileChanges() throws {
        let folder = try makeTemporaryFolder()
        let file = folder.appendingPathComponent("a.png")
        let wide = ImageFixture.png.file(ImageFixture.wide), small = ImageFixture.png.file(ImageFixture.small)
        func write(_ data: Data, dated date: Date) throws {
            try data.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try write(wide, dated: date)
        let host = PreviewHost("![a](a.png)", baseURL: folder.appendingPathComponent("doc.md"))
        host.settle(0.3)
        XCTAssertEqual(host.textView?.textStorage?.attachments.count, 0)

        try write(small + Data(count: wide.count - small.count), dated: date)
        host.show("![a](a.png)\n\nfirst edit")
        host.settle(0.3)
        XCTAssertTrue(host.textView?.string.contains("first edit") == true)
        XCTAssertEqual(host.textView?.textStorage?.attachments.count, 0, "nothing said the file had changed")

        try write(small, dated: date.addingTimeInterval(60))
        host.show("![a](a.png)\n\nsecond edit")
        host.settle(0.3)
        XCTAssertEqual(host.textView?.textStorage?.attachments.count, 1, "a repaired file shows up")
    }

    /// An SVG has no pixel size of its own, but the pictures inside it do.
    @MainActor
    func testVectorImagesAreCheckedForTheirContents() throws {
        let folder = try makeTemporaryFolder()
        func svg(_ body: String, size: String = "width=\"40\" height=\"20\"", prolog: String = "") -> Data {
            Data("\(prolog)<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" \(size)>\(body)</svg>".utf8)
        }
        let small = ImageFixture.dataURI(ImageFixture.png.file(ImageFixture.small), "image/png")
        let wide = ImageFixture.dataURI(ImageFixture.png.file(ImageFixture.wide), "image/png")
        func picture(_ source: String) -> String { "<image width=\"9\" height=\"9\" href=\"\(source)\"/>" }
        let nested = ImageFixture.dataURI(svg(picture(small)), "image/svg+xml")
        let cases: [(name: String, file: Data, isShown: Bool)] = [
            ("plain", svg("<rect width=\"9\" height=\"9\"/>"), true),
            ("picture", svg(picture(small)), true),
            ("nested", svg(picture(nested)), true),
            ("wide-picture", svg(picture(wide)), false),
            ("xlink", svg("<image xlink:href=\"\(wide)\"/>"), false),
            ("nested-wide", svg(picture(ImageFixture.dataURI(svg(picture(wide)), "image/svg+xml"))), false),
            ("entity", svg(picture("&u;"), prolog: "<!DOCTYPE svg [<!ENTITY u \"\(wide)\">]>"), false),
            ("reference", svg(picture("&#100;" + wide.dropFirst())), false),
            ("undecodable", svg(picture("data:image/png;base64,@@@@")), false),
            // Drawn in full into a bitmap the size of the picture: 200 x 2,000,000 pixels.
            ("tall", svg("<rect width=\"9\" height=\"9\"/>", size: "width=\"100\" height=\"1000000\""), false),
        ]
        for image in cases {
            try image.file.write(to: folder.appendingPathComponent("\(image.name).svg"))
            let storage = previewStorage("![alt](\(image.name).svg)", baseURL: folder.appendingPathComponent("doc.md"), settle: 0.05)
            XCTAssertEqual(storage.attachments.count, image.isShown ? 1 : 0, image.name)
            XCTAssertEqual(storage.string.contains("[Image: alt]"), !image.isShown, image.name)
        }
    }

    // MARK: - Exports

    @MainActor
    func testExportsLeaveOutOversizedImages() throws {
        let folder = try makeTemporaryFolder()
        let doc = folder.appendingPathComponent("doc.md")
        let small = ImageFixture.png.file(ImageFixture.small), wide = ImageFixture.png.file(ImageFixture.wide)
        try small.write(to: folder.appendingPathComponent("small.png"))
        try wide.write(to: folder.appendingPathComponent("wide.png"))
        let markdown = """
        ![big](wide.png)

        inline ![big](wide.png) and ![big](\(ImageFixture.dataURI(wide, "image/png")))

        ![ok](small.png)

        inline ![ok](\(ImageFixture.dataURI(small, "image/png")))
        """
        // PDF and RTF are both made from this HTML.
        let html = ExportManager.shared.exportHTML(markdown, includeStyles: false, forAttributedString: true, baseURL: doc, mathImages: [:])
        XCTAssertEqual(count("alt=\"big\"", in: html), 0, html)
        XCTAssertEqual(count("alt=\"ok\"", in: html), 2, html)

        let word = ExportManager.shared.generateDocumentXML(markdown: markdown, baseURL: doc)
        XCTAssertEqual(count("<w:drawing>", in: word), 1)
        XCTAssertTrue(word.contains("[big]"), "the alt text stands in for it")
    }

    /// Word gets a PNG in place of a format it does not read, and that conversion decodes the file.
    @MainActor
    func testWordExportConvertsWithinTheLimits() throws {
        let folder = try makeTemporaryFolder()
        try ImageFixture.webp.file(ImageFixture.small).write(to: folder.appendingPathComponent("small.webp"))
        try ImageFixture.webp.file(ImageFixture.wide).write(to: folder.appendingPathComponent("wide.webp"))
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100000\" height=\"50000\"><rect width=\"9\" height=\"9\"/></svg>".utf8)
            .write(to: folder.appendingPathComponent("poster.svg"))
        let panel = AlertManager.shared.runSavePanel
        defer { AlertManager.shared.runSavePanel = panel }
        let output = folder.appendingPathComponent("out.docx")
        AlertManager.shared.runSavePanel = { _, completion in completion(output) }
        ExportManager.shared.exportToDOCX(content: "![a](small.webp)\n\n![b](wide.webp)\n\n![c](poster.svg)", fileName: "doc.md",
                                          baseURL: folder.appendingPathComponent("doc.md"))
        waitOnMain(20) { FileManager.default.fileExists(atPath: output.path) }

        let unpacked = folder.appendingPathComponent("unpacked")
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-q", output.path, "-d", unpacked.path]
        try unzip.run()
        unzip.waitUntilExit()
        let media = try FileManager.default.contentsOfDirectory(at: unpacked.appendingPathComponent("word/media"), includingPropertiesForKeys: nil)
        XCTAssertEqual(media.count, 2, "the two images that fit: \(media.map(\.lastPathComponent))")
        for file in media {
            let rep = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)))
            XCTAssertTrue(RenderBounds.acceptsBitmap(pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh), "\(rep.pixelsWide) x \(rep.pixelsHigh)")
        }
    }
}
