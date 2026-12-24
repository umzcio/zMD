import AppKit

/// An image and the memory it holds on to: its file, for one that is decoded when it is drawn.
struct LoadedImage {
    let image: NSImage
    let bytes: Int
}

/// Makes images for keys: downloads by URL, diagrams and math by their source.
///
/// A key is worked on once, however many callers ask for it while it waits or runs, and a key
/// that nobody wants any more leaves the queue. So the work never exceeds the distinct keys that
/// some open document still wants, and closing a document leaves nothing of its own behind
/// (security findings, 2026-12: every rebuild of the preview used to queue the same work again).
@MainActor
final class ImageQueue<Key: Hashable> {
    typealias Completion = @MainActor (LoadedImage?) -> Void

    /// One caller's wish for one key.
    final class Request {
        fileprivate let key: Key
        /// nil once the caller has cancelled.
        fileprivate var completion: Completion?

        fileprivate init(key: Key, completion: @escaping Completion) {
            self.key = key
            self.completion = completion
        }
    }

    private struct Job {
        let id: Int
        var requests: [Request]
        var isRunning = false
        var stop: (() -> Void)?
    }

    private let maxRunning: Int
    private let run: (Key, @escaping Completion) -> (() -> Void)?
    /// Saves work when a document is shown again. It drops what it likes, so nobody may take a
    /// missing entry for work that was never done: callers keep what they were given.
    private let cache = NSCache<CacheKey<Key>, CachedImage>()
    private var jobs: [Key: Job] = [:]
    /// In the order asked for. A key that was cancelled can still be in here.
    private var waiting: ArraySlice<Key> = []
    private var running = 0
    private var isStarting = false
    private var lastJobID = 0

    /// - Parameter run: does the work for one key and hands over the image, or nil, at once or
    ///   later. Returns what stops it, or nil if it has to run to its end.
    init(maxRunning: Int, countLimit: Int, byteLimit: Int, run: @escaping (Key, @escaping Completion) -> (() -> Void)?) {
        self.maxRunning = maxRunning
        self.run = run
        cache.countLimit = countLimit
        cache.totalCostLimit = byteLimit
    }

    /// Keys that somebody is waiting for.
    var wanted: Int { jobs.values.count { !$0.requests.isEmpty } }

    /// `completion` runs once, before this returns if the image is at hand, and never after
    /// `cancel`.
    func request(_ key: Key, completion: @escaping Completion) -> Request {
        let request = Request(key: key, completion: completion)
        if let known = cache.object(forKey: CacheKey(key)) {
            completion(known.loaded)
        } else if jobs[key] != nil {
            jobs[key]?.requests.append(request)
        } else {
            lastJobID += 1
            jobs[key] = Job(id: lastJobID, requests: [request])
            waiting.append(key)
            startWaiting()
        }
        return request
    }

    func cancel(_ request: Request) {
        request.completion = nil
        let key = request.key
        guard let index = jobs[key]?.requests.firstIndex(where: { $0 === request }) else { return }
        jobs[key]?.requests.remove(at: index)
        guard let job = jobs[key], job.requests.isEmpty else { return }
        if !job.isRunning {
            jobs[key] = nil
            if waiting.count > 2 * jobs.count { waiting.removeAll { jobs[$0]?.isRunning != false } }
        } else if let stop = job.stop {
            jobs[key] = nil
            running -= 1
            stop()
            startWaiting()
        }
    }

    private func startWaiting() {
        // Work that finishes at once calls back into this; the loop below carries on instead of
        // nesting one call per key.
        guard !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        while running < maxRunning, let key = waiting.popFirst() {
            guard let id = jobs[key]?.id, jobs[key]?.isRunning == false else { continue }
            jobs[key]?.isRunning = true
            running += 1
            let stop = run(key) { [weak self] in self?.finish(key, id: id, $0) }
            if jobs[key]?.id == id { jobs[key]?.stop = stop }
        }
    }

    private func finish(_ key: Key, id: Int, _ loaded: LoadedImage?) {
        // Not the job that was stopped, or that already reported.
        guard let job = jobs[key], job.id == id else { return }
        jobs[key] = nil
        running -= 1
        if let loaded {
            cache.setObject(CachedImage(loaded), forKey: CacheKey(key), cost: RenderBounds.byteCost(of: loaded.image))
        }
        job.requests.forEach { $0.completion?(loaded) }
        startWaiting()
    }
}

/// `NSCache` takes only objects.
private final class CachedImage {
    let loaded: LoadedImage
    init(_ loaded: LoadedImage) { self.loaded = loaded }
}

private nonisolated final class CacheKey<Key: Hashable>: NSObject {
    private let key: Key
    init(_ key: Key) { self.key = key }
    override var hash: Int { key.hashValue }
    override func isEqual(_ object: Any?) -> Bool { (object as? CacheKey)?.key == key }
}

// MARK: - Remote images

extension ImageQueue where Key == URL {
    /// Downloads of the images that documents name. Whoever runs the server is not trusted: the
    /// size, after decompression, and the time of a transfer are limited like the size of a local
    /// image, and `DocumentImage` refuses what must not be decoded (security finding, 2026-12).
    static func downloads(_ configuration: URLSessionConfiguration = .default) -> ImageQueue {
        let maxRunning = 6
        let fetcher = BoundedFetcher(maxBytes: MarkdownParser.maxLocalImageBytes, timeout: 60,
                                     maxConcurrent: maxRunning, configuration: configuration)
        return ImageQueue(maxRunning: maxRunning, countLimit: Cache.imageCountLimit, byteLimit: Cache.imageByteLimit) { url, done in
            fetcher.fetch(URLRequest(url: url)) { result in
                let checked = (try? result.get()).flatMap { DocumentImage($0.data) }
                Task { @MainActor in done(checked?.loaded()) }
            }
        }
    }
}

/// Where the preview gets the images that take a while. Tests put others in their place.
struct ImageSources {
    var remote: ImageQueue<URL>
    var mermaid: ImageQueue<WebRenderer.Diagram>
    var math: ImageQueue<WebRenderer.Math>

    static var shared = ImageSources(remote: .downloads(), mermaid: WebRenderer.shared.mermaid, math: WebRenderer.shared.math)
}
