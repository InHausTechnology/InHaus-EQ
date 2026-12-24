//
//  AudioController.swift
//  InHausEQ
//
//  Owns the EQ engine and the global pipeline, and keeps the pipeline alive through
//  output-device switches, sleep/wake, apps launching later, and calls.
//  Everything here runs on the main thread; only the IOProc inside TapPipeline does not.
//

import Foundation
import CoreAudio
import AppKit
import Observation
import os

@MainActor
@Observable
final class AudioController {
    private(set) var outputKind: OutputKind = .other
    @ObservationIgnored private var sourceListener: AudioObjectPropertyListenerBlock?
    @ObservationIgnored private var sourceAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDataSource, mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain)
    private(set) var outputName = ""
    private(set) var outputUID = ""
    private(set) var isRunning = false
    private(set) var lastError: String?
    /// The output device's current sample rate, and the ones it supports.
    @ObservationIgnored var onRateChanged: (() -> Void)?
    private(set) var sampleRate: Double = 0 {
        didSet { if oldValue != sampleRate { onRateChanged?() } }
    }
    private(set) var availableSampleRates: [Double] = []
    /// True when "System Audio Recording" is turned off for InHaus EQ. Nothing runs until
    /// it's turned back on (a tap without permission would only produce silence).
    private(set) var needsPermission = false

    /// Called whenever audio starts on a different device than last time, including the
    /// very first start (oldUID is "" then). EQModel uses it to swap per-device settings.
    @ObservationIgnored var onOutputDeviceChanged: ((_ oldUID: String, _ newUID: String) -> Void)?

    /// The EQ engine. Lives as long as the app; never destroyed while a pipeline uses it.
    let engine: OpaquePointer
    /// Per-app volume (M6). Apps it manages get their own pipelines.
    let appVolume: AppVolumeManager

    @ObservationIgnored private var pipeline: TapPipeline?
    @ObservationIgnored private var outputDevice = AudioDeviceID(kAudioObjectUnknown)
    @ObservationIgnored private var started = false
    @ObservationIgnored private var awaitingPermission = false
    @ObservationIgnored private var ownProcess: AudioObjectID?
    @ObservationIgnored private var lastBands: [EQBand] = []
    @ObservationIgnored private var lastPreampDB: Float = 0
    @ObservationIgnored private var bypassed = false
    @ObservationIgnored private var rateListener: AudioObjectPropertyListenerBlock?
    @ObservationIgnored private var rateListenerDevice = AudioDeviceID(kAudioObjectUnknown)
    private let watcher: ProcessWatcher
    @ObservationIgnored private var deviceListener: AudioObjectPropertyListenerBlock?
    @ObservationIgnored private var switchTask: Task<Void, Never>?
    @ObservationIgnored private var forceSwitchPending = false
    @ObservationIgnored private var hold: MuteHold?
    @ObservationIgnored private var retries = 0
    @ObservationIgnored private var rateChangedAt: TimeInterval?
    @ObservationIgnored private var serviceListener: AudioObjectPropertyListenerBlock?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var permissionTask: Task<Void, Never>?
    private let log = Logger(subsystem: "com.inhausrepair.eq", category: "AudioController")

    init() {
        guard let engine = eq_create(48000) else {
            fatalError("InHaus EQ could not allocate its EQ engine (out of memory).")
        }
        self.engine = engine
        self.watcher = ProcessWatcher()
        self.appVolume = AppVolumeManager()
    }

    // MARK: - Start / stop

    func start() {
        guard !started else { return }
        started = true

        let removed = CA.destroyOrphanedAggregates(namePrefix: "InHausEQ-")
        if removed > 0 { log.notice("Removed \(removed) leftover aggregate device(s) from a previous run") }

        ownProcess = CA.processObject(forPID: getpid())

        appVolume.onExclusionsChanged = { [weak self] in
            self?.pushExclusions() ?? true
        }
        watcher.onTick = { [weak self] all, playing, inCall in
            self?.appVolume.update(all: all, playing: playing, inCall: inCall)
            self?.checkMusicRate()
        }
        watcher.onChange = { [weak self] newlyPlaying, inCall in
            self?.processesChanged(newlyPlaying: newlyPlaying, inCall: inCall)
        }
        watcher.start()   // first tick runs now, so call exclusions are known before the first build
        addDeviceListener()
        addServiceListener()
        addSystemObservers()
        startIfPermitted()
    }

    // MARK: - Permission

    /// Builds the pipelines once macOS lets us hear system audio. Asks first if the user
    /// hasn't answered the prompt yet.
    private func startIfPermitted() {
        needsPermission = false
        switch AudioPermission.status() {
        case .authorized:
            rebuild(on: nil)
        case .denied:
            permissionDenied()
        case .unknown:
            awaitingPermission = true
            AudioPermission.request { [weak self] granted in
                guard let self, self.started else { return }
                self.awaitingPermission = false
                if granted { self.rebuild(on: nil) } else { self.permissionDenied() }
            }
        }
    }

    /// The panel calls this when it opens, in case permission was turned off meanwhile.
    func checkPermission() {
        guard started, !awaitingPermission, !needsPermission, AudioPermission.status() == .denied else { return }
        permissionDenied()
    }

    private func permissionDenied() {
        log.notice("System audio recording permission is off")
        needsPermission = true
        switchTask?.cancel()
        releaseHold()
        stopPipelines()
        lastError = nil
        watchPermission()
    }

    /// While permission is off, check every 2 seconds and start as soon as it's back on.
    private func watchPermission() {
        guard permissionTask == nil else { return }
        permissionTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.started, !Task.isCancelled else { return }
                if AudioPermission.status() == .authorized {
                    self.needsPermission = false
                    self.permissionTask = nil
                    self.rebuild(on: nil)
                    return
                }
            }
        }
    }

    func stop() {
        guard started else { return }
        started = false
        awaitingPermission = false
        forceSwitchPending = false
        switchTask?.cancel()
        switchTask = nil
        permissionTask?.cancel()
        permissionTask = nil
        musicQuery?.cancel()
        musicQuery = nil
        watcher.stop()
        removeDeviceListener()
        removeServiceListener()
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        stopPipelines()
        releaseHold()
    }

    // MARK: - Silence between pipelines

    /// Mutes everything the EQ covers until the next pipeline runs, so a switch never plays
    /// a burst of the original audio at full volume. Calls and system sounds keep playing,
    /// except calls you muted or turned down.
    private func holdAudio() {
        guard started, !needsPermission, !awaitingPermission else { return }
        let adjusted = Set(appVolume.excludedObjects)
        let keep = watcher.systemSounds.union(watcher.inCall.subtracting(adjusted))
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: liveWithOwn(keep))
        if #available(macOS 26.0, *) {
            description.bundleIDs = Array(ProcessWatcher.systemBundles)
        }
        let next = MuteHold(description)
        hold?.release()
        hold = next
    }

    private func releaseHold(after delay: TimeInterval = 0) {
        if delay > 0 { hold?.release(after: delay) } else { hold?.release() }
        hold = nil
    }

    private func stopPipelines() {
        appVolume.stopAll()
        removeSourceListener()
        removeRateListener()
        pipeline?.stop()
        pipeline = nil
        isRunning = false
    }

    /// Every engine whose audio the analyzer should show: the global one plus per-app ones.
    var analyzerEngines: [OpaquePointer] {
        [engine] + appVolume.engines
    }

    var matchMusic = UserDefaults.standard.bool(forKey: "InHausEQ.matchMusic") {
        didSet {
            UserDefaults.standard.set(matchMusic, forKey: "InHausEQ.matchMusic")
            musicQuery?.cancel()
            musicQuery = nil
            lastRequest = nil
            musicStatus = "Waiting for Apple Music"
            checkMusicRate()
        }
    }
    private(set) var musicStatus = "Waiting for Apple Music"
    private(set) var music = MusicSession()
    /// Matching is on and Music is open, so Music decides the rate. While Music is closed
    /// the setting is kept, but you can pick a rate yourself.
    var isMatchingMusic: Bool { matchMusic && music.isOpen }
    @ObservationIgnored private var musicQuery: Task<Void, Never>?
    @ObservationIgnored private var lastRequest: (device: AudioDeviceID, rate: Double, time: Date)?

    // The aggregate tap itself runs both input and output. CoreSpeech can also
    // keep both active while idle. Neither indicates a call that needs protection.
    private var callBlocksMatching: Bool {
        watcher.inCall.contains { process in
            guard process != ownProcess, CA.pid(ofProcess: process) != getpid() else { return false }
            return CA.bundleID(ofProcess: process) != "com.apple.CoreSpeech"
        }
    }

    private func checkMusicRate() {
        let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
            .first { !$0.isTerminated }
        var session = music
        session.update(isRunning: app != nil, matching: matchMusic, now: ProcessInfo.processInfo.systemUptime)
        if session != music { music = session }
        guard let app else {
            if !music.isOpen { musicClosed() }
            return
        }
        guard matchMusic, isRunning, musicQuery == nil else { return }
        guard !callBlocksMatching else {
            musicStatus = "Matching paused during calls"
            return
        }
        let pid = app.processIdentifier
        let device = outputDevice
        musicQuery = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { MusicRate.read(pid: pid) }.value
            guard let self, !Task.isCancelled else { return }
            self.musicQuery = nil
            guard self.matchMusic, self.isRunning, device == self.outputDevice,
                  !self.callBlocksMatching, !app.isTerminated else { return }
            switch result {
            case .idle: self.musicStatus = "Waiting for playback"
            case .denied: self.musicStatus = "Allow Music in Privacy & Security → Automation"
            case .unavailable: self.musicStatus = "Music hasn’t reported a track rate"
            case .playing(let rate):
                let name = SampleRateMenu.formatRate(rate)
                guard rate != self.sampleRate else {
                    self.musicStatus = "Matched at " + name
                    return
                }
                guard self.availableSampleRates.contains(rate) else {
                    self.musicStatus = name + " unavailable on this output"
                    return
                }
                if let last = self.lastRequest, last.device == device,
                   Date().timeIntervalSince(last.time) < (last.rate == rate ? 30 : 3) {
                    self.musicStatus = "Waiting to match " + name
                    return
                }
                self.lastRequest = (device, rate, Date())
                self.musicStatus = "Switching to " + name
                self.setSampleRate(rate)
            }
        }
    }

    /// Puts the output back to 48 kHz once after Music closes, but never during a call.
    private func musicClosed() {
        if matchMusic {
            musicQuery?.cancel()
            musicQuery = nil
            lastRequest = nil
            let status = "Resumes when Apple Music opens"
            if musicStatus != status { musicStatus = status }
        }
        guard music.needsDefault, isRunning, !callBlocksMatching else { return }
        music.settle()
        if availableSampleRates.contains(MusicSession.defaultRate) { setSampleRate(MusicSession.defaultRate) }
    }

    /// Asks the output device to switch rates. The rate listener rebuilds the pipelines
    /// once the device has actually changed.
    func setSampleRate(_ rate: Double) {
        if music.needsDefault { music.settle() }
        guard outputDevice != kAudioObjectUnknown, rate > 0, rate != sampleRate else { return }
        do {
            try CA.setNominalSampleRate(outputDevice, rate)
        } catch {
            lastError = "Couldn't change the sample rate: \(error)"
            log.error("Sample rate change failed: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Settings (UI thread)

    func setBands(_ bands: [EQBand], preampDB: Float) {
        lastBands = bands
        lastPreampDB = preampDB
        pushBands()
    }

    func setMasterGainDB(_ db: Float) {
        eq_set_master_gain_db(engine, db)
        appVolume.setMasterDB(db)
    }

    /// EQ off = flat filters. Volume, per-app volume and the peak limiter keep working.
    func setBypass(_ on: Bool) {
        bypassed = on
        pushBands()
    }

    private func pushBands() {
        let bands = bypassed ? [] : lastBands
        let preamp = bypassed ? 0 : lastPreampDB
        let count = Int32(min(bands.count, Int(EQ_MAX_BANDS)))
        bands.withUnsafeBufferPointer { buffer in
            _ = eq_set_bands(engine, buffer.baseAddress, count, preamp)   // never blocks or fails
        }
        appVolume.applyEQ(bands: bands, preampDB: preamp)
    }

    // MARK: - Pipeline

    private var excludeList: [AudioObjectID] {
        liveWithOwn(watcher.systemSounds.union(watcher.inCall).union(appVolume.excludedObjects))
    }

    /// Our own process is always kept: a tap that covered it would feed our output back in.
    private func liveWithOwn(_ objects: Set<AudioObjectID>) -> [AudioObjectID] {
        var list = CA.liveProcesses(Array(objects))
        if let own = ownProcess, !list.contains(own) { list.append(own) }
        return list
    }

    /// Restore gain, EQ and mute settings before the new output plays its first buffer.
    private func rebuild(on device: AudioDeviceID?) {
        stopPipelines()
        ownProcess = CA.processObject(forPID: getpid()) ?? ownProcess
        do {
            let target = try device ?? CA.defaultOutputDevice()
            let uid = try CA.deviceUID(target)
            guard !uid.isEmpty else { throw CoreAudioError.missingData }
            outputDevice = target
            refreshOutputIdentity()
            sampleRate = try CA.nominalSampleRate(target)
            availableSampleRates = CA.availableSampleRates(target)
            if uid != outputUID {
                let previous = outputUID
                outputUID = uid
                onOutputDeviceChanged?(previous, uid)
            }
            // Build the global exclusion list only after restoring per-app taps.
            appVolume.setOutputDevice(target)
            watcher.refresh()
            let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excludeList)
            if #available(macOS 26.0, *) {
                // Cover even the first sound before the process-list callback arrives.
                description.bundleIDs = Array(ProcessWatcher.systemBundles)
            }
            let next = TapPipeline(name: "global", tapDescription: description,
                                   outputDevice: target, engine: engine)
            try next.start()
            pipeline = next
            watchOutputSource()
            lastError = nil
            isRunning = true
            watchSampleRate(of: target)
            retries = 0
            releaseHold(after: 0.3)
            if let changed = rateChangedAt {
                let ms = Int((ProcessInfo.processInfo.systemUptime - changed) * 1000)
                log.notice("Audio restarted \(ms) ms after the sample rate changed")
            }
            rateChangedAt = nil
        } catch {
            appVolume.stopAll()
            isRunning = false
            lastError = "Couldn't start audio: \(error)"
            log.error("Rebuild failed: \(String(describing: error), privacy: .public)")
            retryLater()
        }
    }

    /// A device that isn't ready yet often works a moment later. Tries again after
    /// 1, 2, 4 and 8 seconds, then waits for the next output change.
    private func retryLater() {
        guard started, retries < 4 else {
            releaseHold()
            return
        }
        let delay = 1 << retries
        retries += 1
        scheduleSwitch(force: true, delay: .seconds(delay), isRetry: true)
    }

    /// Updates the global tap's exclude list. Returns false if macOS refused it. Apps with
    /// their own pipeline would then play twice, even muted ones, so this also mutes
    /// everything and rebuilds with a new tap.
    @discardableResult
    private func pushExclusions() -> Bool {
        guard let pipeline, pipeline.isRunning else { return true }   // the next rebuild applies it
        for _ in 1...2 {   // an app can quit just after the list was made, so make it again once
            do {
                try pipeline.updateTapProcesses(excludeList)
                return true
            } catch {
                log.error("Tap update failed: \(String(describing: error), privacy: .public)")
            }
        }
        if !forceSwitchPending { scheduleSwitch(force: true, delay: .milliseconds(20)) }
        return false
    }

    private func processesChanged(newlyPlaying: Set<AudioObjectID>, inCall: Set<AudioObjectID>) {
        // Calls changed -> new exclude list. New app playing -> same list, but re-setting
        // it makes the live tap pick that app up (otherwise it can end up silent).
        pushExclusions()
    }

    // MARK: - Device switches

    private func addDeviceListener() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // A rate change on the same device can also report the default device.
                // Don't let that push back the rebuild that's already on its way.
                if self.forceSwitchPending, (try? CA.defaultOutputDevice()) == self.outputDevice { return }
                self.scheduleSwitch(force: false, delay: .milliseconds(300))
            }
        }
        let err = AudioObjectAddPropertyListenerBlock(CA.system, &address, DispatchQueue.main, block)
        if err == noErr {
            deviceListener = block
        } else {
            log.error("Couldn't watch the default output: \(CoreAudioError.code(err), privacy: .public)")
        }
    }

    private func removeDeviceListener() {
        guard let block = deviceListener else { return }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(CA.system, &address, DispatchQueue.main, block)
        deviceListener = nil
    }

    // MARK: - Audio service restarts

    private static let serviceAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyServiceRestarted,
                                                                   mScope: kAudioObjectPropertyScopeGlobal,
                                                                   mElement: kAudioObjectPropertyElementMain)

    private func addServiceListener() {
        var address = Self.serviceAddress
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.serviceRestarted() }
        }
        if AudioObjectAddPropertyListenerBlock(CA.system, &address, DispatchQueue.main, block) == noErr {
            serviceListener = block
        }
    }

    private func removeServiceListener() {
        guard let block = serviceListener else { return }
        var address = Self.serviceAddress
        AudioObjectRemovePropertyListenerBlock(CA.system, &address, DispatchQueue.main, block)
        serviceListener = nil
    }

    /// Every audio object and listener from before the restart is gone. Set them all up again.
    private func serviceRestarted() {
        guard started else { return }
        log.notice("The macOS audio service restarted")
        stopPipelines()
        watcher.stop()
        removeDeviceListener()
        removeServiceListener()
        appVolume.forgetProcesses()
        ownProcess = CA.processObject(forPID: getpid())
        watcher.start()
        addDeviceListener()
        addServiceListener()
        scheduleSwitch(force: true, delay: .milliseconds(500))
    }

    /// Debounced: a burst of change notifications produces one switch.
    private func scheduleSwitch(force: Bool, delay: Duration, isRetry: Bool = false) {
        if !isRetry {
            retries = 0
            let current = try? CA.defaultOutputDevice()
            if force || current != outputDevice || pipeline?.isRunning != true { holdAudio() }
        }
        // A default-device notification can follow a rate change on the same device.
        forceSwitchPending = forceSwitchPending || force
        switchTask?.cancel()
        switchTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            let pending = self.forceSwitchPending
            self.forceSwitchPending = false
            await self.switchOutput(force: pending)
        }
    }

    private func switchOutput(force: Bool) async {
        guard started, !needsPermission, !awaitingPermission else { return }
        guard let newDevice = try? CA.defaultOutputDevice() else {
            stopPipelines()
            releaseHold()
            lastError = "No audio output available."
            return
        }
        if !force && newDevice == outputDevice && pipeline?.isRunning == true {
            refreshOutputIdentity()
            releaseHold()
            return
        }

        stopPipelines()

        // Bluetooth devices in particular take a moment to come up.
        for _ in 0..<30 where !CA.isAlive(newDevice) {
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled { return }
        }

        rebuild(on: newDevice)
    }

    private func refreshOutputIdentity() {
        outputName = CA.deviceName(outputDevice)
        outputKind = CA.outputKind(outputDevice, name: outputName)
    }

    // Some Macs switch the headphone jack on the existing built-in device.
    private func watchOutputSource() {
        guard AudioObjectHasProperty(outputDevice, &sourceAddress) else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refreshOutputIdentity() }
        }
        if AudioObjectAddPropertyListenerBlock(outputDevice, &sourceAddress, .main, block) == noErr {
            sourceListener = block
        }
    }

    private func removeSourceListener() {
        guard let sourceListener else { return }
        AudioObjectRemovePropertyListenerBlock(outputDevice, &sourceAddress, .main, sourceListener)
        self.sourceListener = nil
    }

    // MARK: - Sample rate changes (from our picker or Audio MIDI Setup)

    private func watchSampleRate(of device: AudioDeviceID) {
        guard device != rateListenerDevice else { return }
        removeRateListener()
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.sampleRateChanged() }
        }
        if AudioObjectAddPropertyListenerBlock(device, &address, DispatchQueue.main, block) == noErr {
            rateListener = block
            rateListenerDevice = device
        }
    }

    private func removeRateListener() {
        guard let block = rateListener else { return }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(rateListenerDevice, &address, DispatchQueue.main, block)
        rateListener = nil
        rateListenerDevice = AudioDeviceID(kAudioObjectUnknown)
    }

    private func sampleRateChanged() {
        guard let rate = try? CA.nominalSampleRate(outputDevice), rate != sampleRate else { return }
        sampleRate = rate
        // The EQ math depends on the rate, so rebuild everything at the new rate.
        rateChangedAt = ProcessInfo.processInfo.systemUptime
        scheduleSwitch(force: true, delay: .milliseconds(20))
    }

    // MARK: - Sleep and quit

    private func addSystemObservers() {
        let wake = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleSwitch(force: true, delay: .seconds(1)) }
        }
        let quit = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        observers = [wake, quit]
    }
}
