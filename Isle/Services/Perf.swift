import AppKit
import Combine
import IOKit
import SwiftUI
import SystemConfiguration

// MARK: - Kinds

enum PerfKind: String, CaseIterable, Identifiable {
    case cpu, gpu, memory, network

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cpu: "CPU Overview"
        case .gpu: "GPU Overview"
        case .memory: "Memory Overview"
        case .network: "Network Overview"
        }
    }

    var symbol: String {
        switch self {
        case .cpu: "cpu"
        case .gpu: "display"
        case .memory: "memorychip"
        case .network: "arrow.up.arrow.down"
        }
    }

    var tint: Color {
        switch self {
        case .cpu: Color(red: 0.35, green: 0.65, blue: 1.00)
        case .gpu: Color(red: 0.85, green: 0.35, blue: 1.00)
        case .memory: Color(red: 0.30, green: 0.85, blue: 0.45)
        case .network: Color(red: 1.00, green: 0.62, blue: 0.20)
        }
    }
}

// MARK: - GPU

enum GPUReader {
    struct Reading: Sendable {
        var device = 0.0
        var renderer = 0.0
        var tiler = 0.0
        var name = "GPU"
        var cores = 0
    }

    /// Reads the accelerator's PerformanceStatistics from the IO registry (works on Apple Silicon).
    nonisolated static func read() -> Reading {
        var result = Reading()
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return result
        }
        defer { IOObjectRelease(iterator) }
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            var unmanaged: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(entry, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let dict = unmanaged?.takeRetainedValue() as? [String: Any] {
                if let perf = dict["PerformanceStatistics"] as? [String: Any] {
                    func number(_ key: String) -> Double { (perf[key] as? NSNumber)?.doubleValue ?? 0 }
                    result.device = max(result.device, number("Device Utilization %") / 100)
                    result.renderer = max(result.renderer, number("Renderer Utilization %") / 100)
                    result.tiler = max(result.tiler, number("Tiler Utilization %") / 100)
                }
                if let cores = dict["gpu-core-count"] as? NSNumber { result.cores = cores.intValue }
                if let model = dict["model"] as? String {
                    result.name = model
                } else if let data = dict["model"] as? Data, let text = String(data: data, encoding: .utf8) {
                    result.name = text.trimmingCharacters(in: .controlCharacters)
                }
            }
            IOObjectRelease(entry)
            entry = IOIteratorNext(iterator)
        }
        return result
    }
}

// MARK: - Models

struct RawProc: Sendable {
    var pid: Int32
    var cpu: Double
    var rss: Double
    var name: String
}

struct ProcInfo: Identifiable {
    let id: Int32
    let name: String
    let cpu: Double
    let rss: Double
    let icon: NSImage?
}

struct NetInterface: Identifiable {
    let id: String
    let label: String
    let active: Bool
    let ipv4: String
    let rx: UInt64
    let tx: UInt64
}

// MARK: - Sampling (only runs while a popover is open)

@MainActor
final class PerfDetails: ObservableObject {
    @Published var cpuUser = 0.0
    @Published var cpuSystem = 0.0
    @Published var cpuIdle = 1.0
    @Published var loadAverage: [Double] = [0, 0, 0]
    @Published var uptime: TimeInterval = 0
    let cores = ProcessInfo.processInfo.activeProcessorCount

    @Published var gpu = GPUReader.Reading()
    @Published var gpuAverage = 0.0
    @Published var gpuUpdated = Date()

    @Published var memApp = 0.0
    @Published var memCached = 0.0
    @Published var memWired = 0.0
    @Published var memCompressed = 0.0
    @Published var swapUsed = 0.0
    let memTotal = Double(ProcessInfo.processInfo.physicalMemory)

    @Published var down = 0.0
    @Published var up = 0.0
    @Published var peakDown = 0.0
    @Published var peakUp = 0.0
    @Published var totalDown: UInt64 = 0
    @Published var totalUp: UInt64 = 0
    @Published var interfaces: [NetInterface] = []

    @Published var byCPU: [ProcInfo] = []
    @Published var byMemory: [ProcInfo] = []

    var memUsed: Double { memApp + memWired + memCompressed }
    var memFree: Double { max(0, memTotal - memUsed) }

