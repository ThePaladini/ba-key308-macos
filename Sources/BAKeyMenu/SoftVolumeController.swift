import AppKit
import CoreAudio
import SoftVolume

/// Software volume for outputs that have none (HDMI/DisplayPort): watches the default output, runs the engine
/// while that output has no volume control of its own, and takes over the volume keys meanwhile. When the output
/// has a real volume (Mac speakers, USB, Bluetooth), the engine is off and keys go to macOS untouched.
@MainActor
final class SoftVolumeController: ObservableObject {
    enum Phase: Equatable {
        case off                 // feature disabled
        case unsupported         // macOS older than 14.2
        case noOutput
        case native              // the current output has its own volume: nothing to do
        case starting
        case active
        case failed(String)
    }

    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            defaults.set(enabled, forKey: Keys.enabled)
            AppLog.write("soft volume: \(enabled ? "enabled" : "disabled")")
            updateInterceptor()
            evaluate()
        }
    }
    @Published private(set) var phase: Phase = .off
    @Published private(set) var output: AudioOutputDevice?
    @Published private(set) var volume = VolumeState()
    @Published private(set) var needsAccessibility = false

    // Sound settings, for every fixed output (they fix the monitor's speakers, not a source).
    /// Peak limiter at -1 dBFS: nothing reaches the monitor above that, so the mix can't clip.
    @Published var limiter: Bool { didSet { defaults.set(limiter, forKey: Keys.limiter); applySound() } }
    /// Loudness at 100 %, in dB (0 or negative): headroom for an amplifier that distorts at full scale.
    @Published var maxOutputDB: Double { didSet { defaults.set(maxOutputDB, forKey: Keys.maxOutput); apply(showHUD: false) } }
    /// Bass cut frequency (0 = off): small speakers distort on deep bass.
    @Published var bassCutHz: Double { didSet { defaults.set(bassCutHz, forKey: Keys.bassCut); applySound() } }
    /// Tone controls, in dB (0 = flat). "Nasal" small speakers: lower Mid around 800 Hz–1.5 kHz.
    @Published var bassDB: Double { didSet { defaults.set(bassDB, forKey: Keys.bass); applySound() } }
    @Published var midDB: Double { didSet { defaults.set(midDB, forKey: Keys.mid); applySound() } }
    @Published var trebleDB: Double { didSet { defaults.set(trebleDB, forKey: Keys.treble); applySound() } }
    /// Center of the Mid control.
    @Published var midHz: Double { didSet { defaults.set(midHz, forKey: Keys.midHz); applySound() } }
    /// Last few seconds of levels, for the menu.
    @Published private(set) var meter: SoftVolumeDiagnostics?

    static let maxOutputChoices: [Double] = [0, -3, -6, -9, -12]
    static let bassCutChoices: [Double] = [0, 80, 120, 180]
    static let midHzChoices: [Double] = [500, 800, 1000, 1500, 2500]
    static let toneRange: ClosedRange<Double> = -12...6

    private enum Keys {
        static let enabled = "softVolume.enabled"
        static let devices = "softVolume.devices"
        static let limiter = "softVolume.limiter"
        static let maxOutput = "softVolume.maxOutputDB"
        static let bassCut = "softVolume.bassCutHz"
        static let bass = "softVolume.bassDB"
        static let mid = "softVolume.midDB"
        static let treble = "softVolume.trebleDB"
        static let midHz = "softVolume.midHz"
    }

    private let defaults = UserDefaults.standard
    private let hud = VolumeHUD()
    private let interceptor = MediaKeyInterceptor()
    /// Engine lifecycle runs off the main thread: the first start shows a permission prompt and Core Audio
    /// calls can block, and the main thread also serves the key event tap.
    private let engineQueue = DispatchQueue(label: "BAKeyMenu.softVolume", qos: .userInitiated)
    private let engine: AnyObject?
    /// `engineSignature` of the device the engine was last started for.
    private var runningSignature: String?
    private var generation = 0

    private var systemListeners: [AudioPropertyListener] = []
    private var watchdog = SoftVolumeWatchdog()
    private var watchdogTimer: Timer?
    /// Tap kinds that have delivered audio since launch: their silence is real silence.
    private var provenTaps: Set<String> = []
    /// Set after the watchdog gave the audio back: wait until nobody is playing before muting anyone again.
    private var waitingForQuiet = false
    /// Consecutive failed starts or rebuilds. Stops retrying after `maxFailures` until something changes.
    private var failures = 0
    private static let maxFailures = 3
    private var failedSignature: String?
    private var deviceListeners: [AudioPropertyListener] = []
    private var watchedDevice: AudioObjectID?
    private var evaluateTask: Task<Void, Never>?
    private var accessibilityTimer: Timer?
    private var meterTimer: Timer?

    init() {
        let d = UserDefaults.standard
        enabled = d.bool(forKey: Keys.enabled)
        limiter = d.object(forKey: Keys.limiter) as? Bool ?? true
        maxOutputDB = d.object(forKey: Keys.maxOutput) as? Double ?? 0
        bassCutHz = d.object(forKey: Keys.bassCut) as? Double ?? 0
        bassDB = d.object(forKey: Keys.bass) as? Double ?? 0
        midDB = d.object(forKey: Keys.mid) as? Double ?? 0
        trebleDB = d.object(forKey: Keys.treble) as? Double ?? 0
        midHz = d.object(forKey: Keys.midHz) as? Double ?? 1000
        if #available(macOS 14.2, *) { engine = SoftVolumeEngine() } else { engine = nil }
        applySound()

        interceptor.handler = { [unowned self] event in
            MainActor.assumeIsolated { self.handleKey(event) }
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        systemListeners = [
            // The device list catches a multi-output member coming back.
            AudioPropertyListener(object: system, selector: kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
                MainActor.assumeIsolated { self?.scheduleEvaluate() }
            },
            AudioPropertyListener(object: system, selector: kAudioHardwarePropertyDevices) { [weak self] in
                MainActor.assumeIsolated { self?.scheduleEvaluate() }
            },
            AudioPropertyListener(object: system, selector: kAudioHardwarePropertyServiceRestarted) { [weak self] in
                MainActor.assumeIsolated { self?.audioServiceRestarted() }
            },
        ].compactMap { $0 }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdown() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                          queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleEvaluate(delay: 2) }
        }
        updateInterceptor()
        evaluate()
    }

    var isActive: Bool { phase == .active }

    // MARK: - User actions

    /// From the menu slider. No HUD: the slider is its own feedback.
    func setLevel(_ level: Double) {
        volume.muted = false
        volume.setLevel(level)
        apply(showHUD: false)
    }

    func toggleMute(showHUD: Bool = true) {
        volume.toggleMute()
        apply(showHUD: showHUD)
    }

    func requestAccessibility() {
        MediaKeyInterceptor.requestAccessibility()
        openPrivacySettings("Privacy_Accessibility")
    }

    func openAudioCaptureSettings() {
        openPrivacySettings("Privacy_ScreenCapture")   // "Screen & System Audio Recording" pane
    }

    func retry() {
        runningSignature = nil
        clearFailures()
        updateInterceptor()
        evaluate()
    }

    // MARK: - Keys

    /// Runs inside the event tap callback. True = the key was ours.
    private func handleKey(_ event: MediaKeyInterceptor.Event) -> Bool {
        guard isActive else { return false }
        // Option alone opens Sound settings in macOS: leave that to the system.
        if event.option && !event.shift { return false }
        guard event.isDown else { return true }   // swallow the matching key-up
        switch event.key {
        case .volumeUp: volume.step(up: true, fine: event.shift && event.option)
        case .volumeDown: volume.step(up: false, fine: event.shift && event.option)
        case .mute:
            if event.isRepeat { return true }
            volume.toggleMute()
        }
        apply(showHUD: true)
        return true
    }

    /// Volume gain × the "max volume" headroom.
    private var outputGain: Float { volume.gain * Float(pow(10, maxOutputDB / 20)) }

    private func applySound() {
        guard #available(macOS 14.2, *), let engine = engine as? SoftVolumeEngine else { return }
        engine.setLimiter(enabled: limiter)
        engine.setBassCut(hz: bassCutHz)
        engine.setTone(bassDB: bassDB, midDB: midDB, trebleDB: trebleDB, midHz: midHz)
    }

    /// A complete sound setup: bass cut, tone, max volume. The limiter stays on in all of them.
    struct SoundPreset: Identifiable, Equatable {
        let id: String
        let name: String
        let detail: String
        let bassCutHz, bassDB, midDB, midHz, trebleDB, maxOutputDB: Double
    }

    /// Built-in starting points. The iMac one was tuned by ear (A/B rounds over speech) on a 27" Mid 2011
    /// (A1312) converted to a monitor: 150 Hz (the reported cabinet resonance) sounded odd in a band test, and a
    /// wide cut at 500 Hz plus a treble lift removed the boxy voice. Not a microphone measurement.
    static let presets: [SoundPreset] = [
        SoundPreset(id: "flat", name: "Flat", detail: "No tone change",
                    bassCutHz: 0, bassDB: 0, midDB: 0, midHz: 1000, trebleDB: 0, maxOutputDB: 0),
        SoundPreset(id: "imac-a1312", name: "iMac 27\" 2011 (A1312)",
                    detail: "Calibrated by ear on a converted A1312: no boxy \"hand over the mouth\" voice, no 150 Hz cabinet boom",
                    bassCutHz: 180, bassDB: 0, midDB: -8, midHz: 500, trebleDB: 4, maxOutputDB: 0),
        SoundPreset(id: "voice", name: "Voice (calls, videos)",
                    detail: "Clear speech: less low end and boxiness, a lift for consonants",
                    bassCutHz: 120, bassDB: -2, midDB: -3, midHz: 800, trebleDB: 2, maxOutputDB: 0),
    ]

    /// The preset that matches the current settings, or nil ("Custom").
    var currentPreset: SoundPreset? {
        Self.presets.first {
            $0.bassCutHz == bassCutHz && $0.bassDB == bassDB && $0.midDB == midDB && $0.midHz == midHz
                && $0.trebleDB == trebleDB && $0.maxOutputDB == maxOutputDB
        }
    }

    func apply(_ preset: SoundPreset) {
        bassCutHz = preset.bassCutHz
        bassDB = preset.bassDB
        midDB = preset.midDB
        midHz = preset.midHz
        trebleDB = preset.trebleDB
        maxOutputDB = preset.maxOutputDB
        limiter = true
        AppLog.write("soft volume: preset \(preset.id)")
    }

    func resetTone() {
        bassDB = 0
        midDB = 0
        trebleDB = 0
        midHz = 1000
    }

    private func apply(showHUD: Bool) {
        if #available(macOS 14.2, *), let engine = engine as? SoftVolumeEngine {
            engine.setGain(outputGain)
        }
        if let uid = output?.uid { save(volume, for: uid) }
        if showHUD { hud.show(level: volume.level, muted: volume.muted) }
    }

    private func updateInterceptor() {
        guard enabled else {
            interceptor.stop()
            needsAccessibility = false
            stopAccessibilityPolling()
            return
        }
        if interceptor.start() {
            needsAccessibility = false
            stopAccessibilityPolling()
            AppLog.write("soft volume: volume keys tap running")
        } else {
            needsAccessibility = true
            if !askedForAccessibility {
                // The system prompt (with a button to Settings). macOS shows it only once per app anyway.
                askedForAccessibility = true
                MediaKeyInterceptor.requestAccessibility()
            }
            startAccessibilityPolling()
        }
    }
    private var askedForAccessibility = false

    /// The tap can only be created once Accessibility is granted; check every 2 s until then.
    private func startAccessibilityPolling() {
        guard accessibilityTimer == nil else { return }
        accessibilityTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, MediaKeyInterceptor.accessibilityGranted else { return }
                self.updateInterceptor()
            }
        }
    }

    private func stopAccessibilityPolling() {
        accessibilityTimer?.invalidate()
        accessibilityTimer = nil
    }

    // MARK: - Output tracking

    /// Device changes arrive in bursts (unplugging fires default-output, alive and format changes): settle first.
    private func scheduleEvaluate(delay: TimeInterval = 0.3) {
        evaluateTask?.cancel()
        evaluateTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.evaluate()
        }
    }

    private func evaluate() {
        guard enabled else {
            stopEngine()
            clearFailures()
            watch(nil)
            output = nil
            phase = .off
            return
        }
        guard #available(macOS 14.2, *) else {
            phase = .unsupported
            return
        }
        guard let id = CoreAudioQuery.defaultOutputDevice(), let device = CoreAudioQuery.device(id) else {
            stopEngine()
            watch(nil)
            output = nil
            phase = .noOutput
            return
        }
        watch(device.id, isGroup: device.group != nil || device.transport == kAudioDeviceTransportTypeAggregate)
        if output?.uid != device.uid { volume = savedVolume(for: device.uid) }
        output = device

        if device.hasNativeVolume {
            if phase != .native {
                AppLog.write("soft volume: \"\(device.name)\" (\(device.transportName)) has its own volume, staying out")
            }
            stopEngine()
            phase = .native
            return
        }
        if runningSignature == device.engineSignature, phase == .active || phase == .starting { return }
        if failedSignature != device.engineSignature { clearFailures() }
        if waitingForQuiet || failures >= Self.maxFailures { return }
        startEngine(for: device)
    }

    private func clearFailures() {
        failures = 0
        failedSignature = nil
        waitingForQuiet = false
    }

    /// coreaudiod restarted: the tap and the aggregate are gone and every object ID may be different.
    private func audioServiceRestarted() {
        AppLog.write("soft volume: coreaudiod restarted, rebuilding")
        stopEngine()
        phase = .noOutput
        watch(nil)
        clearFailures()
        scheduleEvaluate(delay: 1)
    }

    private func watch(_ id: AudioObjectID?, isGroup: Bool = false) {
        guard id != watchedDevice else { return }
        watchedDevice = id
        deviceListeners = []
        guard let id else { return }
        var selectors: [(AudioObjectPropertySelector, AudioObjectPropertyScope)] = [
            (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
            (kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput),
            (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal),
        ]
        if isGroup {   // a member was added, removed, unplugged or plugged back in
            selectors.append((kAudioAggregateDevicePropertyComposition, kAudioObjectPropertyScopeGlobal))
            selectors.append((kAudioAggregateDevicePropertyActiveSubDeviceList, kAudioObjectPropertyScopeGlobal))
        }
        deviceListeners = selectors.compactMap { selector, scope in
            AudioPropertyListener(object: id, selector: selector, scope: scope) { [weak self] in
                MainActor.assumeIsolated { self?.scheduleEvaluate() }
            }
        }
    }

    // MARK: - Engine

    private func startEngine(for device: AudioOutputDevice) {
        guard #available(macOS 14.2, *), let engine = engine as? SoftVolumeEngine else { return }
        generation += 1
        let gen = generation
        let gain = outputGain
        phase = .starting
        runningSignature = device.engineSignature
        AppLog.write("soft volume: starting on \"\(device.name)\" (\(device.transportName), \(Int(device.sampleRate)) Hz, \(device.outputChannels) ch)")
        engineQueue.async {
            var failure: String?
            do {
                try engine.start(on: device, gain: gain)
                let members = device.group.map { " → " + $0.members.map(\.uid).joined(separator: " + ") } ?? ""
                AppLog.write("soft volume: running, \(engine.tapKind) tap\(members)")
            } catch {
                failure = "\(error)"
                AppLog.write("soft volume: start failed: \(error)")
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, gen == self.generation else { return }
                if let failure {
                    // The engine already removed its tap, so the original audio is back.
                    self.recordFailure(failure, signature: device.engineSignature)
                } else {
                    self.phase = .active
                    self.startMeter()
                    self.startWatchdog()
                    engine.setGain(self.outputGain)   // in case a key moved it while starting
                }
            }
        }
    }

    private func recordFailure(_ message: String, signature: String) {
        runningSignature = nil
        failedSignature = signature
        failures += 1
        phase = .failed(message)
        if failures < Self.maxFailures { scheduleEvaluate(delay: Double(failures) * 3) }
    }

    private func startWatchdog() {
        watchdog = SoftVolumeWatchdog()
        guard watchdogTimer == nil else { return }
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: SoftVolumeWatchdog.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchdogTick() }
        }
    }

    private func watchdogTick() {
        guard let output else { return }
        if waitingForQuiet {
            guard !CoreAudioQuery.isSomeonePlaying(to: output) else { return }
            clearFailures()
            evaluate()
            return
        }
        guard isActive, #available(macOS 14.2, *), let engine = engine as? SoftVolumeEngine else { return }
        let kind = engine.tapKind
        let heard = engine.heardAudio
        if heard { provenTaps.insert(kind) }
        let proven = heard || provenTaps.contains(kind)
        let action = watchdog.tick(cycles: engine.cycles, heardAudio: proven,
                                   someonePlaying: !proven && CoreAudioQuery.isSomeonePlaying(to: output))
        switch action {
        case .none:
            break
        case .rebuild:
            AppLog.write("soft volume: audio callback stalled, rebuilding")
            stopEngine()
            recordFailure("The audio device stopped asking for audio.", signature: output.engineSignature)
        case .release:
            AppLog.write("soft volume: apps are playing but the \(kind) tap is silent, giving the original audio back")
            stopEngine()
            failedSignature = output.engineSignature
            waitingForQuiet = true
            phase = .failed("macOS isn't delivering the audio to BA-KEY Menu, so the original sound was restored. Check the System Audio Recording permission.")
        }
    }

    /// Every 5 s while active: levels for the menu, and a log line when something was clipping or limited.
    private func startMeter() {
        guard meterTimer == nil else { return }
        meterTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.readMeter() }
        }
    }

    private func readMeter() {
        guard isActive, #available(macOS 14.2, *), let engine = engine as? SoftVolumeEngine else {
            meterTimer?.invalidate()
            meterTimer = nil
            meter = nil
            return
        }
        let d = engine.takeDiagnostics()
        meter = d.hadAudio ? d : nil
        if d.hadAudio, d.inputPeakDB > -1 || d.limiterDB < -0.5 || d.underruns > 0 {
            AppLog.write(String(format: "soft volume: in peak %.1f dBFS, %llu clipped samples, limiter %.1f dB, %llu underruns",
                                d.inputPeakDB, d.clippedSamples, d.limiterDB, d.underruns))
        }
    }

    private func stopEngine() {
        guard runningSignature != nil || phase == .active || phase == .starting else { return }
        generation += 1
        runningSignature = nil
        guard #available(macOS 14.2, *), let engine = engine as? SoftVolumeEngine else { return }
        engineQueue.async {
            guard engine.isRunning else { return }
            engine.stop()
            AppLog.write("soft volume: stopped")
        }
    }

    /// Quit: tear down synchronously so the original audio is unmuted before the process ends.
    private func shutdown() {
        interceptor.stop()
        generation += 1
        guard #available(macOS 14.2, *), let engine = engine as? SoftVolumeEngine else { return }
        engineQueue.sync { engine.stop() }
    }

    // MARK: - Per-device persistence (key: Core Audio device UID)

    private func savedVolume(for uid: String) -> VolumeState {
        guard let all = defaults.dictionary(forKey: Keys.devices) as? [String: [String: Any]],
              let entry = all[uid], let level = entry["level"] as? Double
        else { return VolumeState() }
        return VolumeState(level: level, muted: entry["muted"] as? Bool ?? false,
                           lastAudible: entry["lastAudible"] as? Double)
    }

    private func save(_ state: VolumeState, for uid: String) {
        var all = defaults.dictionary(forKey: Keys.devices) as? [String: [String: Any]] ?? [:]
        all[uid] = ["level": state.level, "muted": state.muted, "lastAudible": state.lastAudible]
        defaults.set(all, forKey: Keys.devices)
    }

    private func openPrivacySettings(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
