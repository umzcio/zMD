import Foundation
import ImageIO

/// Which image files may be decoded: one rule for the preview, every export, email and Quick Look.
///
/// Decoding costs what a file declares, not what it weighs. A PNG of a few hundred kilobytes can
/// stand for a bitmap of gigabytes, and AppKit decodes it at full size, on the main thread, when
/// it draws it. So the size of every frame is read from the headers first, which decodes nothing,
/// and a file past these limits shows as its placeholder (security finding, 2026-12).
///
/// Foundation and ImageIO only: a member of the app, the Quick Look extension and the tests.
nonisolated enum ImageLimits {
    /// One bitmap, in pixels. A 2x snapshot of the largest math rect, or the largest Mermaid
    /// canvas, is about 4096 x 4096 pixels; this leaves room for a 3x display.
    static let maxBitmapDimension = 8192 + 2
    static let maxBitmapArea = 4096 * 4096 * 2
    /// Frames of an animation, and pages of any other container. ImageIO walks a TIFF from its
    /// start for every page, so reading the sizes of 5,000 pages took nine seconds.
    static let maxFrames = 5_000
    static let maxPages = 100

    static func acceptsBitmap(pixelsWide: Int, pixelsHigh: Int) -> Bool {
        guard pixelsWide > 0, pixelsHigh > 0,
              pixelsWide <= maxBitmapDimension, pixelsHigh <= maxBitmapDimension else { return false }
        return pixelsWide * pixelsHigh <= maxBitmapArea
    }

    /// An image whose every frame is within the limits.
    struct Raster: Equatable, Sendable {
        /// Uniform type identifier, from the bytes.
        let type: String
        /// Size of the first frame.
        let pixelsWide: Int
        let pixelsHigh: Int

        /// The MIME type, for the formats that email and raw HTML may show; nil for any other.
        var inlineMIMEType: String? {
            switch type {
            case "public.png": "image/png"
            case "public.jpeg", "public.mpo-image": "image/jpeg"
            case "com.compuserve.gif": "image/gif"
            case "org.webmproject.webp": "image/webp"
            case "com.microsoft.bmp": "image/bmp"
            case "public.tiff": "image/tiff"
            default: nil
            }
        }
    }

    private static let animatedTypes: Set<String> = [
        "com.compuserve.gif", "public.png", "org.webmproject.webp", "public.heics", "public.avis",
    ]

    /// The raster image in `data`; nil when there is none, or when a frame is past the limits or
    /// does not state its size. Vector formats (PDF, SVG) are nil too.
    static func raster(in data: Data) -> Raster? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(source) as String? else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 0, count <= (animatedTypes.contains(type) ? maxFrames : maxPages) else { return nil }
        var first: Raster?
        for index in 0..<count {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, options) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  acceptsBitmap(pixelsWide: width, pixelsHigh: height) else { return nil }
            if first == nil { first = Raster(type: type, pixelsWide: width, pixelsHigh: height) }
        }
        return first
    }

    static func isPDF(_ data: Data) -> Bool {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType) as String? == "com.adobe.pdf"
    }

    /// The bytes a `data:` URI stands for, or nil when it is not one or does not decode.
    static func dataURIContent(_ uri: String) -> Data? {
        let bytes = Array(uri.utf8)
        guard let comma = bytes.firstIndex(of: UInt8(ascii: ",")) else { return nil }
        let header = String(decoding: bytes[..<comma], as: UTF8.self).lowercased().filter { !$0.isWhitespace }
        guard header.hasPrefix("data:") else { return nil }
        var content = percentDecoded(bytes[(comma + 1)...])
        guard header.hasSuffix(";base64") else { return content }
        // White space does not count, and the padding is often left out.
        content.removeAll { $0 == 0x20 || (0x09...0x0D).contains($0) }
        while content.last == UInt8(ascii: "=") { content.removeLast() }
        content.append(contentsOf: repeatElement(UInt8(ascii: "="), count: (4 - content.count % 4) % 4))
        return Data(base64Encoded: content)
    }

    private static func percentDecoded(_ bytes: ArraySlice<UInt8>) -> Data {
        guard bytes.contains(UInt8(ascii: "%")) else { return Data(bytes) }
        var decoded = Data(capacity: bytes.count)
        var index = bytes.startIndex
        while index < bytes.endIndex {
            if bytes[index] == UInt8(ascii: "%"), index + 2 < bytes.endIndex,
               let high = hexValue(bytes[index + 1]), let low = hexValue(bytes[index + 2]) {
                decoded.append(high << 4 | low)
                index += 3
            } else {
                decoded.append(bytes[index])
                index += 1
            }
        }
        return decoded
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
