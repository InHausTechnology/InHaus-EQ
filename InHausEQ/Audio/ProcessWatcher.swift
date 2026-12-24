//
//  ProcessWatcher.swift
//  InHausEQ
//
//  Once a second, reads Core Audio's process list: which processes exist, which are
//  playing, and which are on a call (using the mic AND playing).
//

import Foundation
import AppKit
import CoreAudio

@MainActor
final class ProcessWatcher {
    /// Every process except system sounds, the ones playing, and the ones on a call.
    var onTick: ((_ all: Set<AudioObjectID>, _ playing: Set<AudioObjectID>, _ inCall: Set<AudioObjectID>) -> Void)?
    /// Only when something relevant changed: processes that just started playing,
    /// and every process currently on a voice or video call.
    var onChange: ((_ newlyPlaying: Set<AudioObjectID>, _ inCall: Set<AudioObjectID>) -> Void)?

    private(set) var all: Set<AudioObjectID> = []
    private(set) var playing: Set<AudioObjectID> = []
    private(set) var inCall: Set<AudioObjectID> = []

    // Match services, not all Apple software. Music, Safari and TV still need EQ.
    static let systemBundles: Set<String> = [
        "com.apple.systemsoundserverd", "com.apple.audio.systemsoundserverd",
        "com.apple.audio.systemsoundserver-osx", "com.apple.audiomxd",
        "com.apple.audio.coreaudiod", "com.apple.coreaudiod",
        "com.apple.notificationcenterui", "com.apple.notificationcenter",
        "com.apple.usernoted", "com.apple.usernotificationsd",
        "com.apple.systemuiserver", "com.apple.controlcenter", "com.apple.finder",
        "com.apple.dock", "com.apple.screencaptureui", "com.apple.loginwindow"
    ]
    static func isSystemBundle(_ id: String) -> Bool {
        systemBundles.contains(id.lowercased())
    }

    private static func isSystemSound(_ object: AudioObjectID) -> Bool {
        if let id = CA.bundleID(ofProcess: object), isSystemBundle(id) { return true }
        guard let pid = CA.pid(ofProcess: object), pid > 0,
              let app = NSRunningApplication(processIdentifier: pid) else { return false }
        if let id = app.bundleIdentifier, isSystemBundle(id) { return true }
        guard let name = app.executableURL?.lastPathComponent else { return false }
        return ["systemsoundserverd", "audiomxd", "coreaudiod", "usernoted",
                "NotificationCenter", "SystemUIServer"].contains(name)
    }

    private(set) var systemSounds = Set<AudioObjectID>()
    private var listener: AudioObjectPropertyListenerBlock?
    private var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
    private var loop: Task<Void, Never>?
    private var firstTick = true

    func start() {
        guard loop == nil else { return }
        all = []
        playing = []
        inCall = []
        firstTick = true
        // Short effects can start and finish between one-second polls.
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.loop != nil else { return }
                if Set(CA.processObjects()) != self.all { self.refresh() }
            }
        }
        if AudioObjectAddPropertyListenerBlock(CA.system, &address, .main, block) == noErr {
            listener = block
        }
        refresh()   // first reading right away, so callers can use `inCall` immediately
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { break }
                self?.refresh()
            }
        }
    }

    func stop() {
        if let listener {
            AudioObjectRemovePropertyListenerBlock(CA.system, &address, .main, listener)
            self.listener = nil
        }
        loop?.cancel()
        loop = nil
    }

    func refresh() {
        let current = CA.processObjects()
        let excluded = Set(current.filter { Self.isSystemSound($0) })
        var nowPlaying = Set<AudioObjectID>()
        var nowInCall = Set<AudioObjectID>()
        for process in current where !excluded.contains(process) && CA.isRunningOutput(process) {
            nowPlaying.insert(process)
            if CA.isRunningInput(process) { nowInCall.insert(process) }
        }

        update(current: Set(current), excluded: excluded, nowPlaying: nowPlaying, nowInCall: nowInCall)
    }

    func update(current: Set<AudioObjectID>, excluded: Set<AudioObjectID>,
                nowPlaying: Set<AudioObjectID>, nowInCall: Set<AudioObjectID>) {
        let exclusionsChanged = excluded != systemSounds
        systemSounds = excluded
        let newlyPlaying = firstTick ? Set<AudioObjectID>() : nowPlaying.subtracting(playing)
        let callsChanged = nowInCall != inCall
        all = current
        playing = nowPlaying
        inCall = nowInCall
        firstTick = false

        let eligible = all.subtracting(excluded)
        onTick?(eligible, nowPlaying.intersection(eligible), nowInCall.intersection(eligible))
        if !newlyPlaying.isEmpty || callsChanged || exclusionsChanged {
            onChange?(newlyPlaying, nowInCall)
        }
    }
}
