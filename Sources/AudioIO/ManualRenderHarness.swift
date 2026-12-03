import AVFoundation

/// Hardware-free `AVAudioEngine` manual-rendering harness (requirements A6/A7):
/// an `AVAudioSourceNode` pulls from an `EpochPlayer` and fixed-size offline
/// render cycles replace the hardware clock.
///
/// Never touches `engine.inputNode` or `engine.outputNode`, so it runs on
/// headless CI runners (macos-15 without audio hardware) — the same path the
/// `prime-call-probe audio-spike flush` measurement uses.
public final class ManualRenderHarness {

    /// Offline rendering runs at the voice pipeline's target rate.
    public let sampleRate: Double = PCMCaptureTarget.sampleRate
    /// Frames per render cycle. 512 @ 24 kHz ≈ 21.3 ms — the flush latency
    /// budget of one render cycle (I3) is measured in units of this.
    public let cycleFrames: AVAudioFrameCount
    public private(set) var cyclesRendered: Int = 0

    private let engine = AVAudioEngine()
    private let player: EpochPlayer
    private let sourceFormat: AVAudioFormat
    private let renderBuffer: AVAudioPCMBuffer

    public enum HarnessError: Error {
        case renderingFailed(AVAudioEngineManualRenderingStatus)
    }

    public init(player: EpochPlayer, cycleFrames: AVAudioFrameCount = 512) throws {
        self.player = player
        self.cycleFrames = cycleFrames
        sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )!
        let source = AVAudioSourceNode(format: sourceFormat) { [player] _, _, frameCount, ioData in
            let buffers = UnsafeMutableAudioBufferListPointer(ioData)
            guard buffers.count == 1, let data = buffers[0].mData else {
                return kAudioUnitErr_InvalidParameter
            }
            let out = data.assumingMemoryBound(to: Float32.self)
            player.render(into: out, count: Int(frameCount))
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: sourceFormat)
        renderBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: cycleFrames)!
        try engine.enableManualRenderingMode(
            .offline, format: sourceFormat, maximumFrameCount: cycleFrames
        )
        engine.prepare()
        try engine.start()
    }

    /// Renders one cycle and returns the Float32 samples the source node
    /// emitted (length `cycleFrames`).
    @discardableResult
    public func renderCycle() throws -> [Float32] {
        let status = try engine.renderOffline(cycleFrames, to: renderBuffer)
        guard status == .success, renderBuffer.frameLength > 0 else {
            throw HarnessError.renderingFailed(status)
        }
        cyclesRendered += 1
        guard let data = renderBuffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: Int(renderBuffer.frameLength)))
    }

    /// Renders `cycles` cycles, returning concatenated output.
    @discardableResult
    public func renderCycles(_ cycles: Int) throws -> [Float32] {
        var out: [Float32] = []
        out.reserveCapacity(cycles * Int(cycleFrames))
        for _ in 0..<max(0, cycles) { out.append(contentsOf: try renderCycle()) }
        return out
    }

    public func stop() {
        engine.stop()
    }

    deinit {
        engine.stop()
    }
}
