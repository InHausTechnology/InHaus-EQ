//
//  MuteHold.swift
//  InHausEQ
//
//  Keeps apps silent for the moment when no pipeline is reading their audio. Pipelines
//  use .mutedWhenTapped, so between stopping one and starting the next, macOS would play
//  the original audio at full volume without the EQ.
//

import Foundation
import CoreAudio
import AudioToolbox

final class MuteHold: @unchecked Sendable {
    private let lock = NSLock()
    private var tapID = AudioObjectID(kAudioObjectUnknown)

    /// Mutes the processes the description covers. Always lets go after `limit` seconds,
    /// from a background queue, so a stuck start can't leave the Mac silent. Only pass nil
    /// for a single app that should stay silent until you call release().
    /// Returns nil if macOS refuses the tap; the caller then carries on without a hold.
    init?(_ description: CATapDescription, limit: TimeInterval? = 10) {
        description.uuid = UUID()
        description.name = "InHausEQ-hold"
        description.isPrivate = true
        description.muteBehavior = .muted
        var tap = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr,
              tap != kAudioObjectUnknown else { return nil }
        tapID = tap
        if let limit { release(after: limit) }
    }

    deinit { release() }

    /// Give a new pipeline a moment to read its first buffer before letting go.
    func release(after delay: TimeInterval) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { self.release() }
    }

    func release() {
        lock.lock()
        let tap = tapID
        tapID = AudioObjectID(kAudioObjectUnknown)
        lock.unlock()
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
    }
}
