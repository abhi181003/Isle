import AppKit

/// Small, quiet UI sounds built from the system sound set. Toggle from the menu bar menu.
@MainActor
enum Sound: String {
    case tick = "Tink"
    case pop = "Pop"
    case soft = "Purr"
    case glass = "Glass"
    case bottle = "Bottle"

    private static var last: [String: Date] = [:]

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "isle.sounds") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "isle.sounds") }
    }

    func play(volume: Float = 0.22) {
        guard Sound.enabled else { return }
        let now = Date()
        if let previous = Sound.last[rawValue], now.timeIntervalSince(previous) < 0.035 { return }
        Sound.last[rawValue] = now
        // Named sounds are shared instances; copy so rapid ticks can overlap.
        guard let base = NSSound(named: NSSound.Name(rawValue)), let copy = base.copy() as? NSSound else { return }
        copy.volume = volume
        copy.play()
    }
}

/// Sound plus trackpad haptic, used everywhere in the UI.
@MainActor
enum Feedback {
    static var hapticsEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "isle.haptics") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "isle.haptics") }
    }

    /// Light detent: scrubbing, switching tabs, stepping through days.
    static func tick() {
        Sound.tick.play(volume: 0.16)
        haptic(.alignment)
    }

    /// Button press / selection.
    static func select() {
        Sound.pop.play(volume: 0.2)
        haptic(.levelChange)
    }

    private static func haptic(_ pattern: NSHapticFeedbackManager.FeedbackPattern) {
        guard hapticsEnabled else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }
}
