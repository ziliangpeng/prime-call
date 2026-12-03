import AVFoundation

/// Target capture format for the voice pipeline: 24 kHz mono Int16
/// (requirements A6).
public enum PCMCaptureTarget {
    public static let sampleRate: Double = 24_000

    public static func format() -> AVAudioFormat {
        // Force-unwrapping a constant, well-formed format description.
        AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )!
    }
}

/// Streaming converter from an arbitrary hardware / VoiceProcessingIO input
/// format to 24 kHz mono Int16 (requirements A6, spike item 1).
///
/// Multi-channel input (any interleaving) is mixed down to mono first, then a
/// single `AVAudioConverter` resamples to 24 kHz and converts to Int16. The
/// converter's filter state persists across `convert` calls, so feeding it in
/// chunks is safe; `finish` drains what is left at end of stream.
///
/// Supported source formats: Float32 or Int16, any channel count and sample
/// rate. Use one instance per input stream; instances are not thread-safe
/// (the input tap thread owns its converter).
public final class PCMConverter {

    public let sourceFormat: AVAudioFormat
    public let targetFormat: AVAudioFormat
    public let mixdownFormat: AVAudioFormat

    private let converter: AVAudioConverter
    private var monoScratch: AVAudioPCMBuffer
    private let mixScale: Float32

