// Runs `mdfind` in the background with a hard time limit, so a slow or busy Spotlight index
// can never stall the model scan.

import Foundation
import VeloDiveShared

final class SpotlightSearch {
    private let query: String
    private let process = Process()
    private let pipe = Pipe()
    private let finished = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var output = Data()
    private var launched = false

    init(query: String) {
        self.query = query
    }

    /// Launches mdfind (~5 ms) and returns; results are collected on a background thread.
    func start() {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = ["-0", query]            // NUL-separated paths
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            launched = true
        } catch {
            Log.error("Spotlight search could not start: \(error.localizedDescription)", "speech")
            finished.signal()
            return
        }
        let reader = pipe.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async {
            let data = reader.readDataToEndOfFile()   // returns at EOF (exit or terminate)
            self.lock.lock(); self.output = data; self.lock.unlock()
            self.finished.signal()
        }
    }

    /// Paths found by `deadline` (a nowMillis() value). Past it, mdfind is stopped and
    /// whatever it printed so far is used.
    func results(deadline: Double) -> [String] {
        let remaining = max(0, deadline - nowMillis())
        if finished.wait(timeout: .now() + .milliseconds(Int(remaining))) == .timedOut {
            if launched, process.isRunning { process.terminate() }
            Log.info("Spotlight search hit its time limit; using the results so far", "speech")
            _ = finished.wait(timeout: .now() + .milliseconds(100))
        }
        lock.lock()
        let data = output
        lock.unlock()
        return data.split(separator: 0).compactMap { String(data: Data($0), encoding: .utf8) }
            .filter { !$0.isEmpty }
    }
}
