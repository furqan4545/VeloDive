// Streaming SHA-256 with CommonCrypto: memory stays flat for 500 MB model files, and the
// downloader hashes each chunk as it arrives (no second pass over the file).

import CommonCrypto
import Foundation

final class SHA256Stream {
    private var context = CC_SHA256_CTX()

    init() {
        CC_SHA256_Init(&context)
    }

    func update(_ bytes: UnsafeRawBufferPointer) {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return }
        CC_SHA256_Update(&context, base, CC_LONG(bytes.count))
    }

    func update(_ data: Data) {
        data.withUnsafeBytes { update($0) }
    }

    /// Lower-case hex digest. Call once.
    func finish() -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256_Final(&digest, &context)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Feeds the first `length` bytes of a file (1 MB reads). Returns the bytes read.
    @discardableResult
    func update(file path: String, length: Int64) -> Int64 {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        let chunk = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buffer.deallocate() }
        var total: Int64 = 0
        while total < length {
            let want = Int(min(Int64(chunk), length - total))
            let n = read(fd, buffer, want)
            if n <= 0 { break }
            update(UnsafeRawBufferPointer(start: buffer, count: n))
            total += Int64(n)
        }
        return total
    }
}
