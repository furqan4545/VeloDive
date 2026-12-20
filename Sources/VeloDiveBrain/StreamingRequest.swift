// One streaming HTTP request, delivered line by line, with three timeouts:
//  - connect: the request body must be sent within `connect` seconds (refused = at once);
//  - first byte: the server must start answering within `firstByte` (covers a cold model load);
//  - idle: once streaming, no gap longer than `idle`.
// Uses URLSessionDataDelegate (no async/await, works on macOS 10.15). All state lives on one
// serial queue. `onComplete` runs exactly once, unless `cancel()` came first (then never).

import Foundation
import VeloDiveShared

final class StreamingRequest: NSObject, URLSessionDataDelegate, Cancellable {
    struct Timeouts {
        var connect: TimeInterval = 2
        var firstByte: TimeInterval = 60
        var idle: TimeInterval = 20
    }

    /// What the line handler wants next.
    enum LineAction {
        case proceed
        case finish                 // the stream said it is done; stop reading
        case fail(StreamFailure)
    }

    private let request: URLRequest
    private let timeouts: Timeouts
    /// Dropped once the request ends, so nothing they hold (a caller's handle, a screenshot in
    /// the body) outlives it through a cycle. Only touched on `queue`.
    private var onLine: ((String) -> LineAction)?
    private var onComplete: ((StreamFailure?) -> Void)?
    let queue: DispatchQueue
    private let opQueue: OperationQueue

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var buffer = ByteLineBuffer()
    private var status = 0
    private var errorBody = Data()
    private var completed = false
    private var connected = false
    private var gotBytes = false
    private var connectTimer: DispatchSourceTimer?
    private var firstByteTimer: DispatchSourceTimer?
    private var idleTimer: DispatchSourceTimer?
    private let cancelLock = NSLock()
    private var _cancelled = false

    init(request: URLRequest, timeouts: Timeouts, label: String,
         onLine: @escaping (String) -> LineAction,
         onComplete: @escaping (StreamFailure?) -> Void) {
        self.request = request
        self.timeouts = timeouts
        self.onLine = onLine
        self.onComplete = onComplete
        queue = DispatchQueue(label: "velodive.brain.stream.\(label)")
        opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 1
        opQueue.underlyingQueue = queue
        super.init()
    }

    var isCancelled: Bool {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return _cancelled
    }

    /// Online models (Claude, OpenAI): go through the system's proxy settings like any app on the
    /// internet. Local servers never do (Loopback.session).
    var internet = false

    func start() {
        // The session keeps a strong reference to its delegate (self) until invalidated,
        // which keeps this object alive while the request runs.
        let timeout = max(timeouts.firstByte, timeouts.idle) + 5
        let s = internet ? CloudHTTP.session(requestTimeout: timeout, delegate: self, queue: opQueue)
                         : Loopback.session(requestTimeout: timeout, delegate: self, queue: opQueue)
        session = s
        queue.async { [weak self] in
            guard let self = self, !self.isCancelled else { return }
            self.connectTimer = self.timer(self.timeouts.connect) { [weak self] in
                guard let self = self, !self.connected else { return }
                self.finish(.connectTimeout)
            }
            self.firstByteTimer = self.timer(self.timeouts.firstByte) { [weak self] in
                guard let self = self, !self.gotBytes else { return }
                self.finish(.firstByteTimeout(self.timeouts.firstByte))
            }
            let t = s.dataTask(with: self.request)
            self.task = t
            t.resume()
        }
    }

    /// Stops the request. onComplete will not be called after this.
    func cancel() {
        cancelLock.lock()
        let already = _cancelled
        _cancelled = true
        cancelLock.unlock()
        guard !already else { return }
        queue.async { self.teardown() }
    }

    // MARK: - Delegate (runs on `queue`)

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        markConnected()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        markConnected()
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        completionHandler(isCancelled ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !completed, !isCancelled else { return }
        markConnected()
        if !gotBytes {
            gotBytes = true
            firstByteTimer?.cancel(); firstByteTimer = nil
        }
        resetIdle()
        guard status == 200 else {
            if errorBody.count < 65_536 { errorBody.append(data) }
            return
        }
        guard let lines = buffer.append(data) else {
            finish(.transport("a reply line was too long"))
            return
        }
        for line in lines {
            if handle(line) == false { return }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !completed, !isCancelled else { teardown(); return }
        if let e = error as NSError? {
            if e.domain == NSURLErrorDomain {
                let refused: Set<Int> = [NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
                                         NSURLErrorNotConnectedToInternet]
                if refused.contains(e.code) || (e.code == NSURLErrorNetworkConnectionLost && !connected) {
                    finish(.cannotConnect); return
                }
                if e.code == NSURLErrorTimedOut {
                    finish(gotBytes ? .idleTimeout(timeouts.idle) : .firstByteTimeout(timeouts.firstByte)); return
                }
                if e.code == NSURLErrorCancelled { finish(.transport("cancelled")); return }
            }
            finish(.transport(e.localizedDescription))
            return
        }
        if status != 200 {
            finish(.http(status, errorBody))
            return
        }
        if let last = buffer.flush(), handle(last) == false { return }
        finish(nil)
    }

    // MARK: - Helpers

    /// Passes one line to the handler. Returns false when the request is now finished.
    private func handle(_ line: String) -> Bool {
        guard !completed, !isCancelled else { return false }
        switch onLine?(line) ?? .finish {
        case .proceed: return true
        case .finish: finish(nil); return false
        case .fail(let f): finish(f); return false
        }
    }

    private func markConnected() {
        guard !connected else { return }
        connected = true
        connectTimer?.cancel(); connectTimer = nil
    }

    private func resetIdle() {
        idleTimer?.cancel()
        idleTimer = timer(timeouts.idle) { [weak self] in
            guard let self = self else { return }
            self.finish(.idleTimeout(self.timeouts.idle))
        }
    }

    private func timer(_ seconds: TimeInterval, _ fire: @escaping () -> Void) -> DispatchSourceTimer {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + seconds)
        t.setEventHandler(handler: fire)
        t.resume()
        return t
    }

    /// Ends the request once: reports (unless cancelled) and releases everything.
    private func finish(_ failure: StreamFailure?) {
        guard !completed else { return }
        completed = true
        let report = !isCancelled
        let done = onComplete
        teardown()
        if report { done?(failure) }
    }

    private func teardown() {
        connectTimer?.cancel(); connectTimer = nil
        firstByteTimer?.cancel(); firstByteTimer = nil
        idleTimer?.cancel(); idleTimer = nil
        task?.cancel(); task = nil
        session?.invalidateAndCancel(); session = nil
        onLine = nil
        onComplete = nil
    }
}
