import Foundation
import Synchronization

import AudioIO
import CallCore
import VoiceProviders

// MARK: - Typed-speech / spoken-audio provider seams

/// A foreground voice that also accepts captured microphone audio as a
/// finalized spoken utterance (the F1 realtime and F2 HTTP providers conform).
public protocol AudioForegroundVoice: ForegroundVoiceProtocol {
    /// One captured spoken utterance (24 kHz mono PCM16).
    @discardableResult
    func sendUserAudio(_ pcm24k: Data) async throws -> UtteranceID
}

extension OpenAIRealtimeProvider: AudioForegroundVoice {}
extension F2HTTPVoiceProvider: AudioForegroundVoice {}

extension OpenAIRealtimeProvider: TypedSpeechForegroundVoice {}
extension F2HTTPVoiceProvider: TypedSpeechForegroundVoice {}



// MARK: - Base-URL normalization (OpenAI-compatible endpoints)

/// Normalizes the user-entered base URL for OpenAI-compatible HTTP endpoints.
/// Users may enter either an API base (`https://api.example.com/v1`) or a full
/// endpoint URL (`https://api.example.com/v1/chat/completions`); both must work.
public enum VoiceEndpointNormalization {
    static let chatCompletionsPath = "/chat/completions"
    static let transcriptionsPath = "/audio/transcriptions"
    static let speechPath = "/audio/speech"

    /// Trims whitespace and trailing slashes from the entered text.
    static func trimmedBase(_ text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    /// The normalized API base URL: trailing slashes trimmed and a trailing
    /// `/chat/completions` removed (so a full chat URL collapses back to the
    /// base the audio endpoints derive from). `nil` when the text is not a
    /// valid http(s)/ws(s) URL with a host.
    public static func apiBaseURL(from text: String) -> URL? {
        guard case .valid(let url) = SettingsStore.validateBaseURL(text) else { return nil }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.lowercased().hasSuffix(chatCompletionsPath) {
            path.removeLast(chatCompletionsPath.count)
        }
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path
        return components.url
    }

    /// The Chat Completions URL for the entered text: a full
    /// `/chat/completions` URL passes through unchanged; anything else gets
    /// `/chat/completions` appended to the normalized API base.
    public static func chatCompletionsURL(from text: String) -> URL? {
        url(from: text, appending: chatCompletionsPath)
    }

    /// The `/audio/transcriptions` (STT) URL derived from the entered text.
    public static func transcriptionsURL(from text: String) -> URL? {
        url(from: text, appending: transcriptionsPath)
    }

    /// The `/audio/speech` (TTS) URL derived from the entered text.
    public static func speechURL(from text: String) -> URL? {
        url(from: text, appending: speechPath)
    }

    private static func url(from text: String, appending path: String) -> URL? {
        guard let base = apiBaseURL(from: text) else { return nil }
        return url(base, appending: path)
    }

    static func url(_ base: URL, appending path: String) -> URL {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base
        }
        var basePath = components.path
        while basePath.hasSuffix("/") { basePath.removeLast() }
        components.path = basePath + path
        return components.url ?? base
    }
}

// MARK: - Resolved configuration

/// The effective voice configuration, resolved from `SettingsStore` (config
/// file → legacy defaults → environment, in that order). Carries no default
/// endpoint, model, or key: every value is user-supplied.
public struct ResolvedVoiceConfiguration: Sendable, Equatable {
    public let provider: SettingsProvider
    /// Normalized API base URL (trailing slashes and any `/chat/completions`
    /// suffix removed) that the HTTP endpoints derive from.
    public let apiBase: URL
    /// The F1 realtime endpoint: `https` maps to `wss` (and `http` to `ws`).
    public let realtimeEndpoint: URL
    public let model: String
    /// Effective F2 STT model (explicit `sttModel`, else `model`).
    public let sttModel: String
    /// Effective F2 TTS model (explicit `ttsModel`, else `model`).
    public let ttsModel: String
    /// API key from the config file / Keychain / environment; empty when none.
    public let apiKey: String
    /// TTS voice name for F1/F2; empty when unset.
    public let voice: String

