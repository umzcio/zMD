import ImageIO
import SwiftUI
import XCTest
@testable import zMD

/// Shared helpers for the regression tests.

/// A mutable value that crosses threads inside a test, written before the waiting side is released.
nonisolated final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

/// The path with every link on the way resolved.
nonisolated func realPath(_ url: URL) -> String {
    guard let resolved = realpath(url.path, nil) else { return "?" }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// Turns the main run loop until `condition` holds or `seconds` pass.
@MainActor
func waitOnMain(_ seconds: TimeInterval, until condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition(), Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}

// MARK: - Files

extension XCTestCase {
    /// A new folder that is removed when the test ends.
    nonisolated func makeTemporaryFolder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zmd-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    nonisolated func makeFIFO(at url: URL) throws {
        guard mkfifo(url.path, 0o644) == 0 else { throw XCTSkip("mkfifo failed (errno \(errno))") }
    }

    /// Opens the write end of a FIFO after `seconds`, so code that wrongly blocks on it fails its
    /// test instead of hanging the run.
    nonisolated func releaseBlockedReaders(of fifo: URL, after seconds: TimeInterval) -> DispatchWorkItem {
        let path = fifo.path
        let work = DispatchWorkItem {
            let fd = open(path, O_WRONLY | O_NONBLOCK)
            if fd >= 0 { close(fd) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: work)
        return work
    }
}

/// How many descriptors of this process are open on the item at `url`.
nonisolated func openDescriptorCount(at url: URL) -> Int {
    var wanted = stat()
    guard stat(url.path, &wanted) == 0 else { return 0 }
    return (0..<getdtablesize()).filter { fd in
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_ino == wanted.st_ino && info.st_dev == wanted.st_dev
    }.count
}

// MARK: - Image files

/// Small, valid image files in each format that email and raw HTML may show.
nonisolated enum ImageFixture: String, CaseIterable {
    case png, jpeg, gif, webp, bmp, tiff

    typealias Size = (width: Int, height: Int)
    static let small: Size = (3, 2)
    /// Over the limit for one side, yet at most 27 KB in every format.
    static let wide: Size = (9_000, 1)

    var mimeType: String { "image/\(rawValue)" }

    /// An image with one frame or page per size (WebP: one).
    func file(_ sizes: Size...) -> Data {
        let type: String
        switch self {
        case .png: type = "public.png"
        case .jpeg: type = "public.jpeg"
        case .gif: type = "com.compuserve.gif"
        case .bmp: type = "com.microsoft.bmp"
        case .tiff: type = "public.tiff"
        case .webp: return Self.webp(sizes[0])
        }
        return Self.encode(sizes, type: type)
    }

    /// A black image, or several, in any format ImageIO writes.
    static func encode(_ sizes: [Size], type: String) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type as CFString, sizes.count, nil)!
        for size in sizes {
            let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: size.width,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
            CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        }
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// ImageIO does not write WebP. This lossless file codes every pixel in no bits at all, so it is
    /// valid at any size: 14 bits each of width - 1 and height - 1 follow the signature byte.
    private static func webp(_ size: Size) -> Data {
        var data = Data(base64Encoded: "UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA==")!
        let bits = UInt32(size.width - 1) | UInt32(size.height - 1) << 14 | UInt32(data[24] >> 4) << 28
        data.replaceSubrange(21..<25, with: withUnsafeBytes(of: bits.littleEndian) { Data($0) })
        return data
    }

    /// A small PNG as a `data:` URI, for tests about the markup around an image.
    static let pixels = dataURI(png.file(small), "image/png")

    static func dataURI(_ data: Data, _ mimeType: String) -> String { "data:\(mimeType);base64,\(data.base64EncodedString())" }
}

/// An image that says it has this many pixels, without the memory for them.
@MainActor
func fakeBitmap(_ width: Int, _ height: Int) -> NSImage {
    let size = NSSize(width: width, height: height)
    let rep = NSCustomImageRep(size: size, flipped: false) { _ in true }
    (rep.pixelsWide, rep.pixelsHigh) = (width, height)
    let image = NSImage(size: size)
    image.addRepresentation(rep)
    return image
}

extension NSAttributedString {
    /// Every attachment, in order.
    nonisolated var attachments: [NSTextAttachment] {
        var found: [NSTextAttachment] = []
        enumerateAttribute(.attachment, in: NSRange(location: 0, length: length)) { value, _, _ in
            if let attachment = value as? NSTextAttachment { found.append(attachment) }
        }
        return found
    }
}

// MARK: - A server inside the process

/// Answers the requests of one `URLSessionConfiguration` without any network. Each instance has
/// its own host name, so tests running side by side do not see each other's requests.
nonisolated final class StubServer: @unchecked Sendable {
    enum Reply: Sendable {
        case respond(status: Int = 200, headers: [String: String] = [:], body: Data)
        /// A successful response whose body never ends. Nothing more is sent after 128 MiB, so code
        /// that fails to stop it runs into the time limit of its test and not out of memory.
        case stream(chunk: Data)
        /// Accepts the request and never answers.
        case silence
        case fail(URLError.Code)
    }

    private let host = "\(UUID().uuidString.lowercased()).test"
    private let reply: @Sendable (URL) -> Reply
    private let lock = NSLock()
    private var log: [URL] = []
    private var open = 0
    private var peak = 0
    private var ended = 0

    init(_ reply: @escaping @Sendable (URL) -> Reply) {
        self.reply = reply
        StubProtocol.register(self, host: host)
    }

    func url(_ path: String) -> URL { URL(string: "https://\(host)/\(path)")! }

    var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return configuration
    }

    /// Every URL requested so far, in order.
    var requests: [URL] { lock.withLock { log } }
    var peakConcurrency: Int { lock.withLock { peak } }
    /// Requests that were answered in full or given up.
    var finished: Int { lock.withLock { ended } }

    fileprivate func begin(_ url: URL) -> Reply {
        lock.withLock { log.append(url); open += 1; peak = max(peak, open) }
        return reply(url)
    }
    fileprivate func end() { lock.withLock { open -= 1; ended += 1 } }
}

