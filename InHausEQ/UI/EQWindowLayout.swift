import SwiftUI

/// Measures the fixed controls before sharing the remaining height between plot and faders.
/// The window proposal alone determines the breakpoint, independent of scrollbars and content.
struct EQWindowLayout: Layout {
    let viewport: CGSize
    private let sidebar: CGFloat = 223
    private let wideInset: CGFloat = 22
    private let units: CGFloat = 20
    private let column: CGFloat = 50

    var compact: Bool { viewport.width < sidebar + 2 * wideInset + units + 10 * column }

    // Leave room for the Hz and dB rows, vertical padding, and plot-to-fader gap.
    static func plotSizes(height: CGFloat) -> (plot: CGFloat, track: CGFloat) {
        let available = max(0, height - 64)
        let plot = (available * 0.64).rounded()
        return (plot, available - plot)
    }

    private var gap: CGFloat { compact ? 9 : 13 }

    // The children are the header, graph and faders, preamp, and device controls.
    // Measure only the fixed sections. The live graph never dictates window size.
    func frames(measure: (Int, CGFloat) -> CGFloat) -> [CGRect] {
        let inset: CGFloat = compact ? 10 : wideInset
        let x = (compact ? 0 : sidebar) + inset
        let width = viewport.width - x - inset
        let panelWidth = compact ? viewport.width : sidebar
        let header = measure(0, width)
        let footer = measure(2, width)
        let panel = measure(3, panelWidth)
        // The window already reserves the title bar safe area.
        let top: CGFloat = compact ? 8 : 12
        let fixed = top + header + footer + 3 * gap + (compact ? panel : 0)
        let body = max(272, viewport.height - fixed)
        let plotY = top + header + gap
        let footerY = plotY + body + gap
        let panelY = compact ? footerY + footer + gap : 0
        return [
            CGRect(x: x, y: top, width: width, height: header),
            CGRect(x: x, y: plotY, width: width, height: body),
            CGRect(x: x, y: footerY, width: width, height: footer),
            CGRect(x: 0, y: panelY, width: panelWidth, height: compact ? panel : max(panel, viewport.height))
        ]
    }

    private func frames(_ views: Subviews) -> [CGRect] {
        frames { index, width in
            views[index].sizeThatFits(.init(width: width, height: nil)).height
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rects = frames(subviews)
        return CGSize(width: viewport.width, height: max(rects[2].maxY + gap, rects[3].maxY))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, rect) in zip(subviews, frames(subviews)) {
            view.place(at: CGPoint(x: bounds.minX + rect.minX, y: bounds.minY + rect.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(rect.size))
        }
    }
}
