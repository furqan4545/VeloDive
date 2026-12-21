// Small helpers the updater (Updater.swift) uses: running a block from the main run loop, running a
// command-line tool, stopping a transfer from another thread, and a menu item's VoiceOver help.

import AppKit

// MARK: - The main run loop

/// Runs work on the main thread from the run loop rather than the main dispatch queue.
///
/// The main dispatch queue runs one block at a time: while code runs inside a `DispatchQueue.main.async` block, no other
/// main-queue block (an `asyncAfter`, a URLSession callback delivered there) can run, however long a modal alert spins
/// the run loop. The updater's results may show an alert, so they arrive with `MainThread.async`.
enum MainThread {
    /// Runs `block` on the main thread on a later turn of the main run loop, in every common mode (so also while a menu
    /// or a modal alert runs the loop). The block isn't a main-queue block, so it may run a modal alert while the main
    /// queue keeps draining.
    static func async(_ block: @escaping () -> Void) {
        let main = CFRunLoopGetMain()
        CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue, block)
        CFRunLoopWakeUp(main)
    }
}

// MARK: - Command-line tools

struct ProcessResult {
    let status: Int32
    let stdout: String
    let stderr: String
}

enum ProcessRunner {
    /// Runs a tool to completion and captures its output. `onStdoutLine` sees stdout line by line as it arrives.
    @discardableResult
    static func run(_ tool: URL, _ args: [String], onStdoutLine: ((String) -> Void)? = nil) throws -> ProcessResult {
        let process = Process()
        process.executableURL = tool
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        var outData = Data(), errData = Data()
        var lineBuffer = Data()
        let lock = NSLock()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            lock.lock(); outData.append(chunk); lineBuffer.append(chunk)
            var lines: [String] = []
            while let nl = lineBuffer.firstIndex(of: 0x0A) {
                lines.append(String(decoding: lineBuffer[lineBuffer.startIndex..<nl], as: UTF8.self))
                lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
            }
            lock.unlock()
            if let onStdoutLine = onStdoutLine { lines.forEach(onStdoutLine) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            lock.lock(); errData.append(chunk); lock.unlock()
        }

        try process.run()
        process.waitUntilExit()
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        // Drain anything left after the handlers were removed.
        let restOut = outPipe.fileHandleForReading.readDataToEndOfFile()
        let restErr = errPipe.fileHandleForReading.readDataToEndOfFile()
        lock.lock(); outData.append(restOut); errData.append(restErr); lock.unlock()

        return ProcessResult(status: process.terminationStatus,
                             stdout: String(decoding: outData, as: UTF8.self),
                             stderr: String(decoding: errData, as: UTF8.self))
    }
}

// MARK: - Cancelling a transfer

/// Stops a transfer from another thread (the Cancel button of the update's download).
final class TransferCancellation {
    private let lock = NSLock()
    private var cancelled = false
    private var task: URLSessionTask?

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    /// The transfer to stop; false when it was canceled before it started (it is then not to be started).
    func attach(_ task: URLSessionTask) -> Bool {
        lock.lock(); defer { lock.unlock() }
        self.task = task
        return !cancelled
    }
}

// MARK: - Menu items

extension NSMenuItem {
    /// What the item does, for VoiceOver. Not a tooltip: over an open menu that covers its rows, and the pointer waits
    /// for it.
    var explanation: String? {
        get { accessibilityHelp() }
        set { setAccessibilityHelp(newValue) }
    }
}
