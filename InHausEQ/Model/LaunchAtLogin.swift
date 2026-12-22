//
//  LaunchAtLogin.swift
//  InHausEQ
//
//  Start-at-login (System Settings → General → Login Items).
//

import Foundation
import Observation
import ServiceManagement

@MainActor
@Observable
final class LaunchAtLogin {
    static let shared = LaunchAtLogin()
    private(set) var isEnabled = SMAppService.mainApp.status == .enabled

    private init() {}

    func refresh() {
        isEnabled = SMAppService.mainApp.status == .enabled
    }

    /// Turns it on or off. Returns an error message, or nil if it worked.
    @discardableResult
    static func set(_ on: Bool) -> String? {
        defer { shared.refresh() }
        guard on != (SMAppService.mainApp.status == .enabled) else { return nil }
        do {
            if on {
                try SMAppService.mainApp.register()
                if SMAppService.mainApp.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            } else {
                try SMAppService.mainApp.unregister()
            }
            return nil
        } catch {
            return "Couldn't change Launch at Login: \(error.localizedDescription)"
        }
    }
}
