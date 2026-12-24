//
//  AppVolumeList.swift
//  InHausEQ
//
//  Per-app volume sliders shared by the window and panel.
//

import SwiftUI
import AppKit
import Foundation

struct AppVolumeList: View {
    let manager: AppVolumeManager

    var includePaused = false

    var body: some View {
        let sources = includePaused ? manager.apps : manager.apps.filter(\.isPlaying)
        VStack(alignment: .leading, spacing: 6) {
            Text("App Volume")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if sources.isEmpty {
                Text("Apps playing audio show up here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                let rows = ForEach(sources) { app in
                    AppVolumeRow(app: app, manager: manager)
                }
                if !includePaused && sources.count > 3 {
                    ScrollView { VStack(spacing: 6) { rows } }
                        .frame(height: 138)
                } else {
                    rows
                }
            }
        }
    }
}

private struct AppVolumeRow: View {
    let app: AppVolumeManager.AudioApp

    let manager: AppVolumeManager

    var body: some View {
        let muted = manager.muted.contains(app.id)
        let percent = manager.percent(for: app.id)
        VStack(spacing: 2) {
            HStack(spacing: 8) {
                Group {
                    if let icon = app.icon {
                        Image(nsImage: icon).resizable()
                    } else {
                        Image(systemName: "app.dashed").resizable()
                    }
                }
                .frame(width: 18, height: 18)
                .grayscale(muted ? 1 : 0)
                .opacity(app.isPlaying && !muted ? 1 : 0.45)
                .help(muted ? "Muted" : app.isPlaying ? "Playing" : "Paused")

                Text(app.name)
                    .foregroundStyle(muted ? Color.secondary : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Toggle("Mute", isOn: Binding(
                    get: { manager.muted.contains(app.id) },
                    set: { requested in
                        if requested != manager.muted.contains(app.id) { manager.toggleMute(app.id) }
                    }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .help((muted ? "Unmute " : "Mute ") + app.name)
                .accessibilityLabel("Mute " + app.name)

                Button("\(Int(percent.rounded()))%") { manager.setPercent(100, for: app.id) }
                    .buttonStyle(.plain)
                    .monospacedDigit()
                    .font(.caption)
                    .disabled(muted)
                    .foregroundStyle(muted || percent == 100 ? Color.secondary : (percent > 100 ? Color.orange : Color.primary))
                    .frame(width: 40, alignment: .trailing)
                    .help("Click to reset to 100%")
            }
            Slider(value: binding, in: 0...200)
                .disabled(muted)
                .controlSize(.small)
            if let problem {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
    }

    /// Why the app isn't playing at the volume shown. An app that should be silent anyway
    /// has nothing to explain.
    private var problem: String? {
        switch manager.fallbacks[app.id] {
        case .normalVolume:
            return "Couldn’t set this volume, so it’s playing at normal volume. Trying again."
        case .silent where !manager.muted.contains(app.id) && manager.percent(for: app.id) > 0:
            return "Couldn’t set this volume, so it’s silent for now. Trying again."
        default:
            return nil
        }
    }

    /// Snaps to 100% near the middle so "normal" is easy to land on.
    private var binding: Binding<Float> {
        Binding(
            get: { manager.percent(for: app.id) },
            set: { newValue in manager.setPercent(abs(newValue - 100) < 4 ? 100 : newValue, for: app.id) }
        )
    }
}
