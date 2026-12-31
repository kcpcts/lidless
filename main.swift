// Lidless: keeps the Mac awake with the lid shut while Claude is working,
// and lets it sleep when the battery gets low or the Mac gets hot.
import AppKit
import IOKit.ps

let batteryFloor = 20              // On battery, at or below this percent, sleep is always allowed.
let batteryMaxCelsius = 45.0       // With the lid shut, sleep at this battery temperature.
let heatSeconds: TimeInterval = 30 // Heat must last this long, so one odd reading can't trip it.
let graceSeconds: TimeInterval = 300 // Stay awake this long after Claude goes idle.
let pollSeconds: TimeInterval = 5

enum Mode: String, CaseIterable {
    case working, open, always, off
    var title: String {
        switch self {
        case .working: return "While Claude is working"
        case .open: return "While Claude is open"
        case .always: return "Always"
        case .off: return "Off"
        }
    }
}

struct Battery { var percent: Int; var onBattery: Bool }

// MARK: - Decision

func decide(mode: Mode, working: Bool, open: Bool, battery: Battery?, tooHot: Bool = false) -> (awake: Bool, reason: String) {
    if mode == .off { return (false, "Off: normal sleep") }
    if tooHot { return (false, "Too hot: normal sleep until the lid opens") }
    if let b = battery, b.onBattery, b.percent <= batteryFloor {
        return (false, "Battery at \(b.percent)%: normal sleep")
    }
    switch mode {
    case .working: return working ? (true, "Awake: Claude is working") : (false, "Claude is idle: normal sleep")
    case .open: return open ? (true, "Awake: Claude is open") : (false, "Claude is closed: normal sleep")
    default: return (true, "Awake: always on")
    }
}

/// Trips when the Mac is hot with the lid shut, and stays tripped until the lid opens,
/// so it can't cool down in a bag, wake up and heat up again.
struct HeatGuard {
    private(set) var tripped = false
    private var hotSince: Date?

    /// Only "critical" counts from macOS: "serious" can happen in heavy but safe use.
    mutating func update(lidShut: Bool, level: ProcessInfo.ThermalState, celsius: Double?, now: Date) {
        guard lidShut else { tripped = false; hotSince = nil; return }
        guard level == .critical || (celsius ?? 0) >= batteryMaxCelsius else { hotSince = nil; return }
        let since = hotSince ?? now
        hotSince = since
        if now.timeIntervalSince(since) >= heatSeconds { tripped = true }
    }
}

// MARK: - System state

func rootDomainFlag(_ key: String) -> Bool {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard service != 0 else { return false }
    defer { IOObjectRelease(service) }
    let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)
    return (value?.takeRetainedValue() as? Bool) ?? false
}

func sleepDisabled() -> Bool { rootDomainFlag("SleepDisabled") }
/// Lid shut, and macOS would normally sleep because of it (so not docked to a monitor).
func lidShutWantsSleep() -> Bool {
    rootDomainFlag("AppleClamshellState") && rootDomainFlag("AppleClamshellCausesSleep")
}

func readBattery() -> Battery? {
    let blob = IOPSCopyPowerSourcesInfo().takeRetainedValue()
    let sources = IOPSCopyPowerSourcesList(blob).takeRetainedValue() as [CFTypeRef]
    for s in sources {
        guard let d = IOPSGetPowerSourceDescription(blob, s)?.takeUnretainedValue() as? [String: Any],
              d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
              let current = d[kIOPSCurrentCapacityKey] as? Int,
              let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
        return Battery(percent: current * 100 / max,
                       onBattery: d[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue)
    }
    return nil
}

func batteryCelsius() -> Double? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBatteryPack"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    let value = IORegistryEntryCreateCFProperty(service, "BatteryData" as CFString, kCFAllocatorDefault, 0)
    guard let data = value?.takeRetainedValue() as? [String: Any],
          let raw = data["Temperature"] as? Int else { return nil }
    let celsius = Double(raw) / 100
    return (1...100).contains(celsius) ? celsius : nil
}

