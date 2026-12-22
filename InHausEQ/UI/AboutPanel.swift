import AppKit
import SwiftUI

struct StudioLogo: View {
    let size: CGFloat

    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

@MainActor
enum AboutPanel {
    private static let window: NSWindow = {
        let panel = NSWindow(contentViewController: NSHostingController(rootView: AboutView()))
        panel.title = "About InHaus EQ"
        panel.styleMask = [.titled, .closable, .fullSizeContentView]
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.center()
        return panel
    }()

    static func show() {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

private struct AboutView: View {
    @Environment(\.colorScheme) private var scheme

    private var version: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "–"
        guard let build = info?["CFBundleVersion"] as? String else { return "Version \(version)" }
        return "Version \(version)  ·  Build \(build)"
    }

    var body: some View {
        let style = StudioStyle(scheme: scheme)
        VStack(spacing: 18) {
            VStack(spacing: 5) {
                StudioLogo(size: 112)
                    .shadow(color: style.violet.opacity(0.18), radius: 10, y: 5)
                Text("InHaus EQ").font(.system(size: 26, weight: .bold))
                Text(version).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Text("A system-wide equalizer for your Mac.").padding(.top, 6)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
            .background(style.plot, in: RoundedRectangle(cornerRadius: 18))

            VStack(spacing: 7) {
                Text("Headphone corrections").font(.headline)
                Text("[AutoEQ](https://github.com/jaakkopasanen/AutoEq) by Jaakko Pasanen · MIT License")
                Text("Measurements by oratory1990, crinacle, Rtings and others credited in the AutoEQ project.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout)
            .padding(.horizontal, 20)
            if let copyright = Bundle.main.infoDictionary?["NSHumanReadableCopyright"] as? String {
                Text(copyright).font(.caption).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(12)
        .padding(.bottom, 6)
        .frame(width: 376)
        .background(style.sheet.ignoresSafeArea())
        .tint(style.blue)
    }
}
