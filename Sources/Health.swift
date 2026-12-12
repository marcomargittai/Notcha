import AppKit
import SwiftUI
import Darwin
import IOKit
import CoreWLAN

// MARK: - Mac Health: a small control center for the Mac's health, in the menu bar

/// The menu bar item and its popover.
final class HealthMenu: NSObject, NSPopoverDelegate {
    static let shared = HealthMenu()
    private var item: NSStatusItem?
    private let popover = NSPopover()
    private var iconTimer: Timer?
    private var lastSymbol = ""

    func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "NotchaHealth"
        item.behavior = .removalAllowed                     // ⌘-drag it out of the menu bar to hide it
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.toolTip = "Mac Health"
        self.item = item
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: HealthView().environmentObject(HealthModel.shared))
        updateIcon()
        // cheap: memory pressure only, so the icon can warn you
        iconTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.updateIcon() }
    }

    private func updateIcon() {
        let p = MemorySampler.pressureLevel()
        let name = p >= 4 ? "gauge.with.dots.needle.100percent" : p >= 2 ? "gauge.with.dots.needle.67percent" : "gauge.with.dots.needle.33percent"
        guard name != lastSymbol else { return }
        lastSymbol = name
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Mac Health")
        img?.isTemplate = true
        item?.button?.image = img
    }

    @objc private func toggle() {
        guard let b = item?.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        HealthModel.shared.opened()
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func close() { popover.performClose(nil) }

    func popoverDidClose(_ notification: Notification) { HealthModel.shared.closed() }
}

// MARK: - Readings

struct MemoryInfo {
    var total: UInt64 = 0, used: UInt64 = 0, app: UInt64 = 0, wired: UInt64 = 0
    var compressed: UInt64 = 0, cached: UInt64 = 0, swap: UInt64 = 0
    var pressure: Int = 1               // 1 normal, 2 warning, 4 critical (the kernel's own verdict)
}

enum MemorySampler {
    static func pressureLevel() -> Int {
        var lvl: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &lvl, &size, nil, 0) == 0 ? Int(lvl) : 1
    }

    static func read() -> MemoryInfo {
        var m = MemoryInfo()
        m.total = ProcessInfo.processInfo.physicalMemory
        var s = vm_statistics64()
        var n = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &s) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &n) }
        }
        if kr == KERN_SUCCESS {
            let page = UInt64(vm_kernel_page_size)
            let inner = UInt64(s.internal_page_count), purgeable = UInt64(s.purgeable_count)
            m.app = (inner > purgeable ? inner - purgeable : 0) * page
            m.wired = UInt64(s.wire_count) * page
            m.compressed = UInt64(s.compressor_page_count) * page
            m.cached = (UInt64(s.external_page_count) + purgeable) * page
            m.used = min(m.total, m.app + m.wired + m.compressed)     // what Activity Monitor calls "Memory Used"
        }
        var xsw = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &xsw, &size, nil, 0) == 0 { m.swap = xsw.xsu_used }
        m.pressure = pressureLevel()
        return m
    }
}

/// One app (all its helper processes added up) or one command-line program.
struct AppUsage: Identifiable {
    var id: String                       // the app bundle path, or the program name
    var name: String
    var bundlePath: String?
    var memory: UInt64
    var cpu: Double                      // percent of one core
    var pids: [pid_t]
    var canQuit: Bool
}

final class ProcessSampler {
    private var lastCPU: [pid_t: UInt64] = [:]
    private var lastAt: UInt64 = 0
    private let timebase: (n: UInt64, d: UInt64) = {
        var t = mach_timebase_info_data_t(); mach_timebase_info(&t)
        return (UInt64(t.numer), UInt64(max(1, t.denom)))
    }()

    func sample() -> [AppUsage] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let got = pids.withUnsafeMutableBufferPointer {
            proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size))
        }
        let now = mach_absolute_time()
        let elapsedNs = Double((now - lastAt) * timebase.n / timebase.d)
        let first = lastAt == 0
        var nextCPU: [pid_t: UInt64] = [:]
        var groups: [String: AppUsage] = [:]
        let me = getpid()
        var buf = [CChar](repeating: 0, count: 4096)

        for pid in pids.prefix(Int(max(0, got))) where pid > 0 {
            var ri = rusage_info_v4()
            let r = withUnsafeMutablePointer(to: &ri) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard r == 0 else { continue }               // someone else's process
            guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { continue }
            let path = String(cString: buf)
            let cpuNs = (ri.ri_user_time + ri.ri_system_time) * timebase.n / timebase.d
            nextCPU[pid] = cpuNs
            var cpu = 0.0
            if !first, let prev = lastCPU[pid], cpuNs >= prev, elapsedNs > 0 { cpu = Double(cpuNs - prev) / elapsedNs * 100 }

            let key: String, name: String, bundle: String?
            if let r = path.range(of: ".app/") {
                bundle = String(path[..<r.lowerBound]) + ".app"
                key = bundle!
                name = FileManager.default.displayName(atPath: bundle!).replacingOccurrences(of: ".app", with: "")
                    .replacingOccurrences(of: "^claude$", with: "Claude Code", options: .regularExpression)
            } else {
                bundle = nil
                name = (path as NSString).lastPathComponent
                key = name
            }
            var g = groups[key] ?? AppUsage(id: key, name: name, bundlePath: bundle, memory: 0, cpu: 0, pids: [], canQuit: false)
            g.memory += ri.ri_phys_footprint
            g.cpu += cpu
            g.pids.append(pid)
            if pid == me { g.canQuit = false }
            groups[key] = g
        }
        lastCPU = nextCPU
        lastAt = now

        let running = NSWorkspace.shared.runningApplications
        return groups.values.map { g in
            var g = g
            if let b = g.bundlePath, !g.pids.contains(me), !b.hasPrefix("/System/Library/CoreServices") {
                g.canQuit = running.contains { $0.bundleURL?.path == b }
            }
            return g
        }
    }
}

