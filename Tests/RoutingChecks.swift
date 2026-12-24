import CoreAudio
import Foundation

@main
struct RoutingChecks {
    @MainActor static func main() {
        let watcher = ProcessWatcher()
        var mixer = Set<AudioObjectID>()
        var playing = Set<AudioObjectID>()
        var calls = Set<AudioObjectID>()
        var changes = 0
        watcher.onTick = { mixer = $0; playing = $1; calls = $2 }
        watcher.onChange = { _, _ in changes += 1 }
        // A playing process starts a call and then resumes ordinary playback.
        watcher.update(current: [1, 2, 3], excluded: [3], nowPlaying: [2], nowInCall: [])
        precondition(mixer == [1, 2] && playing == [2])
        watcher.update(current: [1, 2, 3], excluded: [3], nowPlaying: [2], nowInCall: [2])
        precondition(mixer == [1, 2] && playing == [2] && calls == [2] && watcher.inCall == [2])
        watcher.update(current: [1, 2, 3], excluded: [3], nowPlaying: [2], nowInCall: [])
        precondition(mixer == [1, 2] && playing == [2] && calls.isEmpty && changes == 3)
        // On a call, an app keeps its own tap only while it's muted or has its own volume.
        precondition(AppVolumeManager.tapped([1, 2], inCall: [2], adjusted: false) == [1])
        precondition(AppVolumeManager.tapped([2], inCall: [2], adjusted: false).isEmpty)
        precondition(AppVolumeManager.tapped([1, 2], inCall: [2], adjusted: true) == [1, 2])
        precondition(ProcessWatcher.isSystemBundle("com.apple.SystemUIServer"))
        precondition(!ProcessWatcher.isSystemBundle("com.apple.Music"))
        precondition(OutputKind.classify(transport: kAudioDeviceTransportTypeUSB,
                                         name: "FiiO K7", headphones: true) == .usbDAC)
        precondition(OutputKind.classify(transport: kAudioDeviceTransportTypeBuiltIn,
                                         name: "Audio", headphones: true) == .wired)
        checkVolumeList()
        checkOutputBounds()
        checkMonoOutput()
        checkMusicSession()
        checkFailures()
        checkQuitApps()
        print("Call routing, failed taps, output identification and stereo buffer checks passed")
    }

    static func checkVolumeList() {
        typealias Manager = AppVolumeManager
        precondition(Manager.isSystemComponent("/System/Library/CoreServices/PowerChime.app"))
        precondition(!Manager.isSystemComponent("/System/Applications/Music.app"))
        precondition(!Manager.isSystemComponent("/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"))
        precondition(!Manager.isSystemComponent("/Applications/Spotify.app"))

        var since: [String: TimeInterval] = [:]
        func settled(_ playing: Set<String>, _ now: TimeInterval) -> Set<String> {
            Manager.settledApps(playing: playing, since: &since, now: now)
        }
        // "chat" plays a short ding, stops, and dings again. "music" keeps playing.
        precondition(settled(["chat", "music"], 0).isEmpty)
        precondition(settled(["chat", "music"], 1).isEmpty)
        precondition(settled(["music"], 2).isEmpty)
        precondition(settled(["chat", "music"], 3) == ["music"])
        precondition(settled(["chat", "music"], 5) == ["music"])
        precondition(settled([], 6).isEmpty && since.isEmpty)
    }

    /// An app keeps its mute and its place in the list until it has really quit.
    static func checkQuitApps() {
        var since: [String: TimeInterval] = [:]
        func quit(_ running: Set<String>, _ now: TimeInterval) -> Set<String> {
            AppVolumeManager.quitApps(["chat", "music"], running: running, missingSince: &since, now: now)
        }
        precondition(quit(["chat", "music"], 0).isEmpty)
        precondition(quit(["chat"], 1).isEmpty)                 // one wrong reading
        precondition(quit(["chat", "music"], 2).isEmpty && since.isEmpty)
        precondition(quit(["chat"], 5).isEmpty)                 // timed from here, not from 1
        precondition(quit(["chat"], 7.9).isEmpty)
        precondition(quit(["chat"], 8) == ["music"])
        precondition(quit([], 9) == ["music"])                  // each app has its own time
        precondition(quit([], 12) == ["chat", "music"])
    }

