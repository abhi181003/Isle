import AppKit
import Combine
import EventKit
import Foundation
import IOKit.ps
import SystemConfiguration
import UserNotifications

// MARK: - System stats

@MainActor
final class SystemStats: ObservableObject {
    @Published var cpu: Double = 0
    @Published var memoryUsed: Double = 0
    @Published var memoryTotal: Double = Double(ProcessInfo.processInfo.physicalMemory)
    @Published var batteryPercent: Double?
    @Published var batteryCharging = false
    @Published var onBattery = false
    @Published var diskFree: Double = 0
    @Published var diskTotal: Double = 0
    @Published var download: Double = 0
    @Published var upload: Double = 0
    @Published var gpu: Double = 0

    private var previousCPU: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?
    // ifi_ibytes / ifi_obytes are 32-bit on macOS, so track them per interface and
    // diff with wrapping arithmetic. That keeps a counter rollover from spiking the rate.
    private var previousNet: [String: (rx: UInt32, tx: UInt32)] = [:]
    private var previousNetDate: Date?

    func sample() {
        sampleCPU()
        sampleMemory()
        sampleBattery()
        sampleDisk()
        sampleNetwork()
        gpu = GPUReader.read().device
    }

    private func sampleCPU() {
        var load = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return }
        let current = (load.cpu_ticks.0, load.cpu_ticks.1, load.cpu_ticks.2, load.cpu_ticks.3)
        if let previous = previousCPU {
            let user = current.0 &- previous.user
            let system = current.1 &- previous.system
            let idle = current.2 &- previous.idle
            let nice = current.3 &- previous.nice
            let total = Double(user) + Double(system) + Double(idle) + Double(nice)
            if total > 0 {
                cpu = (Double(user) + Double(system) + Double(nice)) / total
            }
        }
        previousCPU = current
    }

    private func sampleMemory() {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return }
        let page = Double(sysconf(_SC_PAGESIZE))
        // Matches Activity Monitor's "Memory Used": app memory + wired + compressed.
        let internalPages = UInt64(stats.internal_page_count)
        let purgeable = UInt64(stats.purgeable_count)
        let app = internalPages > purgeable ? internalPages - purgeable : 0
        let pages = app + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
        memoryUsed = Double(pages) * page
        memoryTotal = Double(ProcessInfo.processInfo.physicalMemory)
    }

    private func sampleBattery() {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef]
        else { return }
        for source in list {
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any]
            else { continue }
            let current = (description[kIOPSCurrentCapacityKey] as? NSNumber)?.doubleValue ?? 0
            let max = (description[kIOPSMaxCapacityKey] as? NSNumber)?.doubleValue ?? 100
            batteryPercent = max > 0 ? current / max : current / 100
            batteryCharging = (description[kIOPSIsChargingKey] as? NSNumber)?.boolValue ?? false
            let state = description[kIOPSPowerSourceStateKey] as? String
            onBattery = state == kIOPSBatteryPowerValue
            return
        }
    }

    private func sampleDisk() {
        let url = URL(fileURLWithPath: "/")
        guard let values = try? url.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey
        ]) else { return }
        diskFree = Double(values.volumeAvailableCapacityForImportantUsage ?? 0)
        diskTotal = Double(values.volumeTotalCapacity ?? 0)
    }

    private func sampleNetwork() {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return }
        defer { freeifaddrs(pointer) }

        var current: [String: (rx: UInt32, tx: UInt32)] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            // Only AF_LINK entries carry if_data.
            guard let address = item.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_LINK),
                  let data = item.pointee.ifa_data
            else { continue }
            let flags = Int32(item.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            // Physical Wi-Fi / Ethernet only: skips utun (VPN double counting), awdl, bridge.
            let name = String(cString: item.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }
            let network = data.assumingMemoryBound(to: if_data.self).pointee
            current[name] = (network.ifi_ibytes, network.ifi_obytes)
        }

        let now = Date()
        if let date = previousNetDate {
            let dt = now.timeIntervalSince(date)
            if dt > 0 {
                var rx: UInt64 = 0
                var tx: UInt64 = 0
                for (name, value) in current {
                    guard let previous = previousNet[name] else { continue }
                    rx += UInt64(value.rx &- previous.rx)
                    tx += UInt64(value.tx &- previous.tx)
                }
                download = Double(rx) / dt
                upload = Double(tx) / dt
            }
        }
        previousNet = current
        previousNetDate = now
    }
}