    /// The Chat Completions endpoint in the shared T1/F2 shape.
    public var chatEndpoint: HTTPChatEndpoint {
        HTTPChatEndpoint(baseURL: apiBase, apiKey: apiKey, model: model)
    }

    /// Derived OpenAI-compatible endpoint URLs (F2).
    public var chatURL: URL { VoiceEndpointNormalization.url(apiBase, appending: VoiceEndpointNormalization.chatCompletionsPath) }
    public var transcriptionsURL: URL { VoiceEndpointNormalization.url(apiBase, appending: VoiceEndpointNormalization.transcriptionsPath) }
    public var speechURL: URL { VoiceEndpointNormalization.url(apiBase, appending: VoiceEndpointNormalization.speechPath) }
}

// MARK: - Resolution + provider factory

/// Resolves the effective voice configuration from settings and builds the
/// matching foreground provider (T1 typed, F1 realtime, F2 HTTP) plus the live
/// audio wiring — all values user-supplied, zero hardcoded endpoints (P5).
public enum VoiceRuntime {
    /// Resolves the configuration a Voice segment would run with, or `nil`
    /// when no usable base URL + model is configured anywhere (the UI then
    /// opens Settings instead of entering Voice Mode).
    @MainActor
    public static func resolve(settings: SettingsStore) -> ResolvedVoiceConfiguration? {
        // SettingsStore already merges config file → legacy defaults → env.
        let urlText = settings.baseURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = settings.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !urlText.isEmpty, !model.isEmpty else { return nil }
        guard case .valid = SettingsStore.validateBaseURL(urlText) else { return nil }
        guard let apiBase = VoiceEndpointNormalization.apiBaseURL(from: urlText) else { return nil }
        guard let realtimeEndpoint = Self.realtimeEndpoint(from: urlText) else { return nil }
        let stt = settings.sttModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let tts = settings.ttsModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return ResolvedVoiceConfiguration(
            provider: settings.provider,
            apiBase: apiBase,
            realtimeEndpoint: realtimeEndpoint,
            model: model,
            sttModel: stt.isEmpty ? model : stt,
            ttsModel: tts.isEmpty ? model : tts,
            apiKey: settings.apiKey() ?? "",
            voice: settings.voiceName
        )
    }

