//
//  ResponseCurveView.swift
//  InHausEQ
//
//  Draws what the EQ is doing (the curve, from the same filter math as the audio engine) and, when given an analyzer, the live spectrum of what's playing behind it.
//

import SwiftUI
import Foundation

struct ResponseCurveView: View {
    let bands: [EQBand]
    let preampDB: Float
    var sampleRate: Double = 48000
    var height: CGFloat = 160
    var showsLabels = true
    /// Live spectrum, drawn behind the curve when set.
    var analyzer: SpectrumAnalyzer? = nil

    var activeBand: Int?
    @Environment(\.colorScheme) private var scheme
    private var style: StudioStyle { StudioStyle(scheme: scheme) }

    fileprivate static let minHz = 20.0
    fileprivate static let maxHz = 20000.0
    private static let rangeDB = 15.0
    private static let gridDB: [Double] = [-12, -6, 6, 12]
    private static let points = 256

    var body: some View {
        // Two layers: the spectrum redraws for every frame of levels, the grid and curve
        // only when the EQ changes. Nothing here may read the analyzer's levels.
        ZStack {
            if let analyzer { SpectrumLayer(analyzer: analyzer, showsLabels: showsLabels) }
            Canvas { context, size in
                drawCurve(in: &context, size: size)
            }
        }
        .frame(height: height)
        .onAppear { analyzer?.addViewer() }
        .onDisappear { analyzer?.removeViewer() }
        .background(style.plot)
        .clipShape(RoundedRectangle(cornerRadius: showsLabels ? 17 : 12))
        .accessibilityElement()
        .accessibilityLabel(analyzer == nil ? "EQ response curve" : "EQ response curve and live spectrum")
    }

    // MARK: - Geometry

    fileprivate static func x(_ hz: Double, width: CGFloat) -> CGFloat {
        CGFloat(log10(hz / minHz) / log10(maxHz / minHz)) * width
    }

    // MARK: - EQ curve

    private func drawCurve(in context: inout GraphicsContext, size: CGSize) {
        let w = size.width
        let h = size.height
        let inset: CGFloat = showsLabels ? 14 : 6
        let xFor: (Double) -> CGFloat = { hz in Self.x(hz, width: w) }
        let yFor: (Double) -> CGFloat = { db in
            let clamped = min(max(db, -Self.rangeDB), Self.rangeDB)
            return h / 2 - CGFloat(clamped / Self.rangeDB) * (h / 2 - inset)
        }

        if showsLabels {
            var grid = Path()
            for hz in EQModel.frequencies {
                let x = xFor(Double(hz))
                grid.move(to: CGPoint(x: x, y: 12))
                grid.addLine(to: CGPoint(x: x, y: h - 12))
            }
            for db in Self.gridDB + [0] {
                grid.move(to: CGPoint(x: 30, y: yFor(db)))
                grid.addLine(to: CGPoint(x: w, y: yFor(db)))
            }
            context.stroke(grid, with: .color(Color.secondary.opacity(0.26)), lineWidth: 0.7)
            for db in Self.gridDB {
                let label = db > 0 ? "+\(Int(db))" : "\(Int(db))"
                context.draw(Text(label).font(.system(size: 11)).foregroundStyle(.secondary),
                             at: CGPoint(x: 4, y: yFor(db) - 2), anchor: .bottomLeading)
            }
        }

        // Curve
        var curve = Path()
        let rate = sampleRate > 0 ? sampleRate : 48000
        bands.withUnsafeBufferPointer { buffer in
            let count = Int32(buffer.count)
            for i in 0..<Self.points {
                let t = Double(i) / Double(Self.points - 1)
                let hz = Self.minHz * pow(Self.maxHz / Self.minHz, t)
                let db = eq_response_db(buffer.baseAddress, count, preampDB, rate, hz)
                let point = CGPoint(x: CGFloat(t) * w, y: yFor(db))
                if i == 0 { curve.move(to: point) } else { curve.addLine(to: point) }
            }
        }

        var area = curve
        area.addLine(to: CGPoint(x: w, y: h))
        area.addLine(to: CGPoint(x: 0, y: h))
        area.closeSubpath()
        context.fill(area, with: style.trace(width: w, opacity: 0.08))
        context.stroke(curve, with: style.trace(width: w),
                       style: StrokeStyle(lineWidth: showsLabels ? 2.7 : 1.8, lineCap: .round, lineJoin: .round))
        if let activeBand {
            let hz = Double(EQModel.frequencies[activeBand])
            let db = bands.withUnsafeBufferPointer {
                eq_response_db($0.baseAddress, Int32($0.count), preampDB, rate, hz)
            }
            let x = xFor(hz)
            let dot = Path(ellipseIn: CGRect(x: x - 5, y: yFor(db) - 5, width: 10, height: 10))
            context.fill(dot, with: .color(style.blue))
            context.stroke(dot, with: .color(.white), lineWidth: 2)
            let box = CGRect(x: min(max(x - 65, 6), w - 136), y: 10, width: 130, height: 26)
            context.fill(Path(roundedRect: box, cornerRadius: 9), with: .color(.black.opacity(0.8)))
            let label = Text(String(format: "%.0f Hz   %+.1f dB", hz, db)).font(.callout.bold()).foregroundStyle(.white)
            context.draw(label, at: CGPoint(x: box.midX, y: box.midY))
        }
    }
}

/// The live bars (after the EQ) and dashed line (before it).
private struct SpectrumLayer: View {
    let analyzer: SpectrumAnalyzer
    let showsLabels: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var scheme
    private var style: StudioStyle { StudioStyle(scheme: scheme) }

