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
            self?.pushExclusions()
        }
        watcher.onTick = { [weak self] all, playing in
            self?.appVolume.update(all: all, playing: playing)
            self?.checkMusicRate()
        }
        watcher.onChange = { [weak self] newlyPlaying, inCall in
            self?.processesChanged(newlyPlaying: newlyPlaying, inCall: inCall)
        }
        watcher.start()   // first tick runs now, so call exclusions are known before the first build
        addDeviceListener()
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
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        stopPipelines()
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
        guard matchMusic, isRunning, musicQuery == nil else { return }
        guard !callBlocksMatching else {
            musicStatus = "Matching paused during calls"
            return
        }
        guard let music = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").first else {
            musicStatus = "Waiting for Apple Music"
            return
        }
        let pid = music.processIdentifier
        let device = outputDevice
        musicQuery = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { MusicRate.read(pid: pid) }.value
            guard let self, !Task.isCancelled else { return }
            self.musicQuery = nil
            guard self.matchMusic, self.isRunning, device == self.outputDevice,
                  !self.callBlocksMatching, !music.isTerminated else { return }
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

    /// Asks the output device to switch rates. The rate listener rebuilds the pipelines
    /// once the device has actually changed.
    func setSampleRate(_ rate: Double) {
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
        var list = Array(watcher.systemSounds)
        if let own = ownProcess { list.append(own) }
        for process in watcher.inCall where !list.contains(process) { list.append(process) }
        for process in appVolume.excludedObjects where !list.contains(process) { list.append(process) }
        return list
    }

    /// Restore gain, EQ and mute settings before the new output plays its first buffer.
    private func rebuild(on device: AudioDeviceID?) {
        stopPipelines()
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
        } catch {
            appVolume.stopAll()
            isRunning = false
            lastError = "Couldn't start audio: \(error)"
            log.error("Rebuild failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func pushExclusions() {
        guard let pipeline, pipeline.isRunning else { return }
        do {
            try pipeline.updateTapProcesses(excludeList)
        } catch {
            log.error("Tap update failed: \(String(describing: error), privacy: .public)")
        }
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
            MainActor.assumeIsolated { self?.scheduleSwitch(force: false, delay: .milliseconds(300)) }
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

    /// Debounced: a burst of change notifications produces one switch.
    private func scheduleSwitch(force: Bool, delay: Duration) {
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
            lastError = "No audio output available."
            return
        }
        if !force && newDevice == outputDevice && pipeline?.isRunning == true {
            refreshOutputIdentity()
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
        scheduleSwitch(force: true, delay: .milliseconds(100))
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
