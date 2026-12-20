import Foundation

enum GuardActionMode: String, Codable, CaseIterable {
    case smartKill = "smart_kill"
    case forceKill = "force_kill"
    case freezeOnly = "freeze_only"
    case alertOnly = "alert_only"

    var displayName: String {
        switch self {
        case .smartKill: return "智能强杀（杀后秒重启则改冻结）"
        case .forceKill: return "直接强杀（kill -9）"
        case .freezeOnly: return "安全冻结（SIGSTOP，退出自动恢复）"
        case .alertOnly: return "仅告警（演练模式，不操作进程）"
        }
    }

    var shortName: String {
        switch self {
        case .smartKill: return "智能强杀"
        case .forceKill: return "直接强杀"
        case .freezeOnly: return "安全冻结"
        case .alertOnly: return "仅告警"
        }
    }
}

struct GuardConfig: Codable {
    var actionMode: GuardActionMode = .smartKill

    // Rule A: Fast sustained CPU (consecutive hits)
    var cpuThresholdPercent: Double = 50.0
    var pollIntervalSeconds: Double = 5.0
    var consecutiveHitsRequired: Int = 3
    var gracePeriodSeconds: Double = 10.0
    var respawnWindowSeconds: Double = 90.0

    // Rule B: Intermittent pulse & 60s rolling average CPU
    var detectPulsesAndRollingAvg: Bool = true
    var pulseWindowSamples: Int = 6          // 30s window (6 * 5s)
    var pulseHitsRequired: Int = 3           // >= 3 hits in 30s (non-consecutive)
    var rollingWindowSamples: Int = 12       // 60s window (12 * 5s)
    var rollingAvgCpuThreshold: Double = 25.0 // >= 25% avg over full 60s

    // Rule C: High-frequency wakeup / context-switch storm
    var detectWakeupStorm: Bool = true
    var cswPerSecondThreshold: Double = 15000.0 // >= 15k ctx switches/sec
    var cswMinCpuPercent: Double = 5.0          // must also burn >= 5% CPU
    var cswHitsRequired: Int = 3

    // Rule D: App-group aggregate CPU (e.g. multiple Helpers each 20% = 80%)
    var detectAppGroupCpu: Bool = true
    var appGroupCpuThreshold: Double = 60.0
    var appGroupHitsRequired: Int = 3

    // Rule E: Idle memory leak / runaway growth
    var detectMemoryLeak: Bool = true
    var memoryLeakGrowthMB: Double = 512.0   // +512 MB growth within 60s window
    var memoryLeakMinTotalMB: Double = 1536.0 // and current footprint >= 1.5 GB

    // Rule F: Runaway disk I/O during idle
    var detectDiskIoStorm: Bool = true
    var diskIoMBPerSecThreshold: Double = 30.0 // >= 30 MB/s read+write
    var diskIoHitsRequired: Int = 6            // sustained 30s (6 * 5s)

    // Auto-idle triggers (optional, off by default so manual click stays primary)
    var autoIdleOnScreenLock: Bool = false
    var autoIdleInactivityMinutes: Int = 0 // 0 = disabled; e.g. 5 / 10 / 15 min

    var notifyOnAction: Bool = true
    var whitelistNames: [String] = GuardConfig.defaultWhitelistNames
    var whitelistPathSubstrings: [String] = GuardConfig.defaultWhitelistPaths
    var diskIoExemptNames: [String] = GuardConfig.defaultDiskIoExemptNames

    static let defaultWhitelistNames: [String] = [
        // Own app & shells
        "IdleGuard", "login", "zsh", "bash", "sh", "fish", "sshd",
        "Terminal", "iTerm2", "Warp", "Alacritty", "kitty",
        // macOS essential user session UI/services
        "Finder", "Dock", "SystemUIServer", "ControlCenter",
        "NotificationCenter", "WindowManager", "WindowServer",
        "loginwindow", "cfprefsd", "distnoted", "UserEventAgent",
        "universalaccessd", "Spotlight", "MenuBarAgent",
        "coreaudiod", "AudioComponentRegistrar", "AirPlayUIAgent",
        "TextInputMenuAgent", "TextInputSwitcher", "pboard",
        "WallpaperAgent", "NeptuneOneWallpaper", "ScreenSaverEngine",
        "Activity Monitor", "System Settings",
        // Common remote desktop & menu bar utilities (prevent lockout)
        "UURemote", "UURemoteServer", "Stats", "replayd",
        "VTEncoderXPCService", "VTDecoderXPCService",
        // Audio / Input / IME
        "SCIM", "SCIM_Extension", "SogouInput", "Rime", "Squirrel"
    ]

    static let defaultWhitelistPaths: [String] = [
        "/System/Library/",
        "/usr/libexec/",
        "/usr/sbin/",
        "/sbin/",
        "/Applications/UURemote.app/"
    ]

    // Legitimate bulk transfer / backup tools exempted from Disk I/O rule (still checked for CPU)
    static let defaultDiskIoExemptNames: [String] = [
        "rsync", "cp", "mv", "tar", "ditto", "zip", "unzip",
        "curl", "wget", "aria2c", "git", "brew", "backupd", "tmutil"
    ]

    static var appSupportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("IdleGuard", isDirectory: true)
    }

    static var configURL: URL {
        appSupportDir.appendingPathComponent("config.json")
    }

    static var logURL: URL {
        appSupportDir.appendingPathComponent("idle-guard.log")
    }

    static func load() -> GuardConfig {
        try? FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        guard let data = try? Data(contentsOf: configURL) else {
            let cfg = GuardConfig()
            cfg.save()
            return cfg
        }
        // Tolerant decode: preserve existing user keys while filling new defaults
        if let rawObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let defaultsData = try? JSONEncoder().encode(GuardConfig()),
           var merged = try? JSONSerialization.jsonObject(with: defaultsData) as? [String: Any] {
            for (k, v) in rawObj {
                merged[k] = v
            }
            if let mergedData = try? JSONSerialization.data(withJSONObject: merged),
               let decoded = try? JSONDecoder().decode(GuardConfig.self, from: mergedData) {
                return decoded
            }
        }
        if let decoded = try? JSONDecoder().decode(GuardConfig.self, from: data) {
            return decoded
        }
        return GuardConfig()
    }

    func save() {
        try? FileManager.default.createDirectory(at: Self.appSupportDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) {
            try? data.write(to: Self.configURL, options: .atomic)
        }
    }
}

final class GuardLogger {
    static let shared = GuardLogger()
    private let queue = DispatchQueue(label: "com.local.idleguard.logger")
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    func log(_ message: String) {
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        queue.async {
            let url = GuardConfig.logURL
            try? FileManager.default.createDirectory(at: GuardConfig.appSupportDir, withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                if let data = line.data(using: .utf8) {
                    try? handle.write(contentsOf: data)
                }
            } else {
                try? line.data(using: .utf8)?.write(to: url, options: .atomic)
            }
        }
    }
}
