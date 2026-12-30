import AppKit
import Combine
import CoreImage
import Foundation
import SwiftUI
#if canImport(MediaRemoteAdapter)
import MediaRemoteAdapter
#endif

/// Now Playing source.
///
/// Since macOS 15.4 third-party apps can no longer call the private MediaRemote framework
/// directly (it just returns nothing). `osascript` is an Apple-signed binary that is still
/// allowed to, so we read Now Playing through a short JavaScript-for-Automation script.
/// That covers any app: Music, Spotify, browsers, podcasts.
/// Spotify and Music additionally use AppleScript for artwork and transport controls.
@MainActor
final class MediaStore: ObservableObject {
    @Published var title = ""
    @Published var artist = ""
    @Published var album = ""
    @Published var source = ""
    @Published var duration: Double = 0
    @Published var playing = false
    @Published var artwork: NSImage? {
        didSet {
            ambient = artwork.flatMap { Self.makeAmbient($0) }
            artworkID += 1
        }
    }
    /// Heavily blurred, saturated copy of the cover used as the YouTube-style ambient glow.
    @Published var ambient: NSImage?
    @Published var artworkID = 0
    /// Human readable reason shown when nothing is playing (e.g. a permission problem).
    @Published var status = ""
    /// False when the app on show doesn't listen to the system's playback controls.
    @Published private(set) var canControl = true
    /// Whether the current player says it accepts "next" and "previous".
    @Published private var acceptsNext = true
    @Published private var acceptsPrevious = true
    var canGoNext: Bool { canControl && acceptsNext }
    var canGoPrevious: Bool { canControl && acceptsPrevious }

    /// A player that doesn't tell macOS the title of what it plays. While it is on show,
    /// updates about paused media elsewhere wait in `lastResult`.
    private var soundApp: NSRunningApplication?
    private var heard: (pid: pid_t, count: Int) = (0, 0)
    /// The app macOS sends playback commands to.
    private var currentPlayer: pid_t = 0
    /// Whether macOS says that app is playing. Sound alone can't tell: some keep it open while paused.
    private var currentPlayerPlaying = false
    private var findingPlayer = false
    private var findPlayerAgain = false
    private var soundTicks = 0
    private var toggleToken = 0
    private var confirmingToggle = false
    private var soundingPIDs: Set<pid_t> = []
    private var quietTicks = 0
    /// What Stremio itself last saved about the video on show.
    private var stremio: StremioLibrary.Entry?
    private var readingStremio = false
    private var lastResult: (result: PollResult, image: NSImage?)?

    private var elapsedAnchor: Double = 0
    private var anchorDate = Date()
    private var rate: Double = 0
    private var playerApp = ""
    private var trackKey = ""
    private var artworkToken = 0
    private var refreshing = false
    private var lastPoll = Date.distantPast
    private var artworkAttempts = 0
    private var artworkFromSource = false
    private var adapterHasData = false
#if canImport(MediaRemoteAdapter)
    private var adapter: MediaRemoteAdapter.MediaController?
#endif
    private var lastArtworkAttempt = Date.distantPast

    var hasTrack: Bool { !title.isEmpty }

    var displayElapsed: Double {
        let extra = rate > 0 ? Date().timeIntervalSince(anchorDate) * rate : 0
        let value = elapsedAnchor + extra
        if duration > 0 { return min(duration, max(0, value)) }
        return max(0, value)
    }

    // MARK: MediaRemote adapter (preferred source)

