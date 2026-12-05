// 合盖 AI 守护（LidAIGuard）
//
// 规则：
//   有 AI 在跑时合盖 -> 电脑不睡，内屏立刻熄灭，AI 接着跑；
//   AI 跑完（再等 2 分钟宽限）-> 盖子还合着就让电脑睡眠；
//   没 AI 在跑时合盖 -> 跟平常一样直接睡。
//   接着外接显示器时不插手（macOS 自己的合盖模式会管）。
//   用电池且电量 <= 15% 时不再硬撑，照常睡眠。
//
// 怎么算「AI 在跑」：
//   1. Claude 桌面版正在工作（它工作时会持有名为 "Electron" 的防睡眠断言）；
//   2. caffeinate / claude / codex 持有防睡眠断言（caffeinate 可以手动用来「声明有活在跑」）；
//   3. Antigravity 有对话在跑（由 Antigravity 钩子在 busy/ 文件夹里留标记，
//      开始时写、结束时删，工具调用时刷新；超过 90 分钟没刷新的标记当作失效）。
//
// 合盖不睡的办法：
//   主办法：sudo -n /usr/bin/pmset -a disablesleep 1/0。需要一条只放行这两条命令的免密规则，
//     install.sh 会装到 /etc/sudoers.d/lid-ai-guard（已有同样的规则就不装，比如 Amphetamine Enhancer 的 Power Protect）。
//   后备：IOPMrootDomain 的 kPMSetClamshellSleepState（选择子 12）。这个开关 powerd 会在插拔电源、
//     换显示器、断言变化时自己改回去，合盖那一刻要是刚好被改回去就会睡着，所以只在免密规则不在时用，并且每 2 秒重设一次。
//
// 用法：LidAIGuard run（常驻）| LidAIGuard status（看当前判断）
// 日志：~/Library/Logs/LidAIGuard.log
// 开机启动：~/Library/LaunchAgents/local.lid-ai-guard.plist（install.sh 生成）

import Foundation
import IOKit
import IOKit.pwr_mgt
import IOKit.ps
import CoreGraphics
import Darwin

// MARK: - 配置

let graceSeconds: TimeInterval = 120        // AI 停下后再等多久才让电脑睡
let batteryFloorPercent = 15                // 用电池时低于这个电量就不再硬撑
let agyStaleSeconds: TimeInterval = 90 * 60 // Antigravity 标记多久没刷新算失效
let pollSeconds = 2.0

let home = FileManager.default.homeDirectoryForCurrentUser
let baseDir = home.appendingPathComponent("Library/Application Support/LidAIGuard")
let agyBusyDir = baseDir.appendingPathComponent("busy")
let logURL = home.appendingPathComponent("Library/Logs/LidAIGuard.log")

// 哪些程序的防睡眠断言算「AI 在跑」：进程名 -> 断言名（nil 表示任何名字都算）
let busyRules: [(process: String, name: String?)] = [
    ("Claude", "Electron"),
    ("caffeinate", nil),
    ("claude", nil),
    ("Codex", nil),
    ("codex", nil),
]
let sleepPreventingTypes: Set<String> = [
    "PreventUserIdleSystemSleep", "NoIdleSleepAssertion", "PreventSystemSleep",
]

// MARK: - 日志

func log(_ message: String) {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let line = "\(formatter.string(from: Date())) \(message)\n"
    if let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
       let size = attrs[.size] as? Int, size > 1024 * 1024 {
        try? FileManager.default.removeItem(at: logURL)
    }
    if let handle = try? FileHandle(forWritingTo: logURL) {
        handle.seekToEndOfFile()
        handle.write(line.data(using: .utf8)!)
        try? handle.close()
    } else {
        try? line.data(using: .utf8)!.write(to: logURL)
    }
}

// MARK: - 电源管理（IOPMrootDomain）

let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
var rootConnect: io_connect_t = 0

