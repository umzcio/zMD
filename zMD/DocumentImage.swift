import AppKit
import ImageIO

/// An image that a markdown document names, checked and ready to show or export.
///
/// The preview, PDF, RTF and DOCX use an image file or download only if this accepts it, so no
/// route decodes an image another one refused. The bytes that were checked are the bytes that are
/// used, except by the importer behind PDF and RTF: it takes a path and reads the file itself.
nonisolated struct DocumentImage: Sendable {
    let data: Data
    /// nil for a vector image.
    let raster: ImageLimits.Raster?
    /// Pixels per point stated by a name like `logo@2x.png`.
    private var scale: CGFloat?

    /// nil when `data` is not an image, or is one that must not be decoded.
    init?(_ data: Data) {
        self.data = data
        raster = ImageLimits.raster(in: data)
        guard raster != nil || Self.isAcceptableVector(data) else { return nil }
    }

    init?(contentsOf file: URL) {
        guard let data = try? RegularFile.read(file, maxBytes: MarkdownParser.maxLocalImageBytes) else { return nil }
        self.init(data)
        let name = file.deletingPathExtension().lastPathComponent.lowercased()
        if raster != nil { scale = name.hasSuffix("@2x") ? 2 : name.hasSuffix("@3x") ? 3 : nil }
    }

    /// A vector image takes its size in pixels from where it is drawn, but the pictures inside it
    /// have their own. Quartz decodes those of a PDF in strips, about 50 MB for one of 16,000 x
    /// 16,000 pixels, so only an SVG has to be looked into.
    private static func isAcceptableVector(_ data: Data) -> Bool {
        ImageLimits.isPDF(data) || SVGPictures.areAcceptable(in: data)
    }

    /// The image for AppKit to draw, or nil when it cannot read it after all.
    func makeImage() -> NSImage? {
        let image: NSImage?
        if raster != nil {
            // Same size and orientation as from `NSImage(data:)`, which holds the file twice.
            image = NSBitmapImageRep(data: data).map { rep in
                let image = NSImage(size: rep.size)
                image.addRepresentation(rep)
                return image
            }
        } else {
            image = NSImage(data: data)
        }
        guard let image, let rep = image.representations.first,
              image.size.width > 0, image.size.height > 0 else { return nil }
        if let scale, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            image.size = NSSize(width: CGFloat(rep.pixelsWide) / scale, height: CGFloat(rep.pixelsHigh) / scale)
        }
        return image
    }

    /// The image together with what it holds on to: the file, which is decoded when it is drawn.
    func loaded() -> LoadedImage? {
        makeImage().map { LoadedImage(image: $0, bytes: data.count) }
    }

    /// `size` scaled down to fit, or nil when the image must not be drawn that large: AppKit keeps
    /// a drawn vector image as a bitmap of its whole displayed size, whatever part is visible.
    static func displaySize(_ size: NSSize, maxWidth: CGFloat = .infinity, maxHeight: CGFloat = .infinity) -> NSSize? {
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, maxWidth / size.width, maxHeight / size.height)
        let fitted = NSSize(width: size.width * scale, height: size.height * scale)
        // Two pixels per point each way.
        return fitted.width * fitted.height * 4 <= CGFloat(ImageLimits.maxBitmapArea) ? fitted : nil
    }

    /// The first frame as a PNG, for a reader that does not know the format (Word).
    func pngData() -> Data? {
        let bitmap: CGImage?
        if let raster {
            // Asking for a "thumbnail" of full size also turns a photo upright.
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                           kCGImageSourceThumbnailMaxPixelSize: max(raster.pixelsWide, raster.pixelsHigh)] as [CFString: Any]
            bitmap = CGImageSourceCreateWithData(data as CFData, nil)
                .flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
        } else {
            bitmap = drawnVector()
        }
        return bitmap.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
    }

    /// Longest side of a vector image drawn for a document page, in pixels.
    private static let maxDrawnSide: CGFloat = 2_400

    private func drawnVector() -> CGImage? {
        guard let image = makeImage() else { return nil }
        let scale = min(2, Self.maxDrawnSide / max(image.size.width, image.size.height))
        let width = max(1, Int(image.size.width * scale)), height = max(1, Int(image.size.height * scale))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        return rep.cgImage
    }
}

/// The pictures embedded in an SVG as `data:` URIs. They are decoded at their full size when the
/// SVG is drawn, so together they get the limit of one bitmap.
///
/// The parser undoes entities and character references the way the system's SVG reader does, so a
/// picture cannot hide behind them, and both give up on the same malformed files.
private nonisolated final class SVGPictures: NSObject, XMLParserDelegate {
    /// How deep SVGs may embed each other.
    private static let maxDepth = 4

    private var root: String?
    private var remainingArea = ImageLimits.maxBitmapArea
    /// Embedded content that is not a raster image, to be read as an SVG. It waits for the current
    /// file to end: a parser cannot run inside another one's callback.
    private var embedded: [Data] = []

    /// False too when `data` is not an SVG.
    static func areAcceptable(in data: Data) -> Bool {
        let pictures = SVGPictures()
        var level = [data]
        for _ in 0..<maxDepth where !level.isEmpty {
            for file in level {
                let parser = XMLParser(data: file)
                parser.delegate = pictures
                pictures.root = nil
                guard parser.parse(), pictures.root == "svg" else { return false }
            }
            (level, pictures.embedded) = (pictures.embedded, [])
        }
        return level.isEmpty
    }

    private func localName(_ name: String) -> String {
        String(name[(name.lastIndex(of: ":").map(name.index(after:)) ?? name.startIndex)...]).lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        if root == nil { root = localName(elementName) }
        for (name, value) in attributes where localName(name) == "href" {
            let source = value.trimmingCharacters(in: .whitespacesAndNewlines)
            // Nothing but `data:` URIs is loaded.
            guard source.prefix(5).lowercased() == "data:" else { continue }
            guard let content = ImageLimits.dataURIContent(source) else { return parser.abortParsing() }
            if let raster = ImageLimits.raster(in: content) {
                remainingArea -= raster.pixelsWide * raster.pixelsHigh
                if remainingArea < 0 { return parser.abortParsing() }   // makes `parse()` return false
            } else {
                embedded.append(content)
            }
        }
    }
}