func levelName(_ level: ProcessInfo.ThermalState) -> String {
    switch level {
    case .nominal: return "normal"
    case .fair: return "warm"
    case .serious: return "hot"
    case .critical: return "critical"
    @unknown default: return "unknown"
    }
}

func heatSummary() -> String {
    let battery = batteryCelsius().map { String(format: "%.0f°C", $0) } ?? "unknown"
    return "Heat: \(levelName(ProcessInfo.processInfo.thermalState)), battery \(battery)"
}

func processStart(_ pid: pid_t) -> TimeInterval? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return TimeInterval(info.pbi_start_tvsec)
}

/// Claude Code (CLI and desktop) writes one JSON file per session, with a busy/idle status.
func claudeSessions() -> (live: Int, busy: Int) {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions")
    let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    var live = 0, busy = 0
    for f in files where f.pathExtension == "json" {
        guard let data = try? Data(contentsOf: f),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pid = d["pid"] as? Int, let start = processStart(pid_t(pid)) else { continue }
        // A process younger than its session file means the pid was reused after a crash or reboot.
        if let at = d["startedAt"] as? Double, start > at / 1000 + 5 { continue }
        live += 1
        if d["status"] as? String == "busy" { busy += 1 }
    }
    return (live, busy)
}

func claudeAppOpen() -> Bool {
    !NSRunningApplication.runningApplications(withBundleIdentifier: "com.anthropic.claudefordesktop").isEmpty
}

@discardableResult
func run(_ path: String, _ args: [String]) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