    private var timer: Timer?
    private var tickCount = 0
    private var previousTicks: (UInt32, UInt32, UInt32, UInt32)?
    private var gpuSum = 0.0
    private var gpuSamples = 0
    private var previousNet: [String: (rx: UInt32, tx: UInt32)] = [:]
    private var previousNetDate: Date?
    private var totals: [String: (rx: UInt64, tx: UInt64)] = [:]
    private lazy var friendly: [String: String] = Self.friendlyNames()

    func start() {
        guard timer == nil else { return }
        tickCount = 0
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [self] in self.tick() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        sampleCPU()
        sampleGPU()
        sampleMemory()
        sampleNetwork()
        if tickCount % 2 == 0 { sampleProcesses() }
        tickCount += 1
    }

    // MARK: CPU

    private func sampleCPU() {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return }
        let current = (info.cpu_ticks.0, info.cpu_ticks.1, info.cpu_ticks.2, info.cpu_ticks.3)
        if let p = previousTicks {
            let user = Double(current.0 &- p.0)
            let system = Double(current.1 &- p.1)
            let idle = Double(current.2 &- p.2)
            let nice = Double(current.3 &- p.3)
            let total = user + system + idle + nice
            if total > 0 {
                cpuUser = (user + nice) / total
                cpuSystem = system / total
                cpuIdle = idle / total
            }
        }
        previousTicks = current
        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)
        loadAverage = loads
        uptime = ProcessInfo.processInfo.systemUptime
    }

    // MARK: GPU

    private func sampleGPU() {
        let reading = GPUReader.read()
        gpu = reading
        gpuSum += reading.device
        gpuSamples += 1
        gpuAverage = gpuSum / Double(gpuSamples)
        gpuUpdated = Date()
    }

    // MARK: Memory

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
        let internalPages = UInt64(stats.internal_page_count)
        let purgeable = UInt64(stats.purgeable_count)
        memApp = Double(internalPages > purgeable ? internalPages - purgeable : 0) * page
        memCached = (Double(stats.external_page_count) + Double(stats.purgeable_count)) * page
        memWired = Double(stats.wire_count) * page
        memCompressed = Double(stats.compressor_page_count) * page
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
            swapUsed = Double(swap.xsu_used)
        }
    }

    // MARK: Network

    private func sampleNetwork() {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return }
        defer { freeifaddrs(pointer) }

        var current: [String: (rx: UInt32, tx: UInt32)] = [:]
        var running: Set<String> = []
        var ipv4: [String: String] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            let name = String(cString: item.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            guard let address = item.pointee.ifa_addr else { continue }
            let flags = Int32(item.pointee.ifa_flags)
            switch Int32(address.pointee.sa_family) {
            case AF_LINK:
                guard flags & IFF_UP != 0, let data = item.pointee.ifa_data else { continue }
                let network = data.assumingMemoryBound(to: if_data.self).pointee
                current[name] = (network.ifi_ibytes, network.ifi_obytes)
                if flags & IFF_RUNNING != 0 { running.insert(name) }
            case AF_INET:
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    ipv4[name] = String(cString: host)
                }
            default:
                break
            }
        }

        let now = Date()
        var rxRate: UInt64 = 0
        var txRate: UInt64 = 0
        for (name, value) in current {
            guard let previous = previousNet[name] else { continue }
            let rx = UInt64(value.rx &- previous.rx)
            let tx = UInt64(value.tx &- previous.tx)
            var entry = totals[name] ?? (0, 0)
            entry.rx += rx
            entry.tx += tx
            totals[name] = entry
            if name.hasPrefix("en") {
                rxRate += rx
                txRate += tx
            }
        }
        if let date = previousNetDate {
            let dt = now.timeIntervalSince(date)
            if dt > 0 {
                down = Double(rxRate) / dt
                up = Double(txRate) / dt
                peakDown = max(peakDown, down)
                peakUp = max(peakUp, up)
            }
        }
        previousNet = current
        previousNetDate = now
        totalDown = totals.filter { $0.key.hasPrefix("en") }.values.reduce(0) { $0 + $1.rx }
        totalUp = totals.filter { $0.key.hasPrefix("en") }.values.reduce(0) { $0 + $1.tx }
        interfaces = current.keys.sorted().prefix(6).map { name in
            NetInterface(
                id: name,
                label: friendly[name] ?? name,
                active: running.contains(name) && ipv4[name] != nil,
                ipv4: ipv4[name] ?? "—",
                rx: totals[name]?.rx ?? 0,
                tx: totals[name]?.tx ?? 0
            )
        }
    }

    private static func friendlyNames() -> [String: String] {
        var map: [String: String] = [:]
        guard let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return map }
        for interface in all {
            if let bsd = SCNetworkInterfaceGetBSDName(interface) as String?,
               let name = SCNetworkInterfaceGetLocalizedDisplayName(interface) as String? {
                map[bsd] = name
            }
        }
        return map
    }

    // MARK: Processes

    private func sampleProcesses() {
        Task.detached(priority: .utility) { [self] in
            let raw = Self.readProcesses()
            await self.applyProcesses(raw)
        }
    }

    private func applyProcesses(_ raw: [RawProc]) {
        func build(_ list: [RawProc]) -> [ProcInfo] {
            list.prefix(6).map { proc in
                let app = NSRunningApplication(processIdentifier: proc.pid)
                return ProcInfo(id: proc.pid, name: app?.localizedName ?? proc.name, cpu: proc.cpu, rss: proc.rss, icon: app?.icon)
            }
        }
        byCPU = build(raw.sorted { $0.cpu > $1.cpu })
        byMemory = build(raw.sorted { $0.rss > $1.rss })
    }

    private nonisolated static func readProcesses() -> [RawProc] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-Aceo", "pid=,pcpu=,rss=,comm="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        var result: [RawProc] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count == 4, let pid = Int32(parts[0]), let cpu = Double(parts[1]), let rss = Double(parts[2]) else { continue }
            result.append(RawProc(pid: pid, cpu: cpu, rss: rss * 1024, name: String(parts[3])))
        }
        return result
    }
}