// MARK: - Clipboard

struct ClipItem: Identifiable, Equatable {
    enum Kind: Equatable {
        case text(String)
        case image(Data)
        case file(URL)
    }

    let id = UUID()
    let date = Date()
    let kind: Kind
    let thumbnail: NSImage?

    init(kind: Kind) {
        self.kind = kind
        if case .image(let data) = kind {
            thumbnail = NSImage(data: data)
        } else {
            thumbnail = nil
        }
    }

    static func == (lhs: ClipItem, rhs: ClipItem) -> Bool { lhs.id == rhs.id }

    var title: String {
        switch kind {
        case .text(let text):
            let line = text.replacingOccurrences(of: "\n", with: " ")
            return line.isEmpty ? "Empty text" : line
        case .image:
            return "Image"
        case .file(let url):
            return url.lastPathComponent
        }
    }

    var isImage: Bool {
        if case .image = kind { return true }
        return false
    }
}

@MainActor
final class ClipboardStore: ObservableObject {
    @Published var items: [ClipItem] = []
    @Published var copiedID: UUID?
    private var lastChange = NSPasteboard.general.changeCount

    private static let maxItems = 30
    private static let maxImages = 8
    private static let maxImageBytes = 10_000_000
    /// Types password managers and other apps use to mark clipboard data as private.
    private static let ignoredTypes: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword"
    ]

    func poll() {
        let pasteboard = NSPasteboard.general
        let change = pasteboard.changeCount
        guard change != lastChange else { return }
        lastChange = change
        guard let item = read(pasteboard) else { return }
        if case .text(let text) = item.kind,
           case .text(let previous) = items.first?.kind,
           text == previous {
            return
        }
        items.insert(item, at: 0)
        if items.count > Self.maxItems { items.removeLast(items.count - Self.maxItems) }
        trimImages()
    }

    func copy(_ item: ClipItem) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        switch item.kind {
        case .text(let text):
            pasteboard.setString(text, forType: .string)
        case .image(let data):
            if let image = NSImage(data: data) {
                pasteboard.writeObjects([image])
            }
        case .file(let url):
            pasteboard.writeObjects([url as NSURL])
        }
        lastChange = pasteboard.changeCount
        Feedback.select()
        copiedID = item.id
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            if self.copiedID == item.id { self.copiedID = nil }
        }
    }

    func clear() {
        items.removeAll()
    }

    private func trimImages() {
        var seen = 0
        items.removeAll { item in
            guard item.isImage else { return false }
            seen += 1
            return seen > Self.maxImages
        }
    }

    private func read(_ pasteboard: NSPasteboard) -> ClipItem? {
        let types = pasteboard.types ?? []
        if types.contains(where: { Self.ignoredTypes.contains($0.rawValue) }) { return nil }
        if types.contains(.fileURL),
           let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
           let url = urls.first {
            return ClipItem(kind: .file(url))
        }
        if let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return ClipItem(kind: .text(String(text.prefix(20_000))))
        }
        if let image = NSImage(pasteboard: pasteboard),
           let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]),
           png.count <= Self.maxImageBytes {
            return ClipItem(kind: .image(png))
        }
        return nil
    }
}

// MARK: - Calendar

enum EntryKind {
    case event
    case reminder
}

struct CalendarEntry: Identifiable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let allDay: Bool
    let location: String
    let color: NSColor
    var kind: EntryKind = .event
    var completed = false
    var identifier = ""
}

@MainActor
final class CalendarStore: ObservableObject {
    @Published var events: [CalendarEntry] = []
    @Published var access = ""
    @Published var granted = false
    @Published var denied = false
    @Published var remindersGranted = false
    @Published var calendarCount = 0
    /// Selected day in the calendar strip.
    @Published var selectedDate = Calendar.current.startOfDay(for: Date())
    private let store = EKEventStore()
    private var requested = false
    private var eventItems: [CalendarEntry] = []
    private var reminderItems: [CalendarEntry] = []

