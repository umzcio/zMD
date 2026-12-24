import AppKit

/// Everything the preview loaded, or tried to load, for the document it is showing.
///
/// The preview used to look things up in shared caches and ask again for whatever was missing.
/// Those caches evict, so a document with more images, math or diagrams than they hold asked for
/// them, and rebuilt itself, for ever (security findings, 2026-12). This record evicts nothing:
/// it lives as long as the document is shown, asks for each thing once and remembers the outcome,
/// also when that was nothing.
@MainActor
final class PreviewResources {
    /// Something that is not there at once.
    enum Key: Hashable {
        case remote(URL)
        case mermaid(WebRenderer.Diagram)
        case math(WebRenderer.Math)
    }

    enum State {
        case loading
        case ready(NSImage)
        /// Failed, refused or over the budget. Final.
        case unavailable
    }

    /// Something a rendered element depends on besides its own text.
    enum Use {
        case load(Key, wasLoading: Bool)
        case file(URL, FileVersion)
        case missingFile(String)
    }

    /// Tells a changed file from the one that was read.
    struct FileVersion: Equatable {
        private let inode: UInt64
        private let size: Int64
        private let seconds: Int
        private let nanoseconds: Int

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            (inode, size) = (info.st_ino, info.st_size)
            (seconds, nanoseconds) = (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        }
    }

    private struct Load {
        var state = State.loading
        var bytes = 0
        var cancel: () -> Void = {}

        var isLoading: Bool { if case .loading = state { true } else { false } }
    }

    /// Memory that the images of each kind may hold on to. What arrives after that is not kept;
    /// the element shows its placeholder or its source.
    static let maxBytes = 256 * 1024 * 1024

    /// Called when something arrives that a rendered element is still waiting for.
    var onChange: (() -> Void)?

    private let documentURL: URL?
    private let sources = ImageSources.shared
    private var loads: [Key: Load] = [:]
    private var remainingBytes = (remote: maxBytes, mermaid: maxBytes, math: maxBytes)
    /// `image` is nil for a file that is not an image, or not one that may be shown.
    private var files: [URL: (version: FileVersion, image: NSImage?)] = [:]
    /// The key `state(of:)` is asking for right now.
    private var starting: Key?

    init(documentURL: URL?) {
        self.documentURL = documentURL
    }

    // MARK: - What a build uses

    private var elementUses: [Use] = []
    private var usedKeys = Set<Key>()
    private var usedFiles = Set<URL>()

    func beginElement() { elementUses = [] }

    /// What the element that was rendered since `beginElement` depends on.
    func endElement() -> [Use] {
        keep(elementUses)
        return elementUses
    }

    /// An element that was rendered earlier is still in the document.
    func keep(_ uses: [Use]) {
        for use in uses {
            switch use {
            case .load(let key, _): usedKeys.insert(key)
            case .file(let file, _): usedFiles.insert(file)
            case .missingFile: break
            }
        }
    }

    /// Lets go of what the finished build did not use, and stops loading it.
    func endBuild() {
        for (key, load) in loads where !usedKeys.contains(key) {
            load.cancel()
            charge(key, -load.bytes)
            loads[key] = nil
        }
        for file in files.keys where !usedFiles.contains(file) { files[file] = nil }
        usedKeys = []
        usedFiles = []
    }

    /// False when rendering the element again would come out differently.
    func areCurrent(_ uses: [Use]) -> Bool {
        uses.allSatisfy { use in
            switch use {
            case .load(let key, let wasLoading): !wasLoading || loads[key]?.isLoading == true
            case .file(let file, let version): FileVersion(file) == version
            case .missingFile(let path): MarkdownParser.resolveLocalImage(path, documentURL: documentURL) == nil
            }
        }
    }

    // MARK: - Loading

    /// How far `key` is. Asking for the first time starts loading it.
    func state(of key: Key) -> State {
        if loads[key] == nil { start(key) }
        let load = loads[key] ?? Load(state: .unavailable)
        elementUses.append(.load(key, wasLoading: load.isLoading))
        return load.state
    }