struct BatteryInfo { var health: Double; var cycles: Int; var charge: Int; var charging: Bool }

enum SystemSampler {
    private static var lastTicks: (busy: UInt64, total: UInt64)?

    /// Whole-machine CPU use since the last call, 0…100.
    static func cpuLoad() -> Double {
        var info = host_cpu_load_info()
        var n = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &n) }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let t = info.cpu_ticks
        let user = UInt64(t.0), sys = UInt64(t.1), idle = UInt64(t.2), nice = UInt64(t.3)
        let busy = user + sys + nice, total = busy + idle
        defer { lastTicks = (busy, total) }
        guard let l = lastTicks, total > l.total else { return 0 }
        return Double(busy - l.busy) / Double(total - l.total) * 100
    }

    static func battery() -> BatteryInfo? {
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard s != 0 else { return nil }
        defer { IOObjectRelease(s) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(s, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let d = props?.takeRetainedValue() as? [String: Any] else { return nil }
        let design = d["DesignCapacity"] as? Int ?? 0
        let maxRaw = d["AppleRawMaxCapacity"] as? Int ?? d["NominalChargeCapacity"] as? Int ?? 0
        guard design > 0 else { return nil }
        return BatteryInfo(health: min(1, Double(maxRaw) / Double(design)),
                           cycles: d["CycleCount"] as? Int ?? 0,
                           charge: d["CurrentCapacity"] as? Int ?? 0,
                           charging: d["IsCharging"] as? Bool ?? false)
    }

    static func modelName() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var b = [CChar](repeating: 0, count: max(1, size))
        sysctlbyname("hw.model", &b, &size, nil, 0)
        let id = String(cString: b)
        if id.hasPrefix("MacBookPro") { return "MacBook Pro" }
        if id.hasPrefix("MacBookAir") { return "MacBook Air" }
        if id.hasPrefix("Mac") && id.contains(",") {
            // Apple Silicon ids ("Mac15,3") don't say which Mac; the host name usually does
            return Host.current().localizedName ?? "Mac"
        }
        return id.isEmpty ? "Mac" : id
    }
}

// MARK: - Storage cleanup

struct CleanupGroup: Identifiable {
    enum Kind { case caches, logs, xcode, packages, installers, trash }
    var kind: Kind
    var id: Kind { kind }
    var title: String
    var detail: String
    var symbol: String
    var items: [URL]                    // what gets removed
    var size: UInt64
    var undoable: Bool                  // moved to the Trash instead of deleted
}

enum StorageScanner {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static func url(_ p: String) -> URL { home.appendingPathComponent(p) }

