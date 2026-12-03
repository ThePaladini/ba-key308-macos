import AppKit
import ApplicationServices

/// Catches the volume keys (F10/F11/F12, the knob, any keyboard's media keys) before macOS handles them, and lets
/// a handler decide per event whether to swallow it.
///
/// macOS delivers these keys as `NSSystemDefined` events (subtype 8, `NX_SUBTYPE_AUX_CONTROL_BUTTONS`), after
/// Karabiner-Elements, so one knob click arrives once. Swallowing an event needs an *active* `CGEventTap`, which
/// macOS only allows with the **Accessibility** permission (listening alone needs Input Monitoring).
public final class MediaKeyInterceptor {
    public enum Key: Equatable, Sendable { case volumeUp, volumeDown, mute }

    public struct Event: Equatable, Sendable {
        public let key: Key
        public let isDown: Bool
        public let isRepeat: Bool
        public let shift: Bool
        public let option: Bool
    }

    /// Return true to swallow the event. Called on the main thread, synchronously: keep it short.
    public var handler: ((Event) -> Bool)?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    public init() {}
    deinit { stop() }

    public var isRunning: Bool { tap != nil }

    public static var accessibilityGranted: Bool { AXIsProcessTrusted() }

    /// Shows the "would like to control this computer" prompt (once; later calls just return the state).
    @discardableResult
    public static func requestAccessibility() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// Returns false when the tap can't be created (usually: no Accessibility permission yet).
    @discardableResult
    public func start() -> Bool {
        guard tap == nil else { return true }
        guard Self.accessibilityGranted else { return false }
        let systemDefined = CGEventType(rawValue: UInt32(NSEvent.EventType.systemDefined.rawValue))!
        let mask = CGEventMask(1) << CGEventMask(systemDefined.rawValue)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, ctx in
                guard let ctx else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<MediaKeyInterceptor>.fromOpaque(ctx).takeUnretainedValue()
                return me.handle(type: type, event: event) ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: ctx)
        else { return false }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    public func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
            CFMachPortInvalidate(tap)
        }
        tap = nil
        source = nil
    }

    /// True = swallow.
    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        guard type.rawValue == UInt32(NSEvent.EventType.systemDefined.rawValue),
              let ns = NSEvent(cgEvent: event), ns.type == .systemDefined,
              let parsed = Self.parse(subtype: Int(ns.subtype.rawValue), data1: ns.data1, flags: event.flags)
        else { return false }
        return handler?(parsed) ?? false
    }

    /// Decodes an `NSSystemDefined` event. data1 = key code (high 16 bits) | state (0xA down, 0xB up) << 8 | repeat.
    public static func parse(subtype: Int, data1: Int, flags: CGEventFlags) -> Event? {
        guard subtype == 8 else { return nil }   // NX_SUBTYPE_AUX_CONTROL_BUTTONS
        let code = (data1 & 0xFFFF_0000) >> 16
        let keyFlags = data1 & 0xFFFF
        let state = (keyFlags & 0xFF00) >> 8
        guard state == 0x0A || state == 0x0B else { return nil }
        let key: Key
        switch code {
        case 0: key = .volumeUp      // NX_KEYTYPE_SOUND_UP
        case 1: key = .volumeDown    // NX_KEYTYPE_SOUND_DOWN
        case 7: key = .mute          // NX_KEYTYPE_MUTE
        default: return nil
        }
        return Event(key: key, isDown: state == 0x0A, isRepeat: keyFlags & 0x1 != 0,
                     shift: flags.contains(.maskShift), option: flags.contains(.maskAlternate))
    }
}
