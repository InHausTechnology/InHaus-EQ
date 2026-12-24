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
    @Bindable var analyzer: SpectrumAnalyzer
    @Environment(\.colorScheme) private var scheme
    @State private var activeBand: Int?
    @State private var importUID = ""
    @State private var importing = false
    @State private var confirmingReset = false
    @State private var importError: String?
    /// Shown while the imported profile it belongs to is selected.
    @State private var importNote: (profile: String, text: String)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let style = StudioStyle(scheme: scheme)
        GeometryReader { window in
            let layout = EQWindowLayout(viewport: window.size)
            ScrollView {
                layout {
                    VStack(alignment: .leading, spacing: 10) {
                        header
                        if audio.needsPermission { PermissionBanner() }
                        if let version = UpdateChecker.shared.availableVersion { UpdateBanner(version: version) }
                        if let error = audio.lastError { Text(error).foregroundStyle(.red) }
                    }
                    plotAndFaders(compact: layout.compact)
                    preampControls
                    controls(compact: layout.compact, style: style)
                }
                .frame(width: window.size.width)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(8)
        .frame(minWidth: 480, minHeight: 500)
        .background(style.sheet)
        .tint(style.blue)
    }

    private func plotAndFaders(compact: Bool) -> some View {
        let chain = model.chain()
        return GeometryReader { area in
            let sizes = EQWindowLayout.plotSizes(height: area.size.height)
            VStack(spacing: 10) {
                ResponseCurveView(bands: model.bypass ? [] : chain.bands,
                                  preampDB: model.bypass ? 0 : chain.preampDB,
                                  sampleRate: audio.sampleRate, height: sizes.plot,
                                  analyzer: analyzer, activeBand: activeBand)
                    .opacity(model.bypass ? 0.45 : 1)
                faders(height: sizes.track, compact: compact)
            }
        }
    }

    private var preampControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            HStack(spacing: 16) {
                preampRow
                Toggle("Auto Headroom", isOn: $model.autoHeadroom)
                    .toggleStyle(.switch).fixedSize()
                    .help("Lower the preamp automatically to prevent clipping.")
            }
            Text(String(format: "Effective preamp %+.1f dB", model.bypass ? 0 : model.effectivePreampDB))
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private var output: some View {
        HStack {
            OutputBadge(kind: audio.isRunning ? audio.outputKind : .other)
            VStack(alignment: .leading) {
                Text(audio.isRunning ? audio.outputName : "Not running")
                    .font(.headline).lineLimit(2)
                if audio.isRunning {
                    let rate = SampleRateMenu.formatRate(audio.sampleRate)
                    let link = audio.outputKind.connection
                    Text(link.isEmpty ? rate : rate + "  ·  " + link)
                        .font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }
        }
    }

    private func controls(compact: Bool, style: StudioStyle) -> some View {
        let actionWidth: CGFloat? = compact ? 168 : nil
        return VStack(alignment: .leading, spacing: compact ? 8 : 16) {
            HStack {
                output
                if compact {
                    Spacer()
                    StudioSettings(analyzer: analyzer, expanded: true)
                }
            }
            MasterVolume(model: model)
            Divider()
            headphoneRow(actionWidth: actionWidth)
            Divider()
            SampleRateControls(audio: audio, sidebar: true, actionWidth: actionWidth)
            Divider()
            AppVolumeList(manager: audio.appVolume, includePaused: true)
            if !compact {
                Spacer(minLength: 0)
                StudioSettings(analyzer: analyzer, expanded: true)
            }
        }
        .padding(compact ? 12 : 16)
        .padding(.top, compact ? 0 : 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(style.sidebar, in: RoundedRectangle(cornerRadius: 18))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: compact)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("InHaus EQ")
                    .font(.title2.weight(.semibold))
                if let profile = model.headphone {
                    HStack(spacing: 6) {
                        Text(profile.name).lineLimit(1).minimumScaleFactor(0.85)
                        Text(model.isAdjusted ? "/  Custom" : "/  Reference").fixedSize()
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .help(profile.name)
                } else {
                    Text("No headphone profile").foregroundStyle(.secondary)
                }
            }
            Spacer()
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
            Toggle("EQ", isOn: Binding(get: { !model.bypass }, set: { model.bypass = !$0 }))
                .toggleStyle(.switch).fixedSize()
        }
        .frame(height: 42)
    }

    private func faders(height: CGFloat, compact: Bool) -> some View {
        let correction = model.correctionAtBands()
        return HStack(spacing: 0) {
            VStack {
                Text("Hz")
                Spacer()
                Text("dB")
            }
            .font(.caption).foregroundStyle(.secondary).frame(height: height + 40)
            HStack(alignment: .top, spacing: 0) {
                ForEach(EQModel.frequencies.indices, id: \.self) { i in
                    let shown = correction[i] + model.gains[i]
                    VStack(spacing: 6) {
                        Text(EQModel.labels[i])
                            .font(.caption.weight(.medium))
                            .onTapGesture(count: 2) { model.gains[i] = 0 }
                            .help(model.headphone == nil
                                  ? "Double-click to reset this band"
                                  : "Double-click to put this band back to the correction")
                        VerticalFader(value: sliderBinding(i, base: correction[i]), range: EQModel.gainRange,
                                      step: 0.1, label: "\(EQModel.labels[i]) hertz")
                            .frame(height: height)
                            .id(model.profileRevision)
                        BandReadout(width: compact ? 40 : 48, value: sliderBinding(i, base: correction[i]), label: EQModel.labels[i])
                            .id("\(model.profileRevision)-\(correction[i])")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(abs(shown) < 0.05 ? Color.secondary : Color.primary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(StudioStyle(scheme: scheme).blue.opacity(activeBand == i ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 12))
                    .onHover { inside in
                        if inside { activeBand = i } else if activeBand == i { activeBand = nil }
                    }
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

    private func headphoneRow(actionWidth: CGFloat?) -> some View {
        let row = actionWidth == nil
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
        return VStack(alignment: .leading, spacing: 4) {
            Text("Headphones").font(.headline)
            row {
                StudioProfile(model: model, catalog: catalog)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onChange(of: model.profileRevision) { importError = nil }
                Button("Import from File…") { importUID = model.deviceUID; importing = true }
                    .disabled(model.deviceUID.isEmpty || catalog.libraryError != nil)
                    .buttonStyle(.borderless)
                    .frame(width: actionWidth, height: actionWidth == nil ? nil : 49, alignment: .leading)
                    .padding(.top, actionWidth == nil ? 4 : 0)
            }
            if !catalog.unassigned.isEmpty {
                Menu("Assign older import…") {
                    ForEach(catalog.unassigned, id: \.name) { profile in
                        Button(profile.name) {
                            do { model.headphone = try catalog.saveImport(profile, for: model.deviceUID) }
                            catch { importError = error.localizedDescription }
                        }
                    }
                }
                .disabled(model.deviceUID.isEmpty)
            }
            if let importError {
                Text(importError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if let importNote, importNote.profile == model.headphone?.name {
                Text(importNote.text)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(footnote)
                .font(.caption)
                .foregroundStyle(.secondary)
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
                let (profile, skipped) = try AutoEQParser.parseCounting(text, name: Self.profileName(from: url))
                guard model.deviceUID == importUID else {
                    importError = "Output changed. Import again for the current output."
                    return
                }
                let saved = try catalog.saveImport(profile, for: importUID)
                model.headphone = saved
                importError = nil
                importNote = skipped == 0 ? nil : (saved.name, skipped == 1
                    ? "1 filter in this file isn't supported and was left out."
                    : "\(skipped) filters in this file aren't supported and were left out.")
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
    @Environment(\.colorScheme) private var scheme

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
                    .frame(width: 5, height: track)
                    .offset(y: Self.pad)
                Capsule()
                    .fill(StudioStyle(scheme: scheme).blue)
                    .frame(width: 5, height: abs(thumbY - zeroY))
                    .offset(y: min(thumbY, zeroY))
                Rectangle()
                    .fill(Color.secondary.opacity(0.5))
                    .frame(width: 12, height: 1)
                    .offset(y: zeroY)
                Capsule()
                    .fill(hovered || focused ? StudioStyle(scheme: scheme).blue : Color.white)
                    .frame(width: 23, height: 13)
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                    .offset(y: thumbY - 6.5)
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
        .frame(width: 28)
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
    let width: CGFloat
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
        .lineLimit(1).minimumScaleFactor(0.85)
        .frame(width: width)
        .accessibilityLabel("\(label) hertz gain in decibels")
        .help("Enter −12 to +12 dB. Return applies, Escape cancels.")
    }
}

/// The current output's icon, shared by the EQ window and the menu bar panel.
struct OutputBadge: View {
    let kind: OutputKind
    var size: CGFloat = 40

    private var icon: Image {
        switch kind {
        case .computer: Image("OutputMac")
        case .bluetooth: Image("OutputAirPods")
        case .wired, .usbHeadset: Image("OutputWired")
        case .usbDAC: Image("OutputDAC")
        case .display: Image("OutputHDMI")
        case .airPlay: Image("OutputAirPlay")
        case .bluetoothSpeaker, .usbSpeaker: Image(systemName: "hifispeaker.2")
        case .virtual: Image(systemName: "waveform")
        case .other: Image(systemName: "speaker.wave.2")
        }
    }

    var body: some View {
        icon.resizable().scaledToFit()
            .frame(width: size * 0.7, height: size * 0.7)
            .foregroundStyle(StudioStyle(scheme: .light).blue)
            .frame(width: size, height: size)
            .background(StudioStyle(scheme: .light).plot, in: RoundedRectangle(cornerRadius: 11))
            .accessibilityHidden(true)
    }
}
