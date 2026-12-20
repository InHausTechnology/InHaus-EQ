//
//  EQWindow.swift
//  InHausEQ
//
//  The main equalizer window: response curve, 10 faders, preamp, on/off and reset.
//

import SwiftUI
import AppKit
import Foundation
import UniformTypeIdentifiers

struct EQWindowView: View {
    @Bindable var model: EQModel
    let audio: AudioController
    let catalog: AutoEQCatalog
    let analyzer: SpectrumAnalyzer
    @State private var importing = false
    @State private var confirmingReset = false
    @State private var importError: String?

    var body: some View {
        let chain = model.chain()
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header
                if audio.needsPermission {
                    PermissionBanner()
                }
                ResponseCurveView(bands: chain.bands, preampDB: chain.preampDB,
                                  sampleRate: audio.sampleRate, height: 200,
                                  analyzer: analyzer)
                faders
                Divider()
                preampRow
                HStack {
                    Toggle("Auto Headroom", isOn: $model.autoHeadroom)
                        .help("Lower the preamp when EQ boosts would exceed full scale. Applies to all outputs and leaves volume controls unchanged.")
                    Spacer()
                    if model.autoHeadroom && !model.bypass {
                        Text(String(format: "Effective preamp %+.1f dB", model.effectivePreampDB))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Divider()
                AppVolumeList(manager: audio.appVolume, includePaused: true)
                Divider()
                SampleRateControls(audio: audio)
                headphoneRow
            }
            .padding(20)
        }
        .frame(minWidth: 680, minHeight: 540, alignment: .top)
    }

