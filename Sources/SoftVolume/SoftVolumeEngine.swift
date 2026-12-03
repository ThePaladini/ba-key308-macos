import CoreAudio
import Foundation
import SoftVolumeDSP

/// Turns a fixed-volume output (HDMI/DisplayPort) into one with a volume, using a Core Audio process tap.
///
/// 1. A **muted process tap** captures what every other process sends to the device, so the original audio no
///    longer reaches it. Our own process is excluded, otherwise our output would be captured again (feedback).
/// 2. A **private aggregate device** has the tap as its input and the real device as its output (drift
///    compensation on the tap).
/// 3. Its **IOProc** (`SVIOProc`, in C) copies the tap to the output multiplied by the gain.
///
/// Destroying the tap (stop, quit, crash: both objects are private to this process) gives the audio back.
///
/// Not thread-safe: call `start`/`stop` from one serial queue. `setGain` is lock-free and safe from any thread.
@available(macOS 14.2, *)
public final class SoftVolumeEngine: @unchecked Sendable {
    public enum EngineError: Error, CustomStringConvertible {
        case noProcessObject
        case tap(OSStatus)
        case aggregate(OSStatus)
        case format(String)
        case ioProc(OSStatus)
        case start(OSStatus)

        public var description: String {
            switch self {
            case .noProcessObject: return "Core Audio did not report this app's process object, so its own output can't be excluded."
            case .tap(let e): return "Creating the audio tap failed (\(fourCC(e)))."
            case .aggregate(let e): return "Creating the aggregate device failed (\(fourCC(e)))."
            case .format(let what): return "Unsupported audio format: \(what)."
            case .ioProc(let e): return "Creating the audio callback failed (\(fourCC(e)))."
            case .start(let e): return "Starting audio failed (\(fourCC(e)))."
            }
        }
    }

    /// Glide time constant for gain changes: short enough to feel instant, long enough to avoid clicks.
    public static let glideSeconds = 0.015

    public private(set) var device: AudioOutputDevice?
    /// "device stream" or "global stereo", for the log.
    public private(set) var tapKind = ""

    private let state = SVRenderStateCreate()
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?

    public init() {}

    deinit {
        stop()
        SVRenderStateDestroy(state)
    }

    public var isRunning: Bool { procID != nil }

    /// Linear amplitude 0...1 (see `VolumeCurve`). The IOProc glides to it.
    public func setGain(_ gain: Float) { SVRenderStateSetTargetGain(state, gain) }

    /// Bass cut (2nd-order high-pass) at `hz`, 0 = off. Lock-free, any thread; survives restarts.
    public func setBassCut(hz: Double) { SVRenderStateSetHighpass(state, Float(hz)) }

    /// Peak limiter: the output never exceeds `ceilingDB` dBFS. Lock-free, any thread; survives restarts.
    public func setLimiter(enabled: Bool, ceilingDB: Double = -1) {
        SVRenderStateSetLimiter(state, enabled ? 1 : 0, Float(pow(10, ceilingDB / 20)))
    }

    public func takeDiagnostics() -> SoftVolumeDiagnostics {
        let d = SVRenderStateTakeDiagnostics(state)
        return SoftVolumeDiagnostics(inputPeakDB: d.inputPeak > 0 ? 20 * log10(Double(d.inputPeak)) : -.infinity,
                           limiterDB: 20 * log10(Double(max(d.minLimiterGain, 1e-6))),
                           clippedSamples: UInt64(d.clippedInput), underruns: UInt64(d.underruns))
    }

    /// Builds tap + aggregate for `device` and starts IO at `gain`. Tears everything down on failure.
    /// The first call shows the macOS "System Audio Recording" permission prompt.
    public func start(on device: AudioOutputDevice, gain: Float) throws {
        stop()
        SVRenderStateSetTargetGain(state, gain)
        SVRenderStateSnapToTarget(state)
        guard let me = CoreAudioQuery.ownProcessObject() else { throw EngineError.noProcessObject }
        do {
            let tapUID = try createTap(for: device, excluding: me)
            try createAggregate(output: device, tapUID: tapUID)
            try checkFormats()

            let rate = CoreAudioQuery.value(aggregateID, kAudioDevicePropertyNominalSampleRate, initial: Float64(0)) ?? device.sampleRate
            SVRenderStateConfigure(state, rate > 0 ? rate : 48_000, Self.glideSeconds)
            // Inputs of the output device itself (HDMI has none) come before the tap's.
            SVRenderStateSetInputBufferOffset(state, UInt32(CoreAudioQuery.inputStreamCount(device.id)))

            var proc: AudioDeviceIOProcID?
            var err = AudioDeviceCreateIOProcID(aggregateID, SVIOProc, UnsafeMutableRawPointer(state), &proc)
            guard err == noErr, let proc else { throw EngineError.ioProc(err) }
            procID = proc
            err = AudioDeviceStart(aggregateID, proc)
            guard err == noErr else { throw EngineError.start(err) }
        } catch {
            stop()
            throw error
        }
        self.device = device
    }

