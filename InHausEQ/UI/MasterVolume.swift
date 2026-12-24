//
//  MasterVolume.swift
//  InHausEQ
//
//  The master volume slider shared by the window and panel.
//

import SwiftUI
import Foundation

struct MasterVolume: View {
    @Bindable var model: EQModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Master Volume").fontWeight(.medium)
                Spacer()
                Button("\(Int(model.masterPercent.rounded()))%") { model.masterPercent = 100 }
                    .buttonStyle(.plain)
                    .monospacedDigit()
                    .foregroundStyle(model.masterPercent > 100 ? Color.orange : Color.secondary)
                    .help("Click to reset to 100%")
            }
            .font(.callout)
            Slider(value: binding, in: EQModel.masterRange)
                .accessibilityLabel("Master Volume")
            if model.masterPercent > 100 {
                Text("Boosting past your Mac's max volume")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Snaps to 100% when you drag close to it, so "normal" is easy to land on.
    private var binding: Binding<Float> {
        Binding(
            get: { model.masterPercent },
            set: { newValue in model.masterPercent = abs(newValue - 100) < 4 ? 100 : newValue }
        )
    }
}
