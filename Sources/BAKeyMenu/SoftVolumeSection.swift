import SoftVolume
import SwiftUI

/// Menu section: the "software volume" switch, and a slider while it is driving an output.
struct SoftVolumeSection: View {
    @EnvironmentObject var soft: SoftVolumeController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Software volume for fixed outputs (HDMI/DP)", isOn: $soft.enabled)
                .toggleStyle(.checkbox)
                .font(.callout)
                .help("For monitors whose audio has no volume control in macOS. The volume keys and the knob control it, with the same steps as macOS.")

            if soft.enabled {
                status
                if soft.needsAccessibility { accessibilityHelp }
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch soft.phase {
        case .off:
            EmptyView()
        case .unsupported:
            note("Needs macOS 14.2 or later.")
        case .noOutput:
            note("No audio output selected.")
        case .native:
            note("“\(soft.output?.name ?? "This output")” has its own volume; the keys go to macOS.")
        case .starting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                note("Starting on “\(soft.output?.name ?? "output")”…")
            }
        case .active:
            HStack(spacing: 8) {
                Button { soft.toggleMute(showHUD: false) } label: {
                    Image(systemName: soft.volume.isSilent ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 18)
                }
                .buttonStyle(.plain)
                .help(soft.volume.muted ? "Unmute" : "Mute")
                Slider(value: Binding(get: { soft.volume.level }, set: { soft.setLevel($0) }), in: 0...1)
                Text(soft.volume.muted ? "muted" : "\(Int((soft.volume.level * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 40, alignment: .trailing)
            }
            PresetPicker()
            SoundSettings()
            note("“\(soft.output?.name ?? "Output")” · if you hear nothing, allow BA-KEY Menu under System Audio Recording.")
            Button("Open Privacy settings") { soft.openAudioCaptureSettings() }
                .font(.caption)
        case .failed(let why):
            VStack(alignment: .leading, spacing: 4) {
                Text(why).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                Button("Try again") { soft.retry() }.font(.caption)
            }
        }
    }

    private var accessibilityHelp: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("The volume keys need the Accessibility permission.", systemImage: "hand.raised")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Text("Enable “BA-KEY Menu” in System Settings → Privacy & Security → Accessibility. It starts working right away; the slider works without it.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Settings") { soft.requestAccessibility() }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.15)))
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Limiter, headroom and bass cut, for monitors whose speakers distort.
private struct SoundSettings: View {
    @EnvironmentObject var soft: SoftVolumeController
    @State private var expanded = false

    var body: some View {
        DisclosureGroup("Sound", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                ToneSlider(title: "Bass", value: $soft.bassDB)
                ToneSlider(title: "Mid", value: $soft.midDB)
                Picker("Mid at", selection: $soft.midHz) {
                    ForEach(SoftVolumeController.midHzChoices, id: \.self) { hz in
                        Text(hz < 1000 ? "\(Int(hz)) Hz" : String(format: "%g kHz", hz / 1000)).tag(hz)
                    }
                }
                .help("Center of the Mid control. A nasal, \"boxy\" sound usually sits around 800 Hz–1.5 kHz: lower Mid and try each.")
                ToneSlider(title: "Treble", value: $soft.trebleDB)
                HStack {
                    Text("Nasal sound? Lower Mid.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Flat") { soft.resetTone() }.font(.caption)
                }
                Divider()
                Toggle("Limiter (never clips)", isOn: $soft.limiter)
                    .toggleStyle(.checkbox)
                    .help("Keeps the output under -1 dBFS. Loud peaks are turned down for a moment instead of clipping.")
                Picker("Max volume", selection: $soft.maxOutputDB) {
                    ForEach(SoftVolumeController.maxOutputChoices, id: \.self) { db in
                        Text(db == 0 ? "Full (0 dB)" : String(format: "%.0f dB", db)).tag(db)
                    }
                }
                .help("How loud 100 % is. Lower it if the monitor's speakers distort near the top.")
                Picker("Bass cut", selection: $soft.bassCutHz) {
                    ForEach(SoftVolumeController.bassCutChoices, id: \.self) { hz in
                        Text(hz == 0 ? "Off" : "Below \(Int(hz)) Hz").tag(hz)
                    }
                }
                .help("Small monitor speakers can't play deep bass and distort trying. Cutting it sounds cleaner.")
                if let m = soft.meter {
                    Text(meterText(m))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(m.inputPeakDB > 0 ? .orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 4)
        }
        .font(.callout)
    }

    private func meterText(_ m: SoftVolumeDiagnostics) -> String {
        var parts = [String(format: "Input peak %.1f dB", m.inputPeakDB)]
        if m.clippedSamples > 0 { parts.append("source clipping") }
        if m.limiterDB < -0.1 { parts.append(String(format: "limiter %.1f dB", m.limiterDB)) }
        if m.underruns > 0 { parts.append("\(m.underruns) dropouts") }
        return parts.joined(separator: " · ") + " (last 5 s)"
    }
}

/// One tone control: label, slider in 0.5 dB steps, value. Double-click the value to reset.
private struct ToneSlider: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        HStack(spacing: 6) {
            Text(title).frame(width: 46, alignment: .leading)
            Slider(value: Binding(get: { value }, set: { value = ($0 * 2).rounded() / 2 }),
                   in: SoftVolumeController.toneRange)
            Text(value == 0 ? "0 dB" : String(format: "%+.1f dB", value))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 50, alignment: .trailing)
                .onTapGesture(count: 2) { value = 0 }
                .help("Double-click to reset")
        }
    }
}

/// Ready-made sound setups. Editing any value afterwards shows "Custom".
private struct PresetPicker: View {
    @EnvironmentObject var soft: SoftVolumeController

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Picker("Preset", selection: Binding(
                get: { soft.currentPreset?.id ?? "custom" },
                set: { id in if let p = SoftVolumeController.presets.first(where: { $0.id == id }) { soft.apply(p) } })) {
                ForEach(SoftVolumeController.presets) { Text($0.name).tag($0.id) }
                if soft.currentPreset == nil { Text("Custom").tag("custom") }
            }
            .font(.callout)
            Text(soft.currentPreset?.detail ?? "Your own settings (open Sound below).")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
