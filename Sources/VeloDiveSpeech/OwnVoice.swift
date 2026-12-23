// Taking VeloDive's own voice out of what the microphone hears, so the person can talk over it (23 Dec 2026).
//
// Apple's voice processing does the same, but it changes the microphone's format for every app: the other two engines
// here stop and are rebuilt with each reply, and it takes 1.5 s to start. VeloDive knows what it is
// saying, so the plain microphone is enough: OwnVoice keeps what the speaker plays, by the clock, and EchoFilter learns
// how that sounds in this room and subtracts it. Measured on a MacBook's own speaker and microphone: VeloDive's voice
// goes from -30 dBFS to -40...-70, and a person's voice comes through as it was.

import AVFoundation
import Accelerate

/// What the speaker plays of VeloDive's voice: 16 kHz, numbered by the Mac's clock (16 numbers a millisecond).
final class OwnVoice {
    static let shared = OwnVoice()
    private let lock = NSLock()
    private var ring = [Float](repeating: 0, count: 16_000 * 4)
    private var end = 0
    private var converter: AVAudioConverter?     // the tap's thread only

    static func number(hostTime: UInt64) -> Int { return Int((AVAudioTime.seconds(forHostTime: hostTime) * 16_000).rounded()) }
    static func now() -> Int { return number(hostTime: mach_absolute_time()) }

    /// From the player's tap. `delay`: seconds until the speaker makes the sound (long on Bluetooth).
    func played(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime, delay: Double) {
        guard time.isHostTimeValid else { return }
        if converter == nil { converter = AudioRecorder.makeConverter(from: buffer.format) }
        guard let c = converter else { return }
        // 20 ms early, so that the microphone never hears it before it is here.
        add(AudioRecorder.convert(buffer, with: c), at: OwnVoice.number(hostTime: time.hostTime) + Int(delay * 16_000) - 320)
    }

    func add(_ samples: [Float], at number: Int) {
        guard !samples.isEmpty, samples.count < ring.count else { return }
        lock.lock(); defer { lock.unlock() }
        // One block follows the other: only a real gap moves the count.
        let start = abs(number - end) <= 80 ? end : number
        if start > end { for i in max(end, start - ring.count)..<start { ring[i % ring.count] = 0 } }
        for (i, v) in samples.enumerated() { ring[(start + i) % ring.count] = v }
        end = start + samples.count
    }

    /// What was playing then (silence where nothing was); nil when that isn't known yet.
    func playing(from number: Int, count: Int) -> [Float]? {
        lock.lock(); defer { lock.unlock() }
        guard end >= number + count else { return nil }
        return soFar(number, count)
    }

    func playingAsKnown(from number: Int, count: Int) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return soFar(number, count)
    }

    private func soFar(_ number: Int, _ count: Int) -> [Float] {
        return (number..<(number + count)).map { $0 < end && $0 >= end - ring.count && $0 >= 0 ? ring[$0 % ring.count] : 0 }
    }
}

