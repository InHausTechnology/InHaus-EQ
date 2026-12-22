// swiftc InHausEQ/UI/EQWindowLayout.swift Tests/WindowLayoutChecks.swift -o /tmp/inh-layout
import SwiftUI

@main
struct WindowLayoutChecks {
    static func main() {
        var checks = 0
        for width: CGFloat in [480, 512, 560, 640, 802, 803, 804, 946, 1280] {
            for panel: CGFloat in [290, 380, 540, 980] {
                var lastPlot: CGFloat = 0
                var lastTrack: CGFloat = 0
                for height: CGFloat in [500, 610, 750, 840, 1000, 1440] {
                    let size = CGSize(width: width - 16, height: height - 16)
                    let layout = EQWindowLayout(viewport: size)
                    let frames = layout.frames { index, _ in [42, 0, 62, panel][index] }
                    precondition(frames[0].minY == (layout.compact ? 8 : 12))
                    let controls = frames[3]
                    let graph = frames[1]
                    let sizes = EQWindowLayout.plotSizes(height: graph.height)
                    precondition(layout.compact == (width < 803))
                    precondition(sizes.plot >= lastPlot && sizes.track >= lastTrack)
                    precondition(sizes.plot >= 130 && sizes.track >= 74)
                    precondition(sizes.plot + sizes.track + 64 == graph.height)
                    lastPlot = sizes.plot
                    lastTrack = sizes.track
                    for (i, rect) in frames.enumerated() {
                        precondition(rect.minX >= 0 && rect.maxX <= size.width)
                        for next in frames.dropFirst(i+1) { precondition(!rect.intersects(next)) }
                    }
                    if layout.compact {
                        precondition(controls.minY > frames[2].maxY && controls.width == size.width)
                        precondition(graph.width >= 10 * 40 + 20)
                        precondition(controls.maxY == max(size.height, 8 + 42 + 272 + 62 + 27 + panel))
                    } else {
                        precondition(controls.maxX < graph.minX && controls.height == max(size.height, panel))
                        precondition(graph.width >= 10 * 48 + 20)
                        precondition(frames[2].maxY + 13 == size.height)
                    }
                    checks += 1
                }
            }
        }
        print("Passed \(checks) window layout checks")
    }
}
