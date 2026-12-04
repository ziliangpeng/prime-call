import AppKit

/// The local "got it" tick on push-to-talk release / speech end (issue #35):
/// a short synthesized tone played through `NSSound` — a tiny player of its
/// own that never touches `EpochPlayer`, the audio pipeline, or the Floor, so
/// it can never be gated, truncated, or blocked by agent playback state.
///
/// The tone is a fixed ~45 ms sine sweep with a fast decay, synthesized once
/// into an in-memory WAV (44.1 kHz mono PCM16) at first use.
///
/// `@MainActor`: the cached `NSSound` is mutable UI-adjacent state that is
/// only ever touched from the coordinator's main-actor tick path.
@MainActor
enum AckTickSound {
    /// The synthesized WAV body of the tick (exposed for tests).
    static let wavData: Data = synthesized()

    /// Plays the tick. Returns immediately; the sound plays asynchronously.
    static func play() {
        sound?.play()
    }

    private static let sound: NSSound? = NSSound(data: wavData)

    /// One 45 ms tone: 1.4 kHz sine, ~200 ms^-1 exponential decay, 0.3 peak
    /// amplitude, 44.1 kHz mono PCM16, wrapped in a minimal RIFF/WAVE header.
    private static func synthesized() -> Data {
        let sampleRate = 44_100
        let sampleCount = sampleRate * 45 / 1_000
        var samples = [Int16](repeating: 0, count: sampleCount)
        for index in 0..<sampleCount {
            let t = Double(index) / Double(sampleRate)
            let envelope = exp(-90 * t)
            let value = 0.3 * envelope * sin(2 * .pi * 1_400 * t)
            samples[index] = Int16(max(-1, min(1, value)) * 32_767)
        }
        var pcm = Data(capacity: sampleCount * 2)
        for sample in samples {
            pcm.append(contentsOf: [UInt8(truncatingIfNeeded: sample & 0xff), UInt8(truncatingIfNeeded: sample >> 8)])
        }
        return wavWrapped(pcm16: pcm, sampleRate: sampleRate)
    }

    /// A minimal RIFF/WAVE header for PCM16 mono at `sampleRate`, plus the PCM
    /// payload (the same shape the STT request builder produces).
    private static func wavWrapped(pcm16: Data, sampleRate: Int) -> Data {
        func littleEndian(_ value: UInt32) -> [UInt8] {
            [UInt8(value & 0xff), UInt8((value >> 8) & 0xff), UInt8((value >> 16) & 0xff), UInt8((value >> 24) & 0xff)]
        }
        func littleEndian16(_ value: UInt16) -> [UInt8] {
            [UInt8(value & 0xff), UInt8((value >> 8) & 0xff)]
        }
        let dataLength = UInt32(pcm16.count)
        var wav = Data()
        wav.append(Data("RIFF".utf8))
        wav.append(contentsOf: littleEndian(36 + dataLength))
        wav.append(Data("WAVE".utf8))
        wav.append(Data("fmt ".utf8))
        wav.append(contentsOf: littleEndian(16))
        wav.append(contentsOf: littleEndian16(1))
        wav.append(contentsOf: littleEndian16(1))
        wav.append(contentsOf: littleEndian(UInt32(sampleRate)))
        wav.append(contentsOf: littleEndian(UInt32(sampleRate * 2)))
        wav.append(contentsOf: littleEndian16(2))
        wav.append(contentsOf: littleEndian16(16))
        wav.append(Data("data".utf8))
        wav.append(contentsOf: littleEndian(dataLength))
        wav.append(pcm16)
        return wav
    }
}
