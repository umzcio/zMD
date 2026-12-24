import Foundation

/// Downloads responses into memory, up to a size and a time limit.
///
/// `URLSession`'s convenience calls hold whatever a server sends, after undoing compression, and
/// their timeout is an idle timeout, so a server that keeps sending is never cut off. Used where
/// the other end is not trusted: images named by a document, and the release feed.
///
/// At most `maxConcurrent` transfers run at once, so the memory in use is bounded by
/// `maxConcurrent * maxBytes` however many URLs a document names.
nonisolated final class BoundedFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Response: Sendable {
        let data: Data
        /// The HTTP status, or nil for a response that is not HTTP.
        let status: Int?
    }

    enum Failure: Error, Equatable {
        /// The body, after decompression, is larger than the limit.
        case tooLarge
    }

    typealias Completion = @Sendable (Result<Response, any Error>) -> Void

    /// Its variables are guarded by the fetcher's lock.
    private final class Transfer: @unchecked Sendable {
        let request: URLRequest
        let completion: Completion
        var data = Data()
        var task: URLSessionTask?
        init(request: URLRequest, completion: @escaping Completion) {
            self.request = request
            self.completion = completion
        }
    }

    private let maxBytes: Int
    private let timeout: TimeInterval
    private let maxConcurrent: Int
    private let queue = DispatchQueue(label: "com.zmd.bounded-fetcher", qos: .utility)
    /// Guards everything below. `session` is set once in `init`.
    private let lock = NSLock()
    private var waiting: [Transfer] = []
    private var running: [Int: Transfer] = [:]
    private var session: URLSession!

    /// - Parameter timeout: the longest one whole transfer may take, from when it starts.
    init(maxBytes: Int, timeout: TimeInterval, maxConcurrent: Int = 1, configuration: URLSessionConfiguration = .default) {
        self.maxBytes = maxBytes
        self.timeout = timeout
        self.maxConcurrent = maxConcurrent
        super.init()
        let delegateQueue = OperationQueue()
        delegateQueue.underlyingQueue = queue
        delegateQueue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
    }

    /// `completion` runs exactly once, on a background queue. The returned closure gives up on
    /// the transfer; if it is called first, `completion` does not run at all.
    @discardableResult
    func fetch(_ request: URLRequest, completion: @escaping Completion) -> @Sendable () -> Void {
        let transfer = Transfer(request: request, completion: completion)
        lock.withLock { waiting.append(transfer) }
        startWaiting()
        return { [weak self] in self?.cancel(transfer) }
    }

    private func cancel(_ transfer: Transfer) {
        let task = lock.withLock { () -> URLSessionTask? in
            waiting.removeAll { $0 === transfer }
            guard let task = transfer.task, running.removeValue(forKey: task.taskIdentifier) != nil else { return nil }
            return task
        }
        guard let task else { return }
        task.cancel()
        startWaiting()
    }

    /// The session keeps this object alive until it is invalidated.
    func invalidate() {
        lock.withLock { waiting.removeAll() }
        session.invalidateAndCancel()
    }

    private func startWaiting() {
        lock.withLock {
            while running.count < maxConcurrent, !waiting.isEmpty {
                let transfer = waiting.removeFirst()
                let task = session.dataTask(with: transfer.request)
                transfer.task = task
                running[task.taskIdentifier] = transfer
                queue.asyncAfter(deadline: .now() + timeout) { [weak self, weak task] in
                    guard let task else { return }
                    self?.finish(task, .failure(URLError(.timedOut)))
                }
                task.resume()
            }
        }
    }

    /// Hands out the result of a transfer that is still running. A later event for it does nothing.
    private func finish(_ task: URLSessionTask, _ result: Result<Response, any Error>) {
        guard let transfer = lock.withLock({ running.removeValue(forKey: task.taskIdentifier) }) else { return }
        task.cancel()
        startWaiting()
        transfer.completion(result)
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard response.expectedContentLength <= Int64(maxBytes) else {
            completionHandler(.cancel)
            finish(dataTask, .failure(Failure.tooLarge))
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        // Counted after decompression, which is what ends up in memory.
        let isWithinLimit = lock.withLock { () -> Bool in
            guard let transfer = running[dataTask.taskIdentifier] else { return true }
            guard transfer.data.count + data.count <= maxBytes else { return false }
            transfer.data.append(data)
            return true
        }
        if !isWithinLimit { finish(dataTask, .failure(Failure.tooLarge)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            finish(task, .failure(error))
        } else {
            let data = lock.withLock { running[task.taskIdentifier]?.data ?? Data() }
            finish(task, .success(Response(data: data, status: (task.response as? HTTPURLResponse)?.statusCode)))
        }
    }
}