    // Spectrum scale (its own, independent of the EQ's ±15 dB). The analyzer's tilt
    // around 1 kHz makes typical music look roughly level, like most analyzers.
    private static let spectrumFloor: Float = -84
    private static let spectrumTop: Float = -6

    var body: some View {
        // Read the analyzer here (not inside the Canvas) so each new frame of levels
        // re-renders this view.
        let spectrum: (after: [Float], before: [Float])? =
            analyzer.isLive ? (analyzer.after, analyzer.before) : nil
        let frame = analyzer.frame

        Canvas { context, size in
            _ = frame
            if let spectrum {
                drawSpectrum(after: spectrum.after, before: spectrum.before, in: &context, size: size)
            }
        }
    }

    private func drawSpectrum(after: [Float], before: [Float],
                              in context: inout GraphicsContext, size: CGSize) {
        let w = size.width
        let h = size.height
        let count = min(SpectrumAnalyzer.points, after.count, before.count)
        guard count > 1 else { return }

        func y(_ db: Float, index i: Int) -> CGFloat {
            let t = (SpectrumAnalyzer.tilted(db, index: i) - Self.spectrumFloor)
                / (Self.spectrumTop - Self.spectrumFloor)
            return h - CGFloat(min(max(t, 0), 1)) * h
        }
        func line(_ levels: [Float]) -> Path {
            var path = Path()
            var previous = CGPoint.zero
            for i in 0..<count {
                let point = CGPoint(x: ResponseCurveView.x(SpectrumAnalyzer.frequency(atIndex: i), width: w),
                                    y: y(levels[i], index: i))
                if i == 0 { path.move(to: point) } else {
                    path.addQuadCurve(to: CGPoint(x: (previous.x + point.x) / 2,
                                                  y: (previous.y + point.y) / 2), control: previous)
                }
                previous = point
            }
            path.addLine(to: previous)
            return path
        }

        let layout = SpectrumBarLayout(width: w, scale: displayScale, bins: count, compact: !showsLabels)
        let time = reduceMotion ? 0 : ProcessInfo.processInfo.systemUptime
        var bars = Array(repeating: Path(), count: 7)
        for i in 0..<layout.count {
            var peak: CGFloat = 0
            for bin in layout.bins(for: i) {
                peak = max(peak, h - y(after[bin], index: bin))
            }
            guard peak > 0 else { continue }
            let bar = layout.bar(i, peak: peak, height: h, time: time)
            bars[bar.shade].addRect(bar.rect)
        }
        for (shade, path) in bars.enumerated() {
            context.fill(path, with: style.trace(width: w, opacity: 0.25 + Double(shade) * 0.02))
        }
        if showsLabels {
            context.stroke(line(before), with: .color(Color.secondary.opacity(0.35)),
                           style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
    }
}

private extension StudioStyle {
    func trace(width: CGFloat, opacity: Double = 1) -> GraphicsContext.Shading {
        .linearGradient(Gradient(colors: [blue.opacity(opacity), violet.opacity(opacity)]),
                        startPoint: .zero, endPoint: CGPoint(x: width, y: 0))
    }
}

// Keep the visual texture separate from the analyzer data and the actual EQ curve.
struct SpectrumBarLayout {
    let count: Int
    private let binCount: Int
    private let scale: CGFloat
    private let pitch: CGFloat

    init(width: CGFloat, scale: CGFloat, bins: Int, compact: Bool) {
        self.scale = scale
        binCount = bins
        let pixels = floor(width * scale)
        // Reserve at least one whole pixel of air, even on non-Retina displays.
        count = max(1, min(bins, compact ? 76 : 160, Int(pixels / 3)))
        pitch = pixels / CGFloat(count)
    }

    func bins(for index: Int) -> Range<Int> {
        (index * binCount / count)..<((index + 1) * binCount / count)
    }

    // Sample a shared random sequence at different phases and speeds. The
    // analyzer drives redraws, so this needs no timer or per-frame random draws.
    private static let targets = (0..<4096).map { _ in CGFloat.random(in: -0.07...0.07) }

    private func heightOffset(_ index: Int, time: TimeInterval) -> CGFloat {
        let phase = Double(index) * 23.618033989
        let position = phase + time * (3 + phase.truncatingRemainder(dividingBy: 1))
        let step = Int(position)
        let t = CGFloat(position - Double(step))
        let blend = t * t * (3 - 2 * t)
        let start = Self.targets[step % Self.targets.count]
        let end = Self.targets[(step + 1) % Self.targets.count]
        return start + (end - start) * blend
    }

    func bar(_ index: Int, peak: CGFloat, height: CGFloat, time: TimeInterval) -> (rect: CGRect, shade: Int) {
        let n = CGFloat(index + 1)
        let variation = (n * 0.618033989).truncatingRemainder(dividingBy: 1)
        let shade = Int((n * 0.414213562).truncatingRemainder(dividingBy: 1) * 7)
        let length = min(height, max(0, peak * (1 + heightOffset(index, time: time))))
        let left = (CGFloat(index) * pitch).rounded()
        let cell = (n * pitch).rounded() - left
        // Reserve one clear pixel per cell. Allow fractional widths on 1x
        // screens where a whole pixel would nearly double a narrow bar.
        let target = pitch * (0.55 + variation * 0.16)
        let thickness = max(1, min(cell - 1, scale >= 2 ? target.rounded() : target))
        let x = left + floor((cell - thickness) / 2)
        return (CGRect(x: x / scale, y: height - length, width: thickness / scale, height: length), shade)
    }
}
