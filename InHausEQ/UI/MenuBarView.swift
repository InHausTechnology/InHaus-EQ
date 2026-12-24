//
//  MenuBarView.swift
//  InHausEQ
//
//  The panel that drops down from the menu bar icon.
//

import SwiftUI
import Foundation
import AppKit

struct MenuBarView: View {
    @Bindable var model: EQModel
    let audio: AudioController
    let catalog: AutoEQCatalog
    @Bindable var analyzer: SpectrumAnalyzer
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var scheme

    @State private var panelHeight: CGFloat = 400

    var body: some View {
        let limit = min(540, (NSScreen.main?.visibleFrame.height ?? 800) - 40)
        ScrollView {
            panel.fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelHeight = ceil($0) }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 304, height: min(panelHeight, limit))
        .background(StudioStyle(scheme: scheme).sheet)
        .tint(StudioStyle(scheme: scheme).blue)
        .onAppear {
            audio.checkPermission()
            Task { await UpdateChecker.shared.checkIfDue() }
        }
    }

    private var panel: some View {
        let chain = model.chain()
        return VStack(alignment: .leading, spacing: 8) {
            // Title, device, on/off
            HStack(spacing: 10) {
                OutputBadge(kind: audio.isRunning ? audio.outputKind : .other, size: 36)
                VStack(alignment: .leading, spacing: 1) {
                    Text("InHaus EQ").font(.headline)
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Toggle("EQ on", isOn: Binding(get: { !model.bypass }, set: { model.bypass = !$0 }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                    .help(model.bypass ? "EQ is off" : "EQ is on")
            }

            if audio.needsPermission {
                PermissionBanner()
            }
            if let version = UpdateChecker.shared.availableVersion {
                UpdateBanner(version: version)
            }

            ResponseCurveView(bands: model.bypass ? [] : chain.bands,
                              preampDB: model.bypass ? 0 : chain.preampDB,
                              sampleRate: audio.sampleRate,
                              height: 44, showsLabels: false, analyzer: analyzer)
                .opacity(model.bypass ? 0.4 : 1)

            MasterVolume(model: model)

            Divider()

            AppVolumeList(manager: audio.appVolume)

            Divider()
            SampleRateControls(audio: audio)
            Divider()

            StudioProfile(model: model, catalog: catalog)

            if let error = audio.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack {
                Button("Open Equalizer…") { openEqualizer() }
                    .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                    .controlSize(.regular)
                Spacer()
                StudioSettings(analyzer: analyzer)
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding(12)
    }

    private var statusText: String {
        if audio.needsPermission { return "Needs permission" }
        return audio.isRunning ? audio.outputName + "  ·  " + SampleRateMenu.formatRate(audio.sampleRate) : "Not running"
    }

    private func openEqualizer() {
        openWindow(id: "eq")
        NSApp.activate()
    }
}

struct StudioSettings: View {
    @Bindable var analyzer: SpectrumAnalyzer
    var expanded = false
    @State private var loginError: String?
    @State private var updateOutcome: UpdateChecker.Outcome?

    var body: some View {
        Menu {
            Toggle("Launch at Login", isOn: Binding(
                get: { LaunchAtLogin.shared.isEnabled },
                set: { on in
                    loginError = LaunchAtLogin.set(on)
                }
            ))
            Toggle("Live Menu Bar Icon", isOn: $analyzer.iconEnabled)
            Divider()
            Button("Check for Updates…") {
                Task { updateOutcome = await UpdateChecker.shared.check() }
            }
            Button("About InHaus EQ") { AboutPanel.show() }
        } label: {
            if expanded {
                Label("Settings…", systemImage: "gearshape")
            } else {
                Image(systemName: "ellipsis.circle")
            }
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Settings")
        .onAppear { LaunchAtLogin.shared.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            LaunchAtLogin.shared.refresh()
        }
        .alert("Launch at Login", isPresented: Binding(
            get: { loginError != nil }, set: { if !$0 { loginError = nil } }
        )) { Button("OK") {} } message: { Text(loginError ?? "") }
        .alert(updateTitle, isPresented: Binding(
            get: { updateOutcome != nil }, set: { if !$0 { updateOutcome = nil } }
        ), presenting: updateOutcome) { outcome in
            if case .available = outcome {
                Button("Download") { UpdateChecker.shared.openDownloadPage() }
                Button("Later", role: .cancel) {}
            } else {
                Button("OK") {}
            }
        } message: { outcome in
            switch outcome {
            case .upToDate:
                Text("InHaus EQ \(UpdateChecker.currentVersion) is the newest version.")
            case .available(let version):
                Text("InHaus EQ \(version) is out. You have \(UpdateChecker.currentVersion).")
            case .failed:
                Text("Check your internet connection and try again.")
            }
        }
    }

    private var updateTitle: String {
        switch updateOutcome {
        case .available: "Update available"
        case .failed: "Couldn't check for updates"
        case .upToDate, nil: "You're up to date"
        }
    }
}

struct StudioStyle {
    let scheme: ColorScheme

    private func color(_ light: Int, _ dark: Int) -> Color {
        let rgb = scheme == .dark ? dark : light
        return Color(red: Double(rgb >> 16) / 255,
                     green: Double((rgb >> 8) & 255) / 255,
                     blue: Double(rgb & 255) / 255)
    }

    var blue: Color { color(0x0863d9, 0x77c4ff) }
    var violet: Color { color(0x8443f5, 0xc099ff) }
    var sheet: LinearGradient {
        LinearGradient(colors: [color(0xeaf5ff, 0x213551), color(0xfafdff, 0x131e31)],
                       startPoint: .topLeading, endPoint: .trailing)
    }
    var sidebar: LinearGradient {
        LinearGradient(colors: [color(0xdcedff, 0x294567), color(0xede7ff, 0x322e51)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    var plot: LinearGradient {
        LinearGradient(colors: [color(0xe3f1ff, 0x142f50), color(0xf2eaff, 0x281f43)],
                       startPoint: .leading, endPoint: .trailing)
    }
}

struct StudioProfile: View {
    @Bindable var model: EQModel
    let catalog: AutoEQCatalog
    @State private var expanded = false
    @State private var deletion: HeadphoneProfile?
    @State private var deletionUID = ""
    @State private var deletionError: String?

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading) {
            Button {
                expanded.toggle()
            } label: {
                HStack {
                    Image(systemName: "headphones").font(.title2)
                        .foregroundStyle(StudioStyle(scheme: scheme).blue)
                        .frame(width: 33, height: 33)
                        .background(.white.opacity(0.85), in: RoundedRectangle(cornerRadius: 9))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.headphone?.name ?? "No headphone profile")
                            .font(.headline).lineLimit(2).minimumScaleFactor(0.85)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(model.headphone?.name ?? "No headphone profile")
                        Text(model.isAdjusted ? "Custom" : model.headphone == nil ? "Flat EQ" : "Reference")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                }
                .padding(8)
                .background(.white.opacity(scheme == .dark ? 0.08 : 0.78), in: RoundedRectangle(cornerRadius: 12))
                .shadow(color: .black.opacity(0.06), radius: 3, y: 2)
            }
            .buttonStyle(.plain)
            if expanded {
                HeadphonePicker(model: model, catalog: catalog, maxResults: 4, showHeader: false)
                ForEach(catalog.imports(for: model.deviceUID).reversed(), id: \.name) { profile in
                    choice(profile)
                }
                choice(nil)
                if let error = deletionError ?? catalog.libraryError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
        }
        .onChange(of: model.profileRevision) { expanded = false; deletion = nil; deletionError = nil }
        .alert("Delete imported profile?", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { profile in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                guard deletionUID == model.deviceUID else { return }
                do {
                    try catalog.deleteImport(profile, for: deletionUID)
                    deletionError = nil
                    if model.headphone == profile { model.headphone = nil }
                } catch { deletionError = error.localizedDescription }
            }
        } message: { profile in
            Text("Remove “\(profile.name)” from \(model.deviceName)? The original file will stay on disk.")
        }
    }

    private func choice(_ profile: HeadphoneProfile?) -> some View {
        let selected = model.headphone == profile
        return HStack(spacing: 4) {
            Button {
                if !selected || model.isAdjusted { model.headphone = profile }
                expanded = false
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profile?.name ?? "No headphone profile").fontWeight(.semibold).lineLimit(2)
                        Text(profile == nil ? "Flat EQ" : "Imported").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
                }
                .contentShape(Rectangle())
            }
            if let profile {
                Button { deletionUID = model.deviceUID; deletion = profile } label: {
                    Image(systemName: "xmark").font(.caption).frame(width: 20, height: 24)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Delete " + profile.name)
                .help("Delete from this output")
            }
        }
        .buttonStyle(.plain)
        .padding(6)
        .background(StudioStyle(scheme: scheme).blue.opacity(selected ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 8))
    }
}