    init() {
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [self] in self.reload() }
        }
        refreshStatus()
    }

    /// Picks up permission that was already granted (or refused) on an earlier launch.
    func refreshStatus() {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            if !granted { markGranted() }
        case .denied, .restricted, .writeOnly:
            markDenied(nil)
        default:
            break
        }
        if EKEventStore.authorizationStatus(for: .reminder) == .fullAccess, !remindersGranted {
            remindersGranted = true
            reload()
        }
    }

    func request() {
        refreshStatus()
        guard !granted, !denied, !requested else { return }
        requested = true
        store.requestFullAccessToEvents { [weak self] ok, error in
            guard let self else { return }
            Task { @MainActor [self] in
                self.requested = false
                if ok {
                    self.markGranted()
                } else {
                    self.markDenied(error?.localizedDescription)
                }
            }
        }
    }

    /// Reminders need their own permission. If it was refused, send the user to Settings.
    func requestReminders(openSettingsIfDenied: Bool = false) {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess:
            remindersGranted = true
            reload()
        case .notDetermined:
            store.requestFullAccessToReminders { [weak self] ok, _ in
                guard let self else { return }
                Task { @MainActor [self] in
                    self.remindersGranted = ok
                    self.reload()
                }
            }
        default:
            remindersGranted = false
            if openSettingsIfDenied { openPrivacySettings(reminders: true) }
        }
    }

    func openPrivacySettings(reminders: Bool = false) {
        let pane = reminders ? "Privacy_Reminders" : "Privacy_Calendars"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func markGranted() {
        granted = true
        denied = false
        access = ""
        // A store created before permission was granted can return nothing until it is reset.
        store.reset()
        reload()
        requestReminders()
    }

    private func markDenied(_ message: String?) {
        granted = false
        denied = true
        access = message ?? "Calendar access is off for Isle. Turn it on in System Settings → Privacy & Security → Calendars."
    }

    /// Fifteen days back to forty-six ahead, matching the date scrubber.
    func reload() {
        guard granted else { return }
        calendarCount = store.calendars(for: .event).count
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let start = calendar.date(byAdding: .day, value: -15, to: today) ?? today
        let end = calendar.date(byAdding: .day, value: 46, to: today) ?? today
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        eventItems = store.events(matching: predicate)
            .sorted { $0.startDate < $1.startDate }
            .prefix(500)
            .map { event in
                CalendarEntry(
                    id: (event.eventIdentifier ?? UUID().uuidString) + "\(event.startDate.timeIntervalSince1970)",
                    title: event.title ?? "Untitled",
                    start: event.startDate,
                    end: event.endDate,
                    allDay: event.isAllDay,
                    location: event.location ?? "",
                    color: event.calendar.color ?? .white,
                    kind: .event,
                    identifier: event.eventIdentifier ?? ""
                )
            }
        merge()
        guard remindersGranted else { return }
        // Incomplete reminders due by the end of the range (older ones show as overdue today).
        let reminderPredicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: end, calendars: nil)
        store.fetchReminders(matching: reminderPredicate) { [weak self] reminders in
            let items = (reminders ?? []).compactMap { CalendarStore.entry(from: $0) }
            guard let self else { return }
            Task { @MainActor [self] in
                self.reminderItems = items
                self.merge()
            }
        }
    }

    private nonisolated static func entry(from reminder: EKReminder) -> CalendarEntry? {
        guard let components = reminder.dueDateComponents, let date = Calendar.current.date(from: components) else { return nil }
        return CalendarEntry(
            id: "reminder-" + reminder.calendarItemIdentifier,
            title: reminder.title ?? "Reminder",
            start: date,
            end: date,
            allDay: components.hour == nil,
            location: "",
            color: reminder.calendar?.color ?? NSColor.systemOrange,
            kind: .reminder,
            completed: reminder.isCompleted,
            identifier: reminder.calendarItemIdentifier
        )
    }

    private func merge() {
        events = (eventItems + reminderItems).sorted { $0.start < $1.start }
    }

    func events(on day: Date) -> [CalendarEntry] {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: day)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start
        let today = calendar.startOfDay(for: Date())
        return events.filter { entry in
            switch entry.kind {
            case .event:
                return entry.start < end && entry.end > start
            case .reminder:
                if entry.start >= start && entry.start < end { return true }
                // Overdue, unfinished reminders stay on today's list.
                return start == today && entry.start < today && !entry.completed
            }
        }
    }
}