    /// Maps an http(s) base URL onto the websocket scheme realtime endpoints
    /// need (`https` → `wss`, `http` → `ws`); ws(s) URLs pass through.
    static func realtimeEndpoint(from text: String) -> URL? {
        guard let base = VoiceEndpointNormalization.apiBaseURL(from: text) else { return nil }
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return nil
        }
        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        default: break
        }
        return components.url
    }

    /// The out-of-band HTTP digester for T1/F2 (A3). `nil` when unconfigured;
    /// callers then fall back to the raw distilled text (I5: never drop).
    @MainActor
    public static func httpDigester(settings: SettingsStore) -> HTTPForegroundDigester? {
        guard let configuration = resolve(settings: settings) else { return nil }
        return HTTPForegroundDigester(endpoint: configuration.chatEndpoint)
    }

    /// Builds the foreground provider for one resolved configuration. No
    /// network is touched here: transports open only on `start`/first request.
    public static func makeForegroundProvider(
        configuration: ResolvedVoiceConfiguration,
        instructions: String,
        channel: ForegroundEventChannel,
        audio: VoiceAudioWiring?,
        debugLog: DebugLog? = nil
    ) throws -> any TypedSpeechForegroundVoice {
        switch configuration.provider {
        case .t1TextForeground:
            return TextForegroundProvider(
                configuration: TextForegroundProvider.Configuration(
                    endpoint: configuration.chatEndpoint,
                    instructions: instructions
                ),
                onEvent: { channel.send($0) },
                debugLog: debugLog
            )

        case .f1Realtime:
            var onAudioFrame: (@Sendable (RealtimeAudioFrame) -> Void)?
            if let audio {
                onAudioFrame = { frame in
                    audio.enqueue(
                        utteranceID: frame.utteranceID,
                        pcm: Self.pcm16Samples(frame.pcm16)
                    )
                }
            }
            return OpenAIRealtimeProvider(
                configuration: OpenAIRealtimeConfiguration(
                    endpoint: configuration.realtimeEndpoint,
                    apiKey: configuration.apiKey,
                    voice: configuration.voice,
                    model: configuration.model,
                    instructions: instructions
                ),
                onEvent: { channel.send($0) },
                onAudioFrame: onAudioFrame,
                debugLog: debugLog
            )

        case .f2HTTP:
            var onAudioDelta: (@Sendable (F2AudioDelta) -> Void)?
            var playedAudioMilliseconds: (@Sendable (UtteranceID) -> Double)?
            if let audio {
                onAudioDelta = { delta in
                    audio.enqueue(
                        utteranceID: delta.utteranceID,
                        pcm: Self.pcm16Samples(delta.pcm16)
                    )
                }
                // The heard-prefix trim (issue #35 part 2) asks for the exact
                // played position at truncate/cancel time; the wiring keeps
                // the last position of a flushed utterance.
                playedAudioMilliseconds = { utteranceID in
                    audio.playedMilliseconds(utteranceID: utteranceID)
                }
            }
            return F2HTTPVoiceProvider(
                configuration: F2HTTPConfiguration(
                    apiKey: configuration.apiKey,
                    stt: F2ServiceEndpoint(
                        baseURL: configuration.apiBase,
                        model: configuration.sttModel,
                        path: VoiceEndpointNormalization.transcriptionsPath
                    ),
                    chat: F2ServiceEndpoint(
                        baseURL: configuration.apiBase,
                        model: configuration.model,
                        path: VoiceEndpointNormalization.chatCompletionsPath
                    ),
                    tts: F2ServiceEndpoint(
                        baseURL: configuration.apiBase,
                        model: configuration.ttsModel,
                        path: VoiceEndpointNormalization.speechPath
                    ),
                    ttsVoice: configuration.voice,
                    instructions: instructions
                ),
                onEvent: { channel.send($0) },
                onAudioDelta: onAudioDelta,
                playedAudioMilliseconds: playedAudioMilliseconds,
                debugLog: debugLog
            )
        }
    }

    /// Decodes raw little-endian PCM16 bytes into samples for playback.
    static func pcm16Samples(_ data: Data) -> [Int16] {
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return [] }
        var samples = [Int16](repeating: 0, count: sampleCount)
        samples.withUnsafeMutableBytes { destination in
            data.copyBytes(
                to: destination.baseAddress!.assumingMemoryBound(to: UInt8.self),
                count: sampleCount * 2
            )
        }
        return samples
    }
}

// MARK: - Mic capture buffer

