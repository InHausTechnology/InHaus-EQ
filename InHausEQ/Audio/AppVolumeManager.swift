//
//  AppVolumeManager.swift
//  InHausEQ
//
//  Per-app volume. An app you move off 100% gets its own pipeline (its own tap, EQ engine
//  and gain) and is left out of the global tap. The pipeline stays until the app quits,
//  so dragging a slider never starts and stops audio paths. Volumes are remembered
//  per app and re-applied the next time it runs.
//
//  If an app's pipeline can't start, it's tried again until it works. Meanwhile an app you
//  muted or turned down stays silent, so it never plays louder than you set it.
//
//  Calls skip the EQ. An app on a call is left alone completely unless you muted it or
//  changed its volume; then its pipeline stays, with flat filters.
//

import Foundation
import AppKit
import CoreAudio
import Observation
import os

@MainActor
@Observable
final class AppVolumeManager {
    struct AudioApp: Identifiable, Equatable {
        let id: String              // bundle ID of the app
        let name: String
        let icon: NSImage?
        var processObjects: [AudioObjectID]
        var isPlaying: Bool

        static func == (a: AudioApp, b: AudioApp) -> Bool {
            a.id == b.id && a.name == b.name && a.processObjects == b.processObjects && a.isPlaying == b.isPlaying
        }
    }

    /// Apps that have played continuously for `settleTime`, kept until they quit.
    private(set) var apps: [AudioApp] = []
    private(set) var muted = Set<String>()
    /// Remembered volumes, bundle ID -> percent. Apps at 100% aren't stored.
    private(set) var percents: [String: Float] = [:]

    /// What an app does while its own pipeline can't start.
    enum Fallback { case silent, normalVolume }
    /// Apps whose volume can't be applied right now, for the UI.
    private(set) var fallbacks: [String: Fallback] = [:]

    /// Called when the set of processes that must stay out of the global tap changes.
    /// Returns false if the global tap couldn't be changed. A rebuild is then on its way.
    @ObservationIgnored var onExclusionsChanged: (() -> Bool)?

    private struct Identity {
        let key: String             // "" = not an app we list (daemons, our own process)
        let name: String
        let icon: NSImage?
    }

    private final class AppPipeline {
        let pipeline: TapPipeline
        let engine: OpaquePointer
        var objects: [AudioObjectID]
        var inCall: Bool
        init(pipeline: TapPipeline, engine: OpaquePointer, objects: [AudioObjectID], inCall: Bool) {
            self.pipeline = pipeline
            self.engine = engine
            self.objects = objects
            self.inCall = inCall
        }
    }

    /// An app whose pipeline failed to start.
    private struct Waiting {
        var objects: [AudioObjectID]
        var hold: MuteHold?         // keeps the app silent; nil = the global tap plays it
        let retryAt: TimeInterval
    }

    @ObservationIgnored private var identities: [AudioObjectID: Identity] = [:]
    @ObservationIgnored private var calls = Set<AudioObjectID>()
    @ObservationIgnored private var playingSince: [String: TimeInterval] = [:]
    @ObservationIgnored private var missingSince: [String: TimeInterval] = [:]
    @ObservationIgnored private var pipelines: [String: AppPipeline] = [:]
    @ObservationIgnored private var waiting: [String: Waiting] = [:]
    @ObservationIgnored private var failures: [String: Int] = [:]
    @ObservationIgnored private var outputDevice = AudioDeviceID(kAudioObjectUnknown)
    @ObservationIgnored private var bands: [EQBand] = []
    @ObservationIgnored private var preampDB: Float = 0
    @ObservationIgnored private var masterDB: Float = 0
    private let log = Logger(subsystem: "com.inhausrepair.eq", category: "AppVolume")
    private static let defaultsKey = "InHausEQ.appVolumes"

