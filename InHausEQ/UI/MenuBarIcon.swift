//
//  MenuBarIcon.swift
//  InHausEQ
//
//  The menu bar icon: a tiny live spectrum (7 bars) while audio is playing, the slider symbol otherwise. Drawn as a template image so it matches the menu bar's light or dark appearance.
//

import SwiftUI
import AppKit

struct MenuBarIconLabel: View {
    let analyzer: SpectrumAnalyzer

    var body: some View {
        if analyzer.iconEnabled && analyzer.isLive {
            Image(nsImage: Self.bars(analyzer.iconLevels))
        } else {
            Image(systemName: "slider.vertical.3")
        }
    }

    /// 7 rounded bars, heights 0...1, bottom-aligned.
    static func bars(_ levels: [Float]) -> NSImage {
        let size = NSSize(width: 20, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            let count = max(levels.count, 1)
            let gap: CGFloat = 1.5
            let width = (rect.width - gap * CGFloat(count - 1)) / CGFloat(count)
            let minHeight: CGFloat = 2
            NSColor.black.setFill()
            for (i, level) in levels.enumerated() {
                let height = minHeight + CGFloat(min(max(level, 0), 1)) * (rect.height - 2 - minHeight)
                let bar = NSRect(x: CGFloat(i) * (width + gap), y: 1, width: width, height: height)
                NSBezierPath(roundedRect: bar, xRadius: width / 2, yRadius: width / 2).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// The dropdown's graph already keeps the shared spectrum active while visible.
struct DropdownWaveform: View {
    let analyzer: SpectrumAnalyzer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let resting: [Float] = [0.16, 0.48, 0.98, 0.66, 0.32, 0.47, 0.14]

    var body: some View {
        let live = analyzer.iconLevels
        let playing = !reduceMotion && analyzer.isLive && live.contains { $0 > 0.01 }
        let levels = playing ? live : Self.resting
        HStack(spacing: 2) {
            ForEach(levels.indices, id: \.self) { index in
                Capsule()
                    .fill(.white)
                    .frame(width: 2, height: 3 + 18 * CGFloat(levels[index]))
            }
        }
        .frame(width: 36, height: 36)
        .background(
            LinearGradient(colors: [Color(red: 0.03, green: 0.48, blue: 1),
                                    Color(red: 0.46, green: 0.25, blue: 0.96)],
                           startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .shadow(color: .blue.opacity(0.2), radius: 4, y: 2)
        .accessibilityHidden(true)
    }
}
