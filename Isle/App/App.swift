import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = IsleModel()
    private var panel: NotchPanel?
    private var statusItem: NSStatusItem?
    private var perfItems: [PerfKind: NSStatusItem] = [:]
    private var popover: NSPopover?
    private var popoverKind: PerfKind?
    private var cancellables: Set<AnyCancellable> = []
    private var dragMonitor: Any?
    private var clickMonitor: Any?
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var lastInside = false
    private var insideBeforePress = false
    private var fileDragActive = false
    private var seenDragCount = NSPasteboard(name: .drag).changeCount

    private var menuBarStatsVisible: Bool {
        get { UserDefaults.standard.object(forKey: "isle.menubarStats") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "isle.menubarStats") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        HotkeyCenter.install { [weak self] in
            Task { @MainActor in self?.model.toggleOpen() }
        }
        model.onShowPerf = { [weak self] kind in self?.showPerf(kind) }
        makePanel()
        makeStatusItem()
        makePerfItems()
        startHoverTracking()
        model.start()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        model.stop()
    }

    // MARK: Panel

    private func makePanel() {
        let panel = NotchPanel(contentRect: model.layout.panelFrame())
        let host = HoverHostingView(rootView: rootView)
        host.onScroll = { [weak self] event in self?.model.handleScroll(event) ?? false }
        panel.contentView = host
        host.autoresizingMask = [.width, .height]
        // Typing in the terminal keeps the pill open; clicking away releases it.
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [self] in self.model.terminalFocused = false }
        }
        self.panel = panel
        applyFrame()
        panel.orderFrontRegardless()

        model.$mode
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyFrame() }
            .store(in: &cancellables)
        model.$layout
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyFrame() }
            .store(in: &cancellables)
    }

    private var rootView: some View {
        NotchRootView()
            .environmentObject(model)
            .environmentObject(model.media)
            .environmentObject(model.stats)
            .environmentObject(model.clipboard)
            .environmentObject(model.calendar)
            .environmentObject(model.countdown)
            .environmentObject(model.shell)
            .environmentObject(model.shelf)
    }

    private func applyFrame() {
        guard let panel else { return }
        // The panel itself never animates; only the SwiftUI shape inside it does.
        // While closed or peeking it ignores the mouse so the menu bar stays clickable.
        panel.setFrame(model.layout.panelFrame(), display: true)
        panel.ignoresMouseEvents = model.mode != .open
        panel.hasShadow = false
    }

    // MARK: Hover

    /// Mouse movement events drive hover changes, avoiding a periodic timer while the app is idle.
    private func startHoverTracking() {
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            Task { @MainActor in self?.pollMouse() }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            Task { @MainActor in self?.pollMouse() }
            return event
        }
        pollMouse()
        // File drags: a global monitor sees them while the pill is closed and ignoring the mouse.
        dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [self] in
                self.checkFileDrag()
                self.pollMouse()
            }
        }
        // A click anywhere else on screen closes the pill (and releases the terminal).
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [self] in self.model.dismissFromOutsideClick() }
        }
    }

    private func checkFileDrag() {
        let board = NSPasteboard(name: .drag)
        guard board.changeCount != seenDragCount else { return }
        seenDragCount = board.changeCount
        fileDragActive = board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    private func hit(_ rect: NSRect, _ point: NSPoint, pad: CGFloat = 0) -> Bool {
        // NSRect.contains excludes maxY, which is exactly where the pointer sits at the screen top.
        point.x >= rect.minX - pad && point.x <= rect.maxX + pad
            && point.y >= rect.minY - pad && point.y <= rect.maxY + 1 + pad
    }

    private func pollMouse() {
        let mouse = NSEvent.mouseLocation
        let pressed = NSEvent.pressedMouseButtons != 0
        if fileDragActive, !pressed { fileDragActive = false }

        var inside: Bool
        if model.mode == .open {
            var rect = model.frame(for: .open)
            // Right after a resize, keep the larger area so the pill can't collapse under the pointer.
            if Date().timeIntervalSince(model.tabChangedAt) < 0.6 {
                rect = rect.union(model.layout.openFrame(size: NotchLayout.maxSize))
            }
            inside = hit(rect, mouse, pad: 2)
        } else {
            let notch = model.layout.notch
            // Real notch only: the pointer must be behind it, not merely near it.
            inside = hit(notch.insetBy(dx: 3, dy: 0), mouse)
            if fileDragActive, hit(notch.insetBy(dx: -90, dy: -50), mouse) {
                inside = true
                model.presentForDrop()
            }
        }
        if pressed {
            // Dragging the timer ruler (or a scroll bar) past the edge must not collapse the pill.
            if insideBeforePress, !fileDragActive { inside = true }
        } else {
            insideBeforePress = inside
        }
        guard inside != lastInside else { return }
        lastInside = inside
        model.pointer(inside: inside)
    }

    @objc private func screenChanged() {
        model.refreshLayout()
    }

    // MARK: Menu bar

    private func makeStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(named: "IsleMenuBar")
        item.button?.image?.isTemplate = true
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    /// CPU / GPU / Memory / Network icons. Click one for the extended overview popover.
    private func makePerfItems() {
        for kind in PerfKind.allCases.reversed() {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.image = NSImage(systemSymbolName: kind.symbol, accessibilityDescription: kind.title)
            item.button?.image?.isTemplate = true
            item.button?.toolTip = kind.title
            item.button?.identifier = NSUserInterfaceItemIdentifier(kind.rawValue)
            item.button?.target = self
            item.button?.action = #selector(perfClicked(_:))
            item.isVisible = menuBarStatsVisible
            perfItems[kind] = item
        }
    }

    @objc private func perfClicked(_ sender: NSStatusBarButton) {
        guard let raw = sender.identifier?.rawValue, let kind = PerfKind(rawValue: raw) else { return }
        showPerf(kind)
    }

    func showPerf(_ kind: PerfKind) {
        guard let button = perfItems[kind]?.button else { return }
        if let popover, popover.isShown {
            let same = popoverKind == kind
            popover.performClose(nil)
            if same { return }
        }
        let controller = NSHostingController(rootView: PerfPopoverView(kind: kind, details: model.perf, close: { [weak self] in
            self?.popover?.performClose(nil)
        }))
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.contentSize = NSSize(width: 320, height: 430)
        pop.contentViewController = controller
        pop.delegate = self
        model.perf.start()
        pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover = pop
        popoverKind = kind
    }
}