    init() {
        if let saved = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: Double] {
            percents = saved.mapValues { Float($0) }
        }
    }

    // MARK: - Used by AudioController

    /// The EQ engines of the per-app pipelines (for the spectrum analyzer).
    var engines: [OpaquePointer] {
        pipelines.values.map { $0.engine }
    }

    /// Every process object currently hidden from the global tap.
    var excludedObjects: [AudioObjectID] {
        pipelines.values.flatMap { $0.objects } + waiting.values.flatMap { $0.hold == nil ? [] : $0.objects }
    }

    /// Called every second with Core Audio's process list.
    func update(all: Set<AudioObjectID>, playing: Set<AudioObjectID>, inCall: Set<AudioObjectID>) {
        calls = inCall
        identities = identities.filter { all.contains($0.key) }
        let unknown = all.filter { identities[$0] == nil }
        let running = Dictionary(NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) },
                                     uniquingKeysWith: { first, _ in first })
        let runningIDs = Set(running.values.compactMap(\.bundleIdentifier))
        let now = ProcessInfo.processInfo.systemUptime
        let quit = Self.quitApps(muted.union(apps.map(\.id)), running: runningIDs, missingSince: &missingSince, now: now)
        if !muted.isDisjoint(with: quit) { muted.subtract(quit) }
        for object in unknown {
            identities[object] = Self.identify(object, running: running)
        }

        // Group process objects by app.
        var objectsByApp: [String: [AudioObjectID]] = [:]
        var info: [String: Identity] = [:]
        var playingApps = Set<String>()
        for object in all {
            guard let identity = identities[object], !identity.key.isEmpty else { continue }
            objectsByApp[identity.key, default: []].append(object)
            info[identity.key] = identity
            if playing.contains(object) { playingApps.insert(identity.key) }
        }
        for key in objectsByApp.keys { objectsByApp[key]?.sort() }

        // Keep pipelines in step with the apps.
        var exclusionsChanged = false
        var tappedByApp: [String: [AudioObjectID]] = [:]
        for (key, objects) in objectsByApp {
            let tapped = Self.tapped(objects, inCall: inCall, adjusted: isAdjusted(key))
            if !tapped.isEmpty { tappedByApp[key] = tapped }
        }
        for key in pipelines.keys where tappedByApp[key] == nil {
            stopPipeline(key)               // app quit, or it's on a call at normal volume
            exclusionsChanged = true
        }
        for key in waiting.keys where tappedByApp[key] == nil || !isAdjusted(key) {
            if stopWaiting(key) { exclusionsChanged = true }
        }
        failures = failures.filter { tappedByApp[$0.key] != nil }
        for (key, objects) in tappedByApp {
            if let existing = pipelines[key] {
                if existing.objects != objects {   // e.g. a browser opened a new helper process
                    do {
                        try existing.pipeline.updateTapProcesses(objects)
                        existing.objects = objects
                    } catch {
                        // Never leave a stale tap on a call or claim we cover a new process.
                        log.error("Could not update app tap: \(String(describing: error), privacy: .public)")
                        if isAdjusted(key) { startPipeline(key, objects: objects) } else { stopPipeline(key) }
                    }
                    exclusionsChanged = true
                }
                let onCall = !inCall.isDisjoint(with: objects)
                if let entry = pipelines[key], entry.inCall != onCall {
                    entry.inCall = onCall
                    setBands(on: entry.engine, inCall: onCall)
                }
            } else if let entry = waiting[key], ProcessInfo.processInfo.systemUptime < entry.retryAt {
                if settleWaiting(key, objects: objects) { exclusionsChanged = true }
            } else if isAdjusted(key) {
                startPipeline(key, objects: objects)   // remembered volume, or another try
            }
        }
        if exclusionsChanged { _ = onExclusionsChanged?() }

        let settled = Self.settledApps(playing: playingApps, since: &playingSince, now: now)

        // A paused app can release its audio objects entirely. Never reuse stale IDs.
        var visible = Dictionary(uniqueKeysWithValues: apps.filter { !quit.contains($0.id) }
            .map { ($0.id, $0) })
        for key in Set(visible.keys).union(settled).union(pipelines.keys).union(waiting.keys) {
            if let identity = info[key], let objects = objectsByApp[key] {
                visible[key] = AudioApp(id: key, name: identity.name, icon: identity.icon,
                                        processObjects: objects, isPlaying: playingApps.contains(key))
            } else {
                visible[key]?.processObjects = []
                visible[key]?.isPlaying = false
            }
        }
        let newApps = visible.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if newApps != apps { apps = newApps }
    }

    private func isAdjusted(_ key: String) -> Bool {
        percents[key] != nil || muted.contains(key)
    }

    /// The processes an app's own tap should cover. Processes on a call are left alone
    /// unless the app is muted or has its own volume.
    nonisolated static func tapped(_ objects: [AudioObjectID], inCall: Set<AudioObjectID>,
                                   adjusted: Bool) -> [AudioObjectID] {
        adjusted ? objects : objects.filter { !inCall.contains($0) }
    }

    /// Whether an app whose pipeline can't start is silenced until it can. Otherwise it plays
    /// at normal volume. A call you only turned down is never silenced.
    nonisolated static func staysSilent(percent: Float, muted: Bool, inCall: Bool) -> Bool {
        muted || percent <= 0 || (percent < 100 && !inCall)
    }

    /// Seconds until the next try: 1, 2, 4, 8, 16, then every 30.
    nonisolated static func retryDelay(afterFailures count: Int) -> TimeInterval {
        count > 5 ? 30 : pow(2, Double(max(count, 1) - 1))
    }

    /// Process IDs mean nothing after macOS restarts its audio service.
    func forgetProcesses() {
        identities.removeAll()
        calls.removeAll()
    }

    /// How long an app must play without a break before it gets a slider, so notification
    /// sounds and other short effects don't add their app to the list. This only affects
    /// the list: the EQ applies from the first sample either way.
    nonisolated static let settleTime: TimeInterval = 3

    nonisolated static func settledApps(playing: Set<String>, since: inout [String: TimeInterval],
                                        now: TimeInterval) -> Set<String> {
        since = since.filter { playing.contains($0.key) }
        for key in playing where since[key] == nil { since[key] = now }
        return playing.filter { now - (since[$0] ?? now) >= settleTime }
    }

    /// The known apps that have really quit. macOS can leave a running app out of its list for
    /// a moment, so an app has to be missing for as long as Music does (MusicSession.closeDelay).
    nonisolated static func quitApps(_ known: Set<String>, running: Set<String>,
                                     missingSince since: inout [String: TimeInterval],
                                     now: TimeInterval) -> Set<String> {
        let missing = known.subtracting(running)
        since = since.filter { missing.contains($0.key) }
        for key in missing where since[key] == nil { since[key] = now }
        return missing.filter { now - (since[$0] ?? now) >= MusicSession.closeDelay }
    }

    /// The next watcher refresh restores saved gains and mutes on this output.
    func setOutputDevice(_ device: AudioDeviceID) {
        outputDevice = device
    }

    func applyEQ(bands: [EQBand], preampDB: Float) {
        self.bands = bands
        self.preampDB = preampDB
        for entry in pipelines.values { setBands(on: entry.engine, inCall: entry.inCall) }
    }

    func setMasterDB(_ db: Float) {
        masterDB = db
        for (key, entry) in pipelines {
            eq_set_master_gain_db(entry.engine, gainDB(for: key))
        }
    }

    /// Stops every per-app pipeline. None start again until setOutputDevice is called.
    func stopAll() {
        for key in pipelines.keys { stopPipeline(key) }
        for key in waiting.keys { stopWaiting(key) }
        outputDevice = AudioDeviceID(kAudioObjectUnknown)
    }

    // MARK: - Used by the UI

    func percent(for appID: String) -> Float {
        percents[appID] ?? 100
    }

    /// 0...200%. Values within 0.5 of 100 count as 100 (not remembered).
    func setPercent(_ value: Float, for appID: String) {
        let p = min(max(value.isFinite ? value : 100, 0), 200)
        percents[appID] = abs(p - 100) < 0.5 ? nil : p
        UserDefaults.standard.set(percents.mapValues { Double($0) }, forKey: Self.defaultsKey)

        updateGain(for: appID)
    }

    func resetVolumes() {
        muted.removeAll()
        percents.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
        for entry in pipelines.values {
            eq_set_master_gain_db(entry.engine, masterDB)
        }
        let released = waiting.keys.filter { stopWaiting($0) }
        if !released.isEmpty { _ = onExclusionsChanged?() }
    }

    func toggleMute(_ appID: String) {
        if !muted.insert(appID).inserted { muted.remove(appID) }
        updateGain(for: appID)
    }

    private func gainDB(for key: String) -> Float {
        let level = percent(for: key)
        return muted.contains(key) || level <= 0 ? -.infinity : masterDB + 20 * log10(level / 100)
    }

    private func updateGain(for appID: String) {
        if let entry = pipelines[appID] {
            eq_set_master_gain_db(entry.engine, gainDB(for: appID))
        } else if let entry = waiting[appID] {
            // The next try applies the volume. Until then, only silence can change.
            let changed = isAdjusted(appID) ? settleWaiting(appID, objects: entry.objects) : stopWaiting(appID)
            if changed { _ = onExclusionsChanged?() }
        } else if isAdjusted(appID), let app = apps.first(where: { $0.id == appID }) {
            startPipeline(appID, objects: app.processObjects)
        }
    }

    // MARK: - Pipelines

    /// Replaces the app's current pipeline, if it has one.
    private func startPipeline(_ key: String, objects requested: [AudioObjectID]) {
        let objects = CA.liveProcesses(requested)
        guard outputDevice != kAudioObjectUnknown, !objects.isEmpty, let engine = eq_create(48000) else {
            stopPipeline(key)
            return
        }
        let inCall = !calls.isDisjoint(with: objects)
        setBands(on: engine, inCall: inCall)
        eq_set_master_gain_db(engine, gainDB(for: key))

        let pipeline = TapPipeline(name: "app-\(key)",
                                   tapDescription: CATapDescription(stereoMixdownOfProcesses: objects),
                                   outputDevice: outputDevice, engine: engine)
        // Take the app out of the global tap first, so its audio is never doubled. The hold
        // keeps it silent until its own tap is running.
        let hold = MuteHold(CATapDescription(stereoMixdownOfProcesses: objects))
        stopPipeline(key)
        pipelines[key] = AppPipeline(pipeline: pipeline, engine: engine, objects: objects, inCall: inCall)
        let excluded = waiting[key].map { $0.hold != nil && $0.objects == objects } ?? false
        if !excluded, onExclusionsChanged?() == false {
            stopPipeline(key)       // the global tap still plays it; the rebuild tries again
            hold?.release()
            return
        }
        do {
            try pipeline.start()
            hold?.release(after: 0.3)
            stopWaiting(key)
            failures[key] = nil
        } catch {
            log.error("Per-app pipeline for \(key, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            stopPipeline(key)
            let count = (failures[key] ?? 0) + 1
            failures[key] = count
            waiting[key] = Waiting(objects: waiting[key]?.objects ?? objects, hold: waiting[key]?.hold,
                                   retryAt: ProcessInfo.processInfo.systemUptime + Self.retryDelay(afterFailures: count))
            settleWaiting(key, objects: objects)
            _ = onExclusionsChanged?()
            hold?.release()         // it's silenced or back on its old path by now
        }
    }

    private func stopPipeline(_ key: String) {
        guard let entry = pipelines.removeValue(forKey: key) else { return }
        entry.pipeline.stop()       // the engine must outlive the running pipeline
        eq_destroy(entry.engine)
    }

    /// Silences a waiting app or lets the global tap play it, whichever fits its settings now.
    /// Returns true if that changed which processes stay out of the global tap.
    @discardableResult
    private func settleWaiting(_ key: String, objects: [AudioObjectID]) -> Bool {
        guard var entry = waiting[key] else { return false }
        let old = entry
        let silent = Self.staysSilent(percent: percent(for: key), muted: muted.contains(key),
                                      inCall: !calls.isDisjoint(with: objects))
        entry.objects = objects
        if !silent {
            entry.hold = nil
        } else if old.hold == nil || old.objects != objects {
            entry.hold = MuteHold(CATapDescription(stereoMixdownOfProcesses: objects), limit: nil)
        }
        waiting[key] = entry
        if entry.hold !== old.hold { old.hold?.release() }
        let fallback: Fallback = entry.hold == nil ? .normalVolume : .silent
        if fallbacks[key] != fallback { fallbacks[key] = fallback }
        return (old.hold == nil) != (entry.hold == nil) || (entry.hold != nil && old.objects != objects)
    }

    /// Returns true if the app was kept out of the global tap.
    @discardableResult
    private func stopWaiting(_ key: String) -> Bool {
        guard let entry = waiting.removeValue(forKey: key) else { return false }
        fallbacks[key] = nil
        entry.hold?.release(after: 0.3)
        return entry.hold != nil
    }

    private func setBands(on engine: OpaquePointer, inCall: Bool) {
        let bands = inCall ? [] : self.bands
        let preampDB = inCall ? 0 : self.preampDB
        bands.withUnsafeBufferPointer { buffer in
            _ = eq_set_bands(engine, buffer.baseAddress, Int32(min(buffer.count, Int(EQ_MAX_BANDS))), preampDB)
        }
    }

    // MARK: - Which app owns a process

    private static func identify(_ object: AudioObjectID,
                                 running: [pid_t: NSRunningApplication]) -> Identity {
        let skip = Identity(key: "", name: "", icon: nil)
        guard let pid = CA.pid(ofProcess: object), pid > 0, pid != getpid(),
              let app = owningApp(of: pid, running: running),
              let bundleID = app.bundleIdentifier,
              !ProcessWatcher.isSystemBundle(bundleID),
              !isSystemComponent(app.bundleURL?.path ?? ""),
              bundleID != Bundle.main.bundleIdentifier else { return skip }
        return Identity(key: bundleID, name: app.localizedName ?? bundleID, icon: app.icon)
    }

    /// Parts of macOS that make sounds, such as the charging chime. Apps like Music and
    /// Safari live in an Applications folder, so they still get sliders.
    nonisolated static func isSystemComponent(_ path: String) -> Bool {
        path.contains("/System/Library/")
    }

    /// The .app a process belongs to. Helper processes (Chrome, Electron, Safari's WebKit
    /// processes) are traced back to their app.
    private static func owningApp(of pid: pid_t,
                                  running: [pid_t: NSRunningApplication]) -> NSRunningApplication? {
        func isApp(_ app: NSRunningApplication?) -> Bool { app?.bundleURL?.pathExtension == "app" }

        if isApp(running[pid]) { return running[pid] }
        if let responsible = responsiblePID(for: pid), isApp(running[responsible]) { return running[responsible] }

        var current = pid
        var visited = Set<pid_t>()
        while current > 1, !visited.contains(current) {
            visited.insert(current)
            if isApp(running[current]) { return running[current] }
            guard let parent = parentPID(of: current), parent != current else { break }
            current = parent
        }
        return nil
    }

    private typealias ResponsibilityFunc = @convention(c) (pid_t) -> pid_t

    /// What Activity Monitor uses to attribute XPC services to their app (not public API,
    /// looked up at runtime; if it's ever missing we fall back to the parent-process walk).
    private static let responsibilityFunc: ResponsibilityFunc? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2),
                                 "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ResponsibilityFunc.self)
    }()

    private static func responsiblePID(for pid: pid_t) -> pid_t? {
        guard let function = responsibilityFunc else { return nil }
        let responsible = function(pid)
        return responsible > 0 && responsible != pid ? responsible : nil
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let parent = info.kp_eproc.e_ppid
        return parent > 0 ? parent : nil
    }
}
