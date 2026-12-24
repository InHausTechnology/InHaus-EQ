//
//  UpdateBanner.swift
//  InHausEQ
//
//  Shown when a newer version is on GitHub.
//

import SwiftUI

struct UpdateBanner: View {
    let version: String

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Label("Update available", systemImage: "arrow.down.circle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.tint)
                Text("InHaus EQ \(version)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Download") { UpdateChecker.shared.openDownloadPage() }
                .controlSize(.small)
                .help("Open the download page")
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(.tint.opacity(0.1)))
    }
}