/// Bounded, lock-guarded buffer for captured microphone PCM. Filled on the
/// capture thread from the moment capture starts, collected on the main actor
/// when VAD reports `speechEnded` (hands-free) or when a push-to-talk hold
/// ends. The buffer is reset when a segment's capture starts (and when it
/// stops), NOT on speech onset: the onset event is processed asynchronously
/// and would clear already-captured audio — including the pre-onset lead-in an
/// STT front end wants.
///
/// Push-to-talk edges (issue #34): while the gate is closed, a rolling
/// pre-roll (the last ~300 ms) is kept and prepended when a hold begins, so
/// the first syllable pressed-then-spoken is not clipped — unless the caller
/// excludes it (agent audio was playing at press time; the pre-roll would
/// contain the agent's own voice). A hold that reaches the 60 s cap does NOT
/// drop the start: `onHoldCapReached` fires once, further frames are
/// discarded, and the coordinator ends the hold and submits the audio from
/// its start.
final class MicCaptureBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Int16] = []
    /// The rolling pre-roll kept while the gate is closed.
    private var preroll: [Int16] = []
    /// Whether captured frames are stored. Open by default (hands-free); in
    /// push-to-talk mode the coordinator closes it except while the key is
    /// held (and for the short tail after key-up), so speaker output and room
    /// noise are never captured.
    private var gateOpen = true
    /// True once the current hold hit the 60 s cap: further gate-open frames
    /// are discarded until the hold's audio is collected.
    private var capped = false
    /// Fired once when a hold's captured audio reaches `sampleLimit` (issue
    /// #34: the 60 s cap ends the hold; the start is never dropped).
    var onHoldCapReached: (@Sendable () -> Void)?

    /// Upper bound (60 s at 24 kHz): an unbounded mic must never grow memory
    /// without limit. A hold that fills it ends (cap callback) instead of
    /// dropping its start.
    private static let sampleLimit = 1_440_000
    /// Rolling pre-roll length while the gate is closed: ~300 ms at 24 kHz.
    static let prerollSamples = 7_200

    /// Clears the buffer (capture start/stop: a fresh segment begins, or the
    /// segment ended and no mic audio is retained).
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        samples.removeAll(keepingCapacity: true)
        preroll.removeAll(keepingCapacity: true)
        capped = false
    }

    /// Opens or closes the capture gate (any thread; lock-guarded). While
    /// closed, `append` only feeds the rolling pre-roll.
    func setCaptureGate(_ open: Bool) {
        lock.lock()
        defer { lock.unlock() }
        gateOpen = open
    }

    /// Begins a push-to-talk hold (issue #34): opens the capture gate and —
    /// atomically, so a release racing the press can never observe a
    /// half-armed hold — seeds the buffer with the rolling pre-roll, unless
    /// the caller excludes it. When the gate is already open (a quick
    /// re-press inside the previous hold's tail), captured audio simply
    /// continues: nothing is wiped and no pre-roll is re-applied.
    func beginHold(includePreroll: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if !gateOpen {
            samples = includePreroll ? preroll : []
            preroll = []
        }
        capped = false
        gateOpen = true
    }

    /// Appends one captured frame (capture thread). While the gate is closed,
    /// only the rolling pre-roll is kept; while a capped hold drains, frames
    /// are discarded.
    func append(_ frame: [Int16]) {
        let capHandler: (@Sendable () -> Void)? = lock.withLock {
            if gateOpen {
                guard !capped else { return nil }
                samples.append(contentsOf: frame)
                if samples.count >= Self.sampleLimit {
                    capped = true
                    return onHoldCapReached
                }
            } else {
                preroll.append(contentsOf: frame)
                if preroll.count > Self.prerollSamples {
                    preroll.removeFirst(preroll.count - Self.prerollSamples)
                }
            }
            return nil
        }
        // Outside the lock: the handler hops to the coordinator and never
        // re-enters this buffer synchronously.
        capHandler?()
    }

    /// Takes the buffered PCM as raw little-endian bytes and clears the buffer
    /// (the pre-roll keeps rolling for the next hold).
    func collect() -> Data {
        lock.lock()
        defer { lock.unlock() }
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        samples.removeAll(keepingCapacity: true)
        capped = false
        return data
    }

    /// Samples held for the current hold (excludes the pre-roll).
    var sampleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return samples.count
    }

    /// Samples currently held in the rolling pre-roll (diagnostics, tests).
    var prerollSampleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return preroll.count
    }
}

// MARK: - Audio wiring

/// The live audio loop handed to `VoiceModeController`: one `AudioPipeline`
/// (mic capture + epoch-gated playback) plus the mic buffer the capture sink
/// fills (issue #34: the per-utterance playback FIFO).
///
/// Playback path: providers only ever APPEND complete frames to a
/// lock-guarded per-utterance FIFO (`enqueue`), however long the utterance
/// is — the `EpochPlayer` ring holds just 2.73 s, so pushing a full TTS body
/// straight into it would silently drop everything past the ring (review
/// P0-1). A single feeder task is the ONLY caller of `pipeline.enqueue`
/// (and therefore of `EpochPlayer.push`): woken by every append, epoch open
/// and end-of-stream — it never polls while idle — it tops the ring up as
/// render space frees, and forwards `endUtterance` to the player only once
/// the FIFO is empty and the provider ended the stream, so
/// `.playbackDrained` (I4) fires only after the last sample actually
/// rendered. The render callback itself never touches the FIFO lock.
///
/// Append, epoch open, truncate, and "ended" all mutate the FIFO under the
/// same lock, so frames can never be reordered or stranded across the
/// epoch-open race; a rejected or truncated id is dropped and ignored from
/// then on until it is freshly granted again.
open class VoiceAudioWiring: @unchecked Sendable {
    public let pipeline: AudioPipeline
    let micBuffer: MicCaptureBuffer