    /// Stops IO and destroys the aggregate and the tap, which unmutes the original audio.
    public func stop() {
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        device = nil
        tapKind = ""
    }

    // MARK: - Building blocks

    /// Prefers a tap of the device's own stream: it only catches audio going to this device (apps that play to
    /// headphones or a call app's own device are left alone) and has the device's channel layout. Falls back to
    /// the global stereo tap of every process.
    private func createTap(for device: AudioOutputDevice, excluding me: AudioObjectID) throws -> String {
        let exclude = [NSNumber(value: me)]
        var candidates: [(String, CATapDescription)] = []
        if device.outputStreams > 0 {
            candidates.append(("device stream", CATapDescription(__excludingProcesses: exclude, andDeviceUID: device.uid, withStream: 0)))
        }
        candidates.append(("global stereo", CATapDescription(__stereoGlobalTapButExcludeProcesses: exclude)))

        var lastError: OSStatus = noErr
        for (kind, desc) in candidates {
            desc.name = "BA-KEY Menu software volume"
            desc.uuid = UUID()
            desc.isPrivate = true
            desc.muteBehavior = .muted
            var id = AudioObjectID(kAudioObjectUnknown)
            lastError = AudioHardwareCreateProcessTap(desc, &id)
            if lastError == noErr, id != AudioObjectID(kAudioObjectUnknown) {
                tapID = id
                tapKind = kind
                return desc.uuid.uuidString
            }
        }
        throw EngineError.tap(lastError)
    }

    private func createAggregate(output device: AudioOutputDevice, tapUID: String) throws {
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "BA-KEY Software Volume",
            kAudioAggregateDeviceUIDKey: "local.bakeymenu.softvolume.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: device.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // Off: with it on, AudioDeviceStart would block until some app plays audio.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: device.uid]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tapUID,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        var id = AudioObjectID(kAudioObjectUnknown)
        let err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &id)
        guard err == noErr, id != AudioObjectID(kAudioObjectUnknown) else { throw EngineError.aggregate(err) }
        aggregateID = id
    }

    /// The C IOProc handles 32-bit float only (what the HAL hands clients in practice).
    private func checkFormats() throws {
        let formats = CoreAudioQuery.streamFormats(aggregateID, scope: kAudioObjectPropertyScopeInput)
            + CoreAudioQuery.streamFormats(aggregateID, scope: kAudioObjectPropertyScopeOutput)
        for f in formats {
            let isFloat = f.mFormatID == kAudioFormatLinearPCM && (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0
                && f.mBitsPerChannel == 32
            if !isFloat {
                throw EngineError.format("\(fourCC(OSStatus(bitPattern: f.mFormatID))) \(f.mBitsPerChannel)-bit flags 0x\(String(f.mFormatFlags, radix: 16))")
            }
        }
    }
}

/// Levels since the previous call (each call resets them).
public struct SoftVolumeDiagnostics: Sendable {
    /// Loudest sample arriving from the tap, in dBFS (above 0 = the system mix itself is clipping).
    public let inputPeakDB: Double
    /// Deepest limiter reduction, in dB (0 = idle).
    public let limiterDB: Double
    public let clippedSamples: UInt64
    public let underruns: UInt64
    public var hadAudio: Bool { inputPeakDB > -90 }
}

/// OSStatus as text: four printable characters ('!obj') when it is a four-char code, else the number.
func fourCC(_ status: OSStatus) -> String {
    let n = UInt32(bitPattern: status)
    let bytes = [24, 16, 8, 0].map { UInt8((n >> UInt32($0)) & 0xFF) }
    if bytes.allSatisfy({ (0x20...0x7E).contains($0) }) {
        return "'" + String(decoding: bytes, as: UTF8.self) + "'"
    }
    return "\(status)"
}