// MARK: - Formatting helpers

extension Formatters {
    static func size(_ bytes: Double) -> String {
        let gb = bytes / 1_073_741_824
        if gb >= 1 { return String(format: "%.2f GB", gb) }
        let mb = bytes / 1_048_576
        if mb >= 1 { return String(format: "%.0f MB", mb) }
        return String(format: "%.0f KB", bytes / 1024)
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1_048_576 { return String(format: "%.1f MB/s", bytesPerSecond / 1_048_576) }
        if bytesPerSecond >= 1024 { return String(format: "%.0f KB/s", bytesPerSecond / 1024) }
        return String(format: "%.0f B/s", bytesPerSecond)
    }

    static func percent1(_ value: Double) -> String {
        String(format: "%.1f%%", value * 100)
    }

    static func uptime(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let days = total / 86_400
        let hours = (total % 86_400) / 3600
        let minutes = (total % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)min" }
        return "\(minutes)min"
    }
}

// MARK: - Popover UI

struct PerfRing<Center: View>: View {
    var segments: [(value: Double, color: Color)]
    var track: Color = Color.white.opacity(0.1)
    var lineWidth: CGFloat = 9
    @ViewBuilder var center: () -> Center

    var body: some View {
        ZStack {
            Circle().stroke(track, lineWidth: lineWidth)
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                let start = segments.prefix(index).reduce(0) { $0 + $1.value }
                Circle()
                    .trim(from: min(1, start), to: min(1, start + max(segment.value, 0.0005)))
                    .stroke(segment.color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))
                    .rotationEffect(.degrees(-90))
            }
            center()
        }
        .animation(.easeOut(duration: 0.4), value: segments.map { $0.value })
    }
}

