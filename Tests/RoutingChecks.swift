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
        print("Call routing, output identification and stereo buffer checks passed")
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

    static func checkMusicSession() {
        var music = MusicSession()
        music.update(isOpen: false, matching: true)      // app launched with Music closed
        precondition(!music.needsDefault)
        music.update(isOpen: true, matching: true)
        music.update(isOpen: false, matching: true)
        precondition(!music.isOpen && music.needsDefault)
        music.update(isOpen: false, matching: true)      // still waiting, e.g. for a call to end
        precondition(music.needsDefault)
        music.settle()
        music.update(isOpen: false, matching: true)      // only once, so a manual choice sticks
        precondition(!music.needsDefault)
        music.update(isOpen: true, matching: false)      // matching off: leave the rate alone
        music.update(isOpen: false, matching: false)
        precondition(!music.needsDefault)
        music.update(isOpen: true, matching: true)
        music.update(isOpen: false, matching: true)
        music.update(isOpen: true, matching: true)       // reopened before the change was made
        precondition(!music.needsDefault)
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