func openRootDomain() -> Bool {
    guard rootDomain != 0 else { return false }
    return IOServiceOpen(rootDomain, mach_task_self_, 0, &rootConnect) == KERN_SUCCESS
}

/// true = 合盖不睡；false = 恢复合盖就睡
@discardableResult
func setClamshellSleepDisabled(_ disabled: Bool) -> kern_return_t {
    var input: UInt64 = disabled ? 1 : 0
    return IOConnectCallScalarMethod(rootConnect, 12, &input, 1, nil, nil)
}

func rootDomainBool(_ key: String) -> Bool? {
    guard let value = IORegistryEntryCreateCFProperty(rootDomain, key as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() else { return nil }
    if let b = value as? Bool { return b }
    return (value as? NSNumber)?.boolValue
}

func lidClosed() -> Bool { rootDomainBool("AppleClamshellState") ?? false }

/// 系统层面的「禁止睡眠」（pmset disablesleep）现在是否开着
func systemSleepDisabled() -> Bool { rootDomainBool("SleepDisabled") ?? false }

/// 用免密规则执行 pmset -a disablesleep 1/0，成功返回 true
func sudoDisableSleep(_ on: Bool) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
    p.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

func amphetamineRunning() -> Bool {
    var pids = [pid_t](repeating: 0, count: 4096)
    let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    return pids.prefix(Int(max(n, 0))).contains { $0 > 0 && processName($0) == "Amphetamine" }
}

var sleepBlocked = false      // 我们这边正在挡着睡眠
var usingLidSwitch = false    // 免密规则用不了，正在用选择子 12 后备
var lastSudoRetry = Date.distantPast

// 挡着睡眠时留一个标记文件 ~/Library/Application Support/LidAIGuard/blocking，
// 别的脚本（比如自己写的「合盖+电池就睡」脚本）可以看它在不在，在就让路
let blockingMarker = baseDir.appendingPathComponent("blocking")
func setBlockingMarker(_ on: Bool) {
    if on {
        FileManager.default.createFile(atPath: blockingMarker.path, contents: Data())
    } else {
        try? FileManager.default.removeItem(at: blockingMarker)
    }
}

func setSleepBlocked(_ on: Bool) {
    setBlockingMarker(on)
    let ok = sudoDisableSleep(on)
    if on {
        usingLidSwitch = !ok
        if ok {
            log("sleep blocked: pmset disablesleep 1 ok (SleepDisabled=\(systemSleepDisabled()))")
        } else {
            let r = setClamshellSleepDisabled(true)
            log("sleep blocked: pmset disablesleep 1 FAILED, using lid switch fallback (result \(r))")
        }
    } else {
        if usingLidSwitch { setClamshellSleepDisabled(false) }
        usingLidSwitch = false
        log("sleep allowed again: pmset disablesleep 0 \(ok ? "ok" : "FAILED") (SleepDisabled=\(systemSleepDisabled()))")
    }
    sleepBlocked = on
}

// MARK: - 屏幕

func onlineDisplays() -> [CGDirectDisplayID] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetOnlineDisplayList(16, &ids, &count)
    return Array(ids[0..<Int(count)])
}

func externalDisplayConnected() -> Bool {
    onlineDisplays().contains { CGDisplayIsBuiltin($0) == 0 }
}

func builtinDisplayAwake() -> Bool {
    onlineDisplays().contains { CGDisplayIsBuiltin($0) != 0 && CGDisplayIsAsleep($0) == 0 }
}

func runPmset(_ args: [String]) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    p.arguments = args
    try? p.run()
    p.waitUntilExit()
}

// MARK: - 电池

func batteryState() -> (onBattery: Bool, percent: Int) {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
        return (false, 100)
    }
    for source in list {
        guard let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any]
        else { continue }
        let state = desc[kIOPSPowerSourceStateKey] as? String
        let percent = desc[kIOPSCurrentCapacityKey] as? Int ?? 100
        return (state == kIOPSBatteryPowerValue, percent)
    }
    return (false, 100)
}

