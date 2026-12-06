import SwiftUI

// MARK: - Dot-matrix state

/// What the dot matrix is showing. Mapped from the live Floor state by
/// `DotMatrixState.init(voice:)`; the matrix itself knows nothing about voice.
enum DotMatrixState: Equatable {
    /// Not in Voice Mode: the static 1-3-5-3-1 emblem, nothing moves.
    case emblem
    /// Floor is open: one dot per column, a barely-there breath.
    case open
    /// The user holds the floor. `live` is a real mic hold (Signal Orange).
    case listening(live: Bool)
    /// Working: one slow sweep.
    case thinking
    /// The agent is talking: rhythmic vocal bars mirrored around the centre.
    case speaking
    /// Speech ended but the tail is still playing: bars settle.
    case draining

    /// Everything but the emblem and a non-live listening hold moves.
    var isAnimated: Bool {
        switch self {
        case .emblem: return false
        case .listening(let live): return live
        default: return true
        }
    }

    var isLive: Bool {
        if case .listening(let live) = self { return live }
        return false
    }
}

extension DotMatrixState {
    /// Floor badge → matrix state. Live (orange) only while the mic is open to
    /// the user: a push-to-talk hold, or hands-free listening, and not muted.
    @MainActor
    init(voice: VoiceModeController) {
        switch voice.floorBadge {
        case .inactive:
            self = .emblem
        case .open:
            self = voice.activeAgentUtteranceID != nil ? .draining : .open
        case .listening:
            let micOpen = voice.inputMode == .handsFree || voice.isPushToTalkActive
            self = .listening(live: micOpen && !voice.isMicMuted)
        case .thinking:
            self = .thinking
        case .speaking:
            self = .speaking
        }
    }
}

// MARK: - Amplitude model

/// Pure amplitude function for one column, in 0...1. Deterministic in `t`, so the
/// matrix needs no per-frame state and previews stay stable.
enum DotMatrixAmplitude {
    static func bell(_ column: Int, of count: Int) -> Double {
        let half = Double(count - 1) / 2
        guard half > 0 else { return 1 }
        let x = (Double(column) - half) / half
        return exp(-x * x * 1.6)
    }

    static func value(for state: DotMatrixState, column i: Int, of n: Int, at t: Double) -> Double {
        let b = bell(i, of: n)
        let a: Double
        switch state {
        case .emblem:
            a = b
        case .open:
            a = 0.02 + 0.05 * (0.5 + 0.5 * sin(t * 5.0 + Double(i) * 0.35)) * b
        case .listening(let live):
            if live {
                let envelope = 0.55 + 0.45 * abs(sin(t * 3.1))
                let jitter = 0.5 + 0.5 * abs(sin(t * 9.7 + Double(i) * 1.9) * sin(t * 4.3 - Double(i) * 0.7))
                a = (0.2 + 0.8 * jitter) * b * envelope
            } else {
                a = 0.06 * b
            }
        case .thinking:
            let centre = (t * 0.42).truncatingRemainder(dividingBy: 1.4) - 0.2
            let d = Double(i) - centre * Double(n)
            a = 0.05 + 0.55 * exp(-(d * d) / (Double(n) * 0.04 + 1))
        case .speaking:
            a = b * (0.25 + 0.75 * abs(sin(t * 6.3 + Double(i) * 0.8) * sin(t * 2.1 + Double(i) * 0.27)))
        case .draining:
            a = b * 0.28 * (0.5 + 0.5 * abs(sin(t * 5 + Double(i))))
        }
        return min(1, max(0, a))
    }

    /// Lit dots in a column of `rows` for amplitude `a`: odd, centred, at least one.
    static func litCount(amplitude a: Double, rows: Int) -> Int {
        let steps = Double(rows - 1) / 2
        return 1 + 2 * Int((a * steps).rounded())
    }

    /// The emblem's fixed 1-3-5-3-1 profile.
    static let emblemProfile = [1, 3, 5, 3, 1]
}

// MARK: - The visualizer

/// The app icon's dot matrix as a live acoustic visualizer: pure `Canvas` in a
/// `TimelineView`. Renders at display rate while animating and is a single static
/// frame when idle or when Reduce Motion is on.
struct DotMatrixVisualizer: View {
    var state: DotMatrixState
    var columns = 5
    var rows = 5
    /// Dot diameter as a fraction of the cell.
    var dotScale: CGFloat = 0.6
    /// Dot colour when lit and not live. Defaults to ink.
    var ink: Color = QI.ink
    /// Dot colour while the mic is live.
    var live: Color = QI.signal
    var off: Color = QI.dotOff

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let animated = state.isAnimated && !reduceMotion
        TimelineView(.animation(minimumInterval: state == .open ? 1.0 / 24 : nil, paused: !animated)) { timeline in
            Canvas(rendersAsynchronously: false) { context, size in
                draw(
                    in: &context,
                    size: size,
                    t: animated ? timeline.date.timeIntervalSinceReferenceDate : 0
                )
            }
        }
        .accessibilityHidden(true)
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, t: Double) {
        let cellW = size.width / CGFloat(columns)
        let cellH = size.height / CGFloat(rows)
        let diameter = min(cellW, cellH) * dotScale
        let mid = Double(rows - 1) / 2
        let onColor = state.isLive ? live : ink
        for i in 0..<columns {
            let lit: Int
            if state == .emblem, columns == 5, rows == 5 {
                lit = DotMatrixAmplitude.emblemProfile[i]
            } else {
                let a = DotMatrixAmplitude.value(for: state, column: i, of: columns, at: t)
                lit = DotMatrixAmplitude.litCount(amplitude: a, rows: rows)
            }
            for j in 0..<rows {
                let isOn = abs(Double(j) - mid) <= Double(lit - 1) / 2
                let rect = CGRect(
                    x: cellW * (CGFloat(i) + 0.5) - diameter / 2,
                    y: cellH * (CGFloat(j) + 0.5) - diameter / 2,
                    width: diameter,
                    height: diameter
                )
                context.fill(Path(ellipseIn: rect), with: .color(isOn ? onColor : off))
            }
        }
    }
}

// MARK: - Orb and emblem

/// The compact orb for the header and the floating pill: the 5×5 matrix on a
/// graphite disc, switching to Signal Orange while the mic is live.
struct DotMatrixOrb: View {
    var state: DotMatrixState
    var diameter: CGFloat = 28

    var body: some View {
        let live = state.isLive
        ZStack {
            Circle().fill(live ? QI.signal : QI.ink)
            DotMatrixVisualizer(
                state: state,
                ink: live ? .white : QI.inkOn,
                live: .white,
                off: Color.gray.opacity(0.28)
            )
            .frame(width: diameter * 0.64, height: diameter * 0.64)
        }
        .frame(width: diameter, height: diameter)
        .animation(QI.ease, value: live)
    }
}

/// The launch emblem: the app icon's rounded tile with the 5×5 matrix.
struct DotMatrixEmblem: View {
    var size: CGFloat = 96

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
                .fill(QI.emblemBase)
            DotMatrixVisualizer(
                state: .emblem,
                dotScale: 0.6,
                ink: QI.emblemDot,
                off: QI.emblemDot.opacity(0.12)
            )
            .frame(width: size * 0.64, height: size * 0.64)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