    /// The per-utterance playback FIFO (issue #34). All mutation happens
    /// under `fifo`'s lock.
    private struct PlaybackFIFO: Sendable {
        /// The utterance the FIFO currently belongs to; `nil` when empty and
        /// unclaimed.
        var utteranceID: UtteranceID?
        var samples: [Int16] = []
        /// Consumed prefix of `samples` (the feeder advances this; compaction
        /// removes it) — avoids an O(n) shift on every top-up.
        var head = 0
        /// The provider ended the stream for `utteranceID`.
        var ended = false
        /// Bumped on every clear/claim, so a feeder pass aborted by a
        /// concurrent truncate can detect that its snapshot is stale.
        var generation = 0
        /// Upper bound (60 s at 24 kHz): the FIFO lives for one utterance
        /// and never grows without limit. Overflow drops the utterance's
        /// unplayed tail (a truncated playback, never a crash).
        static let sampleLimit = 1_440_000
    }

    private let fifo = Mutex(PlaybackFIFO())
    /// Ids the Floor owner dropped (`dropPlayback`): their frames are ignored
    /// until a fresh `setPlaybackEpoch` re-arms them (issue #34).
    private let dropped = Mutex<[UtteranceID]>([])
    /// Ids whose FIFO overflowed (their unplayed tail was dropped, issue #34):
    /// the coordinator consumes the mark and reports the playback as
    /// truncated instead of delivered (I4).
    private let overflowedIDs = Mutex<[UtteranceID]>([])
    /// Last played position of flushed/dropped utterances, snapshotted before
    /// the flush clears the epoch (issue #35 part 2: the heard-prefix trim
    /// asks for the played position AT truncate time, after the barge-in
    /// flush already ran). Evicted in insertion order (PR #41 review nit 6:
    /// the oldest snapshot goes, not the lexicographically smallest id).
    private let lastPlayed = Mutex<(positions: [UtteranceID: Double], order: [UtteranceID])>(([:], []))
    private static let lastPlayedLimit = 64
    private static let droppedLimit = 64

    /// Serializes feeder passes so exactly one pusher moves FIFO samples into
    /// the ring at a time (SPSC discipline on `EpochPlayer.push`).
    private let feederGate = NSLock()
    private nonisolated(unsafe) var feederTask: Task<Void, Never>?
    /// Wakes the feeder: fired on enqueue / endUtterance / epoch open. The
    /// feeder otherwise sleeps — an idle wiring must never poll (issue #34 CI:
    /// constant 10 ms ticks across every live wiring starved the cooperative
    /// pool and stretched unrelated timeout tests on small runners).
    private let feederWake: AsyncStream<Void>.Continuation
    /// Retry cadence while the FIFO holds samples the ring cannot fit yet.
    private static let feederInterval: Duration = .milliseconds(10)
    /// Largest chunk the feeder copies per pass (one ring capacity is enough:
    /// the ring cannot accept more between renders).
    private static let feederChunkSamples = 65_536

    init(pipeline: AudioPipeline, micBuffer: MicCaptureBuffer) {
        self.pipeline = pipeline
        self.micBuffer = micBuffer
        let (stream, continuation) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        feederWake = continuation
        startFeeder(stream)
    }

    deinit {
        feederTask?.cancel()
        feederWake.finish()
    }

    /// The live wiring: hardware `AVAudioEngine` pipeline; `nil` only if the
    /// engine cannot be created at all.
    public static func makeLive() -> VoiceAudioWiring? {
        let micBuffer = MicCaptureBuffer()
        guard let pipeline = try? AudioPipeline(onCapturedFrame: { micBuffer.append($0) }) else {
            return nil
        }
        return VoiceAudioWiring(pipeline: pipeline, micBuffer: micBuffer)
    }

    /// The offline wiring for deterministic tests (manual rendering, no
    /// hardware, no microphone permission).
    public static func makeOffline() throws -> VoiceAudioWiring {
        let micBuffer = MicCaptureBuffer()
        let pipeline = try AudioPipeline(
            config: AudioPipeline.Config(mode: .offline),
            onCapturedFrame: { micBuffer.append($0) }
        )
        return VoiceAudioWiring(pipeline: pipeline, micBuffer: micBuffer)
    }