// MARK: - 「AI 在跑」的判断

func processName(_ pid: pid_t) -> String {
    var buffer = [CChar](repeating: 0, count: 4096)
    if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
        return (String(cString: buffer) as NSString).lastPathComponent
    }
    return ""
}

func busyReasons() -> [String] {
    var reasons: [String] = []

    var byProcess: Unmanaged<CFDictionary>?
    if IOPMCopyAssertionsByProcess(&byProcess) == kIOReturnSuccess,
       let dict = byProcess?.takeRetainedValue() as? [NSNumber: [[String: Any]]] {
        for (pidNumber, assertions) in dict {
            let pid = pid_t(pidNumber.int32Value)
            var name: String? = nil
            for assertion in assertions {
                guard let type = assertion["AssertType"] as? String, sleepPreventingTypes.contains(type)
                else { continue }
                if name == nil {
                    name = (assertion["Process Name"] as? String) ?? processName(pid)
                }
                let assertName = assertion["AssertName"] as? String ?? ""
                if busyRules.contains(where: { $0.process == name && ($0.name == nil || $0.name == assertName) }) {
                    reasons.append("\(name ?? "?")[\(assertName)]")
                }
            }
        }
    }

    if let files = try? FileManager.default.contentsOfDirectory(at: agyBusyDir,
                                                                includingPropertiesForKeys: [.contentModificationDateKey]) {
        for file in files where file.lastPathComponent.hasPrefix("agy-") {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified = modified, Date().timeIntervalSince(modified) < agyStaleSeconds {
                reasons.append("Antigravity")
                break
            }
        }
    }
    return reasons
}

// MARK: - 常驻循环

/// 「禁止睡眠」被别的程序关掉了（有些远程控制软件的系统助手会不时用 pmset 重写电源设置，
/// 实测网易 UU 远程每 5–10 分钟一次）-> 马上重新打开
func reblockIfTurnedOff() {
    guard sleepBlocked && !usingLidSwitch && !systemSleepDisabled() else { return }
    let now = Date()
    guard now.timeIntervalSince(lastSudoRetry) >= 2 else { return }
    lastSudoRetry = now
    log("SleepDisabled was turned off by something else -> blocking again")
    setSleepBlocked(true)
}

var lastBusyAt: Date? = nil
var previousLidClosed = false
var lastDisplayOff = Date.distantPast
var lastSleepNow = Date.distantPast
var lastReasonsText = ""
var lowBatteryLogged = false
var lastTick = Date()
var pendingSleep = false      // AI 刚跑完、盖子合着：等电脑真的睡下去

func tick() {
    let now = Date()
    // 两次检查隔了很久，说明电脑刚睡过一觉（醒来可能只是后台维护），不再追着让它睡
    if now.timeIntervalSince(lastTick) > 15 {
        log("system was asleep for \(Int(now.timeIntervalSince(lastTick)))s")
        pendingSleep = false
    }
    lastTick = now
    let reasons = busyReasons()
    if !reasons.isEmpty { lastBusyAt = now }

    let reasonsText = reasons.sorted().joined(separator: ", ")
    if reasonsText != lastReasonsText {
        log(reasons.isEmpty ? "AI idle" : "AI busy: \(reasonsText)")
        lastReasonsText = reasonsText
    }

    var keepAwake = !reasons.isEmpty
        || (lastBusyAt.map { now.timeIntervalSince($0) < graceSeconds } ?? false)

    let battery = batteryState()
    if battery.onBattery && battery.percent <= batteryFloorPercent {
        if keepAwake && !lowBatteryLogged {
            log("battery \(battery.percent)% <= \(batteryFloorPercent)%: not keeping the Mac awake")
            lowBatteryLogged = true
        }
        keepAwake = false
    } else {
        lowBatteryLogged = false
    }

    let closed = lidClosed()
    let external = externalDisplayConnected()

    if keepAwake != sleepBlocked {
        setSleepBlocked(keepAwake)
        // AI 刚跑完而盖子合着 -> 接下来让电脑睡
        if !keepAwake && closed && !external { pendingSleep = true }
    } else if sleepBlocked {
        if usingLidSwitch {
            setClamshellSleepDisabled(true)            // powerd 会改回去，持续重设
        } else {
            reblockIfTurnedOff()
        }
    }

    if closed && !external {
        if keepAwake {
            pendingSleep = false
            if !previousLidClosed {
                runPmset(["displaysleepnow"])
                lastDisplayOff = now
                log("lid closed while AI busy -> display off, staying awake")
            } else if now.timeIntervalSince(lastDisplayOff) >= 10 && builtinDisplayAwake() {
                runPmset(["displaysleepnow"])
                lastDisplayOff = now
                log("display woke while lid closed -> display off again")
            }
        } else if pendingSleep && now.timeIntervalSince(lastSleepNow) >= 30 {
            lastSleepNow = now
            log("lid closed and AI done -> sleep now")
            runPmset(["sleepnow"])
        }
    } else {
        pendingSleep = false
    }
    previousLidClosed = closed
}

