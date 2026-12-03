import Foundation

/// Shared pure DSP math for the capture-side analysis components
/// (requirements A6). All functions are deterministic and allocation-free;
/// input is 24 kHz mono PCM16.
public enum AudioMath {

    public static let fullScale: Double = 32_768.0

    /// Root-mean-square amplitude of a PCM16 frame, linear in [0, 1].
    @inlinable
    public static func rms(_ samples: [Int16]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for s in samples {
            let v = Double(s) / fullScale
            sum += v * v
        }
        return (sum / Double(samples.count)).squareRoot()
    }

    /// Peak absolute amplitude of a PCM16 frame, linear in [0, 1].
    @inlinable
    public static func peak(_ samples: [Int16]) -> Double {
        var p: Int16 = 0
        for s in samples {
            let a = s < 0 ? (s == Int16.min ? Int16.max : -s) : s
            if a > p { p = a }
        }
        return Double(p) / fullScale
    }

    /// Fraction (0...1) of samples clipped at or beyond ±(1 - 1 LSB) of full
    /// scale.
    @inlinable
    public static func clippingFraction(_ samples: [Int16]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var clipped = 0
        for s in samples where s >= 32_767 || s <= -32_767 {
            clipped += 1
        }
        return Double(clipped) / Double(samples.count)
    }

    /// Linear amplitude to dBFS. Silence maps to a deterministic floor.
    @inlinable
    public static func dbfs(_ linear: Double) -> Double {
        20 * log10(max(linear, 1e-10))
    }

    /// Duration of `count` samples at `sampleRate`, in milliseconds.
    @inlinable
    public static func milliseconds(sampleCount: Int, sampleRate: Double) -> Double {
        guard sampleRate > 0 else { return 0 }
        return Double(sampleCount) / sampleRate * 1000
    }
}