// MARK: - Opening Apple's apps

enum AppleApps {
    /// Opens Calendar on the given day.
    static func openCalendar(on date: Date) {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        let script = """
        tell application "Calendar"
          activate
          set d to current date
          set day of d to 1
          set year of d to \(parts.year ?? 2026)
          set month of d to \(parts.month ?? 1)
          set day of d to \(parts.day ?? 1)
          set time of d to 0
          switch view to day view
          view calendar at d
        end tell
        """
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            var ok = false
            if (try? process.run()) != nil {
                process.waitUntilExit()
                ok = process.terminationStatus == 0
            }
            // If scripting is not allowed, at least open the app.
            if !ok { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Calendar.app")) }
        }
    }

    /// Opens Reminders, on the specific reminder when its identifier is known.
    static func openReminders(_ identifier: String?) {
        if let identifier, !identifier.isEmpty,
           let url = URL(string: "x-apple-reminderkit://REMCDReminder/\(identifier)"),
           NSWorkspace.shared.open(url) {
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Reminders.app"))
    }
}

// MARK: - Clock timer mirroring

/// Apple gives no API to read or control Clock timers. The one supported way in is Shortcuts:
/// create a shortcut named "Isle Timer" that runs "Start Timer" with its input as minutes.
enum ClockSync {
    static let shortcutName = "Isle Timer"

    @MainActor static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "isle.clockSync") }
        set { UserDefaults.standard.set(newValue, forKey: "isle.clockSync") }
    }

    /// Returns an error message, or nil on success.
    nonisolated static func run(minutes: Int) -> String? {
        let file = NSTemporaryDirectory() + "isle-timer-minutes.txt"
        try? "\(minutes)".write(toFile: file, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        process.arguments = ["run", shortcutName, "-i", file]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        do { try process.run() } catch { return error.localizedDescription }
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return nil }
        let text = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let line = text.split(separator: "\n").first.map(String.init) ?? ""
        return line.isEmpty ? "Shortcut \"\(shortcutName)\" failed." : line
    }
}

// MARK: - AirDrop shelf

/// Files staged for AirDrop. Dropping onto the pill adds them and opens the AirDrop picker.
@MainActor
final class ShelfStore: ObservableObject {
    @Published var items: [URL] = []
    @Published var status = "Drop files here to AirDrop them."

    func add(_ urls: [URL]) {
        for url in urls where !items.contains(url) { items.append(url) }
    }

    func remove(_ url: URL) {
        items.removeAll { $0 == url }
    }

    func clear() {
        items.removeAll()
        status = "Drop files here to AirDrop them."
    }

    func send() {
        status = AirDropClient.share(urls: items)
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.prompt = "Add"
        panel.message = "Choose files to stage for AirDrop."
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in self?.add(urls) }
        }
    }
}

// MARK: - Timer

@MainActor
final class CountdownTimer: ObservableObject {
    @Published var remaining: TimeInterval = 25 * 60
    @Published var duration: TimeInterval = 25 * 60
    @Published var running = false
    @Published var finished = false
    @Published var clockStatus = ""
    var onFinished: (() -> Void)?
    private var endDate: Date?

    /// Fraction of the time still left (1 = full, 0 = done).
    var fraction: Double { duration > 0 ? min(1, max(0, remaining / duration)) : 0 }

    /// Compact label for the peek: "24m" or "45s".
    var shortRemaining: String {
        let seconds = Int(remaining.rounded(.up))
        return seconds >= 60 ? "\((seconds + 59) / 60)m" : "\(seconds)s"
    }