    /// The image at `path` as the document writes it. A file is read once until it changes,
    /// whatever came of it.
    func localImage(_ path: String) -> NSImage? {
        guard let file = MarkdownParser.resolveLocalImage(path, documentURL: documentURL), let version = FileVersion(file) else {
            elementUses.append(.missingFile(path))
            return nil
        }
        elementUses.append(.file(file, version))
        if let known = files[file], known.version == version { return known.image }
        let image = DocumentImage(contentsOf: file)?.makeImage()
        files[file] = (version, image)
        return image
    }

    /// Nothing that still arrives is wanted: the document was closed or replaced.
    func cancelAll() {
        onChange = nil
        let cancelled = loads.values
        loads = [:]
        cancelled.forEach { $0.cancel() }
    }

    private func start(_ key: Key) {
        let outer = starting
        starting = key
        defer { starting = outer }
        loads[key] = Load()
        let cancel = switch key {
        case .remote(let url): request(url, from: sources.remote, for: key)
        case .mermaid(let diagram): request(diagram, from: sources.mermaid, for: key)
        case .math(let math): request(math, from: sources.math, for: key)
        }
        if loads[key]?.isLoading == true { loads[key]?.cancel = cancel }
    }

    private func request<Item>(_ item: Item, from queue: ImageQueue<Item>, for key: Key) -> () -> Void {
        let request = queue.request(item) { [weak self] in self?.finish(key, $0) }
        return { queue.cancel(request) }
    }

    private func finish(_ key: Key, _ loaded: LoadedImage?) {
        guard loads[key]?.isLoading == true else { return }
        if let loaded, charge(key, loaded.bytes) {
            loads[key] = Load(state: .ready(loaded.image), bytes: loaded.bytes)
        } else {
            loads[key] = Load(state: .unavailable)
            // Its placeholder already says all there is to say.
            if !key.hasProgressText { return }
        }
        // Whoever is asking right now sees the outcome without a rebuild.
        if key != starting { onChange?() }
    }

    /// False, and nothing charged, when there is no room for `bytes` more.
    @discardableResult
    private func charge(_ key: Key, _ bytes: Int) -> Bool {
        let budget: WritableKeyPath<(remote: Int, mermaid: Int, math: Int), Int> = switch key {
        case .remote: \.remote
        case .mermaid: \.mermaid
        case .math: \.math
        }
        guard bytes <= remainingBytes[keyPath: budget] else { return false }
        remainingBytes[keyPath: budget] -= bytes
        return true
    }
}

private extension PreviewResources.Key {
    /// True when the element says that something is on its way, which has to go when nothing comes.
    var hasProgressText: Bool {
        switch self {
        case .remote: false
        case .mermaid: true
        case .math(let math): math.displayMode
        }
    }
}

/// When to rebuild the preview for things that arrived since the last time.
///
/// Shortly after the last arrival, so that things arriving together share a rebuild; within a
/// second, so that a steady stream does not put it off for ever; and never before the main thread
/// had four times as long for everything else as the last rebuild took. Whoever serves the images
/// decides when they arrive, and used to decide how often the preview was rebuilt with that
/// (security finding, 2026-12).
nonisolated struct RebuildPacer {
    static let quietTime: TimeInterval = 0.1
    static let longestWait: TimeInterval = 1
    static let restFactor: Double = 4

    private var firstArrival: TimeInterval?
    private var earliest: TimeInterval = 0

    /// Something arrived. Returns when to rebuild, unless more arrives before that.
    mutating func dueAfterLoad(at now: TimeInterval) -> TimeInterval {
        let first = firstArrival ?? now
        firstArrival = first
        return max(now, earliest, min(now + Self.quietTime, first + Self.longestWait))
    }

    /// A rebuild, for whatever reason, picked up everything that had arrived.
    mutating func rebuilt(from start: TimeInterval, to end: TimeInterval) {
        firstArrival = nil
        earliest = end + Self.restFactor * (end - start)
    }
}
