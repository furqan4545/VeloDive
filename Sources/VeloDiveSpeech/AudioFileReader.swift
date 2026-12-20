// Reads an audio file (WAV, AIFF, CAF, M4A, ...) into 16 kHz mono Float32 for the engines.
// Used by the CLI's `transcribe <wav>` and the app's say-file test hook.

import AVFoundation
import Foundation
import VeloDiveShared

enum AudioFileReader {
    static let maxSeconds = 600.0

    static func read16kMono(_ url: URL) throws -> [Float] {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw VeloDiveError("VeloDive couldn't open the audio file \(url.lastPathComponent): \(error.localizedDescription)")
        }
        let inFormat = file.processingFormat
        let frames = AVAudioFrameCount(min(Double(file.length), maxSeconds * inFormat.sampleRate))
        guard frames > 0 else { return [] }
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frames) else {
            throw VeloDiveError("The audio file \(url.lastPathComponent) is too big to read.")
        }
        try file.read(into: inBuffer, frameCount: frames)

        let out = AudioRecorder.outputFormat
        if inFormat.sampleRate == out.sampleRate, inFormat.channelCount == 1,
           inFormat.commonFormat == .pcmFormatFloat32, let ch = inBuffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: ch, count: Int(inBuffer.frameLength)))
        }
        guard let converter = AudioRecorder.makeConverter(from: inFormat) else {
            throw VeloDiveError("VeloDive can't convert \(url.lastPathComponent) to 16 kHz.")
        }
        let capacity = AVAudioFrameCount(Double(inBuffer.frameLength) * out.sampleRate / inFormat.sampleRate + 1024)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: out, frameCapacity: capacity) else { return [] }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: outBuffer, error: &error) { _, inputStatus in
            if fed {
                inputStatus.pointee = .endOfStream      // whole file: flush the resampler tail
                return nil
            }
            fed = true
            inputStatus.pointee = .haveData
            return inBuffer
        }
        if status == .error || error != nil {
            throw VeloDiveError("Converting \(url.lastPathComponent) failed: \(error?.localizedDescription ?? "unknown error")")
        }
        guard let ch = outBuffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: ch, count: Int(outBuffer.frameLength)))
    }
}