    // MARK: Playback producer side (called from the provider)

    /// Appends playback PCM16 for `utteranceID` to the per-utterance FIFO
    /// (issue #34). Returns the number of samples appended by this call
    /// (`pcm.count`); 0 for a dropped (truncated/rejected) id or when the
    /// body overflowed the FIFO bound. The feeder moves the samples into the
    /// player ring as render space frees — providers never push the ring
    /// directly.
    @discardableResult
    public func enqueue(utteranceID: UtteranceID, pcm: [Int16]) -> Int {
        guard !pcm.isEmpty else { return 0 }
        if dropped.withLock({ $0.contains(utteranceID) }) { return 0 }
        var wakeFeederOnUnlock = false
        var overflowed = false
        let accepted = fifo.withLock { state -> Int in
            if state.utteranceID != utteranceID {
                // A new utterance's frames replace any stale buffered ones
                // (the previous id will never open an epoch again).
                state.utteranceID = utteranceID
                state.samples = []
                state.head = 0
                state.ended = false
                state.generation &+= 1
            }
            state.samples.append(contentsOf: pcm)
            if state.samples.count - state.head > PlaybackFIFO.sampleLimit {
                // Overflow: drop the unplayed tail and end the stream. The
                // drain that follows must never count as a full delivery
                // (issue #34, I4): the id is marked so the coordinator
                // translates its playbackDrained into a truncated marker.
                state.samples.removeAll()
                state.head = 0
                state.ended = true
                wakeFeederOnUnlock = true
                overflowed = true
                return 0
            }
            wakeFeederOnUnlock = true
            return pcm.count
        }
        if overflowed {
            // The utterance is dead from here (its tail was dropped): late
            // frames are ignored like a truncated id's, and the coordinator
            // consumes the overflow mark when the drain reports.
            dropped.withLock { ids in
                if !ids.contains(utteranceID) {
                    ids.append(utteranceID)
                    if ids.count > Self.droppedLimit {
                        ids.removeFirst(ids.count - Self.droppedLimit)
                    }
                }
            }
            overflowedIDs.withLock { ids in
                if !ids.contains(utteranceID) {
                    ids.append(utteranceID)
                    if ids.count > Self.droppedLimit {
                        ids.removeFirst(ids.count - Self.droppedLimit)
                    }
                }
            }
        }
        // The feeder owns no poll loop: every append wakes it.
        if wakeFeederOnUnlock { wakeFeeder() }
        return accepted
    }

    /// The number of samples currently held in the playback FIFO
    /// (diagnostics and tests: the FIFO must never outlive its utterance).
    var fifoSampleCount: Int {
        fifo.withLock { $0.samples.count - $0.head }
    }

    /// Consumes the overflow mark of `utteranceID` (issue #34): true exactly
    /// once when the utterance's FIFO overflowed and its unplayed tail was
    /// dropped — the drain that follows must be reported as a truncation,
    /// never a full delivery (I4).
    func consumeOverflow(utteranceID: UtteranceID) -> Bool {
        overflowedIDs.withLock { ids in
            guard let index = ids.firstIndex(of: utteranceID) else { return false }
            ids.remove(at: index)
            return true
        }
    }

    /// The utterance the playback FIFO currently belongs to.
    var fifoUtteranceID: UtteranceID? {
        fifo.withLock { $0.utteranceID }
    }

    // MARK: Control plane (called from the coordinator)

    /// Opens the Floor epoch for `utteranceID` and claims the FIFO for it
    /// (issue #34): frames buffered for it (arrived before the epoch opened)
    /// are kept in order; frames of any other id are stale and dropped; a
    /// previously dropped id is re-armed (a fresh grant is a new attempt).
    public func setPlaybackEpoch(utteranceID: UtteranceID) async {
        await pipeline.setPlaybackEpoch(utteranceID: utteranceID)
        // The epoch is open: buffered frames for this id can now flow.
        wakeFeeder()
        dropped.withLock { $0.removeAll { $0 == utteranceID } }
        fifo.withLock { state in
            if state.utteranceID != utteranceID {
                // Fresh claim only: a brand-new FIFO for this id. An EXISTING
                // FIFO keeps its `ended` flag — the provider's end-of-stream
                // may already have landed (endUtterance before the epoch-open
                // effect ran); resetting it here would resurrect the stream
                // and playbackDrained would never fire (review nit 1,
                // issue #34).
                state.utteranceID = utteranceID
                state.samples.removeAll()
                state.head = 0
                state.ended = false
                state.generation &+= 1
            }
        }
    }

