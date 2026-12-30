import AppKit
import CoreAudio

/// Which apps are producing sound right now, straight from Core Audio. Needs no permission.
/// Used for players that never tell macOS what they are playing.
enum AudioActivity {
    /// Regular apps with audio running, leaving out ones that also use the microphone (calls).
    static func playingApps() -> [NSRunningApplication] {
        var apps: [NSRunningApplication] = []
        var inCall: Set<pid_t> = []
        for process in values(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, AudioObjectID(0)) {
            let output = values(process, kAudioProcessPropertyIsRunningOutput, UInt32(0)).first == 1
            let input = values(process, kAudioProcessPropertyIsRunningInput, UInt32(0)).first == 1
            guard output || input,
                  let pid = values(process, kAudioProcessPropertyPID, pid_t(0)).first,
                  let app = owner(of: pid)
            else { continue }
            if input { inCall.insert(app.processIdentifier) }
            if output, !apps.contains(app) { apps.append(app) }
        }
        return apps.filter { !inCall.contains($0.processIdentifier) && $0.processIdentifier != getpid() }
    }

    /// Browsers and web-based players make sound in a helper process; find the app it belongs to.
    static func owner(of pid: pid_t) -> NSRunningApplication? {
        for candidate in [pid, responsiblePID(pid)] {
            if let app = NSRunningApplication(processIdentifier: candidate), app.activationPolicy == .regular { return app }
        }
        return nil
    }

    private typealias ResponsiblePID = @convention(c) (pid_t) -> pid_t
    private static let responsible: ResponsiblePID? = {
        // Not in the public headers, so look it up and carry on without it if it ever goes away.
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ResponsiblePID.self)
    }()

    private static func responsiblePID(_ pid: pid_t) -> pid_t { responsible?(pid) ?? pid }

    private static func values<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ zero: T) -> [T] {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var result = [T](repeating: zero, count: Int(size) / MemoryLayout<T>.stride)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &result) == noErr else { return [] }
        return Array(result.prefix(Int(size) / MemoryLayout<T>.stride))
    }
}
