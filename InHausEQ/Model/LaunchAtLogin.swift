//
//  LaunchAtLogin.swift
//  InHausEQ
//
//  Start-at-login (System Settings → General → Login Items).
//

import Foundation
import ServiceManagement

enum LaunchAtLogin {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Turns it on or off. Returns an error message, or nil if it worked.
    @discardableResult
    static func set(_ on: Bool) -> String? {
        guard on != isEnabled else { return nil }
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