    static func children(_ dir: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [])) ?? []
    }

    /// Allocated size on disk (clones and sparse files counted as they really take space).
    static func size(of u: URL) -> UInt64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let v = try? u.resourceValues(forKeys: keys) else { return 0 }
        if v.isSymbolicLink == true { return 0 }
        if v.isDirectory != true { return UInt64(v.totalFileAllocatedSize ?? 0) }
        var total: UInt64 = 0
        let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true })
        while let f = e?.nextObject() as? URL {
            if let s = try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize { total += UInt64(s) }
        }
        return total
    }

    static func scan() -> [CleanupGroup] {
        let fm = FileManager.default
        var out: [CleanupGroup] = []
        // apps that are open keep using their cache: leave those (and Apple's own) alone
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier?.lowercased() })
        let caches = children(url("Library/Caches")).filter {
            let n = $0.lastPathComponent.lowercased()
            return !n.hasPrefix("com.apple.") && !running.contains(n) && n != (ownBundleID.lowercased())
        }
        out.append(group(.caches, "App caches", "Rebuilt automatically when apps need them. Open apps are skipped.", "archivebox", caches, undoable: false))

        out.append(group(.logs, "Logs", "Old diagnostic logs from apps.", "doc.text", children(url("Library/Logs")), undoable: false))

        var xcode: [URL] = []
        for p in ["Library/Developer/Xcode/DerivedData", "Library/Developer/Xcode/iOS DeviceSupport",
                  "Library/Developer/Xcode/watchOS DeviceSupport", "Library/Developer/CoreSimulator/Caches"] {
            xcode += children(url(p))
        }
        out.append(group(.xcode, "Xcode build data", "Build products and device symbols. Xcode recreates them.", "hammer", xcode, undoable: false))

        let pkgs = [".npm/_cacache", "Library/pnpm/store", ".bun/install/cache", ".gradle/caches", ".cargo/registry/cache"]
            .map(url).filter { fm.fileExists(atPath: $0.path) }
        out.append(group(.packages, "Developer package caches", "npm, pnpm, bun, Gradle, Cargo downloads. Fetched again when needed.", "shippingbox", pkgs, undoable: false))

        let installers = children(url("Downloads")).filter { ["dmg", "pkg", "mpkg", "xip"].contains($0.pathExtension.lowercased()) }
        out.append(group(.installers, "Installers in Downloads", "Disk images and packages you already installed. Moved to the Trash.", "arrow.down.app", installers, undoable: true))

        let trash = url(".Trash")
        let tsize = size(of: trash)
        if tsize > 0 {
            out.append(CleanupGroup(kind: .trash, title: "Trash", detail: "Empties the Trash for good.", symbol: "trash",
                                    items: [trash], size: tsize, undoable: false))
        }
        return out.filter { $0.size > 5_000_000 }
    }

    private static func group(_ k: CleanupGroup.Kind, _ t: String, _ d: String, _ s: String, _ items: [URL], undoable: Bool) -> CleanupGroup {
        CleanupGroup(kind: k, title: t, detail: d, symbol: s, items: items, size: items.reduce(0) { $0 + size(of: $1) }, undoable: undoable)
    }

    /// Removes a group's items. Returns the bytes freed.
    static func clean(_ g: CleanupGroup) -> UInt64 {
        let fm = FileManager.default
        if g.kind == .trash {
            var err: NSDictionary?
            NSAppleScript(source: "tell application \"Finder\" to empty trash")?.executeAndReturnError(&err)
            if err == nil { return g.size }
            // no Automation permission for Finder: try directly (works with Full Disk Access)
            for f in children(g.items[0]) { try? fm.removeItem(at: f) }
            return g.size - min(g.size, size(of: g.items[0]))
        }
        var freed: UInt64 = 0
        for u in g.items {
            let s = size(of: u)
            do {
                if g.undoable { try fm.trashItem(at: u, resultingItemURL: nil) } else { try fm.removeItem(at: u) }
                freed += s
            } catch { /* in use or protected: skip it */ }
        }
        return freed
    }

    static func disk() -> (free: UInt64, total: UInt64) {
        let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        return (UInt64(max(0, v?.volumeAvailableCapacityForImportantUsage ?? 0)), UInt64(max(0, v?.volumeTotalCapacity ?? 0)))
    }

    /// Files over 1 GB in your home folder, via Spotlight (fast, no extra permissions).
    static func largeFiles() -> [(url: URL, size: UInt64)] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        p.arguments = ["-onlyin", home.path, "kMDItemFSSize > 1000000000"]
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let paths = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        return paths
            .filter { !$0.contains("/Library/") && !$0.contains("/.Trash/") && !$0.contains(".app/") }
            .map { URL(fileURLWithPath: $0) }
            .compactMap { u in
                guard let v = try? u.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isDirectoryKey]), v.isDirectory != true else { return nil }
                return (u, UInt64(v.totalFileAllocatedSize ?? 0))
            }
            .sorted { $0.size > $1.size }
            .prefix(12).map { $0 }
    }
}

// MARK: - Speed test

struct SpeedResult { var down: Double; var up: Double; var rpm: Int; var latency: Double }

enum WiFiInfo {
    /// (signal in dBm, transmit rate in Mbps), nil when not on Wi-Fi.
    static func read() -> (rssi: Int, rate: Double)? {
        guard let i = CWWiFiClient.shared().interface(), i.powerOn(), i.rssiValue() != 0 else { return nil }
        return (i.rssiValue(), i.transmitRate())
    }
    static func quality(_ rssi: Int) -> String {
        rssi >= -55 ? "Excellent" : rssi >= -67 ? "Good" : rssi >= -75 ? "Fair" : "Weak"
    }
}

// MARK: - Model

final class HealthModel: ObservableObject {
    static let shared = HealthModel()

    enum Page { case home, memory, storage, network, claude }
    @Published var page: Page = .home

    @Published var memory = MemoryInfo()
    @Published var cpu: Double = 0
    @Published var apps: [AppUsage] = []
    @Published var battery: BatteryInfo?
    @Published var thermal: ProcessInfo.ThermalState = .nominal
    @Published var disk: (free: UInt64, total: UInt64) = (0, 0)
    @Published var memoryHistory: [Double] = []

    @Published var cleanup: [CleanupGroup] = []
    @Published var selected: Set<CleanupGroup.Kind> = [.caches, .logs, .xcode, .packages]
    @Published var scanning = false
    @Published var cleaning = false
    @Published var lastFreed: UInt64?
    @Published var largeFiles: [(url: URL, size: UInt64)] = []

    @Published var speed: SpeedResult?
    @Published var speedRunning = false
    @Published var speedStarted: Date?
    @Published var speedError: String?
    @Published var wifi: (rssi: Int, rate: Double)?

    @Published var advice: String = ""
    @Published var adviceRunning = false
    @Published var adviceError: String?

    @Published var quitting: Set<String> = []

    let model = SystemSampler.modelName()
    private let procs = ProcessSampler()
    private var timer: Timer?
    private let queue = DispatchQueue(label: "health.sample", qos: .utility)
    private var speedProc: Process?
    private var adviceProc: Process?

    func opened() {
        page = .home
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        if cleanup.isEmpty { scanStorage() }
    }

    func closed() {
        timer?.invalidate(); timer = nil
    }

    func refresh() {
        queue.async { [weak self] in
            guard let self else { return }
            let m = MemorySampler.read()
            let c = SystemSampler.cpuLoad()
            let a = self.procs.sample()
            let b = SystemSampler.battery()
            let d = StorageScanner.disk()
            let w = WiFiInfo.read()
            DispatchQueue.main.async {
                self.memory = m
                self.cpu = c
                self.apps = a
                self.battery = b
                self.disk = d
                self.wifi = w
                self.thermal = ProcessInfo.processInfo.thermalState
                self.memoryHistory.append(m.total > 0 ? Double(m.used) / Double(m.total) : 0)
                if self.memoryHistory.count > 40 { self.memoryHistory.removeFirst() }
            }
        }
    }

