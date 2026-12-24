//
//  UpdateChecker.swift
//  InHausEQ
//
//  Asks GitHub for the newest published release and compares it with this copy's version.
//  Nothing is downloaded or installed: the Download button opens the release page.
//  Release tags must be the app's version number with a "v" in front, like v1.2.
//

import AppKit
import Foundation
import Observation
import os

@MainActor
@Observable
final class UpdateChecker {
    enum Outcome: Equatable {
        case upToDate
        case available(String)
        case failed
    }

    static let shared = UpdateChecker()
    nonisolated static let downloadPage = "https://github.com/InHausTechnology/InHaus-EQ/releases/latest"
    private nonisolated static let latestRelease =
        "https://api.github.com/repos/InHausTechnology/InHaus-EQ/releases/latest"
    private static let checkInterval: TimeInterval = 24 * 3600

    /// The newer version's number ("1.3"), or nil when there isn't one.
    private(set) var availableVersion: String?

    private var lastSuccess: Date?
    private var checking = false
    private let log = Logger(subsystem: "com.inhausrepair.eq", category: "UpdateChecker")

    private init() {}

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    /// Checks quietly at launch, then at most once a day when the menu bar panel opens.
    /// A failed check (no internet yet, for example) tries again the next time it opens.
    func checkIfDue() async {
        if checking { return }
        if let lastSuccess, Date().timeIntervalSince(lastSuccess) < Self.checkInterval { return }
        await check()
    }

    @discardableResult
    func check() async -> Outcome {
        checking = true
        defer { checking = false }
        do {
            guard let url = URL(string: Self.latestRelease) else { throw URLError(.badURL) }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let latest = try Self.version(fromRelease: data)
            lastSuccess = Date()
            availableVersion = Self.isNewer(latest, than: Self.currentVersion) ? latest : nil
            return availableVersion.map(Outcome.available) ?? .upToDate
        } catch {
            log.error("Update check failed: \(String(describing: error), privacy: .public)")
            return .failed
        }
    }

    func openDownloadPage() {
        guard let url = URL(string: Self.downloadPage) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Versions

    /// Reads the version out of GitHub's reply: tag "v1.3" gives "1.3".
    nonisolated static func version(fromRelease data: Data) throws -> String {
        struct Release: Decodable { let tag_name: String }
        let tag = try JSONDecoder().decode(Release.self, from: data).tag_name
        let version = tag.lowercased().hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard numbers(version) != nil else { throw URLError(.cannotParseResponse) }
        return version
    }

    /// Compares number by number, so 1.10 is newer than 1.9 and 1.2.0 equals 1.2.
    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let new = numbers(candidate), let old = numbers(current) else { return false }
        for i in 0..<max(new.count, old.count) {
            let a = i < new.count ? new[i] : 0
            let b = i < old.count ? old[i] : 0
            if a != b { return a > b }
        }
        return false
    }

    private nonisolated static func numbers(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        return parts.contains(nil) ? nil : parts.compactMap { $0 }
    }
}
