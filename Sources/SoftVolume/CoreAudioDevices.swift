import CoreAudio
import Foundation

/// What the software volume needs to know about an output device.
public struct AudioOutputDevice: Equatable, Sendable {
    public let id: AudioObjectID
    /// Stable across reconnects and reboots: the key for the saved volume.
    public let uid: String
    public let name: String
    public let sampleRate: Double
    public let outputChannels: Int
    /// Output streams (taps capture one stream; HDMI has one).
    public let outputStreams: Int
    /// Some channel or the main element has a settable `kAudioDevicePropertyVolumeScalar`.
    public let hasNativeVolume: Bool
    /// Some channel or the main element has a settable `kAudioDevicePropertyMute`.
    public let hasNativeMute: Bool
    public let transport: UInt32

    /// Things that force the tap and aggregate device to be rebuilt when they change.
    public var engineSignature: String { "\(id)|\(uid)|\(sampleRate)|\(outputChannels)|\(outputStreams)" }

    public var transportName: String {
        switch transport {
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeVirtual: return "Virtual"
        case kAudioDeviceTransportTypeAggregate: return "Aggregate"
        default: return "Other"
        }
    }
}

/// Small typed wrappers over `AudioObjectGetPropertyData`.
public enum CoreAudioQuery {
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func value<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                         element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
                         initial: T) -> T? {
        var addr = address(selector, scope, element)
        guard AudioObjectHasProperty(object, &addr) else { return nil }
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let err = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        return err == noErr ? value : nil
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        guard AudioObjectHasProperty(object, &addr) else { return nil }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let err = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        guard err == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func objectList(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                           scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var addr = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    /// The system's default output device ("Output" in Sound settings).
    public static func defaultOutputDevice() -> AudioObjectID? {
        let id = value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                       initial: AudioObjectID(kAudioObjectUnknown))
        return id == nil || id == AudioObjectID(kAudioObjectUnknown) ? nil : id
    }

    public static func device(_ id: AudioObjectID) -> AudioOutputDevice? {
        guard let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
        let channels = outputChannelCount(id)
        return AudioOutputDevice(
            id: id,
            uid: uid,
            name: string(id, kAudioObjectPropertyName) ?? uid,
            sampleRate: value(id, kAudioDevicePropertyNominalSampleRate, initial: Float64(0)) ?? 0,
            outputChannels: channels,
            outputStreams: objectList(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput).count,
            hasNativeVolume: anySettable(id, kAudioDevicePropertyVolumeScalar, channels: channels),
            hasNativeMute: anySettable(id, kAudioDevicePropertyMute, channels: channels),
            transport: value(id, kAudioDevicePropertyTransportType, initial: UInt32(0)) ?? 0)
    }

    /// Input streams of a device (the aggregate lists its sub-devices' inputs before the tap's).
    static func inputStreamCount(_ id: AudioObjectID) -> Int {
        objectList(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput).count
    }

    static func outputChannelCount(_ id: AudioObjectID) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// True when the property exists and is settable on the main element or on any output channel.
    static func anySettable(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, channels: Int) -> Bool {
        let elements = [kAudioObjectPropertyElementMain] + (0..<max(channels, 2)).map { AudioObjectPropertyElement($0 + 1) }
        for element in elements {
            var addr = address(selector, kAudioObjectPropertyScopeOutput, element)
            guard AudioObjectHasProperty(id, &addr) else { continue }
            var settable: DarwinBoolean = false
            if AudioObjectIsPropertySettable(id, &addr, &settable) == noErr, settable.boolValue { return true }
        }
        return false
    }

    /// This process's audio process object, needed to keep our own output out of the tap.
    public static func ownProcessObject() -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                             UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return err == noErr && object != AudioObjectID(kAudioObjectUnknown) ? object : nil
    }

    /// Virtual (IOProc) formats of a device's streams in one direction.
    static func streamFormats(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> [AudioStreamBasicDescription] {
        objectList(id, kAudioDevicePropertyStreams, scope: scope).compactMap {
            value($0, kAudioStreamPropertyVirtualFormat, initial: AudioStreamBasicDescription())
        }
    }
}

/// A Core Audio property listener that removes itself when released.
public final class AudioPropertyListener {
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock

    public init?(object: AudioObjectID, selector: AudioObjectPropertySelector,
                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                 queue: DispatchQueue = .main, handler: @escaping () -> Void) {
        self.object = object
        self.address = CoreAudioQuery.address(selector, scope)
        self.queue = queue
        self.block = { _, _ in handler() }
        guard AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr else { return nil }
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
    }
}
