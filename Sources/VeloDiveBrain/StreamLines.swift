// Splits a byte stream into lines across network chunk boundaries (NDJSON and SSE are both
// line based). A UTF-8 character or a JSON object cut between two chunks waits for the rest.

import Foundation
import VeloDiveShared

struct ByteLineBuffer {
    private var pending = Data()
    /// Refuse to grow without bound if a server never sends a newline.
    var maxLineBytes = 8 * 1024 * 1024

    /// Adds bytes and returns every complete line (without "\n" or "\r\n").
    /// Returns nil if a single line grew past maxLineBytes.
    mutating func append(_ data: Data) -> [String]? {
        pending.append(data)
        var lines: [String] = []
        var start = pending.startIndex
        while let nl = pending[start...].firstIndex(of: 0x0A) {
            var end = nl
            if end > start, pending[end - 1] == 0x0D { end -= 1 }
            lines.append(String(decoding: pending[start..<end], as: UTF8.self))
            start = nl + 1
        }
        if start > pending.startIndex {
            pending = Data(pending[start...])   // re-base so indices start at 0 again
        }
        if pending.count > maxLineBytes { return nil }
        return lines
    }

    /// Whatever is left after the stream ended (a last line with no newline), then clears it.
    mutating func flush() -> String? {
        guard !pending.isEmpty else { return nil }
        let s = String(decoding: pending, as: UTF8.self)
        pending = Data()
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