/// 免密规则在不在（只问 sudo 能不能免密执行，不真的执行）
func sudoRuleAvailable() -> Bool {
    ["1", "0"].allSatisfy { value in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", value]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}

func printStatus() {
    let reasons = busyReasons()
    let battery = batteryState()
    print("lid closed: \(lidClosed())")
    print("passwordless pmset disablesleep rule: \(sudoRuleAvailable() ? "yes" : "NO (lid switch fallback, less reliable)")")
    print("SleepDisabled (pmset disablesleep): \(systemSleepDisabled())")
    print("AppleClamshellCausesSleep: \(rootDomainBool("AppleClamshellCausesSleep").map(String.init) ?? "?")")
    print("external display: \(externalDisplayConnected())")
    print("built-in display awake: \(builtinDisplayAwake())")
    print("battery: \(battery.onBattery ? "on battery" : "on AC"), \(battery.percent)%")
    print("AI busy: \(reasons.isEmpty ? "no" : reasons.joined(separator: ", "))")
}

// MARK: - 入口

var signalSources: [DispatchSourceSignal] = []
var mainTimer: DispatchSourceTimer?
var fastCheckTimer: DispatchSourceTimer?
let mode = CommandLine.arguments.dropFirst().first ?? "status"

switch mode {
case "status":
    printStatus()

case "run":
    guard openRootDomain() else { log("cannot open IOPMrootDomain, exiting"); exit(1) }
    try? FileManager.default.createDirectory(at: agyBusyDir, withIntermediateDirectories: true)
    log("started (pid \(getpid()))")
    setBlockingMarker(false)
    // 上次可能是挡着睡眠时意外退出的：Amphetamine 没在用的话，先把「禁止睡眠」关掉
    if systemSleepDisabled() && !amphetamineRunning() {
        log("SleepDisabled was left on -> turning it off (\(sudoDisableSleep(false) ? "ok" : "FAILED"))")
    }

    // 退出时恢复正常睡眠
    for sig in [SIGTERM, SIGINT, SIGHUP] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            if sleepBlocked { setSleepBlocked(false) }
            log("stopping (signal \(sig))")
            exit(0)
        }
        source.resume()
        signalSources.append(source)
    }

    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now(), repeating: pollSeconds)
    timer.setEventHandler { tick() }
    timer.resume()
    mainTimer = timer

    // 每 0.25 秒看一眼「禁止睡眠」还开着没有（只读一个系统属性，开销很小）
    let fastTimer = DispatchSource.makeTimerSource(queue: .main)
    fastTimer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(50))
    fastTimer.setEventHandler { reblockIfTurnedOff() }
    fastTimer.resume()
    fastCheckTimer = fastTimer
    dispatchMain()

default:
    print("usage: LidAIGuard run | status")
    exit(2)
}