    /// Drops buffered frames for `utteranceID` and flushes the player (I3).
    public func flushPlayback(utteranceID: UtteranceID) async {
        rememberLastPlayed(utteranceID: utteranceID)
        clearFIFO(utteranceID: utteranceID)
        await pipeline.flushPlayback(utteranceID: utteranceID)
    }

    /// Drops everything the FIFO holds for `utteranceID`, flushes the player,
    /// and remembers the id as truncated/rejected so late provider frames for
    /// it are ignored until a fresh `setPlaybackEpoch` (issue #34).
    public func dropPlayback(utteranceID: UtteranceID) async {
        rememberLastPlayed(utteranceID: utteranceID)
        dropped.withLock { ids in
            if !ids.contains(utteranceID) {
                ids.append(utteranceID)
                if ids.count > Self.droppedLimit {
                    ids.removeFirst(ids.count - Self.droppedLimit)
                }
            }
        }
        clearFIFO(utteranceID: utteranceID)
        await pipeline.flushPlayback(utteranceID: utteranceID)
    }

    /// Clears all playback state (segment end): the FIFO, the dropped-id and
    /// overflow memories, and whatever epoch the player still holds.
    public func resetPlayback() async {
        fifo.withLock { state in
            state.utteranceID = nil
            state.samples.removeAll()
            state.head = 0
            state.ended = false
            state.generation &+= 1
        }
        dropped.withLock { $0.removeAll() }
        overflowedIDs.withLock { $0.removeAll() }
        if let active = pipeline.activePlaybackUtterance {
            await pipeline.flushPlayback(utteranceID: active)
        }
    }

    private func clearFIFO(utteranceID: UtteranceID) {
        fifo.withLock { state in
            guard state.utteranceID == utteranceID else { return }
            state.utteranceID = nil
            state.samples.removeAll()
            state.head = 0
            state.ended = false
            state.generation &+= 1
        }
    }

    /// Producer end-of-stream for `utteranceID` (issue #34): marks the FIFO
    /// ended; the feeder forwards `endUtterance` to the pipeline only when
    /// the FIFO is empty AND ended, so `.playbackDrained` (I4) can fire only
    /// after every sample has actually been rendered.
    public func endUtterance(utteranceID: UtteranceID) {
        let forwardNow = fifo.withLock { state -> Bool in
            if state.utteranceID == utteranceID {
                state.ended = true
                return false
            }
            // No buffered samples for it (empty body or already drained):
            // forward the end straight to the pipeline.
            return true
        }
        if forwardNow {
            pipeline.endUtterance(utteranceID: utteranceID)
        } else {
            // The FIFO may already be empty: the feeder must forward the end.
            wakeFeeder()
        }
    }

    // MARK: The feeder (issue #34)

    /// The background feeder: woken by `enqueue` / `endUtterance` /
    /// `setPlaybackEpoch`, it tops the player ring up as render space frees.
    /// One per wiring, started at init; `feederWake.finish()` in deinit ends
    /// it. It sleeps while idle (no polling) and retries at
    /// `feederInterval` only while the FIFO still holds samples the ring
    /// cannot fit. `feederGate` keeps its passes serialized with any direct
    /// `feed()` call (offline tests drive the feeder explicitly).
    private func startFeeder(_ stream: AsyncStream<Void>) {
        feederTask = Task { [weak self] in
            for await _ in stream {
                guard let self else { return }
                await self.drainFeeder()
            }
        }
    }

    /// Wakes the feeder (idempotent, cheap — at most one buffered signal).
    private func wakeFeeder() {
        feederWake.yield()
    }