    var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // memory

    var topByMemory: [AppUsage] { Array(apps.sorted { $0.memory > $1.memory }.prefix(8)) }
    var topByCPU: [AppUsage] { Array(apps.filter { $0.cpu >= 1 }.sorted { $0.cpu > $1.cpu }.prefix(5)) }

    func quit(_ a: AppUsage, force: Bool = false) {
        guard let b = a.bundlePath else { return }
        let targets = NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.path == b }
        quitting.insert(a.id)
        for t in targets { _ = force ? t.forceTerminate() : t.terminate() }
        // apps with unsaved work ask first; if it's still there after a while, offer Force Quit
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            self?.quitting.remove(a.id)
            self?.refresh()
        }
    }

    // storage

    func scanStorage() {
        guard !scanning else { return }
        scanning = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let groups = StorageScanner.scan()
            let large = StorageScanner.largeFiles()
            DispatchQueue.main.async {
                self?.cleanup = groups
                self?.largeFiles = large
                self?.scanning = false
            }
        }
    }

    var selectedSize: UInt64 { cleanup.filter { selected.contains($0.kind) }.reduce(0) { $0 + $1.size } }

    func cleanSelected() {
        let groups = cleanup.filter { selected.contains($0.kind) }
        guard !groups.isEmpty, !cleaning else { return }
        cleaning = true
        lastFreed = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let freed = groups.reduce(UInt64(0)) { $0 + StorageScanner.clean($1) }
            DispatchQueue.main.async {
                self?.cleaning = false
                self?.lastFreed = freed
                self?.cleanup = []
                self?.scanStorage()
                self?.refresh()
            }
        }
    }

    func trash(_ u: URL) {
        try? FileManager.default.trashItem(at: u, resultingItemURL: nil)
        largeFiles.removeAll { $0.url == u }
        refresh()
    }

    // network

    func runSpeedTest() {
        guard !speedRunning else { return }
        speedRunning = true
        speedError = nil
        speedStarted = Date()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/networkQuality")
        p.arguments = ["-c", "-M", "25"]
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        speedProc = p
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do { try p.run() } catch {
                DispatchQueue.main.async { self?.speedRunning = false; self?.speedError = "Couldn't start the test." }
                return
            }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            func num(_ k: String) -> Double { (j[k] as? NSNumber)?.doubleValue ?? 0 }
            let down = num("dl_throughput"), up = num("ul_throughput")
            let rpm = Int(num("responsiveness") > 0 ? num("responsiveness") : num("dl_responsiveness"))
            let lat = num("base_rtt")
            DispatchQueue.main.async {
                self?.speedRunning = false
                self?.speedProc = nil
                if down > 0 || up > 0 {
                    self?.speed = SpeedResult(down: down / 1e6, up: up / 1e6, rpm: rpm, latency: lat)
                } else if p.terminationReason != .uncaughtSignal {
                    self?.speedError = "No connection to the test server."
                }
            }
        }
    }

    func stopSpeedTest() { speedProc?.terminate() }

    // Claude checkup

    func snapshotText() -> String {
        let gb = { (b: UInt64) in String(format: "%.1f GB", Double(b) / 1e9) }
        var s = "Mac: \(model), up \(Fmt.duration(uptime)).\n"
        s += "Memory: \(gb(memory.used)) used of \(gb(memory.total)) (apps \(gb(memory.app)), wired \(gb(memory.wired)), compressed \(gb(memory.compressed)), file cache \(gb(memory.cached))), swap used \(gb(memory.swap)), pressure \(Fmt.pressure(memory.pressure)).\n"
        s += "CPU: \(Int(cpu))% overall, thermal state \(Fmt.thermal(thermal)).\n"
        s += "Top apps by memory: " + topByMemory.map { "\($0.name) \(gb($0.memory)) (\(Int($0.cpu))% CPU)" }.joined(separator: "; ") + ".\n"
        s += "Disk: \(gb(disk.free)) free of \(gb(disk.total)).\n"
        if !cleanup.isEmpty { s += "Cleanable: " + cleanup.map { "\($0.title) \(gb($0.size))" }.joined(separator: "; ") + ".\n" }
        if !largeFiles.isEmpty { s += "Largest files: " + largeFiles.prefix(6).map { "\($0.url.lastPathComponent) \(gb($0.size))" }.joined(separator: "; ") + ".\n" }
        if let b = battery { s += "Battery: \(Int(b.health * 100))% health, \(b.cycles) cycles.\n" }
        if let w = wifi { s += "Wi-Fi: \(w.rssi) dBm, \(Int(w.rate)) Mbps link.\n" }
        if let sp = speed { s += "Speed test: \(Int(sp.down)) Mbps down, \(Int(sp.up)) Mbps up, \(sp.rpm) RPM responsiveness.\n" }
        return s
    }

    func askClaude(_ question: String? = nil) {
        guard !adviceRunning else { return }
        guard let cli = QuickChat.cliURL() else { adviceError = "Claude Code isn't installed."; return }
        adviceRunning = true
        adviceError = nil
        advice = ""
        let q = question?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = """
        You are a calm, practical Mac technician inside a tiny menu bar health panel. Here is a live snapshot of this Mac:

        \(snapshotText())
        \((q?.isEmpty == false) ? "The user asks: \(q!)" : "Give a quick checkup.")

        Answer in at most 6 short bullet points, most useful first. Be specific to the numbers above (name the apps and sizes). \
        Be honest: macOS uses free RAM as cache on purpose, so only memory pressure, swap and specific heavy apps matter. \
        Say what to do, not theory. If everything looks healthy, say so in one line. Plain markdown bullets, no headings.
        """
        let p = Process()
        p.executableURL = cli
        p.arguments = ["-p", prompt, "--output-format", "text", "--no-session-persistence",
                       "--disallowedTools", "Bash", "Edit", "Write", "NotebookEdit", "WebFetch", "WebSearch", "Task"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        for k in env.keys where k.hasPrefix("CLAUDE_CODE_") || k == "CLAUDECODE" { env[k] = nil }
        env["__CFBundleIdentifier"] = ownBundleID          // the notch knows this run is ours, not one of your chats
        p.environment = env
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        adviceProc = p
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty, let s = String(data: d, encoding: .utf8) else { return }
            DispatchQueue.main.async { self?.advice += s }
        }
        p.terminationHandler = { [weak self] p in
            out.fileHandleForReading.readabilityHandler = nil
            let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            DispatchQueue.main.async {
                self?.adviceRunning = false
                self?.adviceProc = nil
                if p.terminationStatus != 0, self?.advice.isEmpty == true {
                    self?.adviceError = e.isEmpty ? "Claude didn't answer." : String(e.prefix(200))
                }
            }
        }
        do { try p.run() } catch { adviceRunning = false; adviceError = "Couldn't start Claude." }
    }

    func stopClaude() { adviceProc?.terminate() }
}