    func setMinutes(_ minutes: Int) {
        let seconds = TimeInterval(max(1, minutes) * 60)
        duration = seconds
        remaining = seconds
        running = false
        finished = false
        endDate = nil
    }

    func toggle() {
        if running {
            remaining = max(0, endDate?.timeIntervalSinceNow ?? remaining)
            running = false
            endDate = nil
            return
        }
        if remaining <= 0 { remaining = duration }
        finished = false
        endDate = Date().addingTimeInterval(remaining)
        running = true
        mirrorToClock()
    }

    private func mirrorToClock() {
        guard ClockSync.enabled else { return }
        let minutes = max(1, Int((remaining / 60).rounded(.up)))
        clockStatus = "Sending to Clock…"
        Task { @MainActor [weak self] in
            let error = await Task.detached { ClockSync.run(minutes: minutes) }.value
            self?.clockStatus = error ?? "Started in Clock · pausing here won't stop it"
        }
    }

    func reset() {
        running = false
        finished = false
        endDate = nil
        remaining = duration
    }

    /// Clears the "Done" state once the user has seen it, so the peek stops showing a timer.
    func acknowledge() {
        guard finished else { return }
        finished = false
        remaining = duration
    }

    func tick() {
        guard running, let endDate else { return }
        let left = endDate.timeIntervalSinceNow
        if left <= 0 {
            remaining = 0
            running = false
            self.endDate = nil
            finished = true
            chime()
            onFinished?()
            return
        }
        remaining = left
    }

