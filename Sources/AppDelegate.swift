import AppKit
import CoreGraphics
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let monitor = ProcessMonitor()
    private var config = GuardConfig.load()

    private var isIdleMode = false
    private var autoEnteredIdle = false
    private var pollTimer: Timer?
    private var inactivityTimer: Timer?
    private var isScanningOnce = false

    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.local.idleguard.plist")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu

        monitor.onActionTaken = { [weak self] entry in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.updateStatusIcon()
                if self.config.notifyOnAction {
                    self.sendNotification(
                        title: "IdleGuard · \(entry.action)",
                        body: "\(entry.name) (PID \(entry.pid)) · \(entry.triggerRule)"
                    )
                }
            }
        }

        monitor.onStateUpdated = { [weak self] in
            DispatchQueue.main.async {
                self?.updateStatusIcon()
            }
        }

        // CLI control via DistributedNotificationCenter
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleDistributedCommand(_:)),
            name: Notification.Name("com.local.idleguard.command"),
            object: nil
        )

        // Screen lock / unlock notifications
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleScreenLocked),
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleScreenUnlocked),
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )

        // Display sleep / wake notifications
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleScreenLocked),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleScreenUnlocked),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )

        syncInactivityTimer()
        updateStatusIcon()
        rebuildMenu()
        GuardLogger.shared.log("IdleGuard 已启动 (mode=\(config.actionMode.rawValue), threshold=\(config.cpuThresholdPercent)%)")
    }

    func applicationWillTerminate(_ notification: Notification) {
        inactivityTimer?.invalidate()
        inactivityTimer = nil
        stopIdleMode(resumeFrozen: true, silent: true)
        GuardLogger.shared.log("IdleGuard 已退出")
    }

    @objc private func handleDistributedCommand(_ notification: Notification) {
        let cmd = (notification.object as? String)?.lowercased() ?? ""
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            switch cmd {
            case "on":
                if !self.isIdleMode { self.startIdleMode(autoTriggered: false) }
            case "off":
                if self.isIdleMode { self.stopIdleMode(resumeFrozen: true, silent: false) }
            case "toggle":
                self.toggleIdleMode()
            default:
                break
            }
        }
    }

    @objc private func handleScreenLocked() {
        guard config.autoIdleOnScreenLock, !isIdleMode else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.isIdleMode else { return }
            GuardLogger.shared.log("检测到锁屏/息屏，自动进入空闲模式")
            self.startIdleMode(autoTriggered: true)
        }
    }

    @objc private func handleScreenUnlocked() {
        guard autoEnteredIdle, isIdleMode else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.autoEnteredIdle, self.isIdleMode else { return }
            GuardLogger.shared.log("检测到解锁/亮屏，自动退出空闲模式")
            self.stopIdleMode(resumeFrozen: true, silent: false)
        }
    }

    private func syncInactivityTimer() {
        inactivityTimer?.invalidate()
        inactivityTimer = nil
        guard config.autoIdleInactivityMinutes > 0 else { return }

        // Very lightweight check every 5s when auto-inactivity is enabled
        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let idleSec = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .null)
            let thresholdSec = Double(self.config.autoIdleInactivityMinutes * 60)

            if !self.isIdleMode && idleSec >= thresholdSec {
                GuardLogger.shared.log("检测到无键鼠操作 \(Int(idleSec))s，自动进入空闲模式")
                self.startIdleMode(autoTriggered: true)
            } else if self.isIdleMode && self.autoEnteredIdle && idleSec < 3.0 {
                GuardLogger.shared.log("检测到用户恢复操作，自动退出空闲模式")
                self.stopIdleMode(resumeFrozen: true, silent: false)
            }
        }
        timer.tolerance = 1.0
        RunLoop.main.add(timer, forMode: .common)
        inactivityTimer = timer
    }

    // MARK: - Idle Mode Control

    @objc private func toggleIdleMode() {
        if isIdleMode {
            stopIdleMode(resumeFrozen: true, silent: false)
        } else {
            startIdleMode(autoTriggered: false)
        }
    }

    private func startIdleMode(autoTriggered: Bool) {
        isIdleMode = true
        autoEnteredIdle = autoTriggered
        monitor.startIdleSession()
        pollTimer?.invalidate()
        let interval = max(2.0, config.pollIntervalSeconds)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self = self, self.isIdleMode else { return }
            self.monitor.poll(config: self.config, enforce: true)
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        updateStatusIcon()
        rebuildMenu()

        if config.notifyOnAction {
            let secs = Int(config.pollIntervalSeconds * Double(config.consecutiveHitsRequired))
            let prefix = autoTriggered ? "自动进入空闲模式" : "已进入空闲模式"
            sendNotification(
                title: "IdleGuard · \(prefix)",
                body: "\(config.actionMode.shortName)：连续 \(secs)s >\(Int(config.cpuThresholdPercent))% / 脉冲 / 长窗 / 唤醒 / 内存泄漏全面守护中"
            )
        }
    }

    private func stopIdleMode(resumeFrozen: Bool, silent: Bool) {
        let frozenCount = monitor.frozenProcesses.count
        isIdleMode = false
        autoEnteredIdle = false
        pollTimer?.invalidate()
        pollTimer = nil
        monitor.stopIdleSession(resumeFrozen: resumeFrozen)
        updateStatusIcon()
        rebuildMenu()

        if !silent && config.notifyOnAction {
            let extra = frozenCount > 0 && resumeFrozen ? "，已自动恢复 \(frozenCount) 个冻结进程" : ""
            sendNotification(title: "IdleGuard 已退出空闲模式", body: "监控已停止\(extra)")
        }
    }

    // MARK: - Status Bar Icon & Menu

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let symbolName: String
        let titleText: String

        if !isIdleMode {
            symbolName = "moon.zzz"
            titleText = ""
        } else if !monitor.frozenProcesses.isEmpty {
            symbolName = "snowflake"
            titleText = " \(monitor.frozenProcesses.count)"
        } else if monitor.isInGracePeriod(config: config) {
            symbolName = "shield.lefthalf.filled"
            titleText = " 准备中"
        } else {
            symbolName = "bolt.shield.fill"
            titleText = autoEnteredIdle ? " 自动空闲" : " 空闲"
        }

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "IdleGuard") {
            img.isTemplate = true
            button.image = img
        }
        button.title = titleText
        button.imagePosition = titleText.isEmpty ? .imageOnly : .imageLeading
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        // 1. Primary Toggle
        let toggleTitle = isIdleMode ? "⏹ 退出空闲模式（停止监控）" : "🌙 点击进入空闲模式"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(toggleIdleMode), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        // 2. Status line
        let durationSec = Int(config.pollIntervalSeconds * Double(config.consecutiveHitsRequired))
        let statusLine: String
        if !isIdleMode {
            if config.autoIdleOnScreenLock || config.autoIdleInactivityMinutes > 0 {
                statusLine = "状态：待机中（已开自动空闲触发）"
            } else {
                statusLine = "状态：待机中（定时器已关闭，0% CPU）"
            }
        } else if monitor.isInGracePeriod(config: config) {
            let rem = monitor.remainingGraceSeconds(config: config)
            statusLine = "状态：宽限期倒计时 \(rem)s · \(config.actionMode.shortName)"
        } else {
            statusLine = "状态：守护中 · \(config.actionMode.shortName) · >\(Int(config.cpuThresholdPercent))%(\(durationSec)s) + 多维规则"
        }
        let statusInfo = NSMenuItem(title: statusLine, action: nil, keyEquivalent: "")
        statusInfo.isEnabled = false
        menu.addItem(statusInfo)

        menu.addItem(.separator())

        // 3. Frozen processes (if any)
        if !monitor.frozenProcesses.isEmpty {
            let header = NSMenuItem(title: "已冻结进程（点击单个恢复）", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            for record in monitor.frozenProcesses.values.sorted(by: { $0.frozenAt > $1.frozenAt }) {
                let item = NSMenuItem(
                    title: "❄️ \(record.name) (PID \(record.pid)) · \(record.reason)",
                    action: #selector(resumeSingleFrozen(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = NSNumber(value: record.pid)
                menu.addItem(item)
            }

            let resumeAll = NSMenuItem(title: "♻️ 恢复全部已冻结进程", action: #selector(resumeAllFrozen), keyEquivalent: "")
            resumeAll.target = self
            menu.addItem(resumeAll)
            menu.addItem(.separator())
        }

        // 4. Current Top Processes
        let topHeader = NSMenuItem(
            title: isIdleMode ? "当前高占用进程（最近一次采样）" : "最近扫描的高占用进程",
            action: nil,
            keyEquivalent: ""
        )
        topHeader.isEnabled = false
        menu.addItem(topHeader)

        if monitor.latestTopProcesses.isEmpty {
            let empty = NSMenuItem(
                title: isScanningOnce ? "  正在采样 (1 秒)..." : "  暂无明显高占用进程",
                action: nil,
                keyEquivalent: ""
            )
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for proc in monitor.latestTopProcesses.prefix(6) {
                let tag = proc.isWhitelisted ? " [白名单]" : ""
                var extras = ""
                if proc.cswPerSec >= 8000 {
                    extras += String(format: " · 唤醒%.0fk/s", proc.cswPerSec / 1000.0)
                }
                if proc.diskIoMBPerSec >= 10.0 {
                    extras += String(format: " · IO %.0fMB/s", proc.diskIoMBPerSec)
                }
                let title = String(format: "  %@ (%d) · %.1f%% (均%.0f%%) · %.0fMB%@%@", proc.name, proc.pid, proc.cpuPercent, proc.rollingAvgCpu, proc.memoryMB, extras, tag)
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let sub = NSMenu()

                if !proc.isWhitelisted {
                    let killItem = NSMenuItem(title: "立即强杀 (kill -9)", action: #selector(manualKillProcess(_:)), keyEquivalent: "")
                    killItem.target = self
                    killItem.representedObject = proc
                    sub.addItem(killItem)

                    let freezeItem = NSMenuItem(title: "立即冻结 (SIGSTOP)", action: #selector(manualFreezeProcess(_:)), keyEquivalent: "")
                    freezeItem.target = self
                    freezeItem.representedObject = proc
                    sub.addItem(freezeItem)

                    sub.addItem(.separator())

                    let wlItem = NSMenuItem(title: "将 \"\(proc.name)\" 加入白名单", action: #selector(addWhitelistName(_:)), keyEquivalent: "")
                    wlItem.target = self
                    wlItem.representedObject = proc.name
                    sub.addItem(wlItem)
                } else {
                    let removeWl = NSMenuItem(title: "从名称白名单移除 \"\(proc.name)\"", action: #selector(removeWhitelistName(_:)), keyEquivalent: "")
                    removeWl.target = self
                    removeWl.representedObject = proc.name
                    removeWl.isEnabled = config.whitelistNames.contains(where: { $0.caseInsensitiveCompare(proc.name) == .orderedSame })
                    sub.addItem(removeWl)
                }

                if !proc.path.isEmpty {
                    let pathInfo = NSMenuItem(title: proc.path, action: nil, keyEquivalent: "")
                    pathInfo.isEnabled = false
                    sub.addItem(.separator())
                    sub.addItem(pathInfo)
                }

                item.submenu = sub
                menu.addItem(item)
            }
        }

        let scanItem = NSMenuItem(title: isScanningOnce ? "🔍 正在扫描..." : "🔍 立即扫描当前高占用进程", action: #selector(triggerManualScan), keyEquivalent: "")
        scanItem.target = self
        scanItem.isEnabled = !isScanningOnce
        menu.addItem(scanItem)

        // 5. Recent Action History
        if !monitor.history.isEmpty {
            menu.addItem(.separator())
            let histSub = NSMenu()
            for entry in monitor.history.prefix(12) {
                let ts = timeFormatter.string(from: entry.timestamp)
                let h = NSMenuItem(
                    title: "\(ts) · \(entry.name) (\(entry.pid)) · \(entry.triggerRule) → \(entry.action)",
                    action: nil,
                    keyEquivalent: ""
                )
                h.isEnabled = false
                histSub.addItem(h)
            }
            let histRoot = NSMenuItem(title: "最近处理记录 (\(monitor.history.count))", action: nil, keyEquivalent: "")
            histRoot.submenu = histSub
            menu.addItem(histRoot)
        }

        menu.addItem(.separator())

        // 6. Action Mode submenu
        let modeSub = NSMenu()
        for mode in GuardActionMode.allCases {
            let m = NSMenuItem(title: mode.displayName, action: #selector(selectActionMode(_:)), keyEquivalent: "")
            m.target = self
            m.representedObject = mode.rawValue
            m.state = (config.actionMode == mode) ? .on : .off
            modeSub.addItem(m)
        }
        let modeRoot = NSMenuItem(title: "处置模式：\(config.actionMode.shortName)", action: nil, keyEquivalent: "")
        modeRoot.submenu = modeSub
        menu.addItem(modeRoot)

        // 7. CPU Threshold submenu
        let threshSub = NSMenu()
        for pct in [30.0, 50.0, 80.0, 100.0, 150.0] {
            let m = NSMenuItem(title: "超过 \(Int(pct))% CPU", action: #selector(selectThreshold(_:)), keyEquivalent: "")
            m.target = self
            m.representedObject = NSNumber(value: pct)
            m.state = (abs(config.cpuThresholdPercent - pct) < 0.1) ? .on : .off
            threshSub.addItem(m)
        }
        let threshRoot = NSMenuItem(title: "CPU 阈值：>\(Int(config.cpuThresholdPercent))%", action: nil, keyEquivalent: "")
        threshRoot.submenu = threshSub
        menu.addItem(threshRoot)

        // 8. Sustained Duration submenu
        let hitsSub = NSMenu()
        for hits in [2, 3, 6, 12] {
            let secs = Int(Double(hits) * config.pollIntervalSeconds)
            let m = NSMenuItem(title: "持续 \(secs) 秒（连续 \(hits) 次超标）", action: #selector(selectHits(_:)), keyEquivalent: "")
            m.target = self
            m.representedObject = NSNumber(value: hits)
            m.state = (config.consecutiveHitsRequired == hits) ? .on : .off
            hitsSub.addItem(m)
        }
        let hitsRoot = NSMenuItem(title: "快速判定时长：\(durationSec) 秒", action: nil, keyEquivalent: "")
        hitsRoot.submenu = hitsSub
        menu.addItem(hitsRoot)

        // 9. Multi-scenario protection rules submenu
        let rulesSub = NSMenu()
        let rPulse = NSMenuItem(
            title: "抗间歇脉冲 & 60s长窗均载 (>\(Int(config.rollingAvgCpuThreshold))%)",
            action: #selector(toggleRulePulse),
            keyEquivalent: ""
        )
        rPulse.target = self
        rPulse.state = config.detectPulsesAndRollingAvg ? .on : .off
        rulesSub.addItem(rPulse)

        let rCsw = NSMenuItem(
            title: "高频唤醒 / 上下文切换风暴 (>\(Int(config.cswPerSecondThreshold / 1000))k/s)",
            action: #selector(toggleRuleCsw),
            keyEquivalent: ""
        )
        rCsw.target = self
        rCsw.state = config.detectWakeupStorm ? .on : .off
        rulesSub.addItem(rCsw)

        let rGroup = NSMenuItem(
            title: "应用组多子进程聚合高载 (>\(Int(config.appGroupCpuThreshold))%)",
            action: #selector(toggleRuleAppGroup),
            keyEquivalent: ""
        )
        rGroup.target = self
        rGroup.state = config.detectAppGroupCpu ? .on : .off
        rulesSub.addItem(rGroup)

        let rMem = NSMenuItem(
            title: "空闲内存泄漏暴涨 (+\(Int(config.memoryLeakGrowthMB))MB / 60s)",
            action: #selector(toggleRuleMemLeak),
            keyEquivalent: ""
        )
        rMem.target = self
        rMem.state = config.detectMemoryLeak ? .on : .off
        rulesSub.addItem(rMem)

        let rDisk = NSMenuItem(
            title: "异常磁盘 I/O 风暴 (>\(Int(config.diskIoMBPerSecThreshold))MB/s 持续30s)",
            action: #selector(toggleRuleDiskIo),
            keyEquivalent: ""
        )
        rDisk.target = self
        rDisk.state = config.detectDiskIoStorm ? .on : .off
        rulesSub.addItem(rDisk)

        let enabledRulesCount = [
            config.detectPulsesAndRollingAvg,
            config.detectWakeupStorm,
            config.detectAppGroupCpu,
            config.detectMemoryLeak,
            config.detectDiskIoStorm
        ].filter { $0 }.count
        let rulesRoot = NSMenuItem(title: "多场景防护规则 (\(enabledRulesCount)/5 已启用)", action: nil, keyEquivalent: "")
        rulesRoot.submenu = rulesSub
        menu.addItem(rulesRoot)

        // 10. Auto-Idle triggers submenu
        let autoSub = NSMenu()
        let lockToggle = NSMenuItem(
            title: "锁屏 / 息屏时自动进入（解锁自动恢复）",
            action: #selector(toggleAutoScreenLock),
            keyEquivalent: ""
        )
        lockToggle.target = self
        lockToggle.state = config.autoIdleOnScreenLock ? .on : .off
        autoSub.addItem(lockToggle)

        autoSub.addItem(.separator())
        let inactHeader = NSMenuItem(title: "无键鼠操作自动进入（动鼠标自动恢复）", action: nil, keyEquivalent: "")
        inactHeader.isEnabled = false
        autoSub.addItem(inactHeader)

        for mins in [0, 3, 5, 10, 15] {
            let label = mins == 0 ? "关闭（仅手动点击）" : "无操作 \(mins) 分钟后自动进入"
            let m = NSMenuItem(title: label, action: #selector(selectAutoInactivity(_:)), keyEquivalent: "")
            m.target = self
            m.representedObject = NSNumber(value: mins)
            m.state = (config.autoIdleInactivityMinutes == mins) ? .on : .off
            autoSub.addItem(m)
        }
        let autoLabel: String
        if config.autoIdleOnScreenLock && config.autoIdleInactivityMinutes > 0 {
            autoLabel = "锁屏 + \(config.autoIdleInactivityMinutes)分无操作"
        } else if config.autoIdleOnScreenLock {
            autoLabel = "锁屏触发"
        } else if config.autoIdleInactivityMinutes > 0 {
            autoLabel = "\(config.autoIdleInactivityMinutes)分无操作"
        } else {
            autoLabel = "仅手动"
        }
        let autoRoot = NSMenuItem(title: "自动进入空闲：\(autoLabel)", action: nil, keyEquivalent: "")
        autoRoot.submenu = autoSub
        menu.addItem(autoRoot)

        // 11. Notifications toggle
        let notifyItem = NSMenuItem(title: "处理时发送系统通知", action: #selector(toggleNotify), keyEquivalent: "")
        notifyItem.target = self
        notifyItem.state = config.notifyOnAction ? .on : .off
        menu.addItem(notifyItem)

        // 12. Tools & Settings submenu
        let toolsSub = NSMenu()

        let openCfg = NSMenuItem(title: "编辑白名单与配置文件 (config.json)", action: #selector(openConfigFile), keyEquivalent: "")
        openCfg.target = self
        toolsSub.addItem(openCfg)

        let reloadCfg = NSMenuItem(title: "重新加载配置文件", action: #selector(reloadConfig), keyEquivalent: "")
        reloadCfg.target = self
        toolsSub.addItem(reloadCfg)

        let openLog = NSMenuItem(title: "查看运行日志 (idle-guard.log)", action: #selector(openLogFile), keyEquivalent: "")
        openLog.target = self
        toolsSub.addItem(openLog)

        toolsSub.addItem(.separator())

        let loginItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = FileManager.default.fileExists(atPath: launchAgentURL.path) ? .on : .off
        toolsSub.addItem(loginItem)

        let toolsRoot = NSMenuItem(title: "白名单与设置", action: nil, keyEquivalent: "")
        toolsRoot.submenu = toolsSub
        menu.addItem(toolsRoot)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 IdleGuard", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Menu Actions

    @objc private func resumeSingleFrozen(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        _ = monitor.resumeFrozen(pid: pid_t(num.int32Value))
        updateStatusIcon()
        rebuildMenu()
    }

    @objc private func resumeAllFrozen() {
        monitor.resumeAllFrozen()
        updateStatusIcon()
        rebuildMenu()
    }

    @objc private func manualKillProcess(_ sender: NSMenuItem) {
        guard let proc = sender.representedObject as? ProcessSample else { return }
        let res = kill(proc.pid, SIGKILL)
        GuardLogger.shared.log("手动强杀: \(proc.name) (PID \(proc.pid)), res=\(res)")
        if config.notifyOnAction {
            sendNotification(title: "IdleGuard · 手动强杀", body: "\(proc.name) (PID \(proc.pid))")
        }
        triggerManualScan()
    }

    @objc private func manualFreezeProcess(_ sender: NSMenuItem) {
        guard let proc = sender.representedObject as? ProcessSample else { return }
        _ = monitor.freezeProcess(sample: proc, triggerRule: "手动冻结", reason: "手动冻结")
        triggerManualScan()
    }

    @objc private func addWhitelistName(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        if !config.whitelistNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            config.whitelistNames.append(name)
            config.save()
            GuardLogger.shared.log("已加入白名单: \(name)")
        }
        rebuildMenu()
    }

    @objc private func removeWhitelistName(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        config.whitelistNames.removeAll { $0.caseInsensitiveCompare(name) == .orderedSame }
        config.save()
        GuardLogger.shared.log("已移出白名单: \(name)")
        rebuildMenu()
    }

    @objc private func triggerManualScan() {
        guard !isScanningOnce else { return }
        isScanningOnce = true
        rebuildMenu()
        monitor.oneShotScan(config: config) { [weak self] _ in
            guard let self = self else { return }
            self.isScanningOnce = false
            self.rebuildMenu()
        }
    }

    @objc private func selectActionMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = GuardActionMode(rawValue: raw) else { return }
        config.actionMode = mode
        config.save()
        updateStatusIcon()
        rebuildMenu()
    }

    @objc private func selectThreshold(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        config.cpuThresholdPercent = num.doubleValue
        config.save()
        rebuildMenu()
    }

    @objc private func selectHits(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        config.consecutiveHitsRequired = num.intValue
        config.save()
        rebuildMenu()
    }

    @objc private func toggleRulePulse() {
        config.detectPulsesAndRollingAvg.toggle()
        config.save()
        rebuildMenu()
    }

    @objc private func toggleRuleCsw() {
        config.detectWakeupStorm.toggle()
        config.save()
        rebuildMenu()
    }

    @objc private func toggleRuleAppGroup() {
        config.detectAppGroupCpu.toggle()
        config.save()
        rebuildMenu()
    }

    @objc private func toggleRuleMemLeak() {
        config.detectMemoryLeak.toggle()
        config.save()
        rebuildMenu()
    }

    @objc private func toggleRuleDiskIo() {
        config.detectDiskIoStorm.toggle()
        config.save()
        rebuildMenu()
    }

    @objc private func toggleAutoScreenLock() {
        config.autoIdleOnScreenLock.toggle()
        config.save()
        rebuildMenu()
    }

    @objc private func selectAutoInactivity(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        config.autoIdleInactivityMinutes = num.intValue
        config.save()
        syncInactivityTimer()
        rebuildMenu()
    }

    @objc private func toggleNotify() {
        config.notifyOnAction.toggle()
        config.save()
        rebuildMenu()
    }

    @objc private func openConfigFile() {
        config.save()
        NSWorkspace.shared.open(GuardConfig.configURL)
    }

    @objc private func reloadConfig() {
        config = GuardConfig.load()
        syncInactivityTimer()
        GuardLogger.shared.log("已重新加载配置 (whitelist=\(config.whitelistNames.count))")
        updateStatusIcon()
        rebuildMenu()
    }

    @objc private func openLogFile() {
        if !FileManager.default.fileExists(atPath: GuardConfig.logURL.path) {
            GuardLogger.shared.log("打开日志文件")
        }
        NSWorkspace.shared.open(GuardConfig.logURL)
    }

    @objc private func toggleLaunchAtLogin() {
        let fm = FileManager.default
        if fm.fileExists(atPath: launchAgentURL.path) {
            try? fm.removeItem(at: launchAgentURL)
            GuardLogger.shared.log("已关闭开机自启")
        } else {
            let exePath = Bundle.main.executablePath ?? CommandLine.arguments[0]
            let plist: [String: Any] = [
                "Label": "com.local.idleguard",
                "ProgramArguments": [exePath],
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            try? fm.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: launchAgentURL, options: .atomic)
                GuardLogger.shared.log("已开启开机自启: \(exePath)")
            }
        }
        rebuildMenu()
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }

    // MARK: - Notifications

    private func sendNotification(title: String, body: String) {
        let escTitle = title.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let escBody = body.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "display notification \"\(escBody)\" with title \"\(escTitle)\""
        DispatchQueue.global(qos: .utility).async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            task.arguments = ["-e", script]
            task.standardOutput = Pipe()
            task.standardError = Pipe()
            try? task.run()
            task.waitUntilExit()
        }
    }
}