    // MARK: - Sections

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("InHaus EQ")
                    .font(.title2.weight(.semibold))
                Text(audio.needsPermission ? "Needs permission to hear system audio"
                     : (audio.isRunning ? audio.outputName : (audio.lastError ?? "Not running")))
                    .font(.callout)
                    .foregroundStyle(audio.lastError == nil ? Color.secondary : Color.red)
                    .lineLimit(2)
            }
            Spacer()
            Toggle("EQ on", isOn: Binding(get: { !model.bypass }, set: { model.bypass = !$0 }))
                .toggleStyle(.switch)
            Button("Reset") { confirmingReset = true }
                .help("Restore audio defaults")
                .alert("Reset audio settings?", isPresented: $confirmingReset) {
                    Button("Cancel", role: .cancel) {}
                    Button("Reset", role: .destructive) {
                        model.reset()
                        importError = nil
                    }
                } message: {
                    Text("Restore to original settings. Saved imports and other output profiles stay intact.")
                }
        }
    }

    private var faders: some View {
        let correction = model.correctionAtBands()
        return VStack(alignment: .leading, spacing: 8) {
            if let profile = model.headphone {
                Text(model.isAdjusted
                     ? "Custom, based on the \(profile.name) correction. Reset goes back to it."
                     : "Sliders start at the \(profile.name) correction. Move any of them to fine-tune it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack(alignment: .top, spacing: 0) {
                ForEach(EQModel.frequencies.indices, id: \.self) { i in
                    let shown = correction[i] + model.gains[i]
                    VStack(spacing: 6) {
                        BandReadout(value: sliderBinding(i, base: correction[i]), label: EQModel.labels[i])
                            .id("\(model.deviceName)-\(correction[i])")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(abs(shown) < 0.05 ? Color.secondary : Color.primary)
                        VerticalFader(value: sliderBinding(i, base: correction[i]), range: EQModel.gainRange,
                                      label: "\(EQModel.labels[i]) hertz")
                            .id(model.profileRevision)
                        Text(EQModel.labels[i])
                            .font(.caption.weight(.medium))
                            .onTapGesture(count: 2) { model.gains[i] = 0 }
                            .help(model.headphone == nil
                                  ? "Double-click to reset this band"
                                  : "Double-click to put this band back to the correction")
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .disabled(model.bypass)
        .opacity(model.bypass ? 0.5 : 1)
    }

    /// Slider i shows the correction there plus your adjustment; moving it changes only
    /// your adjustment.
    private func sliderBinding(_ i: Int, base: Float) -> Binding<Float> {
        Binding(
            get: { base + model.gains[i] },
            set: { model.gains[i] = EQModel.adjustment(showing: $0, base: base) }
        )
    }

    private var preampRow: some View {
        let base = model.correctionPreampDB
        return HStack(spacing: 12) {
            Text("Preamp")
                .frame(width: 64, alignment: .leading)
            Slider(value: Binding(get: { base + model.preampDB },
                                  set: { model.preampDB = EQModel.adjustment(showing: $0, base: base) }),
                   in: EQModel.preampRange)
            Text(String(format: "%+.1f dB", base + model.preampDB))
                .font(.callout.monospacedDigit())
                .frame(width: 70, alignment: .trailing)
                .onTapGesture(count: 2) { model.preampDB = 0 }
        }
        .help(model.headphone == nil
              ? "Turn this down if big boosts start to distort"
              : "Starts at the headphone profile's preamp. Turn it down if boosts start to distort")
    }

    private var headphoneRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "headphones")
                    .foregroundStyle(.secondary)
                if let profile = model.headphone {
                    Text(model.headphoneTitle ?? profile.name)
                        .fontWeight(.medium)
                    if model.isAdjusted {
                        Text("based on \(profile.name)")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else {
                    Text("No headphone profile")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if model.headphone != nil {
                    Button("Clear") { model.headphone = nil }
                }
                Button("From File…") { importing = true }
                    .help("Load a ParametricEQ.txt you already have (EqualizerAPO format)")
            }
            HeadphonePicker(model: model, catalog: catalog, showHeader: false)
                .onChange(of: model.profileRevision) { importError = nil }
            if let importError {
                Text(importError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Text(footnote)
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .font(.callout)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText, .text]) { result in
            handleImport(result)
        }

    }

    private var footnote: String {
        let device = model.deviceName.isEmpty ? "this device" : model.deviceName
        if let profile = model.headphone {
            let preamp = String(format: "%+.1f", profile.preampDB)
            return "\(profile.filters.count) correction filters, preamp \(preamp) dB. Saved for \(device)."
        }
        return "Settings are saved for \(device). Each output keeps its own."
    }

    private func handleImport(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            importError = error.localizedDescription
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let text = try String(contentsOf: url, encoding: .utf8)
                let profile = try AutoEQParser.parse(text, name: Self.profileName(from: url))
                model.headphone = try catalog.saveImport(profile)
                importError = nil
            } catch {
                importError = "Couldn't import \(url.lastPathComponent): \(error.localizedDescription)"
            }
        }
    }

    /// "Sennheiser HD 660S2 ParametricEQ.txt" -> "Sennheiser HD 660S2"
    private static func profileName(from url: URL) -> String {
        var name = url.deletingPathExtension().lastPathComponent
        for suffix in [" ParametricEQ", "ParametricEQ", " FixedBandEQ"] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
        }
        name = name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "Imported profile" : name
    }
}

/// A vertical fader: drag or click anywhere on it. VoiceOver sees a normal slider.
struct VerticalFader: View {
    @Binding var value: Float
    let range: ClosedRange<Float>
    var step: Float = 0.5
    var label: String = ""

    @FocusState private var focused: Bool
    @State private var hovered = false
    @State private var heldArrow: KeyEquivalent?

    private func nudge(_ key: KeyEquivalent) {
        let delta: Float = key == .upArrow || key == .rightArrow ? 1 : -1
        let next = min(range.upperBound, max(range.lowerBound, ((value * 10).rounded() + delta) / 10))
        if next != value { value = next }
    }

    @Environment(\.isEnabled) private var enabled

    private static let pad: CGFloat = 8          // room for the thumb at the ends
    private static let thumbSize: CGFloat = 16

    var body: some View {
        GeometryReader { geo in
            let track = max(geo.size.height - Self.pad * 2, 1)
            let span = range.upperBound - range.lowerBound
            let drawn = min(max(value, range.lowerBound), range.upperBound)   // a correction can sit past the ends
            let thumbY = Self.pad + track * CGFloat(1 - (drawn - range.lowerBound) / span)
            let zeroY = Self.pad + track * CGFloat(1 - (0 - range.lowerBound) / span)

            ZStack(alignment: .top) {
                Capsule()
                    .fill(Color.secondary.opacity(0.2))
                    .frame(width: 4, height: track)
                    .offset(y: Self.pad)
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: 4, height: abs(thumbY - zeroY))
                    .offset(y: min(thumbY, zeroY))
                Rectangle()
                    .fill(Color.secondary.opacity(0.5))
                    .frame(width: 12, height: 1)
                    .offset(y: zeroY)
                Circle()
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 2))
                    .frame(width: Self.thumbSize, height: Self.thumbSize)
                    .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
                    .offset(y: thumbY - Self.thumbSize / 2)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let fraction = 1 - Float(min(max((drag.location.y - Self.pad) / track, 0), 1))
                        let raw = range.lowerBound + fraction * span
                        let snapped = (raw / step).rounded() * step
                        value = min(max(snapped, range.lowerBound), range.upperBound)
                    }
            )
        }
        .frame(width: 28, height: 170)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onHover { inside in
            hovered = inside
            if !inside { heldArrow = nil }
            if !inside || (enabled && !(NSApp.keyWindow?.firstResponder is NSTextView)) {
                focused = inside
            }
        }
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow],
                    phases: [.down, .repeat, .up]) { key in
            if key.phase == .up {
                guard heldArrow == key.key else { return .ignored }
                heldArrow = nil
                return .handled
            }
            guard hovered, enabled, key.modifiers.intersection([.command, .option, .control]).isEmpty
            else { return .ignored }
            // Own the repeat cadence so system repeats never double-step.
            if key.phase == .down && heldArrow != key.key {
                heldArrow = key.key
                nudge(key.key)
            }
            return .handled
        }
        .task(id: heldArrow) {
            guard let key = heldArrow else { return }
            do {
                try await Task.sleep(for: .milliseconds(350))
                while !Task.isCancelled && heldArrow == key && focused && hovered && enabled {
                    nudge(key)
                    try await Task.sleep(for: .milliseconds(65))
                }
            } catch { return }
        }
        .onChange(of: focused) { if !focused { heldArrow = nil } }
        .onChange(of: enabled) { if !enabled { heldArrow = nil } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            heldArrow = nil
        }
        .onDisappear { heldArrow = nil }
        .help("Hover and tap or hold an arrow key for 0.1 dB steps")
        .accessibilityRepresentation {
            Slider(value: $value, in: range, step: 0.1) { Text(label) }
        }
    }
}

