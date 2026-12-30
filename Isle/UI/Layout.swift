import AppKit

struct NotchLayout {
    var screenFrame: NSRect
    var notch: NSRect

    /// Largest open size across all tabs. The panel is this big; the visible pill is smaller.
    static let maxSize = NSSize(width: 640, height: 410)
    /// Transparent room around the open pill for its shadow.
    static let margin: CGFloat = 24

    /// The panel never resizes. It is always big enough for the open pill, and SwiftUI
    /// animates the black shape inside it, so opening looks like the notch itself growing.
    func panelFrame() -> NSRect {
        let width = Self.maxSize.width + Self.margin * 2
        let height = Self.maxSize.height + Self.margin
        return NSRect(x: notch.midX - width / 2, y: screenFrame.maxY - height, width: width, height: height)
    }

    static func current() -> NotchLayout {
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main
        guard let screen else {
            return NotchLayout(screenFrame: .zero, notch: NSRect(x: 0, y: 800, width: 180, height: 32))
        }
        let frame = screen.frame
        let left = screen.auxiliaryTopLeftArea
        let right = screen.auxiliaryTopRightArea
        if let left, let right, right.minX > left.maxX {
            let notch = NSRect(
                x: left.maxX,
                y: frame.maxY - max(screen.safeAreaInsets.top, left.height),
                width: right.minX - left.maxX,
                height: max(screen.safeAreaInsets.top, left.height)
            )
            return NotchLayout(screenFrame: frame, notch: notch)
        }
        let height = max(screen.safeAreaInsets.top, frame.maxY - screen.visibleFrame.maxY, 24)
        let width: CGFloat = 180
        let notch = NSRect(x: frame.midX - width / 2, y: frame.maxY - height, width: width, height: height)
        return NotchLayout(screenFrame: frame, notch: notch)
    }

    func openFrame(size: NSSize) -> NSRect {
        NSRect(x: notch.midX - size.width / 2, y: screenFrame.maxY - size.height, width: size.width, height: size.height)
    }

    func frame(for mode: IslandMode) -> NSRect {
        switch mode {
        case .closed:
            return notch
        case .peek:
            let ear: CGFloat = 72
            var rect = NSRect(
                x: notch.midX - (notch.width + ear * 2) / 2,
                y: notch.minY,
                width: notch.width + ear * 2,
                height: notch.height
            )
            rect.origin.x = min(max(8, rect.minX), screenFrame.maxX - rect.width - 8)
            return rect
        case .open:
            let size = IslandTab.media.openSize
            var rect = NSRect(
                x: notch.midX - size.width / 2,
                y: screenFrame.maxY - size.height,
                width: size.width,
                height: size.height
            )
            rect.origin.x = min(max(12, rect.minX), screenFrame.maxX - rect.width - 12)
            return rect
        }
    }
}

enum IslandMode {
    case closed
    case peek
    case open
}

enum IslandTab: String, CaseIterable, Identifiable {
    case media
    case calendar
    case stats
    case clipboard
    case terminal
    case airdrop
    case timer

    var id: String { rawValue }

    var title: String {
        switch self {
        case .media: "Media"
        case .calendar: "Calendar"
        case .stats: "Stats"
        case .clipboard: "Clipboard"
        case .terminal: "Terminal"
        case .airdrop: "AirDrop"
        case .timer: "Timer"
        }
    }

    var symbol: String {
        switch self {
        case .media: "music.note"
        case .calendar: "calendar"
        case .stats: "gauge.with.dots.needle.33percent"
        case .clipboard: "clipboard"
        case .terminal: "terminal"
        case .airdrop: "dot.radiowaves.left.and.right"
        case .timer: "timer"
        }
    }
}

extension IslandTab {
    /// The pill resizes to fit whatever is open. The tab switcher lives beside the notch, so
    /// the pointer stays inside the pill when switching.
    var openSize: NSSize {
        switch self {
        case .media: NSSize(width: 570, height: 212)
        case .calendar: NSSize(width: 570, height: 250)
        case .stats: NSSize(width: 590, height: 238)
        case .clipboard: NSSize(width: 550, height: 266)
        case .terminal: NSSize(width: 630, height: 320)
        case .airdrop: NSSize(width: 550, height: 216)
        case .timer: NSSize(width: 550, height: 222)
        }
    }
}