extension AppDelegate: NSPopoverDelegate {
    func popoverDidClose(_ notification: Notification) {
        // Closing is animated: when another popover already replaced this one, keep sampling for it.
        guard let closed = notification.object as? NSPopover, closed === popover else { return }
        popover = nil
        if model.statsDetail == nil, !model.statsPopoverOpen { model.perf.stop() }
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let open = NSMenuItem(title: model.mode == .open ? "Hide Isle" : "Open Isle", action: #selector(toggle), keyEquivalent: "")
        open.target = self
        menu.addItem(open)

        let pin = NSMenuItem(title: "Pin Open", action: #selector(togglePin), keyEquivalent: "")
        pin.target = self
        pin.state = model.pinned ? .on : .off
        menu.addItem(pin)

        menu.addItem(.separator())
        let stats = NSMenuItem(title: "Menu Bar Stats", action: #selector(toggleMenuBarStats), keyEquivalent: "")
        stats.target = self
        stats.state = menuBarStatsVisible ? .on : .off
        menu.addItem(stats)
        let sounds = NSMenuItem(title: "Sounds", action: #selector(toggleSounds), keyEquivalent: "")
        sounds.target = self
        sounds.state = Sound.enabled ? .on : .off
        menu.addItem(sounds)
        let haptics = NSMenuItem(title: "Haptics", action: #selector(toggleHaptics), keyEquivalent: "")
        haptics.target = self
        haptics.state = Feedback.hapticsEnabled ? .on : .off
        menu.addItem(haptics)
        let clock = NSMenuItem(title: "Mirror Timer to Clock App", action: #selector(toggleClockSync), keyEquivalent: "")
        clock.target = self
        clock.state = ClockSync.enabled ? .on : .off
        menu.addItem(clock)
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = model.loginEnabled ? .on : .off
        menu.addItem(login)
        if !model.loginMessage.isEmpty {
            let note = NSMenuItem(title: model.loginMessage, action: nil, keyEquivalent: "")
            note.isEnabled = false
            menu.addItem(note)
        }

        menu.addItem(.separator())
        let hint = NSMenuItem(title: "⌃⌥I  Show or Hide", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        let quit = NSMenuItem(title: "Quit Isle", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func toggle() { model.toggleOpen() }
    @objc private func togglePin() { model.pinned.toggle() }
    @objc private func toggleLogin() { model.toggleLogin() }
    @objc private func toggleSounds() { Sound.enabled.toggle() }
    @objc private func toggleHaptics() { Feedback.hapticsEnabled.toggle() }
    @objc private func toggleClockSync() { ClockSync.enabled.toggle() }
    @objc private func toggleMenuBarStats() {
        menuBarStatsVisible.toggle()
        for item in perfItems.values { item.isVisible = menuBarStatsVisible }
    }
    @objc private func quit() { NSApp.terminate(nil) }
}

final class NotchPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovable = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class HoverHostingView<Content: View>: NSHostingView<Content> {
    /// Return true when the scroll was handled (timer ruler, tab swipe).
    var onScroll: ((NSEvent) -> Bool)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func scrollWheel(with event: NSEvent) {
        if onScroll?(event) == true { return }
        super.scrollWheel(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }
}

enum HotkeyCenter {
    static var handler: (() -> Void)?
    private static var hotKey: EventHotKeyRef?
    private static var installed = false

    static func install(_ handler: @escaping () -> Void) {
        self.handler = handler
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            HotkeyCenter.handler?()
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: FourCharCode(0x49534C45), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_I), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKey)
    }
}

@main
@MainActor
enum IsleMain {
    static let delegate = AppDelegate()

    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.run()
    }
}