private struct BandReadout: View {
    @Binding var value: Float
    let label: String
    @State private var draft = ""
    @State private var editing = false
    @FocusState private var focused: Bool

    private var display: String {
        let db = abs(value) < 0.005 ? 0 : value
        let hundredths = (db * 100).rounded()
        return String(format: hundredths.truncatingRemainder(dividingBy: 10) == 0 ? "%+.1f" : "%+.2f", db)
    }

    private var parsed: Float? {
        guard let number = Float(draft.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")), EQModel.gainRange.contains(number)
        else { return nil }
        return number
    }

    var body: some View {
        Group {
            if editing {
                TextField("dB", text: $draft)
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.center)
                    .focused($focused)
                    .onAppear { focused = true }
                    .onSubmit {
                        guard let parsed else { NSSound.beep(); return }
                        value = parsed
                        editing = false
                    }
                    .onExitCommand { editing = false }
                    .onChange(of: focused) { if !focused { editing = false } }
                    .background(RoundedRectangle(cornerRadius: 3)
                        .stroke(parsed == nil ? Color.red : Color.accentColor))
            } else {
                Button(display) {
                    draft = display
                    editing = true
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: 48)
        .accessibilityLabel("\(label) hertz gain in decibels")
        .help("Enter −12 to +12 dB. Return applies, Escape cancels.")
    }
}