// MARK: - Formatting

enum Fmt {
    static func bytes(_ b: UInt64) -> String {
        let f = ByteCountFormatter(); f.countStyle = .memory; f.allowedUnits = [.useMB, .useGB, .useTB]
        return f.string(fromByteCount: Int64(b))
    }
    static func disk(_ b: UInt64) -> String {
        let f = ByteCountFormatter(); f.countStyle = .file; f.allowedUnits = [.useMB, .useGB, .useTB]
        return f.string(fromByteCount: Int64(b))
    }
    static func duration(_ t: TimeInterval) -> String {
        let d = Int(t) / 86400, h = Int(t) % 86400 / 3600, m = Int(t) % 3600 / 60
        if d > 0 { return d == 1 ? "1 day" : "\(d) days" }
        if h > 0 { return "\(h) h" }
        return "\(m) min"
    }
    static func pressure(_ p: Int) -> String { p >= 4 ? "critical" : p >= 2 ? "elevated" : "normal" }
    static func thermal(_ t: ProcessInfo.ThermalState) -> String {
        switch t { case .nominal: return "cool"; case .fair: return "warm"; case .serious: return "hot"; case .critical: return "very hot"; @unknown default: return "unknown" }
    }
    static func pressureColor(_ p: Int) -> Color { p >= 4 ? .red : p >= 2 ? .yellow : .green }
}

// MARK: - Views

struct HealthView: View {
    @EnvironmentObject var m: HealthModel

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch m.page {
                case .home: HomePage()
                case .memory: MemoryPage()
                case .storage: StoragePage()
                case .network: NetworkPage()
                case .claude: ClaudePage()
                }
            }
            .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                                    removal: .opacity))
        }
        .padding(14)
        .frame(width: 344)
        .animation(.snappy(duration: 0.28), value: m.page)
    }
}

/// A Control Center–style rounded module.
struct Module<Content: View>: View {
    var action: (() -> Void)?
    @ViewBuilder var content: Content
    @State private var hover = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let body = content
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(.primary.opacity(hover && action != nil ? 0.10 : 0.055)))
            .overlay(shape.strokeBorder(.primary.opacity(0.06)))
            .contentShape(shape)
            .onHover { hover = $0 }
        if let action { Button(action: action) { body }.buttonStyle(.plain) } else { body }
    }
}

struct Ring: View {
    var value: Double
    var color: Color
    var symbol: String
    var body: some View {
        ZStack {
            Circle().stroke(.primary.opacity(0.1), lineWidth: 4)
            Circle().trim(from: 0, to: max(0.02, min(1, value)))
                .stroke(color, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.smooth, value: value)
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
        }
        .frame(width: 34, height: 34)
    }
}