    /// Starts the MediaRemoteAdapter listener when that Swift package is added to the project.
    /// It gives real artwork, accurate position and working controls for every app.
    func start() {
#if canImport(MediaRemoteAdapter)
        let controller = MediaRemoteAdapter.MediaController()
        controller.onTrackInfoReceived = { [weak self] info in
            Task { @MainActor in self?.applyAdapter(info) }
        }
        controller.onListenerTerminated = { [weak self] in
            Task { @MainActor in self?.adapterHasData = false }
        }
        adapter = controller
        controller.startListening()
#endif
    }

#if canImport(MediaRemoteAdapter)
    private func applyAdapter(_ info: TrackInfo?) {
        guard let info, let title = info.payload.title, !title.isEmpty else {
            // An app without a title started, paused or stopped.
            findCurrentPlayer()
            if adapterHasData {
                lastResult = nil
                if soundApp == nil { clear() }
            }
            return
        }
        adapterHasData = true
        let payload = info.payload
        var snap = Snapshot()
        snap.title = title
        snap.artist = payload.artist ?? ""
        snap.album = payload.album ?? ""
        snap.app = Self.appName(bundle: payload.bundleIdentifier ?? "", fallback: payload.applicationName ?? "")
        snap.duration = (payload.durationMicros ?? 0) / 1_000_000
        snap.elapsed = payload.currentElapsedTime ?? (payload.elapsedTimeMicros ?? 0) / 1_000_000
        snap.rate = (payload.isPlaying ?? false) ? max(payload.playbackRate ?? 1, 1) : 0
        apply(PollResult(snapshot: snap), adapterImage: payload.artwork)
        findCurrentPlayer()
    }
#endif

    private var useAdapter: Bool {
#if canImport(MediaRemoteAdapter)
        return adapterHasData && adapter != nil
#else
        return false
#endif
    }

    /// Click or drag on the progress bar. Only available through the adapter.
    func seek(toFraction fraction: Double) {
#if canImport(MediaRemoteAdapter)
        // Apps found by their sound don't accept a new position.
        guard useAdapter, soundApp == nil, duration > 0 else { return }
        let target = max(0, min(duration, fraction * duration))
        adapter?.setTime(seconds: target)
        elapsedAnchor = target
        anchorDate = Date()
#endif
    }

