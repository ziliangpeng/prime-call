import Testing
import AVFoundation
@testable import AudioIO

/// Odd-format `AVAudioConverter` tests: arbitrary hardware / VoiceProcessingIO
/// input formats (Float32/Int16, interleaved or not, stereo/mono, 16–48 kHz)
/// must come out as 24 kHz mono Int16 (requirements A6, spike item 1).
/// Hardware-free: buffers are synthetic DC/sine data.
@Suite struct PCMConverterTests {

    private func makeFormat(
        _ common: AVAudioCommonFormat, rate: Double, channels: Int, interleaved: Bool
    ) -> AVAudioFormat {
        AVAudioFormat(
            commonFormat: common, sampleRate: rate, channels: AVAudioChannelCount(channels),
            interleaved: interleaved
        )!
    }

    /// Fills an interleaved Float32 buffer with per-channel DC values.
    private func dcInterleavedStereo(
        format: AVAudioFormat, frames: Int, left: Float32, right: Float32
    ) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let data = list[0].mData!.assumingMemoryBound(to: Float32.self)
        for f in 0..<frames {
            data[f * 2] = left
            data[f * 2 + 1] = right
        }
        return buffer
    }

    /// Fills a non-interleaved buffer with per-plane DC values.
    private func dcNonInterleaved(
        format: AVAudioFormat, frames: Int, values: [Float32]
    ) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        for (c, value) in values.enumerated() {
            let plane = buffer.floatChannelData![c]
            for f in 0..<frames { plane[f] = value }
        }
        return buffer
    }

    private func dcInt16Mono(format: AVAudioFormat, frames: Int, value: Int16) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        let plane = buffer.int16ChannelData![0]
        for f in 0..<frames { plane[f] = value }
        return buffer
    }

    /// Steady-state check on a DC-converted stream: skip the resampler
    /// priming ramps at both ends, then every sample must match.
    private func assertSteadyState(_ samples: [Int16], expected: Float32, tolerance: Int16 = 3) {
        #expect(samples.count > 200, "need enough samples for a steady-state window")
        let window = samples.dropFirst(100).dropLast(100)
        let target = Int16(expected * 32767.0)
        let worst = window.map { abs(Int($0) - Int(target)) }.max() ?? 999
        #expect(worst <= Int(tolerance),
                "steady-state deviation \(worst) exceeds \(tolerance) (target \(target))")
    }

    @Test func interleavedStereo48kFloat32MixesDownToMono() throws {
        let format = makeFormat(.pcmFormatFloat32, rate: 48_000, channels: 2, interleaved: true)
        guard let converter = PCMConverter(source: format) else {
            Issue.record("converter init failed"); return
        }
        // L = 0.5, R = 0.5 -> mono 0.5 -> Int16 ~16384.
        let input = dcInterleavedStereo(format: format, frames: 4800, left: 0.5, right: 0.5)
        var out = try converter.convert(input)
        // Without end-of-stream the resampler withholds its filter-delay tail.
        out += try converter.finish()
        #expect(abs(out.count - 2400) <= 48, "4800 frames @48 kHz -> ~2400 samples, got \(out.count)")
        assertSteadyState(out, expected: 0.5)
    }

    @Test func interleavedStereoCancellationYieldsSilence() throws {
        let format = makeFormat(.pcmFormatFloat32, rate: 48_000, channels: 2, interleaved: true)
        guard let converter = PCMConverter(source: format) else {
            Issue.record("converter init failed"); return
        }
        // L = 0.5, R = -0.5 -> mono 0.0 -> Int16 ~0.
        let input = dcInterleavedStereo(format: format, frames: 4800, left: 0.5, right: -0.5)
        let out = try converter.convert(input)
        assertSteadyState(out, expected: 0.0)
    }

    @Test func nonInterleavedStereo44k1Float32Resamples() throws {
        let format = makeFormat(.pcmFormatFloat32, rate: 44_100, channels: 2, interleaved: false)
        guard let converter = PCMConverter(source: format) else {
            Issue.record("converter init failed"); return
        }
        // L = 0.25, R = 0.75 -> mono 0.5. 44.1 kHz -> 24 kHz is a
        // non-integer ratio (gcd 60): the interesting resampling case.
        let input = dcNonInterleaved(format: format, frames: 4410, values: [0.25, 0.75])
        var out = try converter.convert(input)
        out += try converter.finish()
        #expect(abs(out.count - 2400) <= 72, "4410 frames @44.1 kHz -> ~2400 samples, got \(out.count)")
        assertSteadyState(out, expected: 0.5)
    }

    @Test func monoInt16At32kPassesValueThroughRateChange() throws {
        let format = makeFormat(.pcmFormatInt16, rate: 32_000, channels: 1, interleaved: false)
        guard let converter = PCMConverter(source: format) else {
            Issue.record("converter init failed"); return
        }
        // Int16 12000 -> float 0.366 -> 24 kHz Int16 ~12000 again.
        let input = dcInt16Mono(format: format, frames: 3200, value: 12000)
        let out = try converter.convert(input)
        #expect(abs(out.count - 2400) <= 48, "3200 frames @32 kHz -> ~2400 samples, got \(out.count)")
        assertSteadyState(out, expected: 12000.0 / 32768.0)
    }

    @Test func mono16kUpsamplesTo24k() throws {
        let format = makeFormat(.pcmFormatFloat32, rate: 16_000, channels: 1, interleaved: false)
        guard let converter = PCMConverter(source: format) else {
            Issue.record("converter init failed"); return
        }
        let input = dcNonInterleaved(format: format, frames: 1600, values: [-0.5])
        var out = try converter.convert(input)
        out += try converter.finish()
        #expect(abs(out.count - 2400) <= 72, "1600 frames @16 kHz -> ~2400 samples, got \(out.count)")
        assertSteadyState(out, expected: -0.5)
    }

    @Test func streamingInSmallChunksIsContinuous() throws {
        let format = makeFormat(.pcmFormatFloat32, rate: 48_000, channels: 1, interleaved: false)
        guard let converter = PCMConverter(source: format) else {
            Issue.record("converter init failed"); return
        }
        var out: [Int16] = []
        for _ in 0..<48 {
            let chunk = dcNonInterleaved(format: format, frames: 100, values: [0.25])
            out += try converter.convert(chunk)
        }
        out += try converter.finish()
        #expect(abs(out.count - 2400) <= 72, "48 x 100 frames -> ~2400 samples, got \(out.count)")
        assertSteadyState(out, expected: 0.25)
    }

    @Test func rejectsUnsupportedFormats() {
        // 32-bit Float64 does not exist; use Int32 which we do not support.
        let format = makeFormat(.pcmFormatInt32, rate: 48_000, channels: 1, interleaved: false)
        #expect(PCMConverter(source: format) == nil)
        let zeroRate = makeFormat(.pcmFormatFloat32, rate: 0, channels: 1, interleaved: false)
        #expect(PCMConverter(source: zeroRate) == nil)
    }

    @Test func targetFormatIs24kMonoInt16() {
        let format = PCMCaptureTarget.format()
        #expect(format.sampleRate == 24_000)
        #expect(format.channelCount == 1)
        #expect(format.commonFormat == .pcmFormatInt16)
    }
}