    private func chime() {
        Sound.glass.play(volume: 0.6)
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = "Timer done"
        content.body = "Your Isle timer finished."
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

// MARK: - Terminal

@MainActor
final class ShellSession: ObservableObject {
    @Published var output = ""
    @Published var command = ""
    @Published var cwd: String
    @Published var running = false
    private var history: [String] = []
    private var historyIndex: Int?
    private var draft = ""
    private var process: Process?
    private var pending = Data()
    private var previousCwd: String?
    private var stopRequested = false
    private var environmentTask: Task<[String: String], Never>?
    private let home = NSHomeDirectory()

    // CSI sequences (colors, cursor moves) and OSC sequences (titles).
    private static let ansi = try! NSRegularExpression(
        pattern: "\u{1B}\\[[0-?]*[ -/]*[@-~]|\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)"
    )

    init() {
        cwd = NSHomeDirectory()
    }

    /// zsh-style prompt, e.g. `jane@MacBook ~ %`.
    var promptString: String {
        let name = cwd == home ? "~" : (cwd as NSString).lastPathComponent
        return "\(NSUserName())@\(Self.hostShort) \(name) %"
    }

    /// The name set in System Settings. `ProcessInfo.hostName` can return whatever the router
    /// calls this Mac, which on some networks is a hardware address.
    private static let hostShort = SCDynamicStoreCopyLocalHostName(nil) as String? ?? "mac"

    var prompt: String {
        let display = cwd.hasPrefix(home) ? "~" + cwd.dropFirst(home.count) : cwd
        return display
    }

    func submit() {
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !running else { return }
        history.append(line)
        historyIndex = nil
        draft = ""
        command = ""
        if line == "clear" || line == "cls" {
            clear()
            return
        }
        append("\(promptString) \(line)\n")
        launch(line)
    }

    /// Same as ⌃C in Terminal, then a hard kill if the command ignores it.
    func cancel() {
        guard running else { return }
        stopRequested = true
        guard let process else { return }
        Self.signalGroup(process, SIGINT)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if process.isRunning { Self.signalGroup(process, SIGKILL) }
        }
    }

    func clear() {
        output = ""
    }

    func historyUp() {
        guard !history.isEmpty else { return }
        if historyIndex == nil {
            draft = command
            historyIndex = history.count - 1
        } else if let index = historyIndex, index > 0 {
            historyIndex = index - 1
        }
        if let historyIndex { command = history[historyIndex] }
    }

    func historyDown() {
        guard let index = historyIndex else { return }
        if index + 1 >= history.count {
            historyIndex = nil
            command = draft
        } else {
            historyIndex = index + 1
            command = history[index + 1]
        }
    }

    /// Loads the login environment ahead of the first command so that one isn't slow.
    func prepare() {
        guard environmentTask == nil else { return }
        environmentTask = Task.detached { await Self.loadEnvironment() }
    }

    /// Apps opened from Finder get a bare PATH, so tools set up in ~/.zprofile or ~/.zshrc
    /// (nvm, pyenv, ...) are missing. Ask a login shell once and reuse its environment.
    private nonisolated static func loadEnvironment() async -> [String: String] {
        let file = NSTemporaryDirectory() + "isle-env-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: file) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-l", "-i", "-c", "umask 077; /usr/bin/env -0 > \"$1\"", "zsh", file]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            process.terminationHandler = { _ in done.resume() }
            do {
                try process.run()
                // A startup file that hangs must not block the terminal forever.
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                    if process.isRunning { signalGroup(process, SIGKILL) }
                }
            } catch {
                process.terminationHandler = nil
                done.resume()
            }
        }
        var environment = ProcessInfo.processInfo.environment
        if let data = FileManager.default.contents(atPath: file) {
            for entry in data.split(separator: 0) {
                let parts = String(decoding: entry, as: UTF8.self).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if parts.count == 2 { environment[String(parts[0])] = String(parts[1]) }
            }
        }
        for key in ["OLDPWD", "SHLVL", "_"] { environment[key] = nil }
        let home = NSHomeDirectory()
        let path = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        if !path.contains("/opt/homebrew/bin") {
            environment["PATH"] = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:\(home)/.local/bin:" + path
        }
        environment["HOME"] = home
        // The output view is plain text, so ask tools not to emit colors or cursor codes.
        environment["TERM"] = "dumb"
        environment["NO_COLOR"] = "1"
        environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
        return environment
    }

    private func launch(_ line: String) {
        running = true
        stopRequested = false
        prepare()
        Task { @MainActor in
            let environment = await environmentTask?.value ?? [:]
            if stopRequested {
                running = false
            } else {
                start(line, environment: environment)
            }
        }
    }

    private func start(_ line: String, environment: [String: String]) {
        var isDirectory: ObjCBool = false
        if !FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory) || !isDirectory.boolValue {
            append("\(cwd) no longer exists, using ~ instead.\n")
            cwd = home
        }
        // zsh reports the folder it ended up in, so every form of cd works
        // (cd a && b, quotes, $VARS, cd -, pushd) and the prompt always matches.
        let folderFile = NSTemporaryDirectory() + "isle-cwd-" + UUID().uuidString
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [
            "-f", "-c",
            "if [[ -n $ISLE_OLDPWD ]]; then builtin cd -q -- \"$ISLE_OLDPWD\" && builtin cd -q -- \"$ISLE_CWD\"; fi 2>/dev/null; trap 'print -rN -- \"$PWD\" \"$OLDPWD\" > \"$ISLE_CWD_FILE\"' EXIT; " + line
        ]
        process.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        var environment = environment
        environment["PWD"] = cwd
        // Visiting the previous folder first is what makes `cd -` work in a fresh shell.
        environment["ISLE_CWD"] = cwd
        environment["ISLE_OLDPWD"] = previousCwd
        environment["ISLE_CWD_FILE"] = folderFile
        process.environment = environment
        // No stdin: ssh, sudo, cat etc. fail fast instead of hanging forever.
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pending = Data()
        let buffer = OutputBuffer()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil // EOF
                buffer.finish()
                return
            }
            // One UI update per 0.1 s at most, however fast the command prints.
            guard buffer.add(data) else { return }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 100_000_000)
                self?.ingest(buffer.take())
            }
        }
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                // Let the last output land. A background child can hold the pipe open, so don't wait long.
                for _ in 0..<30 where !buffer.finished {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                pipe.fileHandleForReading.readabilityHandler = nil
                self?.finish(buffer, folderFile: folderFile)
            }
        }
        do {
            try process.run()
            self.process = process
        } catch {
            append("\(error.localizedDescription)\n")
            running = false
        }
    }

    private func finish(_ buffer: OutputBuffer, folderFile: String) {
        ingest(buffer.take())
        flushPending()
        if !output.isEmpty, !output.hasSuffix("\n") { append("\n") }
        if let data = FileManager.default.contents(atPath: folderFile) {
            let folders = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            if folders.count == 2 {
                cwd = folders[0]
                previousCwd = folders[1]
            }
            try? FileManager.default.removeItem(atPath: folderFile)
        }
        process = nil
        running = false
    }

    /// Each command leads its own process group; signal all of it so children stop too.
    private nonisolated static func signalGroup(_ process: Process, _ signal: Int32) {
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        if kill(-pid, signal) != 0 { kill(pid, signal) }
    }

    /// Decodes the longest valid UTF-8 prefix so multi-byte characters split across
    /// reads are not mangled.
    private func ingest(_ data: Data) {
        pending.append(data)
        var cut = pending.count
        while cut > 0, cut > pending.count - 4 {
            if let text = String(data: pending.prefix(cut), encoding: .utf8) {
                append(Self.clean(text))
                pending.removeFirst(cut)
                return
            }
            cut -= 1
        }
        if pending.count >= 4 {
            flushPending()
        }
    }

    private func flushPending() {
        guard !pending.isEmpty else { return }
        append(Self.clean(String(decoding: pending, as: UTF8.self)))
        pending.removeAll()
    }

    private static func clean(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        let stripped = ansi.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        return stripped.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    private func append(_ text: String) {
        output.append(text)
        if output.count > 16_000 {
            output = String(output.suffix(12_000))
        }
    }

    func stop() {
        stopRequested = true
        if let process, process.isRunning { Self.signalGroup(process, SIGTERM) }
    }
}

