import Foundation
import Darwin

struct ProcessSample {
    let pid: pid_t
    let ppid: pid_t
    let uid: uid_t
    let name: String
    let path: String
    let appGroup: String
    let cpuPercent: Double
    let rollingAvgCpu: Double
    let memoryMB: Double
    let cswPerSec: Double
    let diskIoMBPerSec: Double
    let startSec: UInt64
    let isWhitelisted: Bool
}

struct FrozenProcessRecord {
    let pid: pid_t
    let name: String
    let path: String
    let frozenAt: Date
    let cpuAtAction: Double
    let reason: String
}

struct ActionHistoryEntry {
    let timestamp: Date
    let pid: pid_t
    let name: String
    let path: String
    let cpuPercent: Double
    let triggerRule: String
    let action: String
}

final class ProcessMonitor {
    private struct RawSnapshot {
        let pid: pid_t
        let ppid: pid_t
        let uid: uid_t
        let name: String
        let path: String
        let appGroup: String
        let totalCpuNs: UInt64
        let memoryMB: Double
        let totalCsw: UInt64
        let totalDiskBytes: UInt64
        let startSec: UInt64
        let isStopped: Bool
    }

    private struct PreviousSample {
        let totalCpuNs: UInt64
        let totalCsw: UInt64
        let totalDiskBytes: UInt64
        let startSec: UInt64
    }

    private struct RollingState {
        var cpuHistory: [Double] = []
        var memoryHistoryMB: [Double] = []
        var consecutiveHighCpu: Int = 0
        var consecutiveHighCsw: Int = 0
        var consecutiveHighDisk: Int = 0
    }

    private let myUid: uid_t = getuid()
    private let myPid: pid_t = getpid()
    private let timebaseNumer: UInt64
    private let timebaseDenom: UInt64

    private var prevTimestamp: UInt64 = 0
    private var prevSamples: [pid_t: PreviousSample] = [:]
    private var rollingStates: [pid_t: RollingState] = [:]
    private var appGroupHistory: [String: [Double]] = [:]
    private var recentlyKilledKeys: [String: Date] = [:]
    private var lastAlertedPid: [pid_t: Date] = [:]
    private var idleStartedAt: Date?

    private(set) var latestTopProcesses: [ProcessSample] = []
    private(set) var frozenProcesses: [pid_t: FrozenProcessRecord] = [:]
    private(set) var history: [ActionHistoryEntry] = []

    var onActionTaken: ((ActionHistoryEntry) -> Void)?
    var onStateUpdated: (() -> Void)?

