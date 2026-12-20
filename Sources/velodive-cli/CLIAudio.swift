// Audio files for `transcribe` and `say-file`: read any format AVFoundation knows (WAV,
// AIFF, CAF, M4A, MP3, ...) as 16 kHz mono Float32, the format the speech engines take,
// and write 16 kHz mono 16-bit WAV files for the app's say-file path.

import Foundation
import AVFoundation
import VeloDiveShared

struct LoadedAudio {
    var samples: [Float]          // 16 kHz mono, -1...1
    var sourceRate: Double
    var sourceChannels: Int
    var seconds: Double { Double(samples.count) / AudioIO.rate }
}

enum AudioIO {
    static let rate: Double = 16_000

    /// The file's own sample rate and channel count, without decoding it.
    static func inspect(path: String) throws -> (rate: Double, channels: Int) {
        let file = try open(path)
        return (file.fileFormat.sampleRate, Int(file.fileFormat.channelCount))
    }

    /// Decodes the whole file and converts it to 16 kHz mono Float32 (channels mixed down).
    static func load16kMono(path: String) throws -> LoadedAudio {
        let file = try open(path)
        let inFormat = file.processingFormat   // Float32, deinterleaved, the file's rate
        let frames = AVAudioFrameCount(file.length)
        guard frames > 0 else { throw VeloDiveError("The audio file \(path) is empty.") }
        guard let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frames) else {
            throw VeloDiveError("Not enough memory to read \(path).")
        }
        try file.read(into: input)
        let channels = Int(inFormat.channelCount)

        if inFormat.sampleRate == rate {
            // Same rate: just average the channels.
            return LoadedAudio(samples: mixDown(input), sourceRate: rate, sourceChannels: channels)
        }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: target) else {
            throw VeloDiveError("Can't convert \(path) to 16 kHz.")
        }
        converter.downmix = true
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        var out: [Float] = []
        out.reserveCapacity(Int(Double(frames) * rate / inFormat.sampleRate) + 1024)
        var fed = false
        let chunk: AVAudioFrameCount = 16_384
        while true {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: chunk) else { break }
            var error: NSError?
            let status = converter.convert(to: buffer, error: &error) { _, inputStatus in
                if fed {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                fed = true
                inputStatus.pointee = .haveData
                return input
            }
            if let data = buffer.floatChannelData, buffer.frameLength > 0 {
                out.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
            }
            if status == .error {
                throw VeloDiveError("Can't convert \(path) to 16 kHz: \(error?.localizedDescription ?? "unknown error")")
            }
            if status == .endOfStream || (status == .inputRanDry && buffer.frameLength == 0) { break }
        }
        return LoadedAudio(samples: out, sourceRate: inFormat.sampleRate, sourceChannels: channels)
    }

    /// Writes 16 kHz mono 16-bit PCM WAV (the most widely readable form).
    static func writeWAV16k(_ samples: [Float], to url: URL) throws {
        var data = Data()
        let byteCount = UInt32(samples.count * 2)
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); u32(36 + byteCount)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(1)                      // PCM
        u16(1)                      // mono
        u32(UInt32(rate))           // sample rate
        u32(UInt32(rate) * 2)       // byte rate
        u16(2)                      // block align
        u16(16)                     // bits per sample
        data.append(contentsOf: Array("data".utf8)); u32(byteCount)
        data.reserveCapacity(data.count + samples.count * 2)
        for s in samples {
            let v = Int16(max(-1, min(1, s)) * 32767)
            u16(UInt16(bitPattern: v))
        }
        try data.write(to: url, options: .atomic)
    }

    // MARK: Private

    private static func open(_ path: String) throws -> AVAudioFile {
        guard FileManager.default.fileExists(atPath: path) else {
            throw VeloDiveError("No file at \(path).")
        }
        do {
            return try AVAudioFile(forReading: URL(fileURLWithPath: path))
        } catch {
            throw VeloDiveError("Can't read \(path) as audio (\(error.localizedDescription)).")
        }
    }

    private static func mixDown(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard let data = buffer.floatChannelData else { return [] }
        let n = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        if channels == 1 { return Array(UnsafeBufferPointer(start: data[0], count: n)) }
        var out = [Float](repeating: 0, count: n)
        for c in 0..<channels {
            let ch = data[c]
            for i in 0..<n { out[i] += ch[i] }
        }
        let scale = 1 / Float(channels)
        for i in 0..<n { out[i] *= scale }
        return out
    }
}
