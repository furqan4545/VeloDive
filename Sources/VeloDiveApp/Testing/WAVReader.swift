// Reads a WAV file into 16 kHz mono Float32 (for the --allow-cli say-file test channel).
// Handles PCM 16/24/32-bit and Float32, any channel count (first channel used) and any
// sample rate (linear resampling — fine for test clips).

import Foundation
import VeloDiveShared

enum WAVReader {
    static func read16kMono(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count > 44, String(data: data[0..<4], encoding: .ascii) == "RIFF",
              String(data: data[8..<12], encoding: .ascii) == "WAVE" else {
            throw VeloDiveError("Not a WAV file: \(url.lastPathComponent)")
        }
        var format = 0, channels = 0, rate = 0, bits = 0
        var pcm: Data?
        var offset = 12
        while offset + 8 <= data.count {
            let id = String(data: data[offset..<offset + 4], encoding: .ascii) ?? ""
            let size = Int(le32(data, offset + 4))
            let start = offset + 8
            let end = min(data.count, start + size)
            if id == "fmt " {
                format = Int(le16(data, start))
                channels = Int(le16(data, start + 2))
                rate = Int(le32(data, start + 4))
                bits = Int(le16(data, start + 14))
                if format == 0xFFFE, size >= 26 { format = Int(le16(data, start + 24)) }  // WAVE_FORMAT_EXTENSIBLE
            } else if id == "data" {
                pcm = data.subdata(in: start..<end)
            }
            offset = start + size + (size & 1)
        }
        guard let body = pcm, channels > 0, rate > 0, bits > 0 else { throw VeloDiveError("WAV file has no audio data") }
        let bytesPerSample = bits / 8
        let frameBytes = bytesPerSample * channels
        let frames = body.count / frameBytes
        var mono = [Float](repeating: 0, count: frames)
        body.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for i in 0..<frames {
                let p = i * frameBytes
                switch (format, bits) {
                case (1, 16): mono[i] = Float(Int16(bitPattern: UInt16(raw[p]) | UInt16(raw[p + 1]) << 8)) / 32768
                case (1, 24):
                    let v = Int32(raw[p]) | Int32(raw[p + 1]) << 8 | Int32(Int8(bitPattern: raw[p + 2])) << 16
                    mono[i] = Float(v) / 8_388_608
                case (1, 32):
                    let v = UInt32(raw[p]) | UInt32(raw[p + 1]) << 8 | UInt32(raw[p + 2]) << 16 | UInt32(raw[p + 3]) << 24
                    mono[i] = Float(Int32(bitPattern: v)) / 2_147_483_648
                case (3, 32):
                    let v = UInt32(raw[p]) | UInt32(raw[p + 1]) << 8 | UInt32(raw[p + 2]) << 16 | UInt32(raw[p + 3]) << 24
                    mono[i] = Float(bitPattern: v)
                default:
                    break
                }
            }
        }
        if format != 1 && format != 3 { throw VeloDiveError("Unsupported WAV format \(format)") }
        return rate == 16_000 ? mono : resample(mono, from: Double(rate), to: 16_000)
    }

    private static func resample(_ x: [Float], from: Double, to: Double) -> [Float] {
        guard !x.isEmpty else { return x }
        let n = Int(Double(x.count) * to / from)
        var out = [Float](repeating: 0, count: n)
        let step = from / to
        for i in 0..<n {
            let pos = Double(i) * step
            let j = Int(pos)
            let f = Float(pos - Double(j))
            let a = x[min(j, x.count - 1)], b = x[min(j + 1, x.count - 1)]
            out[i] = a + (b - a) * f
        }
        return out
    }

    private static func le16(_ d: Data, _ o: Int) -> UInt16 {
        UInt16(d[d.startIndex + o]) | UInt16(d[d.startIndex + o + 1]) << 8
    }
    private static func le32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(le16(d, o)) | UInt32(le16(d, o + 2)) << 16
    }
}