/// An adaptive filter (partitioned, in the frequency domain): 192 ms of room, in blocks of 16 ms. One thread at a time.
final class EchoFilter {
    static let block = 256
    private static let n = 512, parts = 12
    private let fft = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))!
    private var wr = [Float](repeating: 0, count: n * parts), wi = [Float](repeating: 0, count: n * parts)    // the room
    private var xr = [Float](repeating: 0, count: n * parts), xi = [Float](repeating: 0, count: n * parts)    // what played
    private var power = [Float](repeating: 1e-3, count: n)
    private var last = [Float](repeating: 0, count: block)
    private var newest = 0
    private var active = 0          // blocks of this reply so far
    private var left: Float = 1     // while learning: the part of the sound that stays
    private var leak: Float = 0.1   // afterwards: what it usually leaves, as a part of what it takes out
    private var near = 0, talkRun = 0
    /// It knows the room. Before that nothing passes while VeloDive speaks: its voice and a person's can't be told apart.
    private(set) var ready = false
    /// The last block was kept back for that reason.
    private(set) var withheld = false

    deinit { vDSP_destroy_fftsetup(fft) }

    /// A new reply: the room stays known, the sound of the last one is gone.
    func begin() {
        for i in xr.indices { xr[i] = 0; xi[i] = 0 }
        for i in last.indices { last[i] = 0 }
        active = 0; near = 0; talkRun = 0; withheld = false
    }

    /// One block from the microphone and what was playing then: the microphone without it.
    func clean(_ mic: [Float], _ played: [Float]) -> [Float] {
        let n = EchoFilter.n, b = EchoFilter.block, parts = EchoFilter.parts
        newest = (newest + parts - 1) % parts
        var re = last + played, im = [Float](repeating: 0, count: n)
        last = played
        transform(&re, &im, FFTDirection(kFFTDirection_Forward))
        for k in 0..<n { xr[newest * n + k] = re[k]; xi[newest * n + k] = im[k] }

        var sum = [Float](repeating: 0, count: n), yr = sum, yi = sum
        for p in 0..<parts {
            let x = ((newest + p) % parts) * n, w = p * n
            for k in 0..<n {
                let ar = xr[x + k], ai = xi[x + k], br = wr[w + k], bi = wi[w + k]
                sum[k] += ar * ar + ai * ai
                yr[k] += ar * br - ai * bi
                yi[k] += ar * bi + ai * br
            }
        }
        for k in 0..<n { power[k] = 0.8 * power[k] + 0.2 * sum[k] }
        guard sum.reduce(0, +) / Float(n) >= 0.05 else { withheld = false; return mic }      // nothing is playing
        active += 1
        transform(&yr, &yi, FFTDirection(kFFTDirection_Inverse))
        var out = [Float](repeating: 0, count: b)
        for i in 0..<b { out[i] = mic[i] - yr[b + i] / Float(n) }

        let rest = level(out), taken = level((0..<b).map { yr[b + $0] / Float(n) }), heard = level(mic)
        var step: Float = 0.5, pass: Float = 0
        if !ready {
            if heard > 1e-6 { left = 0.95 * left + 0.05 * min(1.5, rest / heard) }
            if left < 0.15 { ready = true; leak = 0.1 }
        } else {
            let part = rest / (taken + 1e-9)
            leak = min(0.3, part < leak ? 0.9 * leak + 0.1 * part : leak * 1.004)
            // Far more is left than usual: somebody talks. (The first 0.4 s only line the two sounds up again.)
            let talk = active > 25 && part > 5 * leak && rest > 3e-5
            near = talk ? 12 : max(0, near - 1)
            talkRun = talk ? talkRun + 1 : max(0, talkRun - 1)
            if talk { step *= 0.02 }
            if talkRun > 400 { ready = false; left = 1; talkRun = 0 }       // not a person: the room or the speaker changed
            pass = near > 0 ? 1 : 0.1
        }

        withheld = !ready

        // Learn from what is left.
        var er = [Float](repeating: 0, count: b) + out, ei = [Float](repeating: 0, count: n)
        transform(&er, &ei, FFTDirection(kFFTDirection_Forward))
        for k in 0..<n { let s = step / (power[k] + 1e-2); er[k] *= s; ei[k] *= s }
        for p in 0..<parts {
            let x = ((newest + p) % parts) * n, w = p * n
            var gr = [Float](repeating: 0, count: n), gi = gr
            for k in 0..<n {
                let ar = xr[x + k], ai = xi[x + k]
                gr[k] = ar * er[k] + ai * ei[k]
                gi[k] = ar * ei[k] - ai * er[k]
            }
            transform(&gr, &gi, FFTDirection(kFFTDirection_Inverse))
            for k in 0..<n { gr[k] = k < b ? gr[k] / Float(n) : 0; gi[k] = 0 }
            transform(&gr, &gi, FFTDirection(kFFTDirection_Forward))
            for k in 0..<n { wr[w + k] += gr[k]; wi[w + k] += gi[k] }
        }
        return out.map { $0 * pass }
    }

    private func level(_ s: [Float]) -> Float { return s.reduce(0) { $0 + $1 * $1 } / Float(max(1, s.count)) }

    private func transform(_ re: inout [Float], _ im: inout [Float], _ direction: FFTDirection) {
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { i in
                var z = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zip(fft, &z, 1, 9, direction)
            }
        }
    }
}