private nonisolated final class StubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: StubServer] = [:]
    private var timer: Timer?
    private var server: StubServer?
    private var unsent = 128 << 20

    static func register(_ server: StubServer, host: String) { lock.withLock { servers[host] = server } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let server = Self.lock.withLock({ Self.servers[url.host ?? ""] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        self.server = server
        switch server.begin(url) {
        case .respond(let status, let headers, let body):
            startResponse(url, status, headers)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        case .stream(let chunk):
            startResponse(url, 200, [:])
            let timer = Timer(timeInterval: 0.002, repeats: true) { [weak self] _ in
                guard let self, self.unsent >= chunk.count else { return }
                self.unsent -= chunk.count
                self.client?.urlProtocol(self, didLoad: chunk)
            }
            self.timer = timer
            RunLoop.current.add(timer, forMode: .default)
        case .silence:
            break
        case .fail(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        }
    }

    private func startResponse(_ url: URL, _ status: Int, _ headers: [String: String]) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    override func stopLoading() {
        timer?.invalidate()
        server?.end()
        server = nil
    }
}

// MARK: - Hosting the real preview

/// The text storage of a real `MarkdownTextView`, built in a window that is never shown.
@MainActor
func previewStorage(_ markdown: String, baseURL: URL? = nil, allowsRemoteContent: Bool = true, settle: TimeInterval = 0.3) -> NSTextStorage {
    let host = PreviewHost(markdown, baseURL: baseURL, allowsRemoteContent: allowsRemoteContent)
    host.settle(settle)
    return host.textView?.textStorage ?? NSTextStorage()
}

@MainActor
final class PreviewHost {
    let window: NSWindow
    private let host: NSHostingView<AnyView>
    /// How often the text was replaced.
    private(set) var rebuilds = 0
    private var observer: (any NSObjectProtocol)?
    /// Another id, or another folder, is another document to the preview.
    var documentId = UUID()
    var baseURL: URL?
    private let allowsRemoteContent: Bool

    init(_ markdown: String, baseURL: URL? = nil, allowsRemoteContent: Bool = true) {
        self.baseURL = baseURL
        self.allowsRemoteContent = allowsRemoteContent
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        host = NSHostingView(rootView: AnyView(EmptyView()))
        window.contentView = host   // never ordered front
        show(markdown)
    }

    func show(_ markdown: String, zoom: CGFloat = 1) {
        let view = MarkdownTextView(
            content: markdown, baseURL: baseURL, directoryBookmark: nil, allowsRemoteContent: allowsRemoteContent, documentId: documentId,
            scrollToHeadingId: .constant(nil), searchText: "", currentMatchIndex: 0,
            fontStyle: .system, zoomLevel: zoom, initialScrollPosition: 0,
            onScrollPositionChanged: nil, onMatchCountChanged: nil, onScrollPercentChanged: nil, scrollToPercent: nil,
            isRegexSearch: false, isCaseSensitive: false, contentAlignment: .center, contentWidth: .medium,
            onToggleTask: nil)
        host.rootView = AnyView(view.frame(width: 700, height: 500))
        host.layoutSubtreeIfNeeded()
        guard observer == nil, let storage = textView?.textStorage else { return }
        rebuilds = storage.length > 0 ? 1 : 0
        observer = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuilds += 1 }
        }
    }

    /// Takes the preview off the window, as closing its document does.
    func close() {
        observer.map(NotificationCenter.default.removeObserver)
        host.rootView = AnyView(EmptyView())
        host.layoutSubtreeIfNeeded()
    }

    var storage: NSTextStorage { textView?.textStorage ?? NSTextStorage() }

    func settle(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        host.layoutSubtreeIfNeeded()
    }

    var textView: NSTextView? {
        func find(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView { return text }
            for sub in view.subviews { if let text = find(sub) { return text } }
            return nil
        }
        return find(host)
    }
}