struct PageHeader: View {
    @EnvironmentObject var m: HealthModel
    var title: String
    var body: some View {
        HStack(spacing: 6) {
            Button { m.page = .home } label: {
                Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            Text(title).font(.system(size: 15, weight: .semibold))
            Spacer()
        }
        .padding(.bottom, 10)
    }
}

struct ActionRow: View {
    var symbol: String
    var tint: Color
    var title: String
    var detail: String
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(tint.gradient))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .medium))
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.primary.opacity(hover ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct HomePage: View {
    @EnvironmentObject var m: HealthModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Mac Health").font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("\(m.model) · up \(Fmt.duration(m.uptime))").font(.system(size: 11)).foregroundStyle(.secondary)
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                Module(action: { m.page = .memory }) {
                    tile(ring: Ring(value: m.memory.total > 0 ? Double(m.memory.used) / Double(m.memory.total) : 0,
                                    color: Fmt.pressureColor(m.memory.pressure), symbol: "memorychip"),
                         title: "Memory", value: "\(Fmt.bytes(m.memory.used)) of \(Fmt.bytes(m.memory.total))",
                         note: "Pressure \(Fmt.pressure(m.memory.pressure))")
                }
                Module(action: { m.page = .storage }) {
                    let used = m.disk.total > m.disk.free ? m.disk.total - m.disk.free : 0
                    let frac = m.disk.total > 0 ? Double(used) / Double(m.disk.total) : 0
                    tile(ring: Ring(value: frac, color: frac > 0.9 ? .red : frac > 0.8 ? .yellow : .blue, symbol: "internaldrive"),
                         title: "Storage", value: "\(Fmt.disk(m.disk.free)) free", note: "of \(Fmt.disk(m.disk.total))")
                }
                Module(action: { m.page = .memory }) {
                    tile(ring: Ring(value: m.cpu / 100, color: m.thermal.rawValue >= 2 ? .orange : .mint, symbol: "cpu"),
                         title: "CPU", value: "\(Int(m.cpu.rounded()))%", note: "Running \(Fmt.thermal(m.thermal))")
                }
                if let b = m.battery {
                    Module(action: nil) {
                        tile(ring: Ring(value: b.health, color: b.health < 0.8 ? .yellow : .green, symbol: b.charging ? "bolt.fill" : "battery.75percent"),
                             title: "Battery", value: "\(Int((b.health * 100).rounded()))% health", note: "\(b.cycles) cycles · \(b.charge)%")
                    }
                } else {
                    Module(action: { m.page = .network }) {
                        tile(ring: Ring(value: m.wifi.map { Double(min(max($0.rssi + 90, 0), 50)) / 50 } ?? 0, color: .teal, symbol: "wifi"),
                             title: "Wi-Fi", value: m.wifi.map { WiFiInfo.quality($0.rssi) } ?? "Not connected",
                             note: m.wifi.map { "\($0.rssi) dBm" } ?? "")
                    }
                }
            }

            if m.uptime > 7 * 86400 {
                Label("Up for \(Fmt.duration(m.uptime)). A restart clears leaks and swap.", systemImage: "arrow.clockwise.circle")
                    .font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 4)
            }

            VStack(spacing: 2) {
                ActionRow(symbol: "memorychip", tint: .green, title: "Free up memory",
                          detail: memoryDetail) { m.page = .memory }
                ActionRow(symbol: "sparkles", tint: .blue, title: "Clean up storage",
                          detail: storageDetail) { m.page = .storage }
                ActionRow(symbol: "speedometer", tint: .teal, title: "Test internet speed",
                          detail: m.speed.map { "Last: \(Int($0.down)) Mbps down · \(Int($0.up)) up" } ?? "Download, upload and responsiveness") { m.page = .network }
                ActionRow(symbol: "stethoscope", tint: Color(red: 0.93, green: 0.27, blue: 0.43), title: "Ask Claude for a checkup",
                          detail: "Looks at all of this and tells you what to do") { m.page = .claude; if m.advice.isEmpty { m.askClaude() } }
            }
            .padding(.top, 2)

            Divider().padding(.vertical, 2)
            HStack {
                Button("Activity Monitor") { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")); HealthMenu.shared.close() }
                Spacer()
                Button("Storage Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.Storage")!); HealthMenu.shared.close()
                }
            }
            .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private var memoryDetail: String {
        if let top = m.topByMemory.first(where: { $0.canQuit }) { return "\(top.name) uses \(Fmt.bytes(top.memory))" }
        return "See which apps use the most"
    }
    private var storageDetail: String {
        if m.scanning && m.cleanup.isEmpty { return "Looking for things to clean…" }
        let total = m.cleanup.reduce(0) { $0 + $1.size }
        return total > 0 ? "\(Fmt.disk(total)) can be cleaned" : "Caches, logs, build data, installers"
    }

    private func tile(ring: Ring, title: String, value: String, note: String) -> some View {
        HStack(spacing: 10) {
            ring
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                Text(value).font(.system(size: 13, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                Text(note).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

struct MemoryPage: View {
    @EnvironmentObject var m: HealthModel
    @State private var byCPU = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PageHeader(title: "Memory")
            Module(action: nil) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Circle().fill(Fmt.pressureColor(m.memory.pressure)).frame(width: 8, height: 8)
                        Text("Memory pressure \(Fmt.pressure(m.memory.pressure))").font(.system(size: 13, weight: .semibold))
                        Spacer()
                        Text("\(Fmt.bytes(m.memory.used)) / \(Fmt.bytes(m.memory.total))").font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Sparkline(values: m.memoryHistory, color: Fmt.pressureColor(m.memory.pressure)).frame(height: 30)
                    HStack(spacing: 12) {
                        legend("Apps", m.memory.app, .blue)
                        legend("Wired", m.memory.wired, .orange)
                        legend("Compressed", m.memory.compressed, .purple)
                        legend("Swap", m.memory.swap, .red)
                    }
                    Text(pressureAdvice).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }

            Picker("", selection: $byCPU) {
                Text("Most memory").tag(false)
                Text("Most CPU").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()

            VStack(spacing: 0) {
                let list = byCPU ? m.topByCPU : m.topByMemory
                if list.isEmpty { Text("Nothing busy right now.").font(.system(size: 12)).foregroundStyle(.secondary).padding(8) }
                ForEach(list) { a in AppRow(app: a, byCPU: byCPU) }
            }
        }
    }

    private var pressureAdvice: String {
        switch m.memory.pressure {
        case 4...: return "Your Mac is out of memory and swapping. Quit the apps at the top of the list below."
        case 2...: return "Memory is getting tight. Quitting one heavy app you aren't using will help."
        default:
            return m.memory.swap > 2_000_000_000
                ? "Fine for now, but \(Fmt.bytes(m.memory.swap)) went to swap earlier. A restart clears it."
                : "All good. macOS keeps spare memory busy as cache on purpose, so \"full\" is normal."
        }
    }

    private func legend(_ t: String, _ b: UInt64, _ c: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 3) { Circle().fill(c).frame(width: 5, height: 5); Text(t).font(.system(size: 9)).foregroundStyle(.secondary) }
            Text(Fmt.bytes(b)).font(.system(size: 11, weight: .medium)).monospacedDigit()
        }
    }
}

