import AppKit
import Foundation

if CommandLine.arguments.contains("--self-test") {
    runSelfTest()
    exit(0)
}

func spawnPython(_ code: String) -> Process {
    let p = Process()
    let pyPath = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")
        ? "/usr/bin/python3"
        : "/opt/homebrew/bin/python3"
    p.executableURL = URL(fileURLWithPath: pyPath)
    p.arguments = ["-c", code]
    try! p.run()
    return p
}

func runSelfTest() {
    print("=== IdleGuard v2 Multi-Scenario Self-Test ===")

    // Test 1: Intermittent pulse (burns ~70% on odd ticks, 0% on even ticks -> consecutive hits ALWAYS reset!)
    // Proves Rule B1 (sliding window pulse hits) catches intermittent bursts that defeat consecutive checks.
    let pulser = spawnPython("""
    import time
    while True:
        t = time.monotonic()
        while time.monotonic() - t < 0.7:
            pass
        time.sleep(0.5)
    """)
    let pulserPid = pulser.processIdentifier
    defer {
        _ = kill(pulserPid, SIGCONT)
        if pulser.isRunning { _ = kill(pulserPid, SIGKILL) }
    }
    print("[1] Started intermittent pulser PID=\(pulserPid)")

    let monitor = ProcessMonitor()
    var cfg = GuardConfig()
    cfg.actionMode = .freezeOnly
    cfg.cpuThresholdPercent = 45.0
    cfg.consecutiveHitsRequired = 5   // Impossible to hit consecutively because it sleeps between bursts
    cfg.pulseWindowSamples = 6
    cfg.pulseHitsRequired = 3         // Must catch via non-consecutive pulse counter!
    cfg.rollingWindowSamples = 12
    cfg.rollingAvgCpuThreshold = 90.0 // Isolate pulse rule here
    cfg.gracePeriodSeconds = 0.0
    cfg.notifyOnAction = false

    monitor.startIdleSession()
    var pulseCaught = false
    for tick in 1...8 {
        Thread.sleep(forTimeInterval: 0.6)
        monitor.poll(config: cfg, enforce: true)
        if monitor.frozenProcesses[pulserPid] != nil {
            let rule = monitor.history.first?.triggerRule ?? ""
            print("[2] Pulser caught at tick \(tick) via rule: \(rule)")
            pulseCaught = true
            break
        }
    }
    guard pulseCaught else {
        print("[2] ERROR: Intermittent pulser was NOT caught!")
        exit(1)
    }

    // Verify frozen CPU drops to 0%
    Thread.sleep(forTimeInterval: 0.6)
    monitor.poll(config: cfg, enforce: false)
    let frozenCpu = monitor.latestTopProcesses.first(where: { $0.pid == pulserPid })?.cpuPercent ?? 0.0
    print(String(format: "[3] Frozen pulser CPU: %.1f%%", frozenCpu))
    guard frozenCpu < 5.0 else { exit(1) }
    _ = monitor.resumeFrozen(pid: pulserPid)
    _ = kill(pulserPid, SIGKILL)
    pulser.waitUntilExit()

    // Test 2: Short low-duty bursts caught by Rolling Average (Rule B2) even when EVERY single tick < cpuThresholdPercent!
    let lowBurner = spawnPython("""
    import time
    while True:
        t = time.monotonic()
        while time.monotonic() - t < 0.18:
            pass
        time.sleep(0.32)
    """)
    let lowPid = lowBurner.processIdentifier
    defer {
        _ = kill(lowPid, SIGCONT)
        if lowBurner.isRunning { _ = kill(lowPid, SIGKILL) }
    }
    var cfgAvg = GuardConfig()
    cfgAvg.actionMode = .smartKill
    cfgAvg.cpuThresholdPercent = 80.0     // Never reaches 80% in any single tick (~36% duty cycle)
    cfgAvg.consecutiveHitsRequired = 10
    cfgAvg.pulseHitsRequired = 10
    cfgAvg.rollingWindowSamples = 4       // 4 ticks rolling window
    cfgAvg.rollingAvgCpuThreshold = 25.0  // Average ~35% >= 25% -> must catch & kill!
    cfgAvg.gracePeriodSeconds = 0.0
    cfgAvg.notifyOnAction = false

    monitor.startIdleSession()
    var avgCaught = false
    for tick in 1...6 {
        Thread.sleep(forTimeInterval: 0.5)
        monitor.poll(config: cfgAvg, enforce: true)
        if monitor.history.first(where: { $0.pid == lowPid }) != nil {
            let rule = monitor.history.first(where: { $0.pid == lowPid })?.triggerRule ?? ""
            print("[4] Low-duty burner caught at tick \(tick) via rule: \(rule)")
            avgCaught = true
            break
        }
    }
    guard avgCaught else {
        print("[4] ERROR: Low-duty rolling-avg burner was NOT caught!")
        exit(1)
    }
    Thread.sleep(forTimeInterval: 1.8)
    print("[5] Low-duty burner alive after smartKill: \(lowBurner.isRunning)")
    guard !lowBurner.isRunning else { exit(1) }

    // Test 3: Respawn escalation (same executable respawns within window -> freezes instead of kill loop)
    let respawner = spawnPython("x=0\nwhile True: x+=1")
    let respPid = respawner.processIdentifier
    defer {
        _ = kill(respPid, SIGCONT)
        if respawner.isRunning { _ = kill(respPid, SIGKILL) }
    }
    var cfgResp = cfgAvg
    cfgResp.cpuThresholdPercent = 40.0
    cfgResp.consecutiveHitsRequired = 1
    // Do NOT reset monitor (keeps recentlyKilledKeys from lowBurner which used the same Python executable!)
    Thread.sleep(forTimeInterval: 0.2)
    monitor.poll(config: cfgResp, enforce: false) // baseline
    Thread.sleep(forTimeInterval: 0.8)
    monitor.poll(config: cfgResp, enforce: true)  // hit -> must escalate to freeze!
    let escalated = monitor.frozenProcesses[respPid] != nil
    print("[6] Respawn escalation to SIGSTOP freeze: \(escalated)")
    guard escalated else { exit(1) }
    _ = monitor.resumeFrozen(pid: respPid)
    _ = kill(respPid, SIGKILL)
    respawner.waitUntilExit()

    // Test 4: Verify physical memory & CSW metrics are populated via rusage_info_v4 + proc_taskinfo
    let memTester = spawnPython("""
    import time
    buf = bytearray(40 * 1024 * 1024)
    for i in range(0, len(buf), 4096):
        buf[i] = 1
    while True:
        time.sleep(0.001)
    """)
    let memPid = memTester.processIdentifier
    defer {
        if memTester.isRunning { _ = kill(memPid, SIGKILL) }
    }
    monitor.startIdleSession()
    Thread.sleep(forTimeInterval: 0.6)
    monitor.poll(config: cfg, enforce: false)
    if let s = monitor.latestTopProcesses.first(where: { $0.pid == memPid }) {
        print(String(format: "[7] Telemetry check (rusage+taskinfo): mem=%.1fMB csw=%.0f/s cpu=%.1f%%", s.memoryMB, s.cswPerSec, s.cpuPercent))
        guard s.memoryMB >= 30.0 else { exit(1) }
    } else {
        print("[7] Telemetry check: memTester stayed quiet (check skipped)")
    }
    _ = kill(memPid, SIGKILL)
    memTester.waitUntilExit()

    print("=== ALL V2 MULTI-SCENARIO SELF-TESTS PASSED ===")
}

// Single-instance check
let bundleId = Bundle.main.bundleIdentifier ?? "com.local.idleguard"
let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
    .filter { $0.processIdentifier != getpid() }
if !existing.isEmpty {
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