    /// What happens when macOS refuses a tap or an app's own pipeline doesn't start.
    static func checkFailures() {
        // One process that quit must not cost the others their place in the list.
        precondition(CA.live([4, 7, 9], in: [9, 4, 5]) == [4, 9])
        precondition(CA.live([4, 7], in: []) == [4, 7])     // unreadable list: keep everything

        typealias Manager = AppVolumeManager
        precondition(Manager.staysSilent(percent: 100, muted: true, inCall: false))
        precondition(Manager.staysSilent(percent: 100, muted: true, inCall: true))
        precondition(Manager.staysSilent(percent: 0, muted: false, inCall: true))
        precondition(Manager.staysSilent(percent: 50, muted: false, inCall: false))
        precondition(!Manager.staysSilent(percent: 50, muted: false, inCall: true))
        precondition(!Manager.staysSilent(percent: 150, muted: false, inCall: false))
        precondition((1...7).map(Manager.retryDelay) == [1, 2, 4, 8, 16, 30, 30])
    }

    static func checkMusicSession() {
        var music = MusicSession()
        var now: TimeInterval = 100
        func see(_ running: Bool, matching: Bool = true, after seconds: TimeInterval = 1) {
            now += seconds
            music.update(isRunning: running, matching: matching, now: now)
        }
        func close(matching: Bool = true) { for _ in 0...3 { see(false, matching: matching) } }

        close()                                          // app launched with Music closed
        precondition(!music.isOpen && !music.needsDefault)
        see(true)
        see(false)                                       // one wrong reading while Music plays
        precondition(music.isOpen && !music.needsDefault)
        see(true)
        see(false, after: 5)                             // each gap is timed from its own start
        see(false, after: 0.01)                          // several readings can come at once
        see(false, after: 0.01)
        precondition(music.isOpen && !music.needsDefault)
        see(true)

        close()
        precondition(!music.isOpen && music.needsDefault)
        see(false)                                       // still waiting, e.g. for a call to end
        precondition(music.needsDefault)
        music.settle()
        see(false)                                       // only once, so a manual choice sticks
        precondition(!music.needsDefault)

        see(true)
        close()
        see(false, matching: false)                      // matching turned off while waiting
        precondition(!music.needsDefault)
        see(false)                                       // turning it back on doesn't bring it back
        precondition(!music.needsDefault)

        see(true)
        see(false)
        see(false, matching: false)                      // turned off before Music counts as closed
        close(matching: false)
        precondition(!music.isOpen && !music.needsDefault)

        see(true, matching: false)                       // matching off: leave the rate alone
        close(matching: false)
        precondition(!music.isOpen && !music.needsDefault)
        see(true)
        close()
        see(true)                                        // reopened before the change was made
        precondition(music.isOpen && !music.needsDefault)
    }

    static func checkMonoOutput() {
        let engine = eq_create(48000)!
        let input = AudioBufferList.allocate(maximumBuffers: 1)
        let output = AudioBufferList.allocate(maximumBuffers: 1)
        defer { eq_destroy(engine); input.unsafeMutablePointer.deallocate(); output.unsafeMutablePointer.deallocate() }
        let block = TapPipeline.makeBlock(engine: engine, nonInterleaved: false, left: 0, right: 1)
        var stamp = AudioTimeStamp()
        var samples: [Float] = [0.5, 0.25]
        var result: [Float] = [0]
        samples.withUnsafeMutableBytes { source in
            result.withUnsafeMutableBytes { dest in
                input[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 8, mData: source.baseAddress)
                output[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 4, mData: dest.baseAddress)
                withUnsafePointer(to: &stamp) { time in
                    block(time, input.unsafePointer, time, output.unsafeMutablePointer, time)
                }
            }
        }
        precondition(result == [0.375])
    }

    static func checkOutputBounds() {
        let engine = eq_create(48000)!
        let input = AudioBufferList.allocate(maximumBuffers: 1)
        let output = AudioBufferList.allocate(maximumBuffers: 2)
        defer { eq_destroy(engine); input.unsafeMutablePointer.deallocate(); output.unsafeMutablePointer.deallocate() }
        let block = TapPipeline.makeBlock(engine: engine, nonInterleaved: false, left: 0, right: 1)
        var stamp = AudioTimeStamp()
        var samples: [Float] = [0.25, -0.5, 0.75, -0.25]
        var result: [Float] = [0, 0, 0, 99]
        samples.withUnsafeMutableBytes { source in
            result.withUnsafeMutableBytes { dest in
                input[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: source.baseAddress)
                output[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: dest.baseAddress)
                // Only one frame on the right. The last float is a canary.
                output[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 4, mData: dest.baseAddress! + 8)
                withUnsafePointer(to: &stamp) { time in
                    block(time, input.unsafePointer, time, output.unsafeMutablePointer, time)
                }
            }
        }
        precondition(result == [0.25, 0, -0.5, 99])
    }
}