    init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        self.timebaseNumer = UInt64(info.numer)
        self.timebaseDenom = UInt64(max(info.denom, 1))
    }

    func startIdleSession() {
        idleStartedAt = Date()
        rollingStates.removeAll()
        appGroupHistory.removeAll()
        recentlyKilledKeys.removeAll()
        lastAlertedPid.removeAll()

        let now = DispatchTime.now().uptimeNanoseconds
        let raw = collectRawSnapshots()
        prevTimestamp = now
        prevSamples = Dictionary(uniqueKeysWithValues: raw.map {
            ($0.pid, PreviousSample(
                totalCpuNs: $0.totalCpuNs,
                totalCsw: $0.totalCsw,
                totalDiskBytes: $0.totalDiskBytes,
                startSec: $0.startSec
            ))
        })
        GuardLogger.shared.log("进入空闲模式 (baseline \(raw.count) 个用户进程)")
    }

    func stopIdleSession(resumeFrozen: Bool = true) {
        idleStartedAt = nil
        rollingStates.removeAll()
        appGroupHistory.removeAll()
        prevSamples.removeAll()
        prevTimestamp = 0
        if resumeFrozen {
            resumeAllFrozen()
        }
        GuardLogger.shared.log("退出空闲模式")
    }

    func isInGracePeriod(config: GuardConfig) -> Bool {
        guard let started = idleStartedAt else { return false }
        return Date().timeIntervalSince(started) < config.gracePeriodSeconds
    }

    func remainingGraceSeconds(config: GuardConfig) -> Int {
        guard let started = idleStartedAt else { return 0 }
        let rem = config.gracePeriodSeconds - Date().timeIntervalSince(started)
        return max(0, Int(ceil(rem)))
    }

    /// Perform one sampling tick. If `enforce` is true, apply all enabled multi-scenario rules.
    func poll(config: GuardConfig, enforce: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds
        let rawList = collectRawSnapshots()

        let aliveMap = Dictionary(uniqueKeysWithValues: rawList.map { ($0.pid, $0) })

        // Prune dead frozen records; also detect if a frozen process was externally resumed
        for (pid, rec) in Array(frozenProcesses) {
            guard let live = aliveMap[pid] else {
                frozenProcesses.removeValue(forKey: pid)
                continue
            }
            if !live.isStopped && Date().timeIntervalSince(rec.frozenAt) > 2.0 {
                // Externally resumed (SIGCONT) — allow rules to evaluate it again
                frozenProcesses.removeValue(forKey: pid)
                GuardLogger.shared.log("检测到冻结进程被外部恢复: \(rec.name) (PID \(pid))")
            }
        }

        guard prevTimestamp > 0, now > prevTimestamp else {
            prevTimestamp = now
            prevSamples = Dictionary(uniqueKeysWithValues: rawList.map {
                ($0.pid, PreviousSample(
                    totalCpuNs: $0.totalCpuNs,
                    totalCsw: $0.totalCsw,
                    totalDiskBytes: $0.totalDiskBytes,
                    startSec: $0.startSec
                ))
            })
            return
        }

        let elapsedNs = Double(now - prevTimestamp)
        let elapsedSec = max(elapsedNs / 1_000_000_000.0, 0.05)
        let ancestorPids = computeAncestorPids(from: rawList)
        let whitelistNameSet = Set(config.whitelistNames.map { $0.lowercased() })
        let diskExemptSet = Set(config.diskIoExemptNames.map { $0.lowercased() })
        let maxWindow = max(config.rollingWindowSamples, config.pulseWindowSamples, 12)

        var samples: [ProcessSample] = []
        samples.reserveCapacity(rawList.count)

        var nextPrev: [pid_t: PreviousSample] = [:]
        nextPrev.reserveCapacity(rawList.count)

        let inGrace = isInGracePeriod(config: config)
        var actedPidsThisTick: Set<pid_t> = []
        var nonWhitelistedByGroup: [String: [ProcessSample]] = [:]

        for item in rawList {
            nextPrev[item.pid] = PreviousSample(
                totalCpuNs: item.totalCpuNs,
                totalCsw: item.totalCsw,
                totalDiskBytes: item.totalDiskBytes,
                startSec: item.startSec
            )

            var cpuPct: Double = 0.0
            var cswPerSec: Double = 0.0
            var diskMBPerSec: Double = 0.0

            if let prev = prevSamples[item.pid], prev.startSec == item.startSec {
                if item.totalCpuNs >= prev.totalCpuNs {
                    cpuPct = (Double(item.totalCpuNs - prev.totalCpuNs) / elapsedNs) * 100.0
                }
                if item.totalCsw >= prev.totalCsw {
                    cswPerSec = Double(item.totalCsw - prev.totalCsw) / elapsedSec
                }
                if item.totalDiskBytes >= prev.totalDiskBytes {
                    diskMBPerSec = (Double(item.totalDiskBytes - prev.totalDiskBytes) / (1024.0 * 1024.0)) / elapsedSec
                }
            }

            let whitelisted = isProtected(
                item: item,
                ancestorPids: ancestorPids,
                whitelistNames: whitelistNameSet,
                whitelistPathSubstrings: config.whitelistPathSubstrings
            )

            // Update per-PID rolling state
            var state = rollingStates[item.pid] ?? RollingState()
            if enforce && !inGrace {
                state.cpuHistory.append(cpuPct)
                if state.cpuHistory.count > maxWindow {
                    state.cpuHistory.removeFirst(state.cpuHistory.count - maxWindow)
                }
                state.memoryHistoryMB.append(item.memoryMB)
                if state.memoryHistoryMB.count > maxWindow {
                    state.memoryHistoryMB.removeFirst(state.memoryHistoryMB.count - maxWindow)
                }
            }
            let rollingAvg = state.cpuHistory.isEmpty
                ? cpuPct
                : state.cpuHistory.reduce(0.0, +) / Double(state.cpuHistory.count)

            let sample = ProcessSample(
                pid: item.pid,
                ppid: item.ppid,
                uid: item.uid,
                name: item.name,
                path: item.path,
                appGroup: item.appGroup,
                cpuPercent: cpuPct,
                rollingAvgCpu: rollingAvg,
                memoryMB: item.memoryMB,
                cswPerSec: cswPerSec,
                diskIoMBPerSec: diskMBPerSec,
                startSec: item.startSec,
                isWhitelisted: whitelisted
            )
            samples.append(sample)

            guard enforce, !inGrace, !whitelisted, frozenProcesses[item.pid] == nil else {
                if !enforce || inGrace {
                    rollingStates.removeValue(forKey: item.pid)
                }
                continue
            }

            if !item.appGroup.isEmpty {
                nonWhitelistedByGroup[item.appGroup, default: []].append(sample)
            }

            // Evaluate per-process rules A, B, C, E, F
            if cpuPct >= config.cpuThresholdPercent {
                state.consecutiveHighCpu += 1
            } else {
                state.consecutiveHighCpu = 0
            }

            if config.detectWakeupStorm && cswPerSec >= config.cswPerSecondThreshold && cpuPct >= config.cswMinCpuPercent {
                state.consecutiveHighCsw += 1
            } else {
                state.consecutiveHighCsw = 0
            }

            let diskExempt = diskExemptSet.contains(item.name.lowercased())
            if config.detectDiskIoStorm && !diskExempt && diskMBPerSec >= config.diskIoMBPerSecThreshold {
                state.consecutiveHighDisk += 1
            } else {
                state.consecutiveHighDisk = 0
            }

            var triggeredRule: String? = nil

            // Rule A: Fast sustained high CPU
            if state.consecutiveHighCpu >= max(1, config.consecutiveHitsRequired) {
                triggeredRule = "持续高CPU (\(String(format: "%.0f", cpuPct))%)"
            }

            // Rule B1: Intermittent pulse hits within 30s sliding window (non-consecutive!)
            if triggeredRule == nil && config.detectPulsesAndRollingAvg {
                let recentSlice = state.cpuHistory.suffix(max(1, config.pulseWindowSamples))
                let pulseHits = recentSlice.filter { $0 >= config.cpuThresholdPercent }.count
                if pulseHits >= max(2, config.pulseHitsRequired) {
                    triggeredRule = "高频脉冲超标 (\(recentSlice.count)次中命中\(pulseHits)次)"
                }
            }

            // Rule B2: 60s rolling average CPU (catches short bursts under single-tick threshold)
            if triggeredRule == nil && config.detectPulsesAndRollingAvg && state.cpuHistory.count >= max(2, config.rollingWindowSamples) {
                let win = state.cpuHistory.suffix(config.rollingWindowSamples)
                let avg = win.reduce(0.0, +) / Double(win.count)
                if avg >= config.rollingAvgCpuThreshold {
                    triggeredRule = "长窗均载超标 (均\(String(format: "%.0f", avg))%)"
                }
            }

            // Rule C: Context-switch / wakeup storm
            if triggeredRule == nil && config.detectWakeupStorm && state.consecutiveHighCsw >= max(1, config.cswHitsRequired) {
                triggeredRule = "高频唤醒风暴 (\(Int(cswPerSec))/s)"
            }

            // Rule E: Idle memory leak / runaway growth
            if triggeredRule == nil && config.detectMemoryLeak && state.memoryHistoryMB.count >= 4 {
                if let oldestMem = state.memoryHistoryMB.first {
                    let growth = item.memoryMB - oldestMem
                    if growth >= config.memoryLeakGrowthMB && item.memoryMB >= config.memoryLeakMinTotalMB {
                        triggeredRule = "空闲内存暴涨 (+\(Int(growth))MB→\(Int(item.memoryMB))MB)"
                    }
                }
            }

            // Rule F: Sustained runaway disk I/O
            if triggeredRule == nil && config.detectDiskIoStorm && state.consecutiveHighDisk >= max(1, config.diskIoHitsRequired) {
                triggeredRule = "异常磁盘I/O (\(String(format: "%.0f", diskMBPerSec))MB/s)"
            }

            if let rule = triggeredRule {
                handleOffender(sample: sample, triggerRule: rule, config: config)
                actedPidsThisTick.insert(sample.pid)
                rollingStates.removeValue(forKey: item.pid)
            } else {
                rollingStates[item.pid] = state
            }
        }

        // Rule D: App-group aggregate CPU (e.g. multiple Electron/Chrome helpers each 20% -> 80% total)
        if enforce && !inGrace && config.detectAppGroupCpu {
            var activeGroups: Set<String> = []
            for (group, members) in nonWhitelistedByGroup {
                activeGroups.insert(group)
                // Only check multi-process groups that didn't already get acted on individually
                guard members.count >= 2 else { continue }
                if members.contains(where: { actedPidsThisTick.contains($0.pid) }) {
                    appGroupHistory.removeValue(forKey: group)
                    continue
                }
                let groupCpu = members.reduce(0.0) { $0 + $1.cpuPercent }
                var gHist = appGroupHistory[group] ?? []
                gHist.append(groupCpu)
                let winLen = max(config.appGroupHitsRequired * 2, 6)
                if gHist.count > winLen {
                    gHist.removeFirst(gHist.count - winLen)
                }
                let hits = gHist.filter { $0 >= config.appGroupCpuThreshold }.count
                if hits >= max(2, config.appGroupHitsRequired) {
                    // Pick the heaviest helper/child first (prefer Helper/Renderer over main process if comparable)
                    let sorted = members.sorted { a, b in
                        let aHelper = a.name.localizedCaseInsensitiveContains("helper") || a.name.localizedCaseInsensitiveContains("renderer")
                        let bHelper = b.name.localizedCaseInsensitiveContains("helper") || b.name.localizedCaseInsensitiveContains("renderer")
                        if aHelper != bHelper && min(a.cpuPercent, b.cpuPercent) >= 10.0 {
                            return aHelper
                        }
                        return a.cpuPercent > b.cpuPercent
                    }
                    if let target = sorted.first, target.cpuPercent >= 10.0 {
                        let rule = "应用组聚合高载 (\(group) \(members.count)进程合计\(String(format: "%.0f", groupCpu))%)"
                        handleOffender(sample: target, triggerRule: rule, config: config)
                        rollingStates.removeValue(forKey: target.pid)
                        appGroupHistory.removeValue(forKey: group)
                        continue
                    }
                }
                appGroupHistory[group] = gHist
            }
            for g in Array(appGroupHistory.keys) where !activeGroups.contains(g) {
                appGroupHistory.removeValue(forKey: g)
            }
        }

        // Prune exited PIDs from rollingStates
        for pid in Array(rollingStates.keys) where aliveMap[pid] == nil {
            rollingStates.removeValue(forKey: pid)
        }

        prevTimestamp = now
        prevSamples = nextPrev
        latestTopProcesses = samples
            .filter { $0.pid != myPid && ($0.cpuPercent >= 0.5 || $0.cswPerSec >= 3000 || $0.diskIoMBPerSec >= 5.0) }
            .sorted { $0.cpuPercent > $1.cpuPercent }
            .prefix(8)
            .map { $0 }

        onStateUpdated?()
    }

    /// One-shot scan (for manual "Scan Top Processes" when idle mode is off)
    func oneShotScan(config: GuardConfig, completion: @escaping ([ProcessSample]) -> Void) {
        let start = DispatchTime.now().uptimeNanoseconds
        let first = collectRawSnapshots()
        let firstMap = Dictionary(uniqueKeysWithValues: first.map {
            ($0.pid, PreviousSample(
                totalCpuNs: $0.totalCpuNs,
                totalCsw: $0.totalCsw,
                totalDiskBytes: $0.totalDiskBytes,
                startSec: $0.startSec
            ))
        })
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self else { return }
            let end = DispatchTime.now().uptimeNanoseconds
            let second = self.collectRawSnapshots()
            let elapsedNs = Double(max(end - start, 1))
            let elapsedSec = max(elapsedNs / 1_000_000_000.0, 0.05)
            let ancestors = self.computeAncestorPids(from: second)
            let wlNames = Set(config.whitelistNames.map { $0.lowercased() })
            var results: [ProcessSample] = []
            for item in second {
                guard let prev = firstMap[item.pid], prev.startSec == item.startSec else { continue }
                let cpuPct = item.totalCpuNs >= prev.totalCpuNs ? (Double(item.totalCpuNs - prev.totalCpuNs) / elapsedNs) * 100.0 : 0.0
                let cswRate = item.totalCsw >= prev.totalCsw ? Double(item.totalCsw - prev.totalCsw) / elapsedSec : 0.0
                let diskRate = item.totalDiskBytes >= prev.totalDiskBytes ? (Double(item.totalDiskBytes - prev.totalDiskBytes) / (1024.0 * 1024.0)) / elapsedSec : 0.0
                if cpuPct < 0.5 && cswRate < 3000 && diskRate < 5.0 { continue }
                let wl = self.isProtected(
                    item: item,
                    ancestorPids: ancestors,
                    whitelistNames: wlNames,
                    whitelistPathSubstrings: config.whitelistPathSubstrings
                )
                results.append(ProcessSample(
                    pid: item.pid, ppid: item.ppid, uid: item.uid,
                    name: item.name, path: item.path, appGroup: item.appGroup,
                    cpuPercent: cpuPct, rollingAvgCpu: cpuPct,
                    memoryMB: item.memoryMB, cswPerSec: cswRate,
                    diskIoMBPerSec: diskRate, startSec: item.startSec,
                    isWhitelisted: wl
                ))
            }
            let top = results.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(8).map { $0 }
            DispatchQueue.main.async {
                self.latestTopProcesses = top
                completion(top)
            }
        }
    }

    @discardableResult
    func resumeFrozen(pid: pid_t) -> Bool {
        guard let record = frozenProcesses.removeValue(forKey: pid) else { return false }
        let res = kill(pid, SIGCONT)
        GuardLogger.shared.log("已恢复冻结进程: \(record.name) (PID \(pid)), result=\(res)")
        onStateUpdated?()
        return res == 0
    }

    func resumeAllFrozen() {
        let pids = Array(frozenProcesses.keys)
        for pid in pids {
            _ = resumeFrozen(pid: pid)
        }
    }

    private func handleOffender(sample: ProcessSample, triggerRule: String, config: GuardConfig) {
        let now = Date()
        let key = sample.path.isEmpty ? sample.name : sample.path

        for (p, t) in recentlyKilledKeys where now.timeIntervalSince(t) > config.respawnWindowSeconds {
            recentlyKilledKeys.removeValue(forKey: p)
        }

        switch config.actionMode {
        case .alertOnly:
            if let last = lastAlertedPid[sample.pid], now.timeIntervalSince(last) < 60 {
                return
            }
            lastAlertedPid[sample.pid] = now
            recordAction(sample: sample, triggerRule: triggerRule, action: "仅告警（未操作）")

        case .freezeOnly:
            freezeProcess(sample: sample, triggerRule: triggerRule, reason: triggerRule)

        case .forceKill:
            forceKill(sample: sample, triggerRule: triggerRule, immediateSigkill: true)

        case .smartKill:
            if let prevKilledAt = recentlyKilledKeys[key],
               now.timeIntervalSince(prevKilledAt) <= config.respawnWindowSeconds {
                freezeProcess(sample: sample, triggerRule: triggerRule, reason: "强杀后被拉起，改用冻结")
            } else {
                recentlyKilledKeys[key] = now
                forceKill(sample: sample, triggerRule: triggerRule, immediateSigkill: false)
            }
        }
    }

    @discardableResult
    func freezeProcess(sample: ProcessSample, triggerRule: String = "手动冻结", reason: String) -> Bool {
        let res = kill(sample.pid, SIGSTOP)
        if res == 0 {
            frozenProcesses[sample.pid] = FrozenProcessRecord(
                pid: sample.pid,
                name: sample.name,
                path: sample.path,
                frozenAt: Date(),
                cpuAtAction: sample.cpuPercent,
                reason: reason
            )
            recordAction(sample: sample, triggerRule: triggerRule, action: "已冻结")
            onStateUpdated?()
            return true
        } else {
            GuardLogger.shared.log("冻结失败: \(sample.name) (PID \(sample.pid)), errno=\(errno)")
            return false
        }
    }

    private func forceKill(sample: ProcessSample, triggerRule: String, immediateSigkill: Bool) {
        if immediateSigkill {
            let killRes = kill(sample.pid, SIGKILL)
            if killRes == 0 {
                recordAction(sample: sample, triggerRule: triggerRule, action: "已强杀 (kill -9)")
            } else {
                GuardLogger.shared.log("强杀失败: \(sample.name) (PID \(sample.pid)), errno=\(errno)")
            }
            return
        }

        let termRes = kill(sample.pid, SIGTERM)
        if termRes != 0 {
            let killRes = kill(sample.pid, SIGKILL)
            if killRes == 0 {
                recordAction(sample: sample, triggerRule: triggerRule, action: "已强杀 (kill -9)")
            } else {
                GuardLogger.shared.log("强杀失败: \(sample.name) (PID \(sample.pid)), errno=\(errno)")
            }
            return
        }

        recordAction(sample: sample, triggerRule: triggerRule, action: "已强杀")
        let targetPid = sample.pid
        let targetName = sample.name
        let expectedStartSec = sample.startSec
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
            var bsd = proc_bsdinfo()
            let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            if proc_pidinfo(targetPid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize,
               bsd.pbi_start_tvsec == expectedStartSec {
                let res = kill(targetPid, SIGKILL)
                GuardLogger.shared.log("SIGTERM 未退出，已补发 SIGKILL: \(targetName) (PID \(targetPid)), res=\(res)")
            }
        }
    }

    private func recordAction(sample: ProcessSample, triggerRule: String, action: String) {
        let entry = ActionHistoryEntry(
            timestamp: Date(),
            pid: sample.pid,
            name: sample.name,
            path: sample.path,
            cpuPercent: sample.cpuPercent,
            triggerRule: triggerRule,
            action: action
        )
        history.insert(entry, at: 0)
        if history.count > 30 {
            history.removeLast(history.count - 30)
        }
        GuardLogger.shared.log("\(action) [\(triggerRule)]: \(sample.name) (PID \(sample.pid)) CPU=\(String(format: "%.1f", sample.cpuPercent))% MEM=\(Int(sample.memoryMB))MB CSW=\(Int(sample.cswPerSec))/s IO=\(String(format: "%.1f", sample.diskIoMBPerSec))MB/s PATH=\(sample.path)")
        onActionTaken?(entry)
    }

    private func isProtected(
        item: RawSnapshot,
        ancestorPids: Set<pid_t>,
        whitelistNames: Set<String>,
        whitelistPathSubstrings: [String]
    ) -> Bool {
        if item.pid <= 1 || item.pid == myPid || ancestorPids.contains(item.pid) {
            return true
        }
        if item.uid != myUid {
            return true
        }
        let lowerName = item.name.lowercased()
        if whitelistNames.contains(lowerName) {
            return true
        }
        if !item.path.isEmpty {
            let exeName = URL(fileURLWithPath: item.path).lastPathComponent.lowercased()
            if whitelistNames.contains(exeName) {
                return true
            }
            for sub in whitelistPathSubstrings where !sub.isEmpty {
                if item.path.contains(sub) {
                    return true
                }
            }
        }
        return false
    }

    private func computeAncestorPids(from list: [RawSnapshot]) -> Set<pid_t> {
        var ppidMap: [pid_t: pid_t] = [:]
        for item in list {
            ppidMap[item.pid] = item.ppid
        }
        var ancestors: Set<pid_t> = [myPid]
        var cur = getppid()
        var guardCounter = 0
        while cur > 1 && !ancestors.contains(cur) && guardCounter < 64 {
            ancestors.insert(cur)
            guard let next = ppidMap[cur] else { break }
            cur = next
            guardCounter += 1
        }
        return ancestors
    }

    private static func extractAppGroup(path: String) -> String {
        guard !path.isEmpty else { return "" }
        // Match first top-level *.app bundle in path (e.g. /Applications/Example.app/...)
        let parts = path.split(separator: "/")
        for part in parts {
            if part.hasSuffix(".app") {
                return String(part)
            }
        }
        return ""
    }

    private func collectRawSnapshots() -> [RawSnapshot] {
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return [] }
        let capacity = Int(estimatedCount) + 128
        var pids = [pid_t](repeating: 0, count: capacity)
        let bytes = Int32(capacity * MemoryLayout<pid_t>.size)
        let actualCount = proc_listallpids(&pids, bytes)
        guard actualCount > 0 else { return [] }

        var results: [RawSnapshot] = []
        results.reserveCapacity(Int(actualCount))

        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        let taskSize = Int32(MemoryLayout<proc_taskinfo>.size)
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)

        for i in 0..<Int(actualCount) {
            let pid = pids[i]
            if pid <= 1 { continue }

            var bsd = proc_bsdinfo()
            let bsdRet = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize)
            if bsdRet != bsdSize { continue }

            // Only inspect current user's processes (kernel-enforced safety boundary)
            if bsd.pbi_uid != myUid { continue }

            var task = proc_taskinfo()
            let taskRet = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, taskSize)
            if taskRet != taskSize { continue }

            // Fetch real physical footprint + disk I/O via proc_pid_rusage (zero subprocess overhead)
            var rusage = rusage_info_v4()
            let rusageOk = withUnsafeMutablePointer(to: &rusage) { ptr -> Bool in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rPtr in
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, rPtr) == 0
                }
            }

            let pathLen = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            let path = pathLen > 0 ? String(cString: pathBuffer) : ""

            let rawName = withUnsafeBytes(of: bsd.pbi_name) { ptr -> String in
                let cstr = ptr.bindMemory(to: CChar.self)
                if let base = cstr.baseAddress, base.pointee != 0 {
                    return String(cString: base)
                }
                return ""
            }
            let commName = withUnsafeBytes(of: bsd.pbi_comm) { ptr -> String in
                let cstr = ptr.bindMemory(to: CChar.self)
                if let base = cstr.baseAddress, base.pointee != 0 {
                    return String(cString: base)
                }
                return ""
            }
            let name: String
            if !path.isEmpty {
                name = URL(fileURLWithPath: path).lastPathComponent
            } else if !rawName.isEmpty {
                name = rawName
            } else {
                name = commName
            }

            let totalTicks = task.pti_total_user &+ task.pti_total_system
            let totalNs = (totalTicks / timebaseDenom) &* timebaseNumer &+ ((totalTicks % timebaseDenom) &* timebaseNumer) / timebaseDenom
            let memBytes = rusageOk && rusage.ri_phys_footprint > 0 ? rusage.ri_phys_footprint : task.pti_resident_size
            let memMB = Double(memBytes) / (1024.0 * 1024.0)
            let totalDiskBytes = rusageOk ? (rusage.ri_diskio_bytesread &+ rusage.ri_diskio_byteswritten) : 0
            let isStopped = (bsd.pbi_status == UInt32(SSTOP))

            results.append(RawSnapshot(
                pid: pid,
                ppid: pid_t(bsd.pbi_ppid),
                uid: bsd.pbi_uid,
                name: name,
                path: path,
                appGroup: Self.extractAppGroup(path: path),
                totalCpuNs: totalNs,
                memoryMB: memMB,
                totalCsw: UInt64(max(0, task.pti_csw)),
                totalDiskBytes: totalDiskBytes,
                startSec: bsd.pbi_start_tvsec,
                isStopped: isStopped
            ))
        }
        return results
    }
}
