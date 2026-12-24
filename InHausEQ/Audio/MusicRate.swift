import Foundation
import Carbon

/// Tracks whether Music is open, so closing it can put the output back to a normal rate.
struct MusicSession: Equatable {
    /// The rate to return to when Music closes while matching is on.
    static let defaultRate = 48000.0
    /// macOS can leave Music out of the running apps for a moment while it plays, so it only
    /// counts as closed after it has been missing for this long.
    static let closeDelay: TimeInterval = 3

    private(set) var isOpen = false
    /// True from the moment Music closes until the output has been put back.
    private(set) var needsDefault = false
    private var missingSince: TimeInterval?

    /// `now` must never go backward and shouldn't count time asleep, like systemUptime.
    mutating func update(isRunning: Bool, matching: Bool, now: TimeInterval) {
        if isRunning || !matching { needsDefault = false }
        if isRunning {
            isOpen = true
            missingSince = nil
        } else if isOpen {
            let since = missingSince ?? now
            missingSince = since
            guard now - since >= Self.closeDelay else { return }
            isOpen = false
            missingSince = nil
            needsDefault = matching
        }
    }

    /// The rate has been put back, or something else now decides it.
    mutating func settle() { needsDefault = false }
}

/// Read Music's scripting dictionary properties by PID so polling never launches Music.
enum MusicRate {
    case idle, unavailable, denied, playing(Double)

    static func read(pid: pid_t) -> Self {
        typealias Descriptor = NSAppleEventDescriptor
        func code(_ name: String) -> UInt32 {
            name.utf8.reduce(0) { $0 << 8 | UInt32($1) }
        }
        func property(_ name: String, of container: Descriptor = .null()) -> Descriptor {
            let record = Descriptor.record()
            record.setDescriptor(Descriptor(typeCode: code("prop")), forKeyword: code("want"))
            record.setDescriptor(Descriptor(enumCode: code("prop")), forKeyword: code("form"))
            record.setDescriptor(Descriptor(typeCode: code(name)), forKeyword: code("seld"))
            record.setDescriptor(container, forKeyword: code("from"))
            return record.coerce(toDescriptorType: code("obj ")) ?? .null()
        }
        func get(_ object: Descriptor) throws -> Descriptor? {
            let event = Descriptor(eventClass: code("core"), eventID: code("getd"),
                targetDescriptor: Descriptor(processIdentifier: pid), returnID: -1, transactionID: 0)
            event.setParam(object, forKeyword: code("----"))
            let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 2)
            return reply.paramDescriptor(forKeyword: code("----"))
        }
        do {
            guard let state = try get(property("pPlS")) else { return .unavailable }
            guard state.enumCodeValue == code("kPSP") else { return .idle }
            guard let rate = try get(property("pSRt", of: property("pTrk")))?.int32Value,
                  rate > 0 else { return .unavailable }
            return .playing(Double(rate))
        } catch {
            return (error as NSError).code == -1743 ? .denied : .unavailable
        }
    }
}
