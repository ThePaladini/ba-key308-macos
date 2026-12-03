import Foundation

/// Slider level (0...1, what the user sees) → linear amplitude, and the keyboard's stepping.
///
/// The level is perceptual: the top 15/16 of the range is a straight line in decibels (-50 dB → 0 dB), so each
/// key press sounds like the same change. The lowest step fades linearly from -47 dB to true silence.
public enum VolumeCurve {
    /// Key presses from silence to full volume, like macOS.
    public static let steps = 16
    /// With Shift+Option held, like macOS.
    public static let fineSteps = 64
    /// Loudness range covered by the curve, in dB.
    public static let rangeDB = 50.0

    /// Linear amplitude (0...1) for a level (0...1).
    public static func gain(for level: Double) -> Float {
        let l = min(max(level, 0), 1)
        guard l > 0 else { return 0 }
        var g = pow(10, -rangeDB * (1 - l) / 20)
        let knee = 1.0 / Double(steps)
        if l < knee { g *= l / knee }
        return Float(g)
    }

    /// The level one key press away. Snaps to the step grid first, like macOS: from 0.30, "up" goes to 6/16.
    public static func step(_ level: Double, up: Bool, fine: Bool) -> Double {
        let n = Double(fine ? fineSteps : steps)
        let scaled = min(max(level, 0), 1) * n
        let next = up ? (scaled + 1e-6).rounded(.down) + 1 : (scaled - 1e-6).rounded(.up) - 1
        return min(max(next / n, 0), 1)
    }
}

/// Level and mute of one output, with macOS-like key behaviour. Pure value type, so it can be unit tested.
public struct VolumeState: Equatable, Codable, Sendable {
    public var level: Double
    public var muted: Bool
    /// Level that "unmute" returns to when the level itself was stepped down to 0.
    public var lastAudible: Double

    public init(level: Double = 0.5, muted: Bool = false, lastAudible: Double? = nil) {
        self.level = min(max(level, 0), 1)
        self.muted = muted
        self.lastAudible = lastAudible ?? max(self.level, 1.0 / Double(VolumeCurve.steps))
    }

    /// Amplitude to apply.
    public var gain: Float { muted ? 0 : VolumeCurve.gain(for: level) }
    /// Silent, either muted or at level 0.
    public var isSilent: Bool { muted || level == 0 }

    /// Volume up/down key. Unmutes first, as macOS does.
    public mutating func step(up: Bool, fine: Bool) {
        muted = false
        setLevel(VolumeCurve.step(level, up: up, fine: fine))
    }

    /// Mute key: toggles between silence and the last audible level.
    public mutating func toggleMute() {
        if muted {
            muted = false
            if level == 0 { level = lastAudible }
        } else if level == 0 {
            level = lastAudible
        } else {
            muted = true
        }
    }

    public mutating func setLevel(_ value: Double) {
        level = min(max(value, 0), 1)
        if level > 0 { lastAudible = level }
    }
}
