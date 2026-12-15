/// Decides when the running engine is leaving the system silent. The tap mutes the original audio, so a copy that
/// doesn't play must be torn down. Pure value type; fed every `interval` seconds.
public struct SoftVolumeWatchdog: Sendable {
    public enum Action: Equatable, Sendable {
        case none
        /// The audio callback stopped running: rebuild.
        case rebuild
        /// Apps are playing but the tap has only ever delivered zeros (no permission, or a tap macOS doesn't
        /// feed): remove it so the original audio comes back.
        case release
    }

    public static let interval = 2.0
    /// Ticks without a single callback before rebuilding (two, so waking from sleep doesn't trigger it).
    static let stallTicks = 2
    /// Ticks of "someone is playing, nothing captured" before releasing: 8 s.
    static let silentTicks = 4

    private var lastCycles: UInt64?
    private var stalled = 0
    private var silent = 0

    public init() {}

    /// `heardAudio`: the tap has delivered a non-zero sample since start. After that, zeros are just silence.
    public mutating func tick(cycles: UInt64, heardAudio: Bool, someonePlaying: Bool) -> Action {
        stalled = cycles == lastCycles ? stalled + 1 : 0
        lastCycles = cycles
        if stalled >= Self.stallTicks { return .rebuild }
        silent = !heardAudio && someonePlaying ? silent + 1 : 0
        return silent >= Self.silentTicks ? .release : .none
    }
}