    private nonisolated static func appName(bundle: String, fallback: String) -> String {
        if !fallback.isEmpty { return fallback }
        if bundle == "com.spotify.client" { return "Spotify" }
        if bundle == "com.apple.Music" { return "Music" }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
            return url.deletingPathExtension().lastPathComponent
        }
        return bundle.split(separator: ".").last.map(String.init) ?? ""
    }

    // MARK: Polling

    func refresh() {
        checkSound()
        guard !adapterHasData, !refreshing, Date().timeIntervalSince(lastPoll) > 3.9 else { return }
        refreshing = true
        lastPoll = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Self.poll()
            guard let self else { return }
            Task { @MainActor [self] in
                self.refreshing = false
                self.apply(result)
            }
        }
    }

    private func apply(_ result: PollResult, adapterImage: NSImage? = nil) {
        lastResult = (result, adapterImage)
        if soundApp != nil {
            // Something with a title started playing: that wins. Paused media does not.
            guard let snap = result.snapshot, snap.rate > 0.01 else { return }
            soundApp = nil
            stremio = nil
            trackKey = ""
        }
        canControl = true
        guard let snap = result.snapshot else {
            clear()
            status = result.status
            return
        }
        status = ""
        playerApp = snap.app
        source = snap.app
        let key = snap.title + "\u{1}" + snap.album + "\u{1}" + snap.app
        let changed = key != trackKey
        if changed {
            trackKey = key
            artworkToken += 1 // drop a lookup still running for the previous track
            artwork = nil
            artworkAttempts = 0
            artworkFromSource = false
        }
        title = snap.title
        artist = snap.artist
        album = snap.album
        duration = snap.duration
        elapsedAnchor = snap.elapsed
        anchorDate = Date()
        rate = snap.rate
        playing = snap.rate > 0.01
        if let image = adapterImage {
            // Real artwork from the system always wins over lookups.
            if !artworkFromSource {
                artwork = image
                artworkFromSource = true
            }
        } else if let data = snap.artworkData, !data.isEmpty {
            if !artworkFromSource, let image = NSImage(data: data) {
                artwork = image
                artworkFromSource = true
            }
        } else if changed {
            startArtworkFetch(snap)
        } else if artwork == nil, artworkAttempts < 4, Date().timeIntervalSince(lastArtworkAttempt) > 8 {
            startArtworkFetch(snap)
        }
    }

    private func clear() {
        title = ""
        artist = ""
        album = ""
        source = ""
        duration = 0
        playing = false
        rate = 0
        elapsedAnchor = 0
        artworkToken += 1
        artwork = nil
        playerApp = ""
        trackKey = ""
    }

    // MARK: Players that don't announce what they play

    /// Runs every second. When nothing with a title is playing but macOS's current player is making
    /// sound, show that app instead of whatever was paused last. Sound alone isn't enough: live
    /// wallpapers, games and screen mirroring keep it open too, and have nothing to control.
    private func checkSound() {
        if playing, soundApp == nil {
            heard = (0, 0)
            // Which buttons work can change during playback, for example at the end of a playlist.
            soundTicks += 1
            if soundTicks % 10 == 0 { findCurrentPlayer() }
            return
        }
        let apps = AudioActivity.playingApps()
        let pids = Set(apps.map(\.processIdentifier))
        soundTicks += 1
        let recheck = soundApp != nil ? soundTicks % 5 == 0 : !apps.isEmpty && soundTicks % 15 == 0
        if pids != soundingPIDs || recheck {
            soundingPIDs = pids
            findCurrentPlayer()
        }
        if let current = soundApp {
            if current.isTerminated { return endSound() }
            readStremio(current)
            if !canControl {
                quietTicks = apps.contains(current) ? 0 : quietTicks + 1
                if quietTicks >= 2 { return endSound() }
            }
            // While it plays, give way only to the app macOS itself treats as the player.
            let replaced = currentPlayerPlaying && currentPlayer != current.processIdentifier
                && apps.contains { $0.processIdentifier == currentPlayer }
            if playing, !replaced {
                heard = (0, 0)
                return
            }
        }
        // A current player can also be paused with its sound left open.
        guard currentPlayerPlaying,
              let next = apps.first(where: { $0.processIdentifier == currentPlayer && $0.localizedName != source })
        else {
            heard = (0, 0)
            return
        }
        // Two checks in a row, so an alert sound doesn't count.
        heard = (next.processIdentifier, heard.pid == next.processIdentifier ? heard.count + 1 : 1)
        if heard.count >= 2 { beginSound(next) }
    }

    private func beginSound(_ app: NSRunningApplication) {
        soundApp = app
        stremio = nil
        heard = (0, 0)
        quietTicks = 0
        let name = app.localizedName ?? "App"
        trackKey = ""
        status = ""
        title = name
        artist = "Playing audio"
        album = ""
        source = name
        playerApp = name
        duration = 0
        elapsedAnchor = 0
        rate = 0
        playing = true
        canControl = true
        artworkToken += 1
        artworkFromSource = true
        let icon = app.icon?.copy() as? NSImage
        icon?.size = NSSize(width: 256, height: 256)
        artwork = icon
        readStremio(app)
        findCurrentPlayer()
    }

    /// Asks macOS which app is the current player and whether it is playing.
    private func findCurrentPlayer() {
        guard !findingPlayer else {
            findPlayerAgain = true // something changed while the last answer was on its way
            return
        }
        findingPlayer = true
        Task { [weak self] in
            let state = await Self.playerState()
            guard let self else { return }
            self.findingPlayer = false
            self.use(state)
            if self.findPlayerAgain {
                self.findPlayerAgain = false
                self.findCurrentPlayer()
            }
        }
    }

    private func use(_ state: PlayerState) {
        currentPlayer = state.app
        currentPlayerPlaying = state.playing
        // Stremio claims to accept both, then does nothing with them.
        let ignores = StremioLibrary.handles(NSRunningApplication(processIdentifier: state.app)?.bundleIdentifier)
        let next = !ignores && state.commands?.contains(4) ?? true
        let previous = !ignores && state.commands?.contains(5) ?? true
        if acceptsNext != next { acceptsNext = next }
        if acceptsPrevious != previous { acceptsPrevious = previous }
        guard let app = soundApp else { return }
        canControl = state.app == app.processIdentifier
        if canControl, !confirmingToggle, playing != state.playing { setPlaying(state.playing) }
    }

    private struct PlayerState: Sendable {
        /// 0 when there is no player. Goes by process, since the identifier macOS gives can differ from the app's own.
        var app: pid_t = 0
        var playing = false
        /// The playback commands it accepts; nil when macOS didn't say.
        var commands: Set<Int>?
    }

    private nonisolated static func playerState() async -> PlayerState {
        let parts = await Task.detached { osascript(["-l", "JavaScript", "-e", currentPlayerJXA]).out }.value
            .split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3, let pid = pid_t(parts[0]), pid > 0 else { return PlayerState() }
        return PlayerState(
            app: AudioActivity.owner(of: pid)?.processIdentifier ?? pid,
            playing: parts[1] == "true",
            commands: parts[2] == "?" ? nil : Set(parts[2].split(separator: ",").compactMap { Int($0) })
        )
    }

    /// Changes the play state and keeps the clock right: it freezes on pause and runs on from there.
    private func setPlaying(_ on: Bool) {
        elapsedAnchor = displayElapsed
        anchorDate = Date()
        rate = on && (soundApp == nil || stremio != nil) ? 1 : 0
        playing = on
    }

    /// Stremio saves its position every few minutes. Count on from there in between.
    private func readStremio(_ app: NSRunningApplication) {
        guard StremioLibrary.handles(app.bundleIdentifier), !readingStremio else { return }
        readingStremio = true
        Task { [weak self] in
            let entry = await Task.detached(priority: .utility) { StremioLibrary.latest() }.value
            guard let self else { return }
            self.readingStremio = false
            guard let entry, self.soundApp == app, entry != self.stremio else { return }
            self.showStremio(entry)
        }
    }

    private func showStremio(_ entry: StremioLibrary.Entry) {
        let age = max(0, Date().timeIntervalSince(entry.savedAt))
        // An old entry may be a different video than the one that just started.
        guard stremio != nil || age < 300 else { return }
        let newPoster = entry.poster != stremio?.poster
        stremio = entry
        title = entry.name
        artist = entry.detail
        duration = entry.duration
        elapsedAnchor = entry.position + (playing ? age : 0)
        anchorDate = Date()
        rate = playing ? 1 : 0
        guard newPoster, let url = URL(string: entry.poster), url.scheme == "https" else { return }
        artworkToken += 1
        artworkFromSource = false
        let token = artworkToken
        Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url) else { return }
            self?.finishArtwork(data, token: token)
        }
    }

    private func endSound() {
        soundApp = nil
        stremio = nil
        trackKey = ""
        canControl = true
        if let lastResult {
            apply(lastResult.result, adapterImage: lastResult.image)
        } else {
            clear()
        }
    }

    // MARK: Controls

    /// Sends a definite "play" or "pause" (some apps ignore the combined toggle), then checks that it
    /// happened. If not, tries the toggle, and if that fails too, shows what the app is really doing.
    func toggle() {
        let wanted = !playing
        let before = (elapsedAnchor, anchorDate, rate)
        setPlaying(wanted)
        let asked = Task { await Self.playerState().app }
        send(command: wanted ? 0 : 1, verb: wanted ? "play" : "pause")
        toggleToken += 1
        let token = toggleToken
        confirmingToggle = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            let target = await asked.value
            var state = await Self.playerState()
            guard let self, self.toggleToken == token else { return }
            // Another app may have become the current player meanwhile; that one must not be toggled.
            if target != 0, state.app == target, state.playing != wanted {
                self.send(command: 2, verb: "playpause")
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                state = await Self.playerState()
                guard self.toggleToken == token else { return }
            }
            self.confirmingToggle = false
            if target != 0, state.app == target, state.playing != wanted, self.playing == wanted {
                (self.elapsedAnchor, self.anchorDate, self.rate) = before
                self.playing = !wanted
            }
            self.use(state)
            self.lastPoll = .distantPast
            self.refresh()
        }
    }

    func next() {
        send(command: 4, verb: "next track")
        pollSoon()
    }

    func previous() {
        send(command: 5, verb: "previous track")
        pollSoon()
    }

    private func pollSoon() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            self.lastPoll = .distantPast
            self.refresh()
        }
    }

    private func send(command: Int, verb: String) {
#if canImport(MediaRemoteAdapter)
        // Works for any current player, also when the adapter has no title to report.
        if let adapter {
            switch command {
            case 0: adapter.play()
            case 1: adapter.pause()
            case 2: adapter.togglePlayPause()
            case 4: adapter.nextTrack()
            case 5: adapter.previousTrack()
            default: break
            }
            return
        }
#endif
        let app = playerApp.lowercased()
        let script: String
        let language: [String]
        if app == "spotify" {
            script = "tell application \"Spotify\" to \(verb)"
            language = []
        } else if app == "music" {
            script = "tell application \"Music\" to \(verb)"
            language = []
        } else {
            script = Self.commandJXA(command)
            language = ["-l", "JavaScript"]
        }
        DispatchQueue.global(qos: .userInitiated).async {
            _ = Self.osascript(language + ["-e", script])
        }
    }

    // MARK: Artwork

    /// Tries the player itself first (Spotify / Music), then falls back to an iTunes Search lookup,
    /// which works for any source (browsers, podcasts apps, ...). Retries a few times if it fails.
    private func startArtworkFetch(_ snap: Snapshot) {
        artworkToken += 1
        let token = artworkToken
        artworkAttempts += 1
        lastArtworkAttempt = Date()
        let app = snap.app, url = snap.artworkURL, title = snap.title, artist = snap.artist
        Task.detached(priority: .utility) { [self] in
            var data = Self.sourceArtwork(app: app, url: url)
            if data == nil { data = await Self.onlineArtwork(title: title, artist: artist) }
            if let data { await self.finishArtwork(data, token: token) }
        }
    }

    private func finishArtwork(_ data: Data, token: Int) {
        guard token == artworkToken, !artworkFromSource, let image = NSImage(data: data) else { return }
        artwork = image
    }

    private nonisolated static func sourceArtwork(app: String, url: String) -> Data? {
        let lower = app.lowercased()
        if lower == "spotify" {
            var link = url
            if link.isEmpty {
                link = osascript(["-e", "tell application \"Spotify\" to return artwork url of current track"]).out
            }
            guard !link.isEmpty, let remote = URL(string: link) else { return nil }
            return try? Data(contentsOf: remote)
        }
        if lower == "music" {
            let path = NSTemporaryDirectory() + "isle-artwork.dat"
            let script = """
            set p to "\(path)"
            try
              tell application "Music"
                set d to raw data of artwork 1 of current track
              end tell
              set f to open for access (POSIX file p) with write permission
              set eof f to 0
              write d to f
              close access f
              return "ok"
            on error
              try
                close access (POSIX file p)
              end try
              return ""
            end try
            """
            guard osascript(["-e", script]).out == "ok" else { return nil }
            return try? Data(contentsOf: URL(fileURLWithPath: path))
        }
        return nil
    }

    private nonisolated static func onlineArtwork(title: String, artist: String) async -> Data? {
        guard !title.isEmpty else { return nil }
        var components = URLComponents(string: "https://itunes.apple.com/search")
        components?.queryItems = [
            URLQueryItem(name: "term", value: (artist + " " + title).trimmingCharacters(in: .whitespaces)),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "8")
        ]
        guard let url = components?.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]]
        else { return nil }
        let wanted = title.lowercased()
        let wantedArtist = artist.lowercased()
        // Require the title to match so we never show a wrong cover.
        let match = results.first { result in
            let name = (result["trackName"] as? String ?? "").lowercased()
            let by = (result["artistName"] as? String ?? "").lowercased()
            let titleOK = !name.isEmpty && (wanted.contains(name) || name.contains(wanted))
            let artistOK = wantedArtist.isEmpty || by.contains(wantedArtist) || wantedArtist.contains(by)
            return titleOK && artistOK
        }
        guard var link = match?["artworkUrl100"] as? String else { return nil }
        link = link.replacingOccurrences(of: "100x100bb", with: "600x600bb")
        guard let imageURL = URL(string: link),
              let (image, _) = try? await URLSession.shared.data(from: imageURL)
        else { return nil }
        return image
    }

    private static let ciContext = CIContext()

    /// Tiny, blurred, saturated copy of the cover. Stretched behind the pill it reads as a soft glow.
    private static func makeAmbient(_ image: NSImage) -> NSImage? {
        guard let tiff = image.tiffRepresentation, let input = CIImage(data: tiff) else { return nil }
        let scale = 64 / max(input.extent.width, input.extent.height, 1)
        let small = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let blurred = small.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 6])
            .cropped(to: small.extent)
        let boosted = blurred.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.5])
        guard let cg = ciContext.createCGImage(boosted, from: boosted.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    // MARK: Scripts (run off the main thread)

    struct Snapshot: Sendable {
        var title = ""
        var artist = ""
        var album = ""
        var app = ""
        var artworkURL = ""
        var artworkData: Data?
        var duration: Double = 0
        var elapsed: Double = 0
        var rate: Double = 0
    }

    struct PollResult: Sendable {
        var snapshot: Snapshot?
        var status = ""
    }

    private nonisolated static func poll() -> PollResult {
        // 0. `media-control` (brew install ungive/media-control) exposes full MediaRemote data,
        //    including artwork, for every app. Optional; used automatically when installed.
        if let tool = mediaControlPath {
            let run = runProcess(tool, ["get", "--now"])
            if let snap = adapterSnapshot(run.out) { return PollResult(snapshot: snap) }
        }

        // 1. System-wide Now Playing through JXA.
        let jxa = osascript(["-l", "JavaScript", "-e", nowPlayingJXA])
        if jxa.out.hasPrefix("{"),
           let data = jxa.out.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let title = json["title"] as? String, !title.isEmpty {
            var snap = Snapshot()
            snap.title = title
            snap.artist = json["artist"] as? String ?? ""
            snap.album = json["album"] as? String ?? ""
            snap.app = json["app"] as? String ?? ""
            snap.duration = (json["duration"] as? NSNumber)?.doubleValue ?? 0
            snap.elapsed = (json["elapsed"] as? NSNumber)?.doubleValue ?? 0
            snap.rate = (json["rate"] as? NSNumber)?.doubleValue ?? 0
            return PollResult(snapshot: snap)
        }

        // 2. Fallback: ask Spotify / Music directly.
        let direct = osascript(["-e", directScript])
        let lines = direct.out.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.count >= 7, lines[0] == "spotify" || lines[0] == "music" {
            let spotify = lines[0] == "spotify"
            var snap = Snapshot()
            snap.app = spotify ? "Spotify" : "Music"
            snap.title = lines[2]
            snap.artist = lines[3]
            snap.album = lines[4]
            let rawDuration = Double(lines[5]) ?? 0
            snap.duration = spotify ? rawDuration / 1000 : rawDuration
            snap.elapsed = Double(lines[6]) ?? 0
            snap.rate = lines[1].lowercased().contains("playing") ? 1 : 0
            if spotify, lines.count >= 8 { snap.artworkURL = lines[7] }
            return PollResult(snapshot: snap)
        }

        var status = ""
        if direct.err.contains("-1743") {
            status = "Allow Isle to control Music/Spotify in System Settings → Privacy & Security → Automation."
        } else if jxa.out.hasPrefix("ERR:") {
            status = "Now Playing unavailable (" + jxa.out.dropFirst(4).prefix(60) + ")"
        } else if !jxa.err.isEmpty {
            status = "Now Playing unavailable: " + String(jxa.err.prefix(70))
        }
        return PollResult(snapshot: nil, status: status)
    }

    private nonisolated static let mediaControlPath: String? = [
        "/opt/homebrew/bin/media-control",
        "/usr/local/bin/media-control"
    ].first { FileManager.default.isExecutableFile(atPath: $0) }

    private nonisolated static func osascript(_ arguments: [String]) -> (out: String, err: String) {
        runProcess("/usr/bin/osascript", arguments)
    }

    private nonisolated static func adapterSnapshot(_ output: String) -> Snapshot? {
        guard output.hasPrefix("{"),
              let data = output.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let json = root["payload"] as? [String: Any] ?? root
        guard let title = json["title"] as? String, !title.isEmpty else { return nil }
        func number(_ key: String) -> Double? { (json[key] as? NSNumber)?.doubleValue }
        var snap = Snapshot()
        snap.title = title
        snap.artist = json["artist"] as? String ?? ""
        snap.album = json["album"] as? String ?? ""
        snap.duration = number("duration") ?? 0
        snap.elapsed = number("elapsedTimeNow") ?? number("elapsedTime") ?? 0
        let playing = (json["playing"] as? Bool) ?? ((number("playbackRate") ?? 0) > 0)
        snap.rate = playing ? max(number("playbackRate") ?? 1, 1) : 0
        let bundle = json["bundleIdentifier"] as? String ?? ""
        switch bundle {
        case "com.spotify.client": snap.app = "Spotify"
        case "com.apple.Music": snap.app = "Music"
        default:
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
                snap.app = url.deletingPathExtension().lastPathComponent
            } else {
                snap.app = bundle.split(separator: ".").last.map(String.init) ?? ""
            }
        }
        if let base64 = json["artworkData"] as? String { snap.artworkData = Data(base64Encoded: base64) }
        return snap
    }

    private nonisolated static func runProcess(_ path: String, _ arguments: [String]) -> (out: String, err: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return ("", error.localizedDescription)
        }
        // Read both pipes before waiting so a full pipe can't deadlock the child.
        let errBox = DataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.data = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        let outText = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let errText = String(data: errBox.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (outText, errText)
    }

    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }

    private nonisolated static let nowPlayingJXA = """
    function val(d, k) {
      try { var v = d.valueForKey(k); return v ? ObjC.unwrap(v) : null; } catch (e) { return null; }
    }
    function run() {
      try {
        $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework/').load;
        var MR = $.NSClassFromString('MRNowPlayingRequest');
        var item = MR.localNowPlayingItem;
        var info = item.nowPlayingInfo;
        var title = val(info, 'kMRMediaRemoteNowPlayingInfoTitle');
        if (!title) { return ''; }
        var app = '';
        try { app = ObjC.unwrap(MR.localNowPlayingPlayerPath.client.displayName) || ''; } catch (e) {}
        var elapsed = NaN;
        try { elapsed = Number(item.metadata.calculatedPlaybackPosition); } catch (e) {}
        if (isNaN(elapsed)) { elapsed = Number(val(info, 'kMRMediaRemoteNowPlayingInfoElapsedTime')) || 0; }
        return JSON.stringify({
          title: String(title),
          artist: String(val(info, 'kMRMediaRemoteNowPlayingInfoArtist') || ''),
          album: String(val(info, 'kMRMediaRemoteNowPlayingInfoAlbum') || ''),
          duration: Number(val(info, 'kMRMediaRemoteNowPlayingInfoDuration')) || 0,
          elapsed: elapsed,
          rate: Number(val(info, 'kMRMediaRemoteNowPlayingInfoPlaybackRate')) || 0,
          app: String(app)
        });
      } catch (e) { return 'ERR:' + e; }
    }
    """

    private nonisolated static let currentPlayerJXA = """
    function run() {
      try {
        $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework/').load;
        var MR = $.NSClassFromString('MRNowPlayingRequest');
        var commands = '?';
        try {
          var list = MR.localSupportedCommands, on = [];
          for (var i = 0; i < list.count; i++) {
            var c = list.objectAtIndex(i);
            if (c.isEnabled) { on.push(Number(c.command)); }
          }
          commands = on.join(',');
        } catch (e) {}
        return Number(MR.localNowPlayingPlayerPath.client.processIdentifier) + '|' + (MR.localIsPlaying ? 'true' : 'false') + '|' + commands;
      } catch (e) { return ''; }
    }
    """

    private nonisolated static func commandJXA(_ command: Int) -> String {
        """
        function run() {
          $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework/').load;
          var c = $.NSClassFromString('MRNowPlayingController').localRouteController;
          c.sendCommandOptionsCompletion(\(command), $.NSDictionary.alloc.init, null);
        }
        """
    }

    /// Each player gets its own try block so a missing property (e.g. artwork) can't hide the track.
    private nonisolated static let directScript = """
    try
      if application "Spotify" is running then
        tell application "Spotify"
          if player state is playing or player state is paused then
            set s to player state as text
            set u to ""
            try
              set u to artwork url of current track
            end try
            return "spotify" & linefeed & s & linefeed & (name of current track) & linefeed & (artist of current track) & linefeed & (album of current track) & linefeed & ((duration of current track) as text) & linefeed & ((player position) as text) & linefeed & u
          end if
        end tell
      end if
    end try
    try
      if application "Music" is running then
        tell application "Music"
          if player state is playing or player state is paused then
            set s to player state as text
            return "music" & linefeed & s & linefeed & (name of current track) & linefeed & (artist of current track) & linefeed & (album of current track) & linefeed & ((duration of current track) as text) & linefeed & ((player position) as text)
          end if
        end tell
      end if
    end try
    return ""
    """
}