    /// Pushes until nothing more fits; retries every `feederInterval` only
    /// while samples are still waiting (render consumption is not a wake
    /// source, so a full ring needs the short poll).
    private func drainFeeder() async {
        while !Task.isCancelled {
            if !feed() { return }
            try? await Task.sleep(for: Self.feederInterval)
        }
    }

    /// One feeder pass (the ONLY caller of `pipeline.enqueue` and therefore
    /// of `EpochPlayer.push`): pushes FIFO samples into the ring while the
    /// ring accepts them, then — only when the FIFO is empty AND the provider
    /// ended the stream — forwards `endUtterance` to the pipeline and frees
    /// the FIFO. Uses `push`'s return value as the backpressure signal.
    /// Returns true when the FIFO still holds samples for the active
    /// utterance (more to push once render frees ring space).
    @discardableResult
    func feed() -> Bool {
        feederGate.lock()
        defer { feederGate.unlock() }
        while true {
            // Snapshot a bounded chunk under the lock; push outside it.
            let snapshot: (id: UtteranceID, chunk: [Int16], generation: Int, ended: Bool)? =
                fifo.withLock { state in
                    guard let id = state.utteranceID else { return nil }
                    let available = state.samples.count - state.head
                    guard available > 0 else {
                        return (id, [], state.generation, state.ended)
                    }
                    let count = min(available, Self.feederChunkSamples)
                    return (id, Array(state.samples[state.head..<(state.head + count)]),
                            state.generation, state.ended)
                }
            guard let snapshot else { return false }
            if snapshot.chunk.isEmpty {
                // Empty and ended: hand the end to the player and free the
                // FIFO. Empty and NOT ended: wait for more frames.
                if snapshot.ended {
                    pipeline.endUtterance(utteranceID: snapshot.id)
                    fifo.withLock { state in
                        guard state.utteranceID == snapshot.id, state.head >= state.samples.count else { return }
                        state.utteranceID = nil
                        state.samples.removeAll()
                        state.head = 0
                        state.ended = false
                        state.generation &+= 1
                    }
                }
                return false
            }
            let accepted = pipeline.enqueue(utteranceID: snapshot.id, pcm: snapshot.chunk)
            guard accepted > 0 else {
                // Nothing fit: ring full, or the epoch closed between the
                // claim and the push. Poll only while the epoch is actually
                // open for this id (an epoch-open wake will re-start the
                // feeder otherwise).
                return pipeline.isActiveUtterance(snapshot.id)
            }
            fifo.withLock { state in
                guard state.utteranceID == snapshot.id, state.generation == snapshot.generation else {
                    // Truncated/replaced mid-pass: drop the advance; the
                    // outer loop's next pass re-reads the state.
                    return
                }
                state.head += accepted
                if state.head > Self.feederChunkSamples, state.head * 2 > state.samples.count {
                    state.samples.removeFirst(state.head)
                    state.head = 0
                }
            }
        }
    }

    open func startCapture() async throws {
        try await pipeline.startCapture()
    }

    public func stopCapture() async {
        await pipeline.stopCapture()
    }

    public func duckPlayback(decibels: Double) async {
        await pipeline.duckPlayback(decibels: decibels)
    }

    /// Exact played time of `utteranceID` in milliseconds: the live epoch's
    /// position, or the position snapshotted when a flush/drop ended it
    /// (issue #35 part 2) — 0 when neither exists.
    public func playedMilliseconds(utteranceID: UtteranceID) -> Double {
        let live = pipeline.playedMilliseconds(utteranceID: utteranceID)
        if live > 0 { return live }
        return lastPlayed.withLock { $0.positions[utteranceID] ?? 0 }
    }

    /// Snapshots the played position before the epoch is flushed away.
    private func rememberLastPlayed(utteranceID: UtteranceID) {
        let played = pipeline.playedMilliseconds(utteranceID: utteranceID)
        guard played > 0 else { return }
        lastPlayed.withLock { state in
            if state.positions[utteranceID] == nil {
                state.order.append(utteranceID)
            }
            state.positions[utteranceID] = played
            while state.order.count > Self.lastPlayedLimit {
                state.positions.removeValue(forKey: state.order.removeFirst())
            }
        }
    }
}