/// Collects command output off the main thread. Keeps only the tail when a command prints
/// faster than it can be shown; the view is limited to the last few thousand characters anyway.
private final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var scheduled = false
    private var ended = false

    var finished: Bool { lock.withLock { ended } }

    func finish() { lock.withLock { ended = true } }

    /// Returns true when the caller should schedule a `take()`.
    func add(_ chunk: Data) -> Bool {
        lock.withLock {
            data.append(chunk)
            if data.count > 131_072 { data = Data(data.suffix(65_536)) }
            defer { scheduled = true }
            return !scheduled
        }
    }

    func take() -> Data {
        lock.withLock {
            defer { data = Data() }
            scheduled = false
            return data
        }
    }
}

// MARK: - AirDrop

enum AirDropClient {
    static func share(urls: [URL]) -> String {
        guard !urls.isEmpty else { return "Choose a file first." }
        guard let service = NSSharingService(named: .sendViaAirDrop) else {
            return "AirDrop is unavailable on this Mac."
        }
        guard service.canPerform(withItems: urls) else {
            return "AirDrop can't send that. Turn on AirDrop in Control Center, then try again."
        }
        NSApp.activate(ignoringOtherApps: true)
        service.perform(withItems: urls)
        return "AirDrop opened for \(urls.count) item\(urls.count == 1 ? "" : "s")."
    }

    static func openSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.AirDrop-Handoff-Settings.extension",
            "x-apple.systempreferences:com.apple.Sharing-Settings.extension"
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
    }

    static func chooseAndShare(completion: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.prompt = "AirDrop"
        panel.message = "Choose files to send with AirDrop."
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            DispatchQueue.main.async {
                guard response == .OK else { return }
                completion(share(urls: panel.urls))
            }
        }
    }
}

// MARK: - Formatting

enum Formatters {
    static func clock(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%d:%02d", minutes, seconds)
    }

    static func bytes(_ value: Double) -> String {
        let gb = value / 1_073_741_824
        if gb >= 10 { return String(format: "%.0f GB", gb) }
        return String(format: "%.1f GB", gb)
    }

    static func rate(_ value: Double) -> String {
        if value >= 1_048_576 { return String(format: "%.1f MB/s", value / 1_048_576) }
        if value >= 1024 { return String(format: "%.0f KB/s", value / 1024) }
        return "0 KB/s"
    }

    static func percent(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }
}
