import CoreAudio
import Foundation

@main
struct RoutingChecks {
    @MainActor static func main() {
        let watcher = ProcessWatcher()
        var mixer = Set<AudioObjectID>()
        var playing = Set<AudioObjectID>()
        var changes = 0
        watcher.onTick = { mixer = $0; playing = $1 }
        watcher.onChange = { _, _ in changes += 1 }
        // A playing process starts a call and then resumes ordinary playback.
        watcher.update(current: [1, 2, 3], excluded: [3], nowPlaying: [2], nowInCall: [])
        precondition(mixer == [1, 2] && playing == [2])
        watcher.update(current: [1, 2, 3], excluded: [3], nowPlaying: [2], nowInCall: [2])
        precondition(mixer == [1] && playing.isEmpty && watcher.inCall == [2])
        watcher.update(current: [1, 2, 3], excluded: [3], nowPlaying: [2], nowInCall: [])
        precondition(mixer == [1, 2] && playing == [2] && changes == 3)
        precondition(ProcessWatcher.isSystemBundle("com.apple.SystemUIServer"))
        precondition(!ProcessWatcher.isSystemBundle("com.apple.Music"))
        precondition(OutputKind.classify(transport: kAudioDeviceTransportTypeUSB,
                                         name: "FiiO K7", headphones: true) == .usbDAC)
        precondition(OutputKind.classify(transport: kAudioDeviceTransportTypeBuiltIn,
                                         name: "Audio", headphones: true) == .wired)
        checkOutputBounds()
        print("Call routing, output identification and stereo buffer checks passed")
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