struct AppRow: View {
    @EnvironmentObject var m: HealthModel
    var app: AppUsage
    var byCPU: Bool
    @State private var hover = false
    @State private var lastTap: Date?

    var body: some View {
        HStack(spacing: 8) {
            icon.frame(width: 22, height: 22)
            Text(app.name).font(.system(size: 12)).lineLimit(1)
            Spacer()
            if hover, app.canQuit {
                let stuck = lastTap.map { Date().timeIntervalSince($0) > 5 } ?? false
                Button(m.quitting.contains(app.id) ? "Quitting…" : stuck ? "Force Quit" : "Quit") {
                    m.quit(app, force: stuck)
                    lastTap = Date()
                }
                .controlSize(.small)
                .disabled(m.quitting.contains(app.id))
            } else {
                Text(byCPU ? String(format: "%.0f%%", app.cpu) : Fmt.bytes(app.memory))
                    .font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .padding(.horizontal, 8).frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.primary.opacity(hover ? 0.07 : 0)))
        .onHover { hover = $0 }
    }

    @ViewBuilder private var icon: some View {
        if let b = app.bundlePath {
            Image(nsImage: NSWorkspace.shared.icon(forFile: b)).resizable()
        } else {
            Image(systemName: "terminal").font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }
}

struct Sparkline: View {
    var values: [Double]
    var color: Color
    var body: some View {
        GeometryReader { g in
            let pts = values.enumerated().map { i, v in
                CGPoint(x: values.count > 1 ? g.size.width * CGFloat(i) / CGFloat(max(1, 39)) : 0,
                        y: g.size.height * (1 - CGFloat(v)))
            }
            ZStack {
                Path { p in
                    guard let f = pts.first, let l = pts.last else { return }
                    p.move(to: CGPoint(x: f.x, y: g.size.height)); pts.forEach { p.addLine(to: $0) }
                    p.addLine(to: CGPoint(x: l.x, y: g.size.height)); p.closeSubpath()
                }.fill(color.opacity(0.18))
                Path { p in
                    guard let f = pts.first else { return }
                    p.move(to: f); pts.dropFirst().forEach { p.addLine(to: $0) }
                }.stroke(color, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
            }
        }
    }
}

struct StoragePage: View {
    @EnvironmentObject var m: HealthModel
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PageHeader(title: "Storage")
            Module(action: nil) {
                let used = m.disk.total > m.disk.free ? m.disk.total - m.disk.free : 0
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("\(Fmt.disk(m.disk.free)) available").font(.system(size: 13, weight: .semibold))
                        Spacer()
                        Text("of \(Fmt.disk(m.disk.total))").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    ProgressView(value: m.disk.total > 0 ? Double(used) / Double(m.disk.total) : 0).tint(.blue)
                    if let f = m.lastFreed {
                        Label("Freed \(Fmt.disk(f))", systemImage: "checkmark.circle.fill").font(.system(size: 11, weight: .medium)).foregroundStyle(.green)
                    }
                }
            }

            if m.scanning && m.cleanup.isEmpty {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Looking for things to clean…").font(.system(size: 12)).foregroundStyle(.secondary) }
                    .padding(8)
            } else if m.cleanup.isEmpty {
                Text("Nothing worth cleaning. Nice.").font(.system(size: 12)).foregroundStyle(.secondary).padding(8)
            } else {
                VStack(spacing: 0) {
                    ForEach(m.cleanup) { g in
                        Toggle(isOn: Binding(get: { m.selected.contains(g.kind) },
                                             set: { on in if on { m.selected.insert(g.kind) } else { m.selected.remove(g.kind) } })) {
                            HStack(spacing: 8) {
                                Image(systemName: g.symbol).frame(width: 18).foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(g.title).font(.system(size: 12, weight: .medium))
                                    Text(g.detail).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer()
                                Text(Fmt.disk(g.size)).font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                        .toggleStyle(.checkbox)
                        .padding(.vertical, 5)
                    }
                }

                if confirming {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(confirmText).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Spacer()
                            Button("Cancel") { confirming = false }
                            Button("Clean Up") { confirming = false; m.cleanSelected() }.keyboardShortcut(.defaultAction)
                        }
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.yellow.opacity(0.12)))
                } else {
                    HStack {
                        Button { m.scanStorage() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless).disabled(m.scanning).help("Scan again")
                        Spacer()
                        Button {
                            confirming = true
                        } label: {
                            if m.cleaning { HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Cleaning…") } }
                            else { Text("Clean Up \(Fmt.disk(m.selectedSize))") }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(m.selectedSize == 0 || m.cleaning)
                    }
                }
            }

            if !m.largeFiles.isEmpty {
                Text("Large files").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.top, 4)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(m.largeFiles, id: \.url) { f in LargeFileRow(url: f.url, size: f.size) }
                    }
                }
                .frame(maxHeight: 150)
            }
        }
    }

    private var confirmText: String {
        let sel = m.cleanup.filter { m.selected.contains($0.kind) }
        let gone = sel.filter { !$0.undoable }.map(\.title)
        var s = "Clean up \(Fmt.disk(m.selectedSize))?"
        if !gone.isEmpty { s += " \(gone.joined(separator: ", ")) will be deleted for good." }
        if sel.contains(where: \.undoable) { s += " Installers go to the Trash." }
        return s
    }
}

