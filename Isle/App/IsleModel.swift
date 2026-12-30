import AppKit
import Combine
import Foundation
import ServiceManagement
import SwiftUI
import UserNotifications

/// One tick of a two-finger scroll, forwarded to the timer ruler.
struct ScrollTick {
    var dx: CGFloat
    var precise: Bool
    var phase: NSEvent.Phase
    var momentum: NSEvent.Phase
}

@MainActor
final class IsleModel: ObservableObject {
    @Published var mode: IslandMode = .closed
    @Published var tab: IslandTab = .media
    @Published var pinned = false {
        didSet { UserDefaults.standard.set(pinned, forKey: "isle.pinned") }
    }
    @Published var terminalFocused = false
    @Published var layout = NotchLayout.current()
    @Published var loginEnabled = false
    @Published var loginMessage = ""

    let media = MediaStore()
    let stats = SystemStats()
    let clipboard = ClipboardStore()
    let calendar = CalendarStore()
    let countdown = CountdownTimer()
    let shell = ShellSession()
    let shelf = ShelfStore()
    let timerScroll = PassthroughSubject<ScrollTick, Never>()
    let calendarScroll = PassthroughSubject<ScrollTick, Never>()
    let perf = PerfDetails()
    /// Detailed CPU / GPU / Memory / Network page shown inside the pill.
    @Published var statsDetail: PerfKind?
    private(set) var tabChangedAt = Date.distantPast
    private var lastOpenedAt = Date()

    /// Set by the app delegate; opens the menu-bar popover with extended stats.
    var onShowPerf: ((PerfKind) -> Void)?

    private(set) var hovered = false
    @Published private(set) var statsPopoverOpen = false
    private var openWork: DispatchWorkItem?
    private var collapseWork: DispatchWorkItem?
    private var dismissWork: DispatchWorkItem?
    private var timer: Timer?
    private var calendarTick = 0
    private var swipeAccum: CGFloat = 0
    private var swipeConsumed = false