struct PerfPopoverView: View {
    let kind: PerfKind
    @ObservedObject var details: PerfDetails
    var close: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 6) {
                        Image(systemName: kind.symbol).foregroundStyle(kind.tint)
                        Text(kind.title).font(.system(size: 14, weight: .semibold))
                    }
                    switch kind {
                    case .cpu: cpu
                    case .gpu: gpu
                    case .memory: memory
                    case .network: network
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 20, height: 20)
                    .background(Color.white.opacity(0.12))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(12)
        }
        .frame(width: 320, height: 430)
        .background(Color(white: 0.07))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    // MARK: CPU

    private var cpu: some View {
        let active = 1 - details.cpuIdle
        let load1 = details.loadAverage[0]
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                PerfRing(segments: [(details.cpuSystem, .red), (details.cpuUser, kind.tint)], lineWidth: 10) {
                    VStack(spacing: 1) {
                        Text(Formatters.percent1(active)).font(.system(size: 20, weight: .semibold, design: .rounded))
                        Text("Active").font(.system(size: 9)).foregroundStyle(.white.opacity(0.5))
                    }
                }
                .frame(width: 118, height: 118)
                PerfRing(segments: [(min(1, load1 / Double(max(details.cores, 1))), Color(red: 1.0, green: 0.75, blue: 0.25))], lineWidth: 7) {
                    VStack(spacing: 1) {
                        Text(String(format: "%.2f", load1)).font(.system(size: 14, weight: .semibold, design: .rounded))
                        Text("Load 1m").font(.system(size: 8)).foregroundStyle(.white.opacity(0.5))
                    }
                }
                .frame(width: 80, height: 80)
            }
            section("Usage") {
                legend(.red, "System", Formatters.percent1(details.cpuSystem))
                legend(kind.tint, "User", Formatters.percent1(details.cpuUser))
                legend(.gray, "Idle", Formatters.percent1(details.cpuIdle))
                legend(.white, "Active", Formatters.percent1(active))
            }
            section("System") {
                info("Logical cores", "\(details.cores)")
                info("Uptime", Formatters.uptime(details.uptime))
                info("Load 1m", String(format: "%.2f", details.loadAverage[0]))
                info("Load 5m", String(format: "%.2f", details.loadAverage[1]))
                info("Load 15m", String(format: "%.2f", details.loadAverage[2]))
            }
            processes(details.byCPU) { String(format: "%.1f%%", $0.cpu) }
        }
    }

    // MARK: GPU

    private var gpu: some View {
        let g = details.gpu
        return VStack(alignment: .leading, spacing: 16) {
            Text("Engine Utilization").font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
            HStack(spacing: 12) {
                PerfRing(segments: [(g.renderer, kind.tint)], lineWidth: 6) {
                    Text(Formatters.percent1(g.renderer)).font(.system(size: 10, weight: .semibold, design: .rounded))
                }
                .frame(width: 70, height: 70)
                PerfRing(segments: [(g.device, kind.tint)], lineWidth: 10) {
                    VStack(spacing: 1) {
                        Text(Formatters.percent1(g.device)).font(.system(size: 18, weight: .semibold, design: .rounded))
                        Text("Active").font(.system(size: 9)).foregroundStyle(.white.opacity(0.5))
                    }
                }
                .frame(width: 112, height: 112)
                PerfRing(segments: [(g.tiler, kind.tint.opacity(0.7))], lineWidth: 6) {
                    Text(Formatters.percent1(g.tiler)).font(.system(size: 10, weight: .semibold, design: .rounded))
                }
                .frame(width: 70, height: 70)
            }
            section("Engines") {
                legend(kind.tint, "Render", Formatters.percent1(g.renderer))
                legend(kind.tint.opacity(0.7), "Tiler", Formatters.percent1(g.tiler))
                legend(.white, "Device", Formatters.percent1(g.device))
            }
            section("Averages") {
                info("Session avg", Formatters.percent1(details.gpuAverage))
                info("Last updated", details.gpuUpdated.formatted(date: .omitted, time: .standard))
            }
            section("Device") {
                info("GPU", g.name)
                info("Cores", g.cores > 0 ? "\(g.cores)" : "—")
                info("Temperature", "—")
            }
            processes(details.byCPU) { String(format: "%.1f%%", $0.cpu) }
        }
    }

    // MARK: Memory

    private var memory: some View {
        let total = max(details.memTotal, 1)
        return VStack(alignment: .leading, spacing: 16) {
            PerfRing(segments: [(details.memUsed / total, kind.tint)], lineWidth: 12) {
                VStack(spacing: 1) {
                    Text(Formatters.percent1(details.memUsed / total)).font(.system(size: 22, weight: .semibold, design: .rounded))
                    Text("Used").font(.system(size: 9)).foregroundStyle(.white.opacity(0.5))
                }
            }
            .frame(width: 130, height: 130)
            .frame(maxWidth: .infinity)
            section("Memory") {
                legend(kind.tint, "Used", Formatters.size(details.memUsed))
                legend(.gray, "Free", Formatters.size(details.memFree))
                info("Total", Formatters.size(details.memTotal))
            }
            section("Breakdown") {
                legend(kind.tint, "App", "\(Formatters.size(details.memApp)) · \(Formatters.percent1(details.memApp / total))")
                legend(Color(red: 0.4, green: 0.7, blue: 1.0), "Cached", "\(Formatters.size(details.memCached)) · \(Formatters.percent1(details.memCached / total))")
                legend(Color(red: 1.0, green: 0.7, blue: 0.3), "Wired", "\(Formatters.size(details.memWired)) · \(Formatters.percent1(details.memWired / total))")
                legend(Color(red: 1.0, green: 0.45, blue: 0.45), "Compressed", "\(Formatters.size(details.memCompressed)) · \(Formatters.percent1(details.memCompressed / total))")
                info("Swap used", Formatters.size(details.swapUsed))
            }
            processes(details.byMemory) { Formatters.size($0.rss) }
        }
    }

    // MARK: Network

    private var network: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                rateTile("Download", details.down, "arrow.down", Color(red: 1.0, green: 0.62, blue: 0.20))
                rateTile("Upload", details.up, "arrow.up", Color(red: 0.35, green: 0.75, blue: 1.0))
            }
            section("Session") {
                info("Peak down", Formatters.speed(details.peakDown))
                info("Peak up", Formatters.speed(details.peakUp))
                info("Downloaded", Formatters.size(Double(details.totalDown)))
                info("Uploaded", Formatters.size(Double(details.totalUp)))
            }
            Text("Interfaces").font(.system(size: 12, weight: .semibold))
            VStack(spacing: 8) {
                ForEach(details.interfaces) { item in
                    HStack(spacing: 10) {
                        Image(systemName: item.id.hasPrefix("bridge") ? "point.3.connected.trianglepath.dotted" : "wifi")
                            .foregroundStyle(item.active ? kind.tint : .white.opacity(0.35))
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(item.label).font(.system(size: 12, weight: .medium))
                                if item.active {
                                    Text("Active")
                                        .font(.system(size: 8, weight: .bold))
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(kind.tint.opacity(0.25))
                                        .clipShape(Capsule())
                                        .foregroundStyle(kind.tint)
                                }
                            }
                            Text("\(item.ipv4) · ↓ \(Formatters.size(Double(item.rx))) ↑ \(Formatters.size(Double(item.tx)))")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.white.opacity(0.45))
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(10)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
    }

    // MARK: Pieces

    private func rateTile(_ title: String, _ value: Double, _ symbol: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(color)
            Text(Formatters.speed(value)).font(.system(size: 17, weight: .semibold, design: .rounded)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(0.45))
            content()
        }
    }

    private func legend(_ color: Color, _ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(title).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.75))
            Spacer()
            Text(value).font(.system(size: 11.5, weight: .medium, design: .monospaced))
        }
    }

    private func info(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.6))
            Spacer()
            Text(value).font(.system(size: 11.5, weight: .medium, design: .monospaced)).lineLimit(1)
        }
    }

    private func processes(_ list: [ProcInfo], value: @escaping (ProcInfo) -> String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().overlay(Color.white.opacity(0.08))
            Text("Top Processes").font(.system(size: 12, weight: .semibold))
            ForEach(list) { proc in
                HStack(spacing: 10) {
                    Group {
                        if let icon = proc.icon {
                            Image(nsImage: icon).resizable().scaledToFit()
                        } else {
                            Image(systemName: "square").foregroundStyle(kind.tint)
                        }
                    }
                    .frame(width: 20, height: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(proc.name).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                        Text(Formatters.size(proc.rss)).font(.system(size: 9)).foregroundStyle(.white.opacity(0.4))
                    }
                    Spacer()
                    Text(value(proc)).font(.system(size: 11.5, weight: .semibold, design: .monospaced)).foregroundStyle(kind.tint)
                }
            }
            if list.isEmpty {
                Text("Reading processes…").font(.system(size: 10)).foregroundStyle(.white.opacity(0.4))
            }
        }
    }
}
