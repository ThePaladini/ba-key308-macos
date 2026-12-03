import AppKit
import SwiftUI

/// The on-screen volume indicator shown when a key changes the software volume. Modelled on the classic macOS
/// one: a rounded translucent square near the bottom of the screen under the pointer, speaker icon, 16-segment
/// bar, fading out after about 1.5 s. Never takes focus or mouse clicks.
@MainActor
final class VolumeHUD {
    private static let size = NSSize(width: 200, height: 200)
    private static let bottomOffset: CGFloat = 140
    private static let visibleFor: TimeInterval = 1.5

    private let model = VolumeHUDModel()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    func show(level: Double, muted: Bool) {
        model.level = level
        model.muted = muted
        let panel = panel ?? makePanel()
        self.panel = panel

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        if let frame = screen?.frame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - Self.size.width / 2, y: frame.minY + Self.bottomOffset))
        }
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        hideWork?.cancel()
        let work = DispatchWorkItem { [weak panel] in
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.35
                panel?.animator().alphaValue = 0
            }, completionHandler: {
                MainActor.assumeIsolated {
                    if panel?.alphaValue == 0 { panel?.orderOut(nil) }
                }
            })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.visibleFor, execute: work)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true

        let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: Self.size))
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 18
        blur.layer?.masksToBounds = true

        let host = NSHostingView(rootView: VolumeHUDView(model: model))
        host.frame = blur.bounds
        host.autoresizingMask = [.width, .height]
        blur.addSubview(host)
        panel.contentView = blur
        return panel
    }
}

final class VolumeHUDModel: ObservableObject {
    @Published var level = 0.0
    @Published var muted = false
}

struct VolumeHUDView: View {
    @ObservedObject var model: VolumeHUDModel

    private var symbol: String {
        if model.muted || model.level == 0 { return "speaker.slash.fill" }
        switch model.level {
        case ..<0.34: return "speaker.wave.1.fill"
        case ..<0.67: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }

    var body: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 0)
            Image(systemName: symbol)
                .font(.system(size: 72, weight: .regular))
                .frame(height: 90)
                .foregroundStyle(.primary.opacity(0.85))
            HStack(spacing: 2) {
                ForEach(0..<16, id: \.self) { i in
                    // Each segment fills by quarters, so the fine steps (1/64) show too.
                    let fill = model.muted ? 0 : min(max(model.level * 16 - Double(i), 0), 1)
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color.primary.opacity(0.18))
                        GeometryReader { g in
                            Rectangle().fill(Color.primary.opacity(0.85)).frame(width: g.size.width * fill)
                        }
                    }
                    .frame(width: 7, height: 7)
                }
            }
            .padding(.bottom, 26)
        }
        .frame(width: 200, height: 200)
        .accessibilityElement()
        .accessibilityLabel(model.muted ? "Volume muted" : "Volume \(Int((model.level * 100).rounded())) percent")
    }
}