struct LargeFileRow: View {
    @EnvironmentObject var m: HealthModel
    var url: URL
    var size: UInt64
    @State private var hover = false
    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 0) {
                Text(url.lastPathComponent).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                Text(url.deletingLastPathComponent().path.replacingOccurrences(of: StorageScanner.home.path, with: "~"))
                    .font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
            }
            Spacer()
            if hover {
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.borderless).help("Show in Finder")
                Button { m.trash(url) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Move to Trash")
            } else {
                Text(Fmt.disk(size)).font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .padding(.horizontal, 6).frame(height: 32)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.primary.opacity(hover ? 0.07 : 0)))
        .onHover { hover = $0 }
    }
}

struct NetworkPage: View {
    @EnvironmentObject var m: HealthModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PageHeader(title: "Internet")
            if let w = m.wifi {
                Module(action: nil) {
                    HStack {
                        Image(systemName: "wifi").foregroundStyle(.teal)
                        Text("Wi-Fi signal \(WiFiInfo.quality(w.rssi).lowercased())").font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text("\(w.rssi) dBm · \(Int(w.rate)) Mbps link").font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }

            Module(action: nil) {
                VStack(spacing: 12) {
                    HStack(spacing: 0) {
                        gauge("Download", m.speed.map { $0.down }, "arrow.down.circle.fill", .blue)
                        Divider().frame(height: 44)
                        gauge("Upload", m.speed.map { $0.up }, "arrow.up.circle.fill", .purple)
                    }
                    if let s = m.speed, s.rpm > 0 {
                        HStack {
                            Text("Responsiveness").font(.system(size: 11)).foregroundStyle(.secondary)
                            Spacer()
                            Text("\(rpmWord(s.rpm)) · \(s.rpm) RPM\(s.latency > 0 ? String(format: " · %.0f ms", s.latency) : "")")
                                .font(.system(size: 11, weight: .medium)).monospacedDigit()
                        }
                    }
                    if m.speedRunning {
                        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                            let e = m.speedStarted.map { Date().timeIntervalSince($0) } ?? 0
                            VStack(spacing: 4) {
                                ProgressView(value: min(1, e / 22))
                                Text("Testing… about \(max(1, 22 - Int(e))) s").font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let e = m.speedError { Text(e).font(.system(size: 11)).foregroundStyle(.red) }
                }
            }

            HStack {
                Text("Uses Apple's own test servers.").font(.system(size: 10)).foregroundStyle(.tertiary)
                Spacer()
                if m.speedRunning { Button("Stop") { m.stopSpeedTest() } }
                else { Button(m.speed == nil ? "Start Test" : "Test Again") { m.runSpeedTest() }.buttonStyle(.borderedProminent) }
            }
        }
    }

    private func gauge(_ t: String, _ v: Double?, _ s: String, _ c: Color) -> some View {
        VStack(spacing: 2) {
            Label(t, systemImage: s).font(.system(size: 11)).foregroundStyle(c)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(v.map { $0 >= 100 ? "\(Int($0))" : String(format: "%.1f", $0) } ?? "–")
                    .font(.system(size: 26, weight: .semibold, design: .rounded)).monospacedDigit()
                Text("Mbps").font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func rpmWord(_ r: Int) -> String { r >= 1000 ? "High" : r >= 200 ? "Medium" : "Low" }
}

struct ClaudePage: View {
    @EnvironmentObject var m: HealthModel
    @State private var question = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PageHeader(title: "Checkup with Claude")
            Module(action: nil) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if m.advice.isEmpty && m.adviceRunning {
                            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Claude is looking at your Mac…").font(.system(size: 12)).foregroundStyle(.secondary) }
                        } else if let e = m.adviceError {
                            Text(e).font(.system(size: 12)).foregroundStyle(.red)
                        } else {
                            Text(markdown(m.advice)).font(.system(size: 12)).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 80, maxHeight: 260)
            }
            HStack(spacing: 6) {
                TextField("Ask about your Mac…", text: $question)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(ask)
                if m.adviceRunning {
                    Button { m.stopClaude() } label: { Image(systemName: "stop.fill") }
                } else {
                    Button(action: ask) { Image(systemName: question.isEmpty ? "arrow.clockwise" : "arrow.up") }
                        .buttonStyle(.borderedProminent)
                }
            }
            Text("Claude sees only the numbers on these pages. It can't change anything on your Mac.")
                .font(.system(size: 10)).foregroundStyle(.tertiary)
        }
    }

    private func ask() { m.askClaude(question); question = "" }

    private func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}

// MARK: - Debug: render each page to a PNG (Notcha --health-shot <folder>)

enum HealthDebug {
    static func shot(to dir: String) {
        let m = HealthModel.shared
        m.refresh(); m.scanStorage()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { m.refresh() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            print(m.snapshotText())
            for (name, page) in [("home", HealthModel.Page.home), ("memory", .memory), ("storage", .storage), ("network", .network)] {
                m.page = page
                let v = HealthView().environmentObject(m).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .dark)
                let r = ImageRenderer(content: v); r.scale = 2
                if let img = r.nsImage, let t = img.tiffRepresentation, let rep = NSBitmapImageRep(data: t),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("health-\(name).png"))
                }
            }
            exit(0)
        }
    }
}
