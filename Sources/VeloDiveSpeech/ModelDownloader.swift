// Downloads a catalog model the user picked: streamed into "<file>.part" while SHA-256 is
// computed on the fly, then the exact size and hash are checked and the file is renamed into
// place, so a stopped or damaged download never looks installed. A ".part" left by a failed
// network transfer is resumed (HTTP Range) next time; an explicit cancel deletes it.
// Idea adapted from Freefall (MIT): src/freefall/audio/local_speech.py:240-309.

import Foundation
import VeloDiveShared

public final class ModelDownloader: ModelDownloading {
    private let destinationDir: URL?

    /// destinationDir nil = Paths.models (~/Library/Application Support/VeloDive/Models).
    /// Tests pass a scratch folder.
    public init(destinationDir: URL? = nil) {
        self.destinationDir = destinationDir
    }

    public func download(_ option: SpeechDownloadOption,
                         progress: @escaping (Double, Int64, Int64) -> Void,
                         completion: @escaping (Result<SpeechModelInfo, Error>) -> Void) -> Cancellable {
        let job = DownloadJob(option: option, directory: destinationDir ?? Paths.models,
                              progress: progress, completion: completion)
        job.start()
        return job
    }
}

/// One download. All state lives on `queue` (also the URLSession delegate queue);
/// progress and completion are delivered on main. After cancel() neither is called again.
final class DownloadJob: NSObject, URLSessionDataDelegate, Cancellable {
    private let option: SpeechDownloadOption
    private let directory: URL
    private let progress: (Double, Int64, Int64) -> Void
    private let completion: (Result<SpeechModelInfo, Error>) -> Void
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.name = "com.velodive.speech.download"
        return q
    }()
    private let cancelled = CancelToken()

    // queue only
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var fd: Int32 = -1
    private var hasher = SHA256Stream()
    private var received: Int64 = 0
    private var finished = false
    private var lastProgressAt = 0.0
    private var startedAt = 0.0

    private var finalURL: URL { directory.appendingPathComponent(option.fileName) }
    private var partURL: URL { directory.appendingPathComponent(option.fileName + ".part") }

    init(option: SpeechDownloadOption, directory: URL,
         progress: @escaping (Double, Int64, Int64) -> Void,
         completion: @escaping (Result<SpeechModelInfo, Error>) -> Void) {
        self.option = option
        self.directory = directory
        self.progress = progress
        self.completion = completion
    }

    func start() {
        queue.addOperation { self.begin() }
    }

    func cancel() {
        guard !cancelled.isCancelled else { return }
        cancelled.cancel()
        queue.addOperation {
            guard !self.finished else { return }
            self.finished = true
            self.task?.cancel()
            self.session?.invalidateAndCancel()
            self.closeFile()
            try? FileManager.default.removeItem(at: self.partURL)
            Log.info("download of \(self.option.fileName) cancelled", "speech")
        }
    }

    // MARK: - Steps (queue)

    private func begin() {
        guard !cancelled.isCancelled else { return }
        startedAt = nowMillis()
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return fail("VeloDive couldn't create its models folder (\(error.localizedDescription)).")
        }

        // Already there with the exact size: the hash was checked when it was written.
        if fileSize(finalURL.path) == option.sizeBytes {
            Log.info("\(option.fileName) is already downloaded", "speech")
            return succeed()
        }

        // Resume a .part from an earlier failed transfer (hash what is already there).
        let partSize = fileSize(partURL.path) ?? 0
        if partSize > 0 && partSize < option.sizeBytes {
            let hashed = hasher.update(file: partURL.path, length: partSize)
            if hashed == partSize {
                received = partSize
                Log.info("resuming \(option.fileName) at \(partSize / 1_000_000) MB", "speech")
            } else {
                hasher = SHA256Stream()
                try? fm.removeItem(at: partURL)
            }
        } else if partSize > 0 {
            try? fm.removeItem(at: partURL)
        }

        if let free = freeBytes(), free < option.sizeBytes - received + 20_000_000 {
            return fail("There isn't enough free disk space: \(option.name) needs \(mb(option.sizeBytes - received)) and only \(mb(free)) is free.")
        }

        fd = open(partURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else {
            return fail("VeloDive couldn't write to its models folder (\(String(cString: strerror(errno)))).")
        }

        var request = URLRequest(url: option.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        if received > 0 { request.setValue("bytes=\(received)-", forHTTPHeaderField: "Range") }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.waitsForConnectivity = false
        let s = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        session = s
        let t = s.dataTask(with: request)
        task = t
        t.resume()
        Log.info("downloading \(option.fileName) (\(mb(option.sizeBytes))) from \(option.url.host ?? "?")", "speech")
        reportProgress(force: true)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !finished, let http = response as? HTTPURLResponse else { return completionHandler(.cancel) }
        switch http.statusCode {
        case 206 where received > 0:
            completionHandler(.allow)
        case 200:
            if received > 0 {                         // the server ignored Range: start over
                Log.info("server restarted the download from the beginning", "speech")
                ftruncate(fd, 0)
                received = 0
                hasher = SHA256Stream()
            }
            completionHandler(.allow)
        case 416:
            // Range not satisfiable: the .part is already complete or bad. Start fresh next time.
            completionHandler(.cancel)
            try? FileManager.default.removeItem(at: partURL)
            fail("The download couldn't continue where it stopped. Try again.")
        default:
            completionHandler(.cancel)
            fail("The download server answered with error \(http.statusCode). Try again later.")
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !finished else { return }
        let ok = data.withUnsafeBytes { raw -> Bool in
            hasher.update(raw)
            return writeAll(raw)
        }
        guard ok else {
            task?.cancel()
            return fail("VeloDive couldn't save the download (\(String(cString: strerror(errno)))). Is the disk full?")
        }
        received += Int64(data.count)
        if received > option.sizeBytes {
            task?.cancel()
            try? FileManager.default.removeItem(at: partURL)
            return fail("The download is bigger than expected, so VeloDive stopped it. Try again later.")
        }
        reportProgress(force: false)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished else { return }
        closeFile()
        if let error = error {
            return fail(Self.networkMessage(error))        // .part kept: the next try resumes
        }
        guard received == option.sizeBytes else {
            if received > option.sizeBytes { try? FileManager.default.removeItem(at: partURL) }
            return fail("The download stopped early (\(mb(received)) of \(mb(option.sizeBytes))). Try again to continue.")
        }
        if let expected = option.sha256?.lowercased() {
            let got = hasher.finish()
            guard got == expected else {
                try? FileManager.default.removeItem(at: partURL)
                Log.error("\(option.fileName): sha256 \(got) != \(expected)", "speech")
                return fail("The downloaded file is damaged (its checksum doesn't match), so VeloDive deleted it. Try again.")
            }
        }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: finalURL.path) { try fm.removeItem(at: finalURL) }
            try fm.moveItem(at: partURL, to: finalURL)
        } catch {
            return fail("VeloDive couldn't put the model in place (\(error.localizedDescription)).")
        }
        Log.info(String(format: "downloaded and verified %@ in %.1f s", option.fileName, (nowMillis() - startedAt) / 1000), "speech")
        reportProgress(force: true)
        succeed()
    }

    // MARK: - Finish

    private func succeed() {
        finished = true
        session?.finishTasksAndInvalidate()
        let path = finalURL.path
        let info = SpeechModelScanner.describe(fileAt: path, source: "VeloDive") ?? fallbackInfo(path)
        DispatchQueue.main.async {
            guard !self.cancelled.isCancelled else { return }
            self.completion(.success(info))
        }
    }

    private func fail(_ message: String) {
        guard !finished else { return }
        finished = true
        closeFile()
        session?.invalidateAndCancel()
        Log.error("download of \(option.fileName) failed: \(message)", "speech")
        DispatchQueue.main.async {
            guard !self.cancelled.isCancelled else { return }
            self.completion(.failure(VeloDiveError(message)))
        }
    }

    /// Used only if the probe can't describe the file (e.g. the engine can't load here).
    private func fallbackInfo(_ path: String) -> SpeechModelInfo {
        let traits = ModelNaming.traits(text: option.fileName, probe: nil)
        return SpeechModelInfo(id: path, name: traits.name, family: option.family, path: path,
                               sizeBytes: option.sizeBytes, format: .gguf, source: "VeloDive",
                               runnable: TranscribeRuntime.isAvailable, note: nil, englishOnly: traits.englishOnly)
    }

    // MARK: - Helpers

    private func reportProgress(force: Bool) {
        let now = nowMillis()
        guard force || now - lastProgressAt >= 100 else { return }   // ~10 updates a second
        lastProgressAt = now
        let got = received, total = option.sizeBytes
        let fraction = total > 0 ? min(1, Double(got) / Double(total)) : 0
        DispatchQueue.main.async {
            guard !self.cancelled.isCancelled else { return }
            self.progress(fraction, got, total)
        }
    }

    private func writeAll(_ raw: UnsafeRawBufferPointer) -> Bool {
        guard fd >= 0, var p = raw.baseAddress else { return raw.count == 0 }
        var left = raw.count
        while left > 0 {
            let n = write(fd, p, left)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            left -= n
            p += n
        }
        return true
    }

    private func closeFile() {
        if fd >= 0 { close(fd); fd = -1 }
    }

    private func fileSize(_ path: String) -> Int64? {
        var st = stat()
        return stat(path, &st) == 0 ? Int64(st.st_size) : nil
    }

    private func freeBytes() -> Int64? {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private func mb(_ bytes: Int64) -> String {
        return String(format: "%.0f MB", Double(bytes) / 1_000_000)
    }

    private static func networkMessage(_ error: Error) -> String {
        guard let e = error as? URLError else { return "The download failed: \(error.localizedDescription)" }
        switch e.code {
        case .notConnectedToInternet, .networkConnectionLost:
            return "The download stopped because the Mac is offline. Connect to the internet and try again to continue."
        case .timedOut:
            return "The download timed out. Try again to continue where it stopped."
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            return "VeloDive couldn't reach Hugging Face. Check your internet connection and try again."
        default:
            return "The download failed: \(e.localizedDescription). Try again to continue."
        }
    }
}
