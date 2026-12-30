import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Palette

extension IslandTab {
    var accent: Color {
        switch self {
        case .media: Color(red: 1.00, green: 0.30, blue: 0.45)
        case .calendar: Color(red: 1.00, green: 0.38, blue: 0.32)
        case .stats: Color(red: 0.30, green: 0.85, blue: 0.55)
        case .clipboard: Color(red: 1.00, green: 0.65, blue: 0.20)
        case .terminal: Color(red: 0.35, green: 0.90, blue: 0.45)
        case .airdrop: Color(red: 0.25, green: 0.60, blue: 1.00)
        case .timer: Color(red: 1.00, green: 0.80, blue: 0.20)
        }
    }
}

// MARK: - Shapes
    
    /// Pill silhouette: full-width top edge that flows into the bezel through concave
    /// "shoulders", then a body with rounded bottom corners. Both values animate, so the
    /// same shape morphs between closed, peek and open.
    struct NotchShape: Shape {
        static let defaultShoulder: CGFloat = 14
        var shoulder: CGFloat = NotchShape.defaultShoulder
        var bottomRadius: CGFloat = 28
        
        var animatableData: AnimatablePair<CGFloat, CGFloat> {
            get { AnimatablePair(shoulder, bottomRadius) }
            set {
                shoulder = newValue.first
                bottomRadius = newValue.second
            }
        }
        
        func path(in rect: CGRect) -> Path {
            let f = max(0, shoulder)
            let w = rect.width
            let h = rect.height
            let r = min(max(0, bottomRadius), max(0, (w - 2 * f) / 2), h)
            var p = Path()
            p.move(to: CGPoint(x: 0, y: 0))
            p.addLine(to: CGPoint(x: w, y: 0))
            p.addQuadCurve(to: CGPoint(x: w - f, y: f), control: CGPoint(x: w - f, y: 0))
            p.addLine(to: CGPoint(x: w - f, y: h - r))
            p.addQuadCurve(to: CGPoint(x: w - f - r, y: h), control: CGPoint(x: w - f, y: h))
            p.addLine(to: CGPoint(x: f + r, y: h))
            p.addQuadCurve(to: CGPoint(x: f, y: h - r), control: CGPoint(x: f, y: h))
            p.addLine(to: CGPoint(x: f, y: f))
            p.addQuadCurve(to: CGPoint(x: 0, y: 0), control: CGPoint(x: f, y: 0))
            p.closeSubpath()
            return p
        }
    }
    
    struct ProgressRing: View {
        var progress: Double
        var color: Color
        var lineWidth: CGFloat = 2.5
        
        var body: some View {
            ZStack {
                Circle().stroke(color.opacity(0.25), lineWidth: lineWidth)
                Circle()
                    .trim(from: 0, to: max(0.001, min(1, progress)))
                    .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
    }
    
    // MARK: - Root
    
    struct NotchRootView: View {
        @EnvironmentObject private var model: IsleModel
        @EnvironmentObject private var media: MediaStore
        @EnvironmentObject private var countdown: CountdownTimer
        @EnvironmentObject private var shelf: ShelfStore
        
        private static let openSpring = Animation.spring(response: 0.42, dampingFraction: 0.8)
        private static let closeSpring = Animation.spring(response: 0.30, dampingFraction: 0.92)
        private static let resizeSpring = Animation.spring(response: 0.38, dampingFraction: 0.84)
        
        private var isOpen: Bool { model.mode == .open }
        private var timerActive: Bool { countdown.running || countdown.finished }
        private var mediaAccent: Color { Color.white }
        
        private var openSize: CGSize {
            let size = model.currentOpenSize
            return CGSize(width: size.width, height: size.height)
        }
        
        private var shapeSize: CGSize {
            let notch = model.layout.notch.size
            switch model.mode {
            case .closed: return notch
            case .peek: return CGSize(width: model.layout.frame(for: .peek).width, height: notch.height)
            case .open: return openSize
            }
        }
        
        var body: some View {
            ZStack(alignment: .top) {
                ZStack(alignment: .top) {
                    Color.black
                    if model.mode == .open {
                        openContent
                            .frame(width: openSize.width, height: openSize.height, alignment: .top)
                            .transition(.asymmetric(
                                insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.12)),
                                removal: .opacity.animation(.easeIn(duration: 0.08))
                            ))
                    } else if model.mode == .peek {
                        peekContent
                            .frame(width: shapeSize.width, height: shapeSize.height)
                            .transition(.opacity.animation(.easeOut(duration: 0.15)))
                    }
                }
                .frame(width: shapeSize.width, height: shapeSize.height, alignment: .top)
                .clipShape(NotchShape(shoulder: isOpen ? NotchShape.defaultShoulder : 0, bottomRadius: isOpen ? 30 : 11))
                .shadow(color: .black.opacity(isOpen ? 0.5 : 0), radius: 14, y: 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .animation(isOpen ? Self.openSpring : Self.closeSpring, value: model.mode)
            .animation(Self.resizeSpring, value: model.tab)
            .animation(Self.resizeSpring, value: model.statsDetail)
            .ignoresSafeArea()
        }
        
        // MARK: Open
        
        private var openContent: some View {
            VStack(spacing: 0) {
                topBar
                content
                    .id(model.tab)
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.bottom, 12)
            }
            .padding(.horizontal, NotchShape.defaultShoulder + 4)
        }
        
        /// Module switcher: icons on either side of the notch, so switching never moves the pointer
        /// out of the pill.
        private var topBar: some View {
            let tabs = IslandTab.allCases
            let split = (tabs.count + 1) / 2
            let switcherWidth: CGFloat = 8 * 40 + 6 * 2 + model.layout.notch.width
            return HStack(spacing: 0) {
                HStack(spacing: 2) {
                    ForEach(Array(tabs.prefix(split))) { tabButton($0) }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                Color.clear.frame(width: model.layout.notch.width)
                HStack(spacing: 2) {
                    ForEach(Array(tabs.suffix(from: split))) { tabButton($0) }
                    pinButton
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(
                width: switcherWidth,
                height: max(model.layout.notch.height, 34)
            )
        }
        
        private func tabButton(_ tab: IslandTab) -> some View {
            let selected = model.tab == tab
            return Button {
                model.select(tab)
            } label: {
                Image(systemName: tab.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? tab.accent : Color.white.opacity(0.45))
                    .frame(width: 40, height: 34)
                    .background {
                        selectorBackground(isSelected: selected, tint: tab.accent)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        if tab == .timer, countdown.running {
                            Circle().fill(tab.accent).frame(width: 5, height: 5).offset(x: -3, y: 3)
                        }
                        if tab == .airdrop, !shelfEmpty {
                            Circle().fill(tab.accent).frame(width: 5, height: 5).offset(x: -3, y: 3)
                        }
                    }
            }
            .buttonStyle(.plain)
            .help(tab.title)
        }
        
        private var shelfEmpty: Bool { shelf.items.isEmpty }
        
        @ViewBuilder
        private func selectorBackground(isSelected: Bool, tint: Color) -> some View {
            let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
            if #available(macOS 26.0, *) {
                if isSelected {
                    shape
                        .fill(.clear)
                        .glassEffect(.regular.tint(tint.opacity(0.2)), in: shape)
                }
            } else {
                shape.fill(isSelected ? tint.opacity(0.2) : .clear)
            }
        }
        
        private var pinButton: some View {
            Button {
                Feedback.select()
                model.pinned.toggle()
            } label: {
                Image(systemName: model.pinned ? "pin.fill" : "pin")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(model.pinned ? model.tab.accent : .white.opacity(0.45))
                    .frame(width: 40, height: 34)
                    .background {
                        selectorBackground(isSelected: model.pinned, tint: model.tab.accent)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(model.pinned ? "Unpin" : "Pin open")
        }
        
        @ViewBuilder
        private var content: some View {
            switch model.tab {
            case .media: MediaPage()
            case .calendar: CalendarPage()
            case .stats: StatsPage()
            case .clipboard: ClipboardPage()
            case .terminal: TerminalPage()
            case .airdrop: AirDropPage()
            case .timer: TimerPage()
            }
        }
        
        // MARK: Peek (icons only, so it stays narrow)
        
        private var peekContent: some View {
            let ear = max(0, (shapeSize.width - model.layout.notch.width) / 2)
            return HStack(spacing: 0) {
                peekLeading.frame(width: ear)
                Color.clear.frame(width: model.layout.notch.width)
                peekTrailing.frame(width: ear)
            }
            .frame(maxHeight: .infinity)
        }
        
        @ViewBuilder
        private var peekLeading: some View {
            if media.playing {
                if let artwork = media.artwork {
                    Image(nsImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 18, height: 18)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(mediaAccent)
                }
            } else if countdown.finished {
                Image(systemName: "bell.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.green)
            } else if timerActive {
                Image(systemName: "timer")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(IslandTab.timer.accent)
            }
        }
        
        @ViewBuilder
        private var peekTrailing: some View {
            if countdown.finished {
                Text("Done")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.green)
            } else if countdown.running {
                HStack(spacing: 4) {
                    ProgressRing(progress: countdown.fraction, color: IslandTab.timer.accent, lineWidth: 2)
                        .frame(width: 13, height: 13)
                    Text(countdown.shortRemaining)
                        .font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                }
            } else if media.playing {
                Image(systemName: "waveform")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(mediaAccent)
                    .symbolEffect(.variableColor.iterative, isActive: true)
            }
        }
    }
    
    // MARK: - Media
    
    struct MediaPage: View {
        @EnvironmentObject private var media: MediaStore
        
        var body: some View {
            HStack(spacing: 18) {
                artwork
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 5) {
                        Image(systemName: "waveform")
                            .font(.system(size: 9, weight: .bold))
                        Text(media.hasTrack && !media.source.isEmpty ? media.source.uppercased() : "NOW PLAYING")
                            .font(.system(size: 9, weight: .bold))
                            .tracking(0.6)
                    }
                    .foregroundStyle(.white.opacity(0.55))
                    Text(media.hasTrack ? media.title : "Nothing playing")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.top, 4)
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(2)
                        .padding(.top, 2)
                    Spacer(minLength: 6)
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        VStack(spacing: 6) {
                            bar(progress)
                            HStack {
                                Text(Formatters.clock(media.displayElapsed))
                                Spacer()
                                Text(media.duration > 0 ? Formatters.clock(media.duration) : "–:––")
                            }
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.45))
                        }
                    }
                    HStack(spacing: 18) {
                        Spacer()
                        transport("backward.fill", enabled: media.canGoPrevious, action: media.previous)
                        transport(media.playing ? "pause.fill" : "play.fill", prominent: true, enabled: media.canControl, action: media.toggle)
                        transport("forward.fill", enabled: media.canGoNext, action: media.next)
                        Spacer()
                    }
                    .padding(.top, 8)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        
        private var subtitle: String {
            if !media.hasTrack {
                return media.status.isEmpty ? "Play something in Music, Spotify or a browser." : media.status
            }
            let pieces = [media.artist, media.album].filter { !$0.isEmpty }
            return pieces.isEmpty ? " " : pieces.joined(separator: " · ")
        }
        
        private var progress: Double {
            guard media.duration > 0 else { return 0 }
            return min(1, media.displayElapsed / media.duration)
        }
        
        private var artwork: some View {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.08))
                if let artwork = media.artwork {
                    Image(nsImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .id(media.artworkID)
                        .transition(.opacity)
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .animation(.easeInOut(duration: 0.35), value: media.artworkID)
            .frame(width: 124, height: 124)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .background {
                // The cover bleeds a few percent past its edges; everything else stays black.
                if let ambient = media.ambient {
                    Image(nsImage: ambient)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 124 * 1.2, height: 124 * 1.2)
                        .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
                        .blur(radius: 13)
                        .saturation(1.35)
                        .opacity(0.9)
                        .id(media.artworkID)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.6), value: media.artworkID)
        }
        
        /// Tap or drag to seek (works when the system media adapter is active).
        private func bar(_ value: Double) -> some View {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.2))
                    Capsule().fill(Color.white).frame(width: max(0, geo.size.width * value))
                }
                .contentShape(Rectangle().inset(by: -8))
                .gesture(
                    DragGesture(minimumDistance: 0).onEnded { drag in
                        guard geo.size.width > 0 else { return }
                        media.seek(toFraction: Double(drag.location.x / geo.size.width))
                    }
                )
            }
            .frame(height: 4)
        }
        
        private func transport(_ symbol: String, prominent: Bool = false, enabled: Bool, action: @escaping () -> Void) -> some View {
            Button(action: {
                Feedback.select()
                action()
            }) {
                Image(systemName: symbol)
                    .font(.system(size: prominent ? 17 : 13, weight: .semibold))
                    .foregroundStyle(prominent ? Color.black : Color.white)
                    .frame(width: prominent ? 44 : 34, height: prominent ? 44 : 34)
                    .background {
                        if #available(macOS 26.0, *), prominent {
                            Circle()
                                .fill(.white)
                                .glassEffect(.regular.tint(.white.opacity(0.8)), in: Circle())
                        } else {
                            Circle().fill(prominent ? Color.white : Color.white.opacity(0.12))
                        }
                    }
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!media.hasTrack || !enabled)
            .opacity(media.hasTrack && enabled ? 1 : 0.35)
        }
    }
    
    // MARK: - Calendar
    
    /// Date scrubber like the timer ruler: the selected day stays centred and the strip slides under
    /// it as you drag or swipe with two fingers. Events and reminders for that day are listed below;
    /// click one to open it in Calendar or Reminders.
    struct CalendarPage: View {
        @EnvironmentObject private var calendar: CalendarStore
        @EnvironmentObject private var model: IsleModel
        @State private var position: Double = 0
        @State private var dragStart: Double?
        @State private var lastDay = 0
        @State private var eventPage = 0
        @State private var momentum: Task<Void, Never>?
        private let accent = IslandTab.calendar.accent
        private let cellWidth: CGFloat = 54
        private let dayRange = -14...45
        private var cal: Calendar { Calendar.current }
        private var today: Date { cal.startOfDay(for: Date()) }
        
        private func date(at offset: Int) -> Date { cal.date(byAdding: .day, value: offset, to: today) ?? today }
        private func offset(of date: Date) -> Int {
            cal.dateComponents([.day], from: today, to: cal.startOfDay(for: date)).day ?? 0
        }
        
        var body: some View {
            Group {
                if !calendar.granted {
                    permission
                } else {
                    VStack(spacing: 8) {
                        header
                        scrubber
                        list
                    }
                }
            }
            .onAppear {
                let current = offset(of: calendar.selectedDate)
                position = Double(current)
                lastDay = current
            }
            .onReceive(model.calendarScroll) { tick in
                handleScroll(tick)
            }
            .onChange(of: calendar.selectedDate) { _, new in
                eventPage = 0
                guard dragStart == nil, momentum == nil else { return }
                let target = offset(of: new)
                if target != lastDay { settle(to: Double(target)) }
            }
        }
        
        // MARK: Header
        
        private var header: some View {
            HStack(spacing: 6) {
                Text(calendar.selectedDate.formatted(.dateTime.month(.wide).year()))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .contentTransition(.numericText())
                Spacer()
                if !calendar.remindersGranted {
                    Button {
                        Feedback.select()
                        calendar.requestReminders(openSettingsIfDenied: true)
                    } label: {
                        Label("Allow Reminders", systemImage: "bell.badge")
                    }
                    .buttonStyle(IslandChipStyle(selected: true, tint: accent))
                }
                Button {
                    Feedback.select()
                    AppleApps.openReminders(nil)
                } label: {
                    Image(systemName: "checklist")
                }
                .buttonStyle(IslandChipStyle())
                .help("Open Reminders")
                Button {
                    Feedback.select()
                    AppleApps.openCalendar(on: calendar.selectedDate)
                } label: {
                    Image(systemName: "calendar")
                }
                .buttonStyle(IslandChipStyle())
                .help("Open Calendar on this day")
                Button {
                    Feedback.select()
                    calendar.selectedDate = today
                } label: {
                    Label("Today", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(IslandChipStyle(selected: true, tint: accent))
            }
            .padding(.horizontal, 2)
        }
        
        // MARK: Scrubber
        
        private var visibleOffsets: [Int] {
            let center = Int(position.rounded())
            return (center - 5...center + 5).filter { dayRange.contains($0) }
        }
        
        private var scrubber: some View {
            ZStack {
                ForEach(visibleOffsets, id: \.self) { dayCell($0) }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 62)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.16),
                        .init(color: .black, location: 0.84),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .contentShape(Rectangle())
            .gesture(drag)
        }
        
        private func dayCell(_ offset: Int) -> some View {
            let distance = abs(Double(offset) - position)
            let selected = distance < 0.5
            let day = date(at: offset)
            let entries = calendar.events(on: day)
            let isToday = offset == 0
            return Button {
                Feedback.select()
                settle(to: Double(offset))
            } label: {
                VStack(spacing: 3) {
                    Text(day.formatted(.dateTime.weekday(.abbreviated)).uppercased())
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(selected ? Color.black.opacity(0.7) : Color.white.opacity(0.45))
                    Text(day.formatted(.dateTime.day()))
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(selected ? Color.black : Color.white)
                    HStack(spacing: 4) {
                        ForEach(Array(entries.prefix(3).enumerated()), id: \.offset) { _, entry in
                            Circle()
                                .fill(selected ? Color.black.opacity(0.6) : Color(nsColor: entry.color))
                                .frame(width: 4, height: 4)
                        }
                    }
                    .frame(height: 4)
                }
                .frame(width: 46, height: 58)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(selected ? accent : Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(isToday && !selected ? accent.opacity(0.9) : Color.clear, lineWidth: 1.4)
                )
                .scaleEffect(1 - min(distance, 3) * 0.05)
                .opacity(1 - min(distance, 4) * 0.16)
            }
            .buttonStyle(.plain)
            .offset(x: CGFloat(Double(offset) - position) * cellWidth)
        }
        
        private var drag: some Gesture {
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    momentum?.cancel()
                    momentum = nil
                    if dragStart == nil { dragStart = position }
                    // Dragging right slides the strip right, moving to earlier days (like the timer ruler).
                    let raw = (dragStart ?? position) - Double(value.translation.width / cellWidth)
                    position = min(Double(dayRange.upperBound), max(Double(dayRange.lowerBound), raw))
                    commit()
                }
                .onEnded { value in
                    guard let start = dragStart else { return }
                    dragStart = nil
                    let flung = start - Double(value.predictedEndTranslation.width / cellWidth)
                    let clamped = min(Double(dayRange.upperBound), max(Double(dayRange.lowerBound), flung))
                    settle(to: clamped.rounded())
                }
        }
        
        private func handleScroll(_ tick: ScrollTick) {
            if tick.dx != 0 {
                momentum?.cancel()
                momentum = nil
                let delta = Double(tick.dx) / Double(cellWidth) * (tick.precise ? 0.9 : 3)
                position = min(Double(dayRange.upperBound), max(Double(dayRange.lowerBound), position - delta))
                commit()
            }
            let finished = tick.precise
            ? (tick.momentum.contains(.ended) || tick.phase.contains(.cancelled) || (tick.phase.contains(.ended) && tick.momentum.isEmpty))
            : true
            if finished { settle(to: position.rounded()) }
        }
        
        private func settle(to target: Double) {
            momentum?.cancel()
            let from = position
            let started = Date()
            let duration = 0.2 + min(0.6, abs(target - from) * 0.04)
            momentum = Task { @MainActor in
                while !Task.isCancelled {
                    let t = min(1, Date().timeIntervalSince(started) / duration)
                    position = from + (target - from) * (1 - pow(1 - t, 3))
                    commit()
                    if t >= 1 { break }
                    try? await Task.sleep(nanoseconds: 16_000_000)
                }
                if !Task.isCancelled {
                    position = target
                    commit()
                    momentum = nil
                }
            }
        }
        
        /// Selecting a day ticks once per day crossed.
        private func commit() {
            let day = min(dayRange.upperBound, max(dayRange.lowerBound, Int(position.rounded())))
            guard day != lastDay else { return }
            lastDay = day
            Feedback.tick()
            calendar.selectedDate = date(at: day)
        }
        
        // MARK: List
        
        private var list: some View {
            let entries = calendar.events(on: calendar.selectedDate)
            let pageCount = (entries.count + 1) / 2
            let currentPage = min(eventPage, max(0, pageCount - 1))
            let visibleEntries = Array(entries.dropFirst(currentPage * 2).prefix(2))
            let canAdvance = currentPage < pageCount - 1
            let canGoBack = currentPage > 0

            return Group {
                if entries.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "moon.zzz")
                            .font(.system(size: 20))
                            .foregroundStyle(accent)
                        Text("\(dayTitle) is clear")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.55))
                        Text("Reading \(calendar.calendarCount) calendar\(calendar.calendarCount == 1 ? "" : "s")")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.3))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HStack(spacing: 8) {
                        VStack(spacing: 6) {
                            ForEach(visibleEntries) { entry in
                                row(entry)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        // Beside the events, so they never cover one.
                        if pageCount > 1 {
                            VStack(spacing: 6) {
                                pageArrow("chevron.up", "Earlier events", enabled: canGoBack) { eventPage = currentPage - 1 }
                                pageArrow("chevron.down", "Later events", enabled: canAdvance) { eventPage = currentPage + 1 }
                            }
                            .frame(maxHeight: .infinity, alignment: .top)
                        }
                    }
                    .padding(.horizontal, 4)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .id(calendar.selectedDate)
            .transition(.opacity)
        }
        
        private func pageArrow(_ symbol: String, _ label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
            Button {
                Feedback.tick()
                withAnimation(.easeInOut(duration: 0.18)) { action() }
            } label: {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(enabled ? 0.78 : 0.2))
                    .frame(width: 26, height: 46)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .help(label)
            .accessibilityLabel(label)
        }
        
        private var dayTitle: String {
            if cal.isDateInToday(calendar.selectedDate) { return "Today" }
            if cal.isDateInTomorrow(calendar.selectedDate) { return "Tomorrow" }
            return calendar.selectedDate.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
        }
        
        private func row(_ entry: CalendarEntry) -> some View {
            let color = Color(nsColor: entry.color)
            let isReminder = entry.kind == .reminder
            let overdue = isReminder && entry.start < today && !entry.completed
            let past = (entry.kind == .event && entry.end < Date()) || entry.completed
            return Button {
                Feedback.select()
                if isReminder {
                    AppleApps.openReminders(entry.identifier)
                } else {
                    AppleApps.openCalendar(on: entry.start)
                }
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    if isReminder {
                        Image(systemName: entry.completed ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 15))
                            .foregroundStyle(color)
                            .frame(width: 4 + 10)
                    } else {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(color)
                            .frame(width: 4, height: 30)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        HStack(spacing: 10) {
                            Label(timeText(entry, overdue: overdue), systemImage: isReminder ? "bell" : (entry.allDay ? "sun.max.fill" : "clock"))
                            if !entry.location.isEmpty {
                                Label(entry.location, systemImage: "mappin.and.ellipse")
                            }
                        }
                        .font(.system(size: 10.5))
                        .foregroundStyle(overdue ? Color.red.opacity(0.85) : Color.white.opacity(0.5))
                        .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if !entry.allDay, entry.start > Date() {
                        Text(entry.start, style: .relative)
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(color)
                            .lineLimit(1)
                    }
                    Image(systemName: "arrow.up.forward")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.25))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(color.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .opacity(past ? 0.45 : 1)
            }
            .buttonStyle(.plain)
            .help(isReminder ? "Open in Reminders" : "Open in Calendar")
        }
        
        private func timeText(_ entry: CalendarEntry, overdue: Bool) -> String {
            if entry.kind == .reminder {
                if overdue { return "Overdue · " + entry.start.formatted(.dateTime.month(.abbreviated).day()) }
                return entry.allDay ? "Reminder" : entry.start.formatted(date: .omitted, time: .shortened)
            }
            if entry.allDay { return "All day" }
            let start = entry.start.formatted(date: .omitted, time: .shortened)
            let end = entry.end.formatted(date: .omitted, time: .shortened)
            return "\(start) – \(end)"
        }
        
        // MARK: Permission
        
        private var permission: some View {
            VStack(spacing: 10) {
                Image(systemName: "calendar.badge.exclamationmark")
                    .font(.system(size: 24))
                    .foregroundStyle(accent)
                Text(calendar.access.isEmpty ? "Isle needs access to your calendars to show events." : calendar.access)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
                HStack(spacing: 8) {
                    if !calendar.denied {
                        Button("Allow Access") { calendar.request() }
                            .buttonStyle(IslandChipStyle(selected: true, tint: accent))
                    }
                    Button("Open Settings") { calendar.openPrivacySettings() }
                        .buttonStyle(IslandChipStyle())
                    Button {
                        calendar.refreshStatus()
                        calendar.reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(IslandChipStyle())
                    .help("Check again")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 28)
        }
    }
    
    // MARK: - Stats
    
    struct StatsPage: View {
        @EnvironmentObject private var stats: SystemStats
        @EnvironmentObject private var model: IsleModel
        @State private var selectedPerf: PerfKind?
        
        private var batteryColor: Color {
            let level = stats.batteryPercent ?? 1
            return (level < 0.2 && !stats.batteryCharging) ? .red : Color(red: 0.30, green: 0.85, blue: 0.55)
        }
        
        var body: some View {
            overview
                .onAppear { stats.sample() }
                .onDisappear {
                    guard selectedPerf != nil else { return }
                    selectedPerf = nil
                    model.setStatsPopoverOpen(false)
                    model.perf.stop()
                }
        }
        
        private var overview: some View {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    tile("cpu", "CPU", Formatters.percent(stats.cpu), "Processor", stats.cpu, PerfKind.cpu.tint, perf: .cpu)
                    tile("display", "GPU", Formatters.percent(stats.gpu), "Graphics", stats.gpu, PerfKind.gpu.tint, perf: .gpu)
                    tile("memorychip", "Memory", Formatters.bytes(stats.memoryUsed), "of \(Formatters.bytes(stats.memoryTotal))", fraction(stats.memoryUsed, stats.memoryTotal), PerfKind.memory.tint, perf: .memory)
                }
                HStack(spacing: 8) {
                    tile(
                        stats.batteryCharging ? "battery.100.bolt" : "battery.75",
                        "Battery",
                        stats.batteryPercent.map(Formatters.percent) ?? "—",
                        stats.batteryCharging ? "Charging" : (stats.onBattery ? "On battery" : "Power adapter"),
                        stats.batteryPercent ?? 0,
                        batteryColor
                    )
                    tile("internaldrive", "Disk", Formatters.bytes(stats.diskTotal - stats.diskFree), "\(Formatters.bytes(stats.diskFree)) free", fraction(stats.diskTotal - stats.diskFree, stats.diskTotal), Color(red: 1.0, green: 0.65, blue: 0.25))
                    tile("arrow.up.arrow.down", "Network", Formatters.rate(stats.download), "↑ \(Formatters.rate(stats.upload))", min(1, stats.download / 12_500_000), PerfKind.network.tint, perf: .network)
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 2)
        }
        
        private func fraction(_ used: Double, _ total: Double) -> Double {
            guard total > 0 else { return 0 }
            return min(1, max(0, used / total))
        }
        
        private func tile(_ symbol: String, _ title: String, _ value: String, _ detail: String, _ fraction: Double, _ color: Color, perf: PerfKind? = nil) -> some View {
            let card = VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                    Text(title).font(.system(size: 10, weight: .semibold))
                    Spacer(minLength: 0)
                    if perf != nil {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .bold))
                            .opacity(0.55)
                    }
                }
                .foregroundStyle(color)
                Text(value)
                    .font(.system(size: 19, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(color.opacity(0.2))
                        Capsule().fill(color).frame(width: max(0, geo.size.width * fraction))
                    }
                }
                .frame(height: 4)
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1)
            }
                .padding(11)
                .frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
                .background(color.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            return Group {
                if let perf {
                    Button {
                        Feedback.select()
                        selectedPerf = perf
                        model.setStatsPopoverOpen(true)
                        model.perf.start()
                    } label: { card }
                        .buttonStyle(.plain)
                        .popover(
                            isPresented: Binding(
                                get: { selectedPerf == perf },
                                set: { isPresented in
                                    // Ignore a late close from a tile that another tile already replaced.
                                    if !isPresented, selectedPerf == perf {
                                        selectedPerf = nil
                                        model.setStatsPopoverOpen(false)
                                        model.perf.stop()
                                    }
                                }
                            ),
                            attachmentAnchor: .rect(.bounds),
                            arrowEdge: .bottom
                        ) {
                            PerfPopoverView(kind: perf, details: model.perf) {
                                selectedPerf = nil
                                model.setStatsPopoverOpen(false)
                                model.perf.stop()
                            }
                        }
                } else {
                    card
                }
            }
        }
    }
    
    // MARK: - Clipboard
    
    struct ClipboardPage: View {
        @EnvironmentObject private var clipboard: ClipboardStore
        private let accent = IslandTab.clipboard.accent
        
        var body: some View {
            VStack(spacing: 8) {
                HStack {
                    Text(clipboard.items.isEmpty ? "Copies show up here" : "\(clipboard.items.count) saved · kept until Isle quits")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                    Spacer()
                    if !clipboard.items.isEmpty {
                        Button {
                            clipboard.clear()
                        } label: {
                            Label("Clear", systemImage: "trash")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(accent)
                        }
                        .buttonStyle(IslandChipStyle(selected: true, tint: accent))
                    }
                }
                .padding(.horizontal, 8)
                if clipboard.items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "clipboard")
                            .font(.system(size: 22))
                            .foregroundStyle(accent)
                        Text("Copy text, an image, or a file. Click an item to put it back on the clipboard. Items from password managers are skipped.")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.5))
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 40)
                } else {
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(clipboard.items) { item in
                                Button {
                                    clipboard.copy(item)
                                } label: {
                                    HStack(spacing: 10) {
                                        thumb(item)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title)
                                                .font(.system(size: 12, weight: .medium))
                                                .foregroundStyle(.white)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                            Text(clipboard.copiedID == item.id ? "Copied" : item.date.formatted(date: .omitted, time: .shortened))
                                                .font(.system(size: 10, weight: clipboard.copiedID == item.id ? .semibold : .regular))
                                                .foregroundStyle(clipboard.copiedID == item.id ? Color.green : .white.opacity(0.4))
                                        }
                                        Spacer(minLength: 0)
                                        Image(systemName: clipboard.copiedID == item.id ? "checkmark.circle.fill" : "doc.on.doc")
                                            .font(.system(size: 11))
                                            .foregroundStyle(clipboard.copiedID == item.id ? Color.green : .white.opacity(0.3))
                                    }
                                    .padding(8)
                                    .background(Color.white.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 4)
                    }
                }
            }
        }
        
        @ViewBuilder
        private func thumb(_ item: ClipItem) -> some View {
            switch item.kind {
            case .image:
                if let image = item.thumbnail {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 32, height: 32)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            case .file:
                icon("doc.fill", Color(red: 1.0, green: 0.65, blue: 0.25))
            case .text:
                icon("text.alignleft", Color(red: 0.4, green: 0.7, blue: 1.0))
            }
        }
        
        private func icon(_ name: String, _ color: Color) -> some View {
            Image(systemName: name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 32, height: 32)
                .background(color.opacity(0.16))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
    
    // MARK: - Terminal
    
    /// One surface like Terminal.app: output and the live prompt share the same scrolling text.
    struct TerminalPage: View {
        @EnvironmentObject private var shell: ShellSession
        @EnvironmentObject private var model: IsleModel
        @FocusState private var focused: Bool
        private let accent = IslandTab.terminal.accent
        private let mono = Font.system(size: 11.5, design: .monospaced)
        
        var body: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if shell.output.isEmpty {
                            Text("Click here and type. cd persists, ↑/↓ walk history, ⌃C stops a command, ⌃L clears.")
                                .font(mono)
                                .foregroundStyle(.white.opacity(0.3))
                                .padding(.bottom, 4)
                        } else {
                            Text(rendered)
                                .font(mono)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        // Stays in place while a command runs so it keeps focus and gets ⌃C.
                        promptRow
                        Color.clear.frame(height: 1).id("tail")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(.top)
                .background(Color.white.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onTapGesture { focused = true }
                .onAppear { shell.prepare() }
                .onChange(of: shell.output) { _, _ in proxy.scrollTo("tail") }
                .onChange(of: shell.command) { _, _ in proxy.scrollTo("tail") }
            }
            .overlay(alignment: .topTrailing) {
                if shell.running {
                    Button {
                        Feedback.select()
                        shell.cancel()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.red)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.red.opacity(0.15))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(IslandChipStyle(selected: true, tint: .red))
                    .padding(10)
                }
            }
            .onChange(of: focused) { _, value in
                model.terminalFocused = value
                if value { NSApp.activate(ignoringOtherApps: true) }
            }
            // The app delegate clears the flag when the panel loses the keyboard; the field itself
            // stays focused, so set it again when the keyboard comes back.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                if focused { model.terminalFocused = true }
            }
            // Leaving the tab doesn't report a focus change, which would hold the pill open.
            .onDisappear { model.terminalFocused = false }
        }
        
        private var promptRow: some View {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if !shell.running {
                    Text(shell.promptString)
                        .font(mono.weight(.semibold))
                        .foregroundStyle(accent)
                }
                TextField("", text: $shell.command)
                    .textFieldStyle(.plain)
                    .font(mono)
                    .foregroundStyle(.white)
                    .focused($focused)
                    .onSubmit {
                        guard !shell.running else { return }
                        Feedback.tick()
                        shell.submit()
                    }
                    .onKeyPress(.upArrow) {
                        shell.historyUp()
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        shell.historyDown()
                        return .handled
                    }
                    .onKeyPress(phases: .down) { press in
                        guard press.modifiers.contains(.control) else { return .ignored }
                        if press.key == KeyEquivalent("l") {
                            shell.clear()
                            return .handled
                        }
                        if press.key == KeyEquivalent("c") {
                            if shell.running { shell.cancel() } else { shell.command = "" }
                            return .handled
                        }
                        return .ignored
                    }
            }
        }
        
        /// Prompt part of each echoed command line is tinted; the command itself stays white.
        private var rendered: AttributedString {
            var result = AttributedString()
            let userPrefix = NSUserName() + "@"
            var lines = shell.output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if lines.last == "" { lines.removeLast() }
            for text in lines {
                if text.hasPrefix(userPrefix), let marker = text.range(of: " % ") {
                    var prompt = AttributedString(String(text[..<marker.upperBound]))
                    prompt.foregroundColor = accent
                    var command = AttributedString(String(text[marker.upperBound...]) + "\n")
                    command.foregroundColor = Color.white
                    result += prompt
                    result += command
                } else {
                    var piece = AttributedString(text + "\n")
                    if text.lowercased().contains("error") || text.contains("command not found") || text.hasPrefix("zsh:") {
                        piece.foregroundColor = Color(red: 1.0, green: 0.45, blue: 0.4)
                    } else {
                        piece.foregroundColor = Color.white.opacity(0.88)
                    }
                    result += piece
                }
            }
            return result
        }
    }
    
    // MARK: - AirDrop
    
    struct AirDropPage: View {
        @EnvironmentObject private var shelf: ShelfStore
        @State private var targeted = false
        private let accent = IslandTab.airdrop.accent
        
        var body: some View {
            HStack(spacing: 12) {
                dropZone
                VStack(spacing: 8) {
                    list
                    buttons
                }
                .frame(width: 196)
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 2)
        }
        
        private var dropZone: some View {
            VStack(spacing: 8) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 30, weight: .regular))
                    .foregroundStyle(accent)
                    .symbolEffect(.pulse, isActive: targeted)
                Text(targeted ? "Release to AirDrop" : "Drop files here")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Text(shelf.status)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.5))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(accent.opacity(targeted ? 0.9 : 0.35), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(accent.opacity(targeted ? 0.18 : 0.07))
                    )
            )
            .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                load(providers)
                return true
            }
        }
        
        @ViewBuilder
        private var list: some View {
            if shelf.items.isEmpty {
                Text("Staged files appear here.\nDrag a file toward the notch from anywhere.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.4))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(shelf.items, id: \.self) { url in
                            HStack(spacing: 8) {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                                    .resizable()
                                    .frame(width: 22, height: 22)
                                Text(url.lastPathComponent)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                                Button {
                                    shelf.remove(url)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.white.opacity(0.4))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.06))
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                    }
                }
            }
        }
        
        private var buttons: some View {
            HStack(spacing: 6) {
                Button {
                    Feedback.select()
                    shelf.send()
                } label: {
                    Label("AirDrop", systemImage: "dot.radiowaves.left.and.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(IslandChipStyle(selected: true, tint: accent))
                .disabled(shelf.items.isEmpty)
                .opacity(shelf.items.isEmpty ? 0.45 : 1)
                Button {
                    shelf.choose()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(IslandChipStyle())
                .help("Add files")
                Button {
                    shelf.clear()
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(IslandChipStyle())
                .help("Clear")
            }
        }
        
        /// Dropped files are staged and the system AirDrop picker opens right away.
        private func load(_ providers: [NSItemProvider]) {
            let group = DispatchGroup()
            let lock = NSLock()
            var urls: [URL] = []
            for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    var found: URL?
                    if let url = item as? URL {
                        found = url
                    } else if let data = item as? Data {
                        found = URL(dataRepresentation: data, relativeTo: nil)
                    }
                    if let found {
                        lock.lock()
                        urls.append(found)
                        lock.unlock()
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                lock.lock()
                let collected = urls
                lock.unlock()
                shelf.add(collected)
                shelf.send()
            }
        }
    }
    
    // MARK: - Timer
    
    /// A time over a ruler: drag the ruler under the centre mark and the digits roll with it,
    /// or fling it and it coasts and settles on the nearest minute. While the timer runs the
    /// ruler slides along with the remaining time.
    struct TimerPage: View {
        @EnvironmentObject private var countdown: CountdownTimer
        @EnvironmentObject private var model: IsleModel
        @State private var scrub: Double = 25
        @State private var dragStart: Double?
        @State private var lastTick = 25
        @State private var momentum: Task<Void, Never>?
        private let accent = IslandTab.timer.accent
        private let pointsPerMinute: CGFloat = 13
        private let presets = [5, 15, 30, 45, 60]
        
        private var ringColor: Color { countdown.finished ? .green : accent }
        private var position: Double { countdown.running ? countdown.remaining / 60 : scrub }
        
        var body: some View {
            VStack(spacing: 12) {
                digits
                ruler
                controls
            }
            .padding(.horizontal, 6)
            .onAppear {
                scrub = max(1, countdown.duration / 60)
                lastTick = Int(scrub.rounded())
            }
            .onReceive(model.timerScroll) { tick in
                handleScroll(tick)
            }
            .onChange(of: countdown.duration) { _, new in
                if dragStart == nil, momentum == nil {
                    scrub = new / 60
                    lastTick = Int(scrub.rounded())
                }
            }
        }
        
        // MARK: Pieces
        
        private var digits: some View {
            VStack(spacing: 4) {
                Text(Formatters.clock(countdown.remaining))
                    .font(.system(size: 46, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(countdown.finished ? Color.green : Color.white)
                    .contentTransition(.numericText(countsDown: true))
                    .animation(.snappy(duration: 0.25), value: Int(countdown.remaining.rounded(.up)))
                Label(
                    countdown.finished ? "Done" : (countdown.running ? "Running" : "Drag to set"),
                    systemImage: countdown.finished ? "checkmark" : (countdown.running ? "hourglass" : "hand.draw")
                )
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(ringColor.opacity(0.9))
                if ClockSync.enabled, !countdown.clockStatus.isEmpty {
                    Text(countdown.clockStatus)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.white.opacity(0.4))
                        .lineLimit(1)
                }
            }
        }
        
        private var ruler: some View {
            Canvas { context, size in
                let center = size.width / 2
                let current = position
                let span = Double(center / pointsPerMinute) + 2
                let low = max(0, Int(floor(current - span)))
                let high = min(180, Int(ceil(current + span)))
                guard low <= high else { return }
                for minute in low...high {
                    let x = center + CGFloat(Double(minute) - current) * pointsPerMinute
                    let major = minute % 15 == 0
                    let medium = minute % 5 == 0
                    let height: CGFloat = major ? 24 : (medium ? 16 : 9)
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: size.height))
                    path.addLine(to: CGPoint(x: x, y: size.height - height))
                    context.stroke(path, with: .color(.white.opacity(medium ? 0.65 : 0.28)), lineWidth: medium ? 1.5 : 1)
                    if major {
                        context.draw(
                            Text("\(minute)")
                                .font(.system(size: 9, weight: .medium, design: .rounded))
                                .foregroundStyle(Color.white.opacity(0.5)),
                            at: CGPoint(x: x, y: size.height - height - 12),
                            anchor: .center
                        )
                    }
                }
            }
            .frame(height: 54)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.18),
                        .init(color: .black, location: 0.82),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .overlay(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(ringColor)
                    .frame(width: 3, height: 27) // ends below the minute labels
                    .shadow(color: ringColor.opacity(0.6), radius: 4)
            }
            .contentShape(Rectangle())
            .gesture(drag)
        }
        
        private var controls: some View {
            HStack(spacing: 8) {
                ForEach(presets, id: \.self) { minutes in
                    Button("\(minutes)m") {
                        guard !countdown.running else { return }
                        Feedback.select()
                        settle(to: Double(minutes))
                    }
                    .buttonStyle(IslandChipStyle(selected: Int(scrub.rounded()) == minutes && !countdown.running, tint: accent))
                }
                Spacer()
                Button {
                    Sound.bottle.play(volume: 0.3)
                    countdown.reset()
                    scrub = max(1, countdown.duration / 60)
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .buttonStyle(IslandChipStyle())
                Button {
                    Feedback.select()
                    countdown.toggle()
                } label: {
                    Label(countdown.running ? "Pause" : "Start", systemImage: countdown.running ? "pause.fill" : "play.fill")
                }
                .buttonStyle(IslandChipStyle(selected: true, tint: accent))
            }
        }
        
        // MARK: Scrubbing
        
        /// Two-finger swipe on the trackpad (or the mouse wheel) moves the ruler like a drag.
        private func handleScroll(_ tick: ScrollTick) {
            guard !countdown.running else { return }
            if tick.dx != 0 {
                momentum?.cancel()
                momentum = nil
                // Swiping right slides the ruler right, so the time goes down (same as dragging).
                let delta = Double(tick.dx) / Double(pointsPerMinute) * (tick.precise ? 0.9 : 3)
                scrub = min(180, max(1, scrub - delta))
                commit()
            }
            let finished = tick.precise
            ? (tick.momentum.contains(.ended) || tick.phase.contains(.cancelled) || (tick.phase.contains(.ended) && tick.momentum.isEmpty))
            : true
            if finished { settle(to: scrub.rounded()) }
        }
        
        private var drag: some Gesture {
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    guard !countdown.running else { return }
                    momentum?.cancel()
                    momentum = nil
                    if dragStart == nil { dragStart = scrub }
                    // Dragging right slides the ruler right, so the time goes down.
                    let raw = (dragStart ?? scrub) - Double(value.translation.width / pointsPerMinute)
                    scrub = min(180, max(1, raw))
                    commit()
                }
                .onEnded { value in
                    guard !countdown.running, let start = dragStart else { return }
                    dragStart = nil
                    let flung = start - Double(value.predictedEndTranslation.width / pointsPerMinute)
                    settle(to: min(180, max(1, flung)).rounded())
                }
        }
        
        /// Coasts to the target with an ease-out, ticking past each minute.
        private func settle(to target: Double) {
            momentum?.cancel()
            let from = scrub
            let started = Date()
            let duration = 0.2 + min(0.7, abs(target - from) * 0.02)
            momentum = Task { @MainActor in
                while !Task.isCancelled {
                    let t = min(1, Date().timeIntervalSince(started) / duration)
                    scrub = from + (target - from) * (1 - pow(1 - t, 3))
                    commit()
                    if t >= 1 { break }
                    try? await Task.sleep(nanoseconds: 16_000_000)
                }
                if !Task.isCancelled {
                    scrub = target
                    commit()
                    momentum = nil
                }
            }
        }
        
        /// Applies the whole-minute value and plays a tick when it changes.
        private func commit() {
            let minutes = Int(scrub.rounded())
            guard minutes != lastTick else { return }
            lastTick = minutes
            Feedback.tick()
            countdown.setMinutes(minutes)
        }
    }
    
    struct IslandChipStyle: ButtonStyle {
        var selected = false
        var tint: Color = .white
        
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(selected ? tint : Color.white.opacity(0.8))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background {
                    if #available(macOS 26.0, *), selected {
                        Capsule()
                            .fill(.clear)
                            .glassEffect(
                                .regular.tint(tint.opacity(configuration.isPressed ? 0.38 : 0.22)),
                                in: Capsule()
                            )
                    } else {
                        Capsule().fill(
                            selected
                                ? tint.opacity(configuration.isPressed ? 0.38 : 0.22)
                                : Color.white.opacity(configuration.isPressed ? 0.2 : 0.08)
                        )
                    }
                }
                .clipShape(Capsule())
        }
    }