    public init?(source: AVAudioFormat) {
        guard source.sampleRate > 0, source.channelCount > 0,
              source.commonFormat == .pcmFormatFloat32 || source.commonFormat == .pcmFormatInt16
        else { return nil }
        guard let mono = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: source.sampleRate,
            channels: 1,
            interleaved: false
        ) else { return nil }
        sourceFormat = source
        targetFormat = PCMCaptureTarget.format()
        mixdownFormat = mono
        mixScale = 1 / Float32(source.channelCount)
        monoScratch = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 4096)!
        guard let converter = AVAudioConverter(from: mono, to: targetFormat) else { return nil }
        self.converter = converter
    }

    /// Converts one input chunk. Returns the Int16 samples that became
    /// available (may be empty while the resampler buffers input; a later
    /// chunk or `finish` returns them).
    public func convert(_ input: AVAudioPCMBuffer) throws -> [Int16] {
        mixDown(input)
        return try runConversion(endOfStream: false)
    }

    /// Signals end of stream and returns any resampler tail still buffered.
    public func finish() throws -> [Int16] {
        monoScratch.frameLength = 0
        return try runConversion(endOfStream: true)
    }

    // MARK: Internals

    private func runConversion(endOfStream: Bool) throws -> [Int16] {
        var out: [Int16] = []
        // Generous headroom: ratio + margin, so the converter rarely fills the
        // output buffer mid-stream. If it still fills, the loop drains the
        // converter's internally buffered remainder with an empty input block.
        let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
        let estimate = max(64, Int((Double(monoScratch.frameLength) * ratio).rounded(.up)) + 256)
        var attempts = 0
        while attempts < 8 {
            attempts += 1
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(estimate)
            ) else {
                throw ConversionError.bufferCreationFailed
            }
            var error: NSError?
            // Hand the scratch chunk over exactly once per convert call; the
            // converter buffers anything it cannot use yet internally.
            let supplier = ChunkSupplier(chunk: monoScratch, endOfStream: endOfStream)
            let status = converter.convert(to: buffer, error: &error) { _, inputStatus in
                supplier.take(inputStatus)
            }
            if supplier.consumed {
                // The chunk was handed over; do not hand it over again.
                monoScratch.frameLength = 0
            }
            switch status {
            case .haveData:
                let produced = Int(buffer.frameLength)
                out.append(contentsOf: int16Contents(of: buffer))
                if produced == 0 { return out }
                // Mid-stream with room left: nothing more to drain right now.
                // At end of stream (or with a full buffer) keep draining the
                // converter's internal resampler tail.
                if buffer.frameLength < buffer.frameCapacity && !endOfStream { return out }
            case .inputRanDry, .endOfStream:
                out.append(contentsOf: int16Contents(of: buffer))
                return out
            default:
                if let error { throw ConversionError.avFoundation(error) }
                throw ConversionError.unexpectedStatus
            }
        }
        return out
    }

    private func int16Contents(of buffer: AVAudioPCMBuffer) -> [Int16] {
        guard let channel = buffer.int16ChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    /// Mixes `input` down to mono Float32 in the scratch buffer at the source
    /// sample rate. Handles Float32/Int16, interleaved or not.
    private func mixDown(_ input: AVAudioPCMBuffer) {
        let frames = Int(input.frameLength)
        guard frames > 0 else {
            monoScratch.frameLength = 0
            return
        }
        if Int(monoScratch.frameCapacity) < frames {
            monoScratch = AVAudioPCMBuffer(
                pcmFormat: mixdownFormat, frameCapacity: AVAudioFrameCount(frames * 2)
            )!
        }
        monoScratch.frameLength = AVAudioFrameCount(frames)
        guard let dst = monoScratch.floatChannelData?[0] else { return }
        let channels = Int(input.format.channelCount)
        let interleaved = input.format.isInterleaved

        switch input.format.commonFormat {
        case .pcmFormatFloat32:
            if interleaved, let raw = audioBufferData(input, channel: 0) {
                let src = raw.assumingMemoryBound(to: Float32.self)
                let stride = channels
                for f in 0..<frames {
                    var acc: Float32 = 0
                    for c in 0..<channels { acc += src[f * stride + c] }
                    dst[f] = acc * mixScale
                }
            } else if let planes = input.floatChannelData {
                for f in 0..<frames {
                    var acc: Float32 = 0
                    for c in 0..<channels { acc += planes[c][f] }
                    dst[f] = acc * mixScale
                }
            }
        case .pcmFormatInt16:
            if interleaved, let raw = audioBufferData(input, channel: 0) {
                let src = raw.assumingMemoryBound(to: Int16.self)
                let stride = channels
                for f in 0..<frames {
                    var acc: Float32 = 0
                    for c in 0..<channels { acc += Float32(src[f * stride + c]) }
                    dst[f] = acc * mixScale * (1.0 / 32768.0)
                }
            } else if let planes = input.int16ChannelData {
                for f in 0..<frames {
                    var acc: Float32 = 0
                    for c in 0..<channels { acc += Float32(planes[c][f]) }
                    dst[f] = acc * mixScale * (1.0 / 32768.0)
                }
            }
        default:
            break // Rejected in init.
        }
    }

    private func audioBufferData(_ buffer: AVAudioPCMBuffer, channel: Int) -> UnsafeMutableRawPointer? {
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        guard channel < list.count else { return nil }
        return list[channel].mData
    }

    /// Hands a chunk to `AVAudioConverter` exactly once per convert call,
    /// following the input-block contract of setting `AVAudioConverterInputStatus`.
    /// The converter's input block is `@Sendable`; the block only runs
    /// synchronously on the calling thread, so a plain flag is safe.
    private final class ChunkSupplier: @unchecked Sendable {
        let chunk: AVAudioPCMBuffer
        let endOfStream: Bool
        private(set) var consumed = false

        init(chunk: AVAudioPCMBuffer, endOfStream: Bool) {
            self.chunk = chunk
            self.endOfStream = endOfStream
        }

        func take(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioPCMBuffer? {
            if consumed {
                status.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            consumed = true
            if chunk.frameLength > 0 {
                status.pointee = .haveData
                return chunk
            }
            status.pointee = endOfStream ? .endOfStream : .noDataNow
            return nil
        }
    }

    public enum ConversionError: Error {
        case bufferCreationFailed
        case avFoundation(NSError)
        case unexpectedStatus
    }
}
