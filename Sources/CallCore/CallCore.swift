/// Core module identity and shared pure-Swift types (requirements A1).
/// CallCore stays free of AVFoundation and networking by design.
public enum CallCore {
    /// Package semantic version; keep in sync with `Info.plist`.
    public static let version = SemanticVersion(major: 0, minor: 1, patch: 0)
}

/// Minimal semantic version used for the scaffold smoke tests and later sidecar versioning.
public struct SemanticVersion: Sendable, Equatable, Comparable {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

extension SemanticVersion: CustomStringConvertible {
    public var description: String {
        "\(major).\(minor).\(patch)"
    }
}