    init() {
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: "isle.tab"), let saved = IslandTab(rawValue: raw) {
            tab = saved
        }
        pinned = defaults.bool(forKey: "isle.pinned")
        lastOpenedAt = defaults.object(forKey: "isle.lastOpenedAt") as? Date ?? Date()
    }

    /// Compact "live activity" state: music playing or a timer running.
    var wantsPeek: Bool { media.playing || countdown.running || countdown.finished }

    private var restingMode: IslandMode { wantsPeek ? .peek : .closed }

    /// Current size of the open pill.
    var currentOpenSize: NSSize {
        let switcherWidth = CGFloat(8 * 40 + 6 * 2) + layout.notch.width
        let minimumWidth = switcherWidth + 2 * (NotchShape.defaultShoulder + 4)
        let tabSize = tab.openSize
        let width = max(tabSize.width, minimumWidth)
        if tab == .stats, statsDetail != nil {
            return NSSize(width: max(550, minimumWidth), height: 404)
        }
        return NSSize(width: width, height: tabSize.height)
    }

    func openStatsDetail(_ kind: PerfKind) {
        statsDetail = kind
        perf.start()
    }

    func closeStatsDetail() {
        guard statsDetail != nil else { return }
        statsDetail = nil
        perf.stop()
    }

    func setStatsPopoverOpen(_ isOpen: Bool) {
        guard statsPopoverOpen != isOpen else { return }
        statsPopoverOpen = isOpen
        if isOpen {
            collapseWork?.cancel()
            collapseWork = nil
            dismissWork?.cancel()
            dismissWork = nil
        } else if !hovered, mode == .open {
            scheduleCollapse()
        }
    }

    /// A click anywhere outside the pill: release the terminal and close.
    func dismissFromOutsideClick() {
        terminalFocused = false
        guard mode == .open, !pinned else { return }
        hovered = false
        mode = restingMode
    }

    func start() {
        countdown.onFinished = { [weak self] in
            self?.present(.timer)
        }
        // Notifications only work inside an .app bundle.
        if Bundle.main.bundleURL.pathExtension == "app" {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        refreshLogin()
        media.start()
        calendar.request()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [self] in self.tick() }
        }
        // Start tucked away like a real island; hover the notch to open.
        mode = restingMode
    }

    func tick() {
        clipboard.poll()
        countdown.tick()
        media.refresh()
        if mode == .open, tab == .stats {
            stats.sample()
        }
        calendarTick += 1
        if mode == .open, tab == .calendar, calendar.granted, calendarTick % 30 == 0 {
            calendar.reload()
        }
        if mode != .open, statsDetail != nil { closeStatsDetail() }
        if mode != .open {
            let next = restingMode
            if next != mode, !hovered { mode = next }
        }
    }

    // MARK: Hover (driven only by the app delegate's mouse polling)

    func pointer(inside: Bool) {
        if inside {
            hovered = true
            collapseWork?.cancel()
            collapseWork = nil
            dismissWork?.cancel()
            dismissWork = nil
            if tab == .timer { countdown.acknowledge() }
            guard mode != .open, openWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.openWork = nil
                if self.hovered {
                    self.prepareForReopen()
                    self.mode = .open
                    self.recordOpenTime()
                }
            }
            openWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
        } else {
            hovered = false
            openWork?.cancel()
            openWork = nil
            if mode == .open, collapseWork == nil { scheduleCollapse() }
        }
    }

    func present(_ tab: IslandTab) {
        if tab != self.tab { tabChangedAt = Date() }
        self.tab = tab
        UserDefaults.standard.set(tab.rawValue, forKey: "isle.tab")
        if tab == .calendar {
            calendar.request()
            if calendar.granted { calendar.reload() }
        }
        mode = .open
        recordOpenTime()
        scheduleDismiss()
    }

    func toggleOpen() {
        if mode == .open, !pinned {
            mode = restingMode
        } else {
            let shouldReturnToMedia = media.playing || Date().timeIntervalSince(lastOpenedAt) >= 5 * 60
            present(shouldReturnToMedia ? .media : tab)
        }
    }

    private func prepareForReopen() {
        let shouldReturnToMedia = media.playing || Date().timeIntervalSince(lastOpenedAt) >= 5 * 60
        if shouldReturnToMedia, tab != .media {
            select(.media)
        }
    }

    private func recordOpenTime() {
        lastOpenedAt = Date()
        UserDefaults.standard.set(lastOpenedAt, forKey: "isle.lastOpenedAt")
    }

    func select(_ tab: IslandTab) {
        if tab != self.tab {
            Feedback.tick()
            tabChangedAt = Date()
            if self.tab == .stats { closeStatsDetail() }
        }
        self.tab = tab
        UserDefaults.standard.set(tab.rawValue, forKey: "isle.tab")
        if tab == .calendar {
            calendar.request()
            if calendar.granted { calendar.reload() }
        }
        if tab == .timer { countdown.acknowledge() }
    }

    /// File drag heading for the notch: open straight onto AirDrop.
    func presentForDrop() {
        guard tab != .airdrop || mode != .open else { return }
        select(.airdrop)
        hovered = true
        collapseWork?.cancel()
        collapseWork = nil
        mode = .open
        recordOpenTime()
    }

    // MARK: Two-finger scrolling

    /// Returns true if the scroll was used. The timer tab turns horizontal scrolling into
    /// the ruler; every other tab swipes between tabs.
    func handleScroll(_ event: NSEvent) -> Bool {
        guard mode == .open else { return false }
        let precise = event.hasPreciseScrollingDeltas
        var dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY

        if tab == .timer || tab == .calendar {
            if !precise, dx == 0 { dx = dy }
            if precise, abs(dy) > abs(dx) { return false }
            let tick = ScrollTick(dx: dx, precise: precise, phase: event.phase, momentum: event.momentumPhase)
            if tab == .timer { timerScroll.send(tick) } else { calendarScroll.send(tick) }
            return true
        }

        guard precise else { return false }
        if event.phase.contains(.began) {
            swipeAccum = 0
            swipeConsumed = false
        }
        if !event.momentumPhase.isEmpty {
            if event.momentumPhase.contains(.ended) {
                swipeAccum = 0
                swipeConsumed = false
            }
            return true
        }
        guard abs(dx) >= abs(dy) else { return false }
        swipeAccum += dx
        if !swipeConsumed, abs(swipeAccum) > 80 {
            swipeConsumed = true
            let all = IslandTab.allCases
            if let index = all.firstIndex(of: tab) {
                // Swiping left moves forward, like turning a page.
                let target = swipeAccum < 0 ? index + 1 : index - 1
                if all.indices.contains(target) { select(all[target]) }
            }
        }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            swipeAccum = 0
            swipeConsumed = false
        }
        return true
    }

    // MARK: Layout

    func refreshLayout() {
        layout = NotchLayout.current()
    }

    func frame(for mode: IslandMode) -> NSRect {
        if mode == .open { return layout.openFrame(size: currentOpenSize) }
        return layout.frame(for: mode)
    }

    func showPerf(_ kind: PerfKind) {
        onShowPerf?(kind)
    }

    func stop() {
        timer?.invalidate()
        shell.stop()
    }

    // MARK: Collapse / dismiss

    private func scheduleCollapse() {
        collapseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.collapseWork = nil
            guard !self.hovered, !self.pinned, !self.terminalFocused, !self.statsPopoverOpen else { return }
            self.mode = self.restingMode
        }
        collapseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: work)
    }

    private func scheduleDismiss() {
        dismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.dismissWork = nil
            guard !self.hovered, !self.pinned, !self.terminalFocused else { return }
            if self.tab == .timer { self.countdown.acknowledge() }
            self.mode = self.restingMode
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    // MARK: Login item

    func refreshLogin() {
        loginEnabled = SMAppService.mainApp.status == .enabled
    }

    func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
            loginMessage = ""
        } catch {
            loginMessage = error.localizedDescription
        }
        refreshLogin()
    }
}