/// Needs the sudoers rule that install.sh adds.
func setSleepDisabled(_ on: Bool) -> Bool {
    run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"])
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    var lastBusy = Date.distantPast
    var lidWasShut = false
    var heat = HeatGuard()
    var lastHeatStop: Date?
    var status = "Starting…"
    var signals: [DispatchSourceSignal] = []

    var mode: Mode {
        get { Mode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .working }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "mode") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        for s in [SIGTERM, SIGINT] {
            signal(s, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: s, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signals.append(source)
        }
        let timer = Timer(timeInterval: pollSeconds, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        tick()
    }

    func applicationWillTerminate(_ n: Notification) {
        if sleepDisabled() { release() }
    }

    func tick() {
        let sessions = claudeSessions()
        if sessions.busy > 0 { lastBusy = Date() }
        let lidShut = lidShutWantsSleep()
        let wasTripped = heat.tripped
        heat.update(lidShut: lidShut, level: ProcessInfo.processInfo.thermalState,
                    celsius: batteryCelsius(), now: Date())
        if heat.tripped && !wasTripped && sleepDisabled() { lastHeatStop = Date() }
        let want = decide(mode: mode,
                          working: Date().timeIntervalSince(lastBusy) < graceSeconds,
                          open: claudeAppOpen() || sessions.live > 0,
                          battery: readBattery(),
                          tooHot: heat.tripped)
        status = want.reason

        let isOn = sleepDisabled()
        if want.awake != isOn {
            let ok = want.awake ? setSleepDisabled(true) : release()
            if !ok { status = "Can't change sleep setting: run install.sh" }
        }

        // The panel can stay lit behind a shut lid when sleep is disabled, so turn it off.
        if lidShut && !lidWasShut && sleepDisabled() { run("/usr/bin/pmset", ["displaysleepnow"]) }
        lidWasShut = lidShut

        let on = sleepDisabled()
        let icon = NSImage(systemSymbolName: on ? "eye.fill" : "eye.slash", accessibilityDescription: status)
        icon?.isTemplate = true
        item.button?.image = icon
        item.button?.toolTip = status
    }

    /// Allow sleep again. If the lid is already shut, macOS won't notice by itself, so sleep now.
    @discardableResult
    func release() -> Bool {
        guard setSleepDisabled(false) else { return false }
        if lidShutWantsSleep() { run("/usr/bin/pmset", ["sleepnow"]) }
        return true
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        tick()
        menu.removeAllItems()
        menu.addItem(withTitle: status, action: nil, keyEquivalent: "")
        menu.addItem(withTitle: heatSummary(), action: nil, keyEquivalent: "")
        if let t = lastHeatStop {
            let when = DateFormatter.localizedString(from: t, dateStyle: .short, timeStyle: .short)
            menu.addItem(withTitle: "Last slept from heat: \(when)", action: nil, keyEquivalent: "")
        }
        menu.addItem(.separator())
        for m in Mode.allCases {
            let i = NSMenuItem(title: m.title, action: #selector(pick(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = m.rawValue
            i.state = m == mode ? .on : .off
            menu.addItem(i)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Lidless", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc func pick(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let m = Mode(rawValue: raw) else { return }
        mode = m
        tick()
    }
}

// MARK: - Entry

if CommandLine.arguments.contains("--check") {
    // Read-only: print what the app sees, and check the decision rules.
    let low = Battery(percent: 20, onBattery: true)
    let edge = Battery(percent: 21, onBattery: true)
    let lowCharging = Battery(percent: 5, onBattery: false)
    func trips(_ steps: [(lidShut: Bool, level: ProcessInfo.ThermalState, celsius: Double, at: Double)]) -> Bool {
        var g = HeatGuard()
        for s in steps {
            g.update(lidShut: s.lidShut, level: s.level, celsius: s.celsius, now: Date(timeIntervalSince1970: s.at))
        }
        return g.tripped
    }
    let cases: [(Bool, Bool)] = [
        (decide(mode: .working, working: true, open: true, battery: edge).awake, true),
        (decide(mode: .working, working: true, open: true, battery: low).awake, false),
        (decide(mode: .always, working: true, open: true, battery: low).awake, false),
        (decide(mode: .working, working: true, open: true, battery: lowCharging).awake, true),
        (decide(mode: .working, working: false, open: true, battery: edge).awake, false),
        (decide(mode: .open, working: false, open: true, battery: edge).awake, true),
        (decide(mode: .open, working: false, open: false, battery: edge).awake, false),
        (decide(mode: .off, working: true, open: true, battery: edge).awake, false),
        (decide(mode: .always, working: true, open: true, battery: lowCharging, tooHot: true).awake, false),
        (trips([(true, .nominal, 44, 0), (true, .nominal, 44, 600)]), false),
        (trips([(true, .serious, 40, 0), (true, .serious, 40, 3600)]), false),
        (trips([(true, .nominal, 99, 0), (true, .nominal, 33, 5), (true, .nominal, 99, 35)]), false), // glitches
        (trips([(true, .nominal, 45, 0), (true, .nominal, 45, 25)]), false),
        (trips([(true, .nominal, 45, 0), (true, .nominal, 45, 30)]), true),
        (trips([(true, .critical, 30, 0), (true, .critical, 30, 30)]), true),
        (trips([(false, .critical, 50, 0), (false, .critical, 50, 600)]), false), // lid open
        (trips([(true, .nominal, 46, 0), (true, .nominal, 46, 30), (true, .nominal, 30, 600)]), true),   // stays tripped
        (trips([(true, .nominal, 46, 0), (true, .nominal, 46, 30), (false, .nominal, 46, 35)]), false),  // until the lid opens
    ]
    let failed = cases.indices.filter { cases[$0].0 != cases[$0].1 }
    print("rules:", failed.isEmpty ? "all \(cases.count) pass" : "FAILED \(failed)")
    print("battery:", readBattery().map { "\($0.percent)%, on battery: \($0.onBattery)" } ?? "none")
    print(heatSummary())
    print("claude: app open \(claudeAppOpen()), sessions \(claudeSessions())")
    print("sleep disabled: \(sleepDisabled()), lid shut and wants sleep: \(lidShutWantsSleep())")
    exit(failed.isEmpty ? 0 : 1)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
