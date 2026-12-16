import AppKit
import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt

// MARK: - Core Power Types

enum PowerSourceKind: String, Codable, Equatable {
    case ac
    case battery
    case ups
    case unknown

    var displayText: String {
        switch self {
        case .ac: return "已接通电源（AC）"
        case .battery: return "使用电池"
        case .ups: return "UPS 供电"
        case .unknown: return "电源状态未知"
        }
    }
}

enum TriStateBool: String, Codable, Equatable {
    case yes
    case no
    case unknown
}

enum ThermalPressure: Int, Codable, Comparable, Equatable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    static func < (lhs: ThermalPressure, rhs: ThermalPressure) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    init(processInfoState: ProcessInfo.ThermalState) {
        switch processInfoState {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .serious
        }
    }

    var displayText: String {
        switch self {
        case .nominal: return "正常"
        case .fair: return "轻度温升"
        case .serious: return "严重偏热 ⚠️"
        case .critical: return "危急过热 🔥"
        }
    }
}

enum PowerCommand: String, CaseIterable, Codable, Hashable {
    case disableSleepOff
    case disableSleepOn
    case batteryLowPowerOff
    case batteryLowPowerOn
    case acLowPowerOff
    case acLowPowerOn

    var pmsetArguments: [String] {
        switch self {
        case .disableSleepOff: return ["-a", "disablesleep", "0"]
        case .disableSleepOn: return ["-a", "disablesleep", "1"]
        case .batteryLowPowerOff: return ["-b", "lowpowermode", "0"]
        case .batteryLowPowerOn: return ["-b", "lowpowermode", "1"]
        case .acLowPowerOff: return ["-c", "lowpowermode", "0"]
        case .acLowPowerOn: return ["-c", "lowpowermode", "1"]
        }
    }

    var canonicalCommandLine: String {
        "/usr/bin/pmset " + pmsetArguments.joined(separator: " ")
    }

    var humanDescription: String {
        switch self {
        case .disableSleepOff: return "恢复正常休眠（disablesleep 0）"
        case .disableSleepOn: return "开启合盖不休眠（disablesleep 1）"
        case .batteryLowPowerOff: return "关闭电池低功耗（-b lowpowermode 0）"
        case .batteryLowPowerOn: return "开启电池低功耗（-b lowpowermode 1）"
        case .acLowPowerOff: return "关闭插电低功耗（-c lowpowermode 0）"
        case .acLowPowerOn: return "开启插电低功耗（-c lowpowermode 1）"
        }
    }
}

enum PowerEngineError: LocalizedError, Equatable {
    case commandFailed(command: String, exitCode: Int32, detail: String)
    case verificationMismatch(field: String, expected: String, actual: String)
    case cancelled
    case invalidUsername(String)
    case permissionMissing(String)
    case systemCallFailed(call: String, code: Int32)

    var errorDescription: String? {
        switch self {
        case .commandFailed(let command, let exitCode, let detail):
            if detail.isEmpty {
                return "执行 \(command) 失败（退出码 \(exitCode)）"
            }
            return "执行 \(command) 失败（退出码 \(exitCode)）：\(detail)"
        case .verificationMismatch(let field, let expected, let actual):
            return "\(field) 状态校验不一致（期望：\(expected)，实际：\(actual)）"
        case .cancelled:
            return "已取消管理员授权"
        case .invalidUsername(let user):
            return "当前用户名包含非法字符，拒绝写入 sudoers：\(user)"
        case .permissionMissing(let detail):
            return detail
        case .systemCallFailed(let call, let code):
            return "系统调用 \(call) 失败（错误码 \(code)）"
        }
    }
}

struct PmsetCustomConfig: Equatable, Codable {
    var batteryLowPowerMode: Bool?
    var acLowPowerMode: Bool?
}

struct SystemPowerSnapshot: Equatable {
    var sleepDisabled: TriStateBool
    var clamshellClosed: TriStateBool
    var powerSource: PowerSourceKind
    var batteryPercent: Int?
    var isCharging: Bool?
    var activeLowPowerMode: Bool
    var customConfig: PmsetCustomConfig?
    var thermalPressure: ThermalPressure
}

// MARK: - Shared System Process Lister

enum SystemProcessLister {
    static func listAllPIDs() -> [pid_t] {
        let pidCount = proc_listallpids(nil, 0)
        guard pidCount > 0 else { return [] }
        var capacity = Int(pidCount) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        var count = pids.withUnsafeMutableBufferPointer { buf in
            proc_listallpids(buf.baseAddress, Int32(buf.count * MemoryLayout<pid_t>.size))
        }
        if count >= capacity {
            capacity *= 2
            pids = [pid_t](repeating: 0, count: capacity)
            count = pids.withUnsafeMutableBufferPointer { buf in
                proc_listallpids(buf.baseAddress, Int32(buf.count * MemoryLayout<pid_t>.size))
            }
        }
        guard count > 0 else { return [] }
        let validCount = min(Int(count), pids.count)
        if validCount < pids.count {
            pids.removeSubrange(validCount..<pids.count)
        }
        return pids
    }
}

// MARK: - Safe Subprocess Runner

struct ProcessRunResult: Equatable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool
    let launchError: String?
}

enum SafeProcessRunner {
    static func appleScriptEscape(_ s: String) -> String {
        s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    static func isUserCancelled(_ res: ProcessRunResult) -> Bool {
        res.stderr.contains("-128") || res.stderr.localizedCaseInsensitiveContains("User canceled")
    }

    static func runAdminShellScript(_ shellScript: String, timeout: TimeInterval = 180.0) -> ProcessRunResult {
        let script = "do shell script \"\(appleScriptEscape(shellScript))\" with administrator privileges"
        return run("/usr/bin/osascript", arguments: ["-e", script], timeout: timeout)
    }
    static func run(
        _ executablePath: String,
        arguments: [String],
        timeout: TimeInterval = 15.0,
        maxBytes: Int = 512 * 1024
    ) -> ProcessRunResult {
        var outFds: [Int32] = [-1, -1]
        var errFds: [Int32] = [-1, -1]

        guard pipe(&outFds) == 0 else {
            let errStr = String(cString: strerror(errno))
            return ProcessRunResult(exitCode: -1, stdout: "", stderr: errStr, timedOut: false, launchError: errStr)
        }
        guard pipe(&errFds) == 0 else {
            let errStr = String(cString: strerror(errno))
            close(outFds[0])
            close(outFds[1])
            return ProcessRunResult(exitCode: -1, stdout: "", stderr: errStr, timedOut: false, launchError: errStr)
        }

        // Prevent pipe descriptors from leaking into unrelated exec'd processes
        for fd in [outFds[0], outFds[1], errFds[0], errFds[1]] {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, outFds[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, errFds[1], STDERR_FILENO)

        // Isolate child into its own process group so timeout kills child + grandchildren cleanly
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)

        let argvStrings = [executablePath] + arguments
        var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        defer { cArgv.forEach { if let p = $0 { free(p) } } }

        let envStrings = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
        var cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer { cEnvp.forEach { if let p = $0 { free(p) } } }

        var pid: pid_t = -1
        let spawnRet = posix_spawn(&pid, executablePath, &fileActions, &attr, &cArgv, &cEnvp)

        // Always close parent's write ends immediately on all paths
        close(outFds[1])
        close(errFds[1])
        outFds[1] = -1
        errFds[1] = -1

        guard spawnRet == 0 else {
            close(outFds[0])
            close(errFds[0])
            let errStr = String(cString: strerror(spawnRet))
            return ProcessRunResult(
                exitCode: -1,
                stdout: "",
                stderr: errStr,
                timedOut: false,
                launchError: errStr
            )
        }

        var outReadFd = outFds[0]
        var errReadFd = errFds[0]
        defer {
            if outReadFd >= 0 { close(outReadFd) }
            if errReadFd >= 0 { close(errReadFd) }
        }

        _ = fcntl(outReadFd, F_SETFL, fcntl(outReadFd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(errReadFd, F_SETFL, fcntl(errReadFd, F_GETFL) | O_NONBLOCK)

        var outData = Data()
        var errData = Data()
        var exited = false
        var exitStatus: Int32 = 0
        var timedOut = false

        let startUptime = ProcessInfo.processInfo.systemUptime
        let timeoutDeadline = startUptime + max(0.01, timeout)
        var drainDeadline: TimeInterval? = nil

        func drainFd(_ fd: inout Int32, into buffer: inout Data, maxChunks: Int = 16) {
            guard fd >= 0 else { return }
            var chunk = [UInt8](repeating: 0, count: 16384)
            var chunksRead = 0
            while chunksRead < maxChunks {
                let n = read(fd, &chunk, chunk.count)
                if n > 0 {
                    chunksRead += 1
                    if buffer.count < maxBytes {
                        let remain = maxBytes - buffer.count
                        buffer.append(contentsOf: chunk.prefix(min(n, remain)))
                    }
                } else if n == 0 {
                    close(fd)
                    fd = -1
                    return
                } else {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    close(fd)
                    fd = -1
                    return
                }
            }
        }

        func reapNonBlocking() {
            guard !exited else { return }
            var status: Int32 = 0
            while true {
                let w = waitpid(pid, &status, WNOHANG)
                if w == pid {
                    exited = true
                    exitStatus = decodeWaitStatus(status)
                    drainDeadline = ProcessInfo.processInfo.systemUptime + 1.0
                    return
                } else if w < 0 && errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }

        func isProcessGroupAlive() -> Bool {
            if kill(-pid, 0) == 0 {
                return true
            }
            return errno == EPERM
        }

        func waitForKillReap(maxWait: TimeInterval, waitForGroup: Bool) {
            let killDeadline = ProcessInfo.processInfo.systemUptime + maxWait
            while ProcessInfo.processInfo.systemUptime < killDeadline {
                drainFd(&outReadFd, into: &outData)
                drainFd(&errReadFd, into: &errData)
                reapNonBlocking()
                let done = exited && (!waitForGroup || !isProcessGroupAlive())
                if done { return }
                usleep(10_000)
            }
        }

        let backoffStepsMs: [Double] = [10.0, 25.0, 50.0, 100.0]
        var backoffIndex = 0

        while true {
            var pollFds: [pollfd] = []
            if outReadFd >= 0 {
                pollFds.append(pollfd(fd: outReadFd, events: Int16(POLLIN), revents: 0))
            }
            if errReadFd >= 0 {
                pollFds.append(pollfd(fd: errReadFd, events: Int16(POLLIN), revents: 0))
            }

            let now = ProcessInfo.processInfo.systemUptime
            if exited {
                if pollFds.isEmpty { break }
                let remainMs = Int32(max(0, ((drainDeadline ?? now) - now) * 1000.0))
                if remainMs == 0 {
                    drainFd(&outReadFd, into: &outData)
                    drainFd(&errReadFd, into: &errData)
                    break
                }
                let pRet = pollFds.withUnsafeMutableBufferPointer { buf in
                    poll(buf.baseAddress, nfds_t(buf.count), min(remainMs, 50))
                }
                if pRet > 0 {
                    for pfd in pollFds where pfd.revents != 0 {
                        if pfd.fd == outReadFd {
                            drainFd(&outReadFd, into: &outData)
                        } else if pfd.fd == errReadFd {
                            drainFd(&errReadFd, into: &errData)
                        }
                    }
                }
                if ProcessInfo.processInfo.systemUptime >= (drainDeadline ?? now) {
                    drainFd(&outReadFd, into: &outData)
                    drainFd(&errReadFd, into: &errData)
                    break
                }
                continue
            }

            // Still running: poll stdout/stderr concurrently while monitoring timeout
            let remainSec = timeoutDeadline - now
            if remainSec <= 0 {
                timedOut = true
                kill(-pid, SIGTERM)
                kill(pid, SIGTERM)
                waitForKillReap(maxWait: 0.5, waitForGroup: true)
                if !exited || isProcessGroupAlive() {
                    kill(-pid, SIGKILL)
                    kill(pid, SIGKILL)
                    waitForKillReap(maxWait: 1.0, waitForGroup: true)
                }
                drainFd(&outReadFd, into: &outData)
                drainFd(&errReadFd, into: &errData)
                break
            }

            let stepMs = backoffStepsMs[backoffIndex]
            let waitMs = Int32(max(1, min(remainSec * 1000.0, stepMs)))
            var hadIO = false
            if !pollFds.isEmpty {
                let pRet = pollFds.withUnsafeMutableBufferPointer { buf in
                    poll(buf.baseAddress, nfds_t(buf.count), waitMs)
                }
                if pRet > 0 {
                    hadIO = true
                    for pfd in pollFds where pfd.revents != 0 {
                        if pfd.fd == outReadFd {
                            drainFd(&outReadFd, into: &outData)
                        } else if pfd.fd == errReadFd {
                            drainFd(&errReadFd, into: &errData)
                        }
                    }
                }
            } else {
                usleep(useconds_t(waitMs) * 1000)
            }

            if hadIO {
                backoffIndex = 0
            } else if backoffIndex + 1 < backoffStepsMs.count {
                backoffIndex += 1
            }

            reapNonBlocking()
            if exited {
                // One immediate concurrent drain pass for any trailing buffered bytes
                drainFd(&outReadFd, into: &outData)
                drainFd(&errReadFd, into: &errData)
            }
        }

        let finalOut = String(decoding: outData, as: UTF8.self)
        let finalErr = String(decoding: errData, as: UTF8.self)

        return ProcessRunResult(
            exitCode: timedOut ? -2 : exitStatus,
            stdout: finalOut,
            stderr: timedOut ? (finalErr.isEmpty ? "命令执行超时" : finalErr) : finalErr,
            timedOut: timedOut,
            launchError: nil
        )
    }

    private static func decodeWaitStatus(_ status: Int32) -> Int32 {
        let sig = status & 0x7f
        if sig == 0 {
            return (status >> 8) & 0xff
        }
        return 128 + sig
    }
}

// MARK: - pmset -g custom Parser

enum PmsetCustomParser {
    static func parse(_ output: String) -> PmsetCustomConfig {
        enum Section { case none, battery, ac }
        var section: Section = .none
        var batteryLPM: Bool?
        var acLPM: Bool?

        for rawLine in output.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Battery Power:") {
                section = .battery
                continue
            } else if trimmed.hasPrefix("AC Power:") {
                section = .ac
                continue
            } else if trimmed.hasSuffix(":") {
                section = .none
                continue
            }

            let parts = trimmed.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
            if parts.count >= 2, parts[0] == "lowpowermode" {
                let value: Bool?
                if parts[1] == "1" { value = true }
                else if parts[1] == "0" { value = false }
                else { value = nil }

                switch section {
                case .battery: batteryLPM = value
                case .ac: acLPM = value
                case .none: break
                }
            }
        }
        return PmsetCustomConfig(batteryLowPowerMode: batteryLPM, acLowPowerMode: acLPM)
    }
}

// MARK: - Sudoers Inspection & Safe Installer (sudo -n -ll)

enum SudoersState: Equatable {
    case notConfigured
    case legacyNeedsUpgrade
    case configured
    case partial
    case externallyManaged

    var summaryText: String {
        switch self {
        case .notConfigured: return "未配置"
        case .legacyNeedsUpgrade: return "旧版规则（需升级以支持低功耗免密）"
        case .configured: return "已完整配置（6 条最小权限规则）"
        case .partial: return "部分配置（建议重新安装）"
        case .externallyManaged: return "外部 sudoers 已放行"
        }
    }
}

struct SudoersInspection: Equatable {
    let state: SudoersState
    let allowedNoPasswd: Set<PowerCommand>
    let managedEntryPresent: Bool
}

enum SudoersInspector {
    static let managedPath = "/etc/sudoers.d/lidawake"
    static let canonicalManagedPath = "/private/etc/sudoers.d/lidawake"

    struct ManagedFileFingerprint: Equatable {
        let exists: Bool
        let mtimeSec: Int
        let mtimeNsec: Int
        let ino: UInt64
        let size: Int64
    }

    private static let cacheLock = NSLock()
    private static var cachedEntry: (fingerprint: ManagedFileFingerprint, inspection: SudoersInspection)?

    static func invalidateCache() {
        cacheLock.lock()
        cachedEntry = nil
        cacheLock.unlock()
    }

    static func statFingerprint(atPath path: String = managedPath) -> ManagedFileFingerprint? {
        var st = stat()
        if stat(path, &st) == 0 {
            return ManagedFileFingerprint(
                exists: true,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec,
                ino: st.st_ino,
                size: st.st_size
            )
        }
        if errno == ENOENT {
            return ManagedFileFingerprint(exists: false, mtimeSec: 0, mtimeNsec: 0, ino: 0, size: 0)
        }
        return nil
    }

    static func isValidUsername(_ username: String) -> Bool {
        guard !username.isEmpty, username.count <= 64 else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        return username.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    static func buildRuleLine(username: String) -> String {
        let cmds = PowerCommand.allCases.map(\.canonicalCommandLine).joined(separator: ", ")
        return "\(username) ALL=(root) NOPASSWD: \(cmds)"
    }

    /// Inspect live system using `sudo -n -ll` (immune to `sudo -n -l <cmd>` admin false positive),
    /// cached by `/etc/sudoers.d/lidawake` stat metadata `(exists, mtime, ino, size)`.
    static func inspect(bypassCache: Bool = false) -> SudoersInspection {
        let preFingerprint = statFingerprint(atPath: managedPath)
        if !bypassCache, let fp = preFingerprint {
            cacheLock.lock()
            let cached = cachedEntry
            cacheLock.unlock()
            if let cached, cached.fingerprint == fp {
                return cached.inspection
            }
        }

        let res = SafeProcessRunner.run("/usr/bin/sudo", arguments: ["-n", "-ll"], timeout: 5.0)
        let result: SudoersInspection
        if res.exitCode == 0 {
            result = parse(sudoLLOutput: res.stdout)
        } else {
            result = SudoersInspection(
                state: .notConfigured,
                allowedNoPasswd: [],
                managedEntryPresent: false
            )
        }

        // Do not cache transient timeout / launch failures
        if !res.timedOut && res.launchError == nil,
           let postFingerprint = statFingerprint(atPath: managedPath) {
            cacheLock.lock()
            cachedEntry = (postFingerprint, result)
            cacheLock.unlock()
        }
        return result
    }

    /// Pure parser for `sudo -n -ll` output following sudo's last-match-wins semantics.
    static func parse(sudoLLOutput: String) -> SudoersInspection {
        struct Entry {
            var source: String
            var runAsRoot: Bool = false
            var noPasswd: Bool? = nil // true = !authenticate, false = authenticate, nil = default (authenticate)
            var commands: [String] = []
        }

        var entries: [Entry] = []
        var current: Entry?
        var inCommands = false

        for rawLine in sudoLLOutput.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                continue
            }

            if trimmed.hasPrefix("Sudoers entry:") {
                if let entry = current {
                    entries.append(entry)
                }
                let src = String(trimmed.dropFirst("Sudoers entry:".count)).trimmingCharacters(in: .whitespaces)
                current = Entry(source: src)
                inCommands = false
                continue
            }

            guard var entry = current else { continue }

            if trimmed.hasPrefix("RunAsUsers:") {
                inCommands = false
                let val = String(trimmed.dropFirst("RunAsUsers:".count)).trimmingCharacters(in: .whitespaces)
                let users = val.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                var allowsRoot = false
                for user in users {
                    if user == "ALL" || user == "root" || user == "#0" {
                        allowsRoot = true
                    } else if user == "!ALL" || user == "!root" || user == "!#0" {
                        allowsRoot = false
                    }
                }
                entry.runAsRoot = allowsRoot
                current = entry
            } else if trimmed.hasPrefix("Options:") {
                inCommands = false
                let val = String(trimmed.dropFirst("Options:".count)).trimmingCharacters(in: .whitespaces)
                let tokens = val.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                for token in tokens {
                    if token == "!authenticate" {
                        entry.noPasswd = true
                    } else if token == "authenticate" {
                        entry.noPasswd = false
                    }
                }
                current = entry
            } else if trimmed.hasPrefix("Commands:") {
                inCommands = true
                let rest = String(trimmed.dropFirst("Commands:".count)).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty {
                    entry.commands.append(rest)
                }
                current = entry
            } else if trimmed.contains(":") && !rawLine.hasPrefix("\t") && !rawLine.hasPrefix("        ") {
                inCommands = false
                current = entry
            } else if inCommands {
                entry.commands.append(trimmed)
                current = entry
            }
        }
        if let entry = current {
            entries.append(entry)
        }

        var allowed: Set<PowerCommand> = []
        var matchedSources: [PowerCommand: String] = [:]
        var managedEntryPresent = false

        for entry in entries {
            if isManagedSource(entry.source) {
                managedEntryPresent = true
            }
            guard entry.runAsRoot else { continue }
            let isNoPasswd = (entry.noPasswd == true)

            for rawCmd in entry.commands {
                let normalizedCmd = normalizeWhitespace(rawCmd)
                let isNegated = normalizedCmd.hasPrefix("!")
                let effectivePattern = isNegated
                    ? normalizeWhitespace(String(normalizedCmd.dropFirst()))
                    : normalizedCmd
                for target in PowerCommand.allCases {
                    if commandPattern(effectivePattern, matches: target.canonicalCommandLine) {
                        if isNegated {
                            allowed.remove(target)
                        } else if isNoPasswd {
                            allowed.insert(target)
                        } else {
                            allowed.remove(target)
                        }
                        matchedSources[target] = entry.source
                    }
                }
            }
        }

        let allCommands = Set(PowerCommand.allCases)
        let legacyCommands: Set<PowerCommand> = [.disableSleepOff, .disableSleepOn]

        let state: SudoersState
        if allowed.isEmpty {
            state = .notConfigured
        } else if allowed == allCommands {
            let allFromManaged = allCommands.allSatisfy { cmd in
                matchedSources[cmd].map(isManagedSource) ?? false
            }
            state = allFromManaged ? .configured : .externallyManaged
        } else if allowed == legacyCommands && managedEntryPresent {
            state = .legacyNeedsUpgrade
        } else {
            state = .partial
        }

        return SudoersInspection(
            state: state,
            allowedNoPasswd: allowed,
            managedEntryPresent: managedEntryPresent
        )
    }

    static func installManagedRule() -> Result<SudoersInspection, PowerEngineError> {
        let user = NSUserName()
        guard isValidUsername(user) else {
            return .failure(.invalidUsername(user))
        }
        let rule = buildRuleLine(username: user)
        // Use root-owned private temporary file and visudo verification before atomic install
        let shellCmd = """
        set -e
        TMPDIR_ROOT=$(/usr/bin/mktemp -d /var/root/lidawake_sudoers.XXXXXX)
        trap '/bin/rm -rf "$TMPDIR_ROOT"' EXIT
        TMP="$TMPDIR_ROOT/lidawake"
        /usr/bin/printf '%s\\n' '\(rule)' > "$TMP"
        /bin/chmod 0440 "$TMP"
        /usr/sbin/visudo -cf "$TMP" >/dev/null
        /usr/bin/install -o root -g wheel -m 0440 "$TMP" '\(managedPath)'
        """
        let res = SafeProcessRunner.runAdminShellScript(shellCmd, timeout: 120.0)
        if res.exitCode != 0 {
            if SafeProcessRunner.isUserCancelled(res) {
                return .failure(.cancelled)
            }
            invalidateCache()
            return .failure(.commandFailed(
                command: "安装 sudoers",
                exitCode: res.exitCode,
                detail: res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            ))
        }

        invalidateCache()
        let verified = inspect(bypassCache: true)
        if verified.state != .configured && verified.state != .externallyManaged {
            return .failure(.verificationMismatch(
                field: "免密规则",
                expected: "6 条命令均免密生效",
                actual: verified.state.summaryText
            ))
        }
        return .success(verified)
    }

    static func removeManagedRule() -> Result<SudoersInspection, PowerEngineError> {
        let res = SafeProcessRunner.runAdminShellScript("/bin/rm -f '\(managedPath)'", timeout: 120.0)
        if res.exitCode != 0 {
            if SafeProcessRunner.isUserCancelled(res) {
                return .failure(.cancelled)
            }
            invalidateCache()
            return .failure(.commandFailed(
                command: "移除 sudoers",
                exitCode: res.exitCode,
                detail: res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            ))
        }
        invalidateCache()
        return .success(inspect(bypassCache: true))
    }

    private static func isManagedSource(_ source: String) -> Bool {
        source == managedPath || source == canonicalManagedPath
    }

    private static func normalizeWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func commandPattern(_ pattern: String, matches canonical: String) -> Bool {
        if pattern == "ALL" || pattern == canonical {
            return true
        }
        // Bare command path with no arguments in sudoers (e.g. `/usr/bin/pmset`) allows any arguments
        if !pattern.contains(" ") && canonical.hasPrefix(pattern + " ") {
            return true
        }
        // Handle wildcard forms like `/usr/bin/pmset *` or `/usr/bin/pmset -a disablesleep *`
        if pattern.hasSuffix(" *") {
            let prefix = String(pattern.dropLast(1))
            if canonical.hasPrefix(prefix) {
                return true
            }
        }
        return false
    }
}

// MARK: - Hardware Power Reader & Native IOKit Controls

enum HardwarePowerReader {
    private static func readBoolProperty(_ key: String, from service: io_service_t) -> TriStateBool {
        guard let prop = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return .unknown
        }
        if let boolVal = prop as? Bool {
            return boolVal ? .yes : .no
        }
        if let numVal = prop as? NSNumber {
            return numVal.intValue != 0 ? .yes : .no
        }
        return .unknown
    }

    static func readRootDomainBoolProperty(_ key: String) -> TriStateBool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return .unknown }
        defer { IOObjectRelease(service) }
        return readBoolProperty(key, from: service)
    }

    static func readPowerSourceInfo() -> (source: PowerSourceKind, percent: Int?, isCharging: Bool?) {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return (.unknown, nil, nil)
        }

        let sourceKind: PowerSourceKind
        if let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as? String {
            if type == kIOPSACPowerValue {
                sourceKind = .ac
            } else if type == kIOPSBatteryPowerValue {
                sourceKind = .battery
            } else if type == "UPS Power" {
                sourceKind = .ups
            } else {
                sourceKind = .unknown
            }
        } else {
            sourceKind = .unknown
        }

        var percent: Int?
        var isCharging: Bool?
        if let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                if let desc = IOPSGetPowerSourceDescription(snapshot, ps)?.takeUnretainedValue() as? [String: Any],
                   let psType = desc[kIOPSTypeKey as String] as? String,
                   psType == kIOPSInternalBatteryType {
                    if let cur = desc[kIOPSCurrentCapacityKey as String] as? Int,
                       let maxCap = desc[kIOPSMaxCapacityKey as String] as? Int,
                       maxCap > 0 {
                        percent = Int(round(Double(cur) * 100.0 / Double(maxCap)))
                    }
                    if let charging = desc[kIOPSIsChargingKey as String] as? Bool {
                        isCharging = charging
                    }
                    break
                }
            }
        }
        return (sourceKind, percent, isCharging)
    }

    static func readPmsetCustom() -> PmsetCustomConfig? {
        let res = SafeProcessRunner.run("/usr/bin/pmset", arguments: ["-g", "custom"], timeout: 5.0)
        guard res.exitCode == 0 else { return nil }
        return PmsetCustomParser.parse(res.stdout)
    }

    /// Zero-subprocess IOKit lookup of processes holding active display-sleep-preventing assertions.
    static func readDisplaySleepPreventers() -> [String] {
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess,
              let cfDict = unmanaged?.takeRetainedValue() else {
            return []
        }
        return extractDisplaySleepPreventers(cfAssertionsByProcess: cfDict)
    }

    /// In-place CFDictionary/NSDictionary traversal extracting deduplicated display-sleep preventer process names.
    static func extractDisplaySleepPreventers(cfAssertionsByProcess cfDict: CFDictionary) -> [String] {
        var owners: [String] = []
        var seen = Set<String>()
        forEachActiveDisplaySleepAssertion(in: cfDict) { procName, _ in
            if !procName.isEmpty && seen.insert(procName).inserted {
                owners.append(procName)
            }
            return true
        }
        return owners
    }

    /// Zero-subprocess in-process check for whether the macOS session is currently on the Lock Screen.
    static func isSessionScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool {
            return locked
        }
        if let num = dict["CGSSessionScreenIsLocked"] as? NSNumber {
            return num.boolValue
        }
        return false
    }

    /// Zero-subprocess time elapsed since the last physical/system HID input event.
    static func secondsSinceLastHIDInput() -> TimeInterval {
        // kCGAnyInputEventType is ((CGEventType)(~0)) in CGEventTypes.h
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
    }

    private static let knownRemoteControlProcesses: [(needle: String, label: String)] = [
        ("uuremoteserver", "UU 远程"),
        ("screensharingd", "屏幕共享"),
        ("ardagent", "Apple 远程桌面"),
        ("todesk_session", "ToDesk"),
        ("todesk_service", "ToDesk"),
        ("sunloginclient", "向日葵"),
        ("rustdesk", "RustDesk"),
        ("anydesk", "AnyDesk"),
        ("teamviewer_service", "TeamViewer"),
        ("parsecd", "Parsec"),
        ("sunshine", "Sunshine")
    ]

    private static func matchRemoteControlClient(procName: String, assertName: String) -> String? {
        let lowerProc = procName.lowercased()
        let lowerAssert = assertName.lowercased()
        if lowerAssert.contains("uuremote disable display sleep") {
            return "UU 远程"
        }
        for entry in knownRemoteControlProcesses {
            if lowerProc == entry.needle || lowerProc.contains(entry.needle) {
                return entry.label
            }
        }
        return nil
    }

    /// Zero-subprocess, zero-full-bridge in-process IOKit inspection for active remote-control display sessions (e.g. UURemoteServer).
    static func readActiveRemoteControlClient() -> String? {
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess,
              let cfDict = unmanaged?.takeRetainedValue() else {
            return nil
        }
        return detectActiveRemoteControlClient(cfAssertionsByProcess: cfDict)
    }

    /// Shared in-place CFDictionary/NSDictionary traversal over active display-sleep-preventing assertions
    /// avoiding full Swift dictionary/array bridging on periodic polls. Return `false` from `body` to stop early.
    private static func forEachActiveDisplaySleepAssertion(
        in cfDict: CFDictionary,
        _ body: (_ procName: String, _ assertName: String) -> Bool
    ) {
        let nsDict: NSDictionary = cfDict
        let assertLevelKey: NSString = "AssertLevel"
        let assertTypeKey: NSString = "AssertType"
        let processNameKey: NSString = "Process Name"
        let assertNameKey: NSString = "AssertName"

        let enumerator = nsDict.objectEnumerator()
        while let rawList = enumerator.nextObject() {
            guard let assertions = rawList as? NSArray else { continue }
            let count = assertions.count
            for idx in 0..<count {
                guard let item = assertions.object(at: idx) as? NSDictionary else { continue }
                if let levelNum = item.object(forKey: assertLevelKey) as? NSNumber,
                   levelNum.intValue == 0 {
                    continue
                }
                guard let assertTypeObj = item.object(forKey: assertTypeKey) as? NSString else {
                    continue
                }
                guard assertTypeObj.isEqual(to: "PreventUserIdleDisplaySleep")
                        || assertTypeObj.isEqual(to: "NoDisplaySleepAssertion") else {
                    continue
                }
                let procName = (item.object(forKey: processNameKey) as? String) ?? ""
                let assertName = (item.object(forKey: assertNameKey) as? String) ?? ""
                if !body(procName, assertName) {
                    return
                }
            }
        }
    }

    /// In-place CFDictionary/NSDictionary traversal avoiding full Swift dictionary/array bridging on periodic polls.
    static func detectActiveRemoteControlClient(cfAssertionsByProcess cfDict: CFDictionary) -> String? {
        var matched: String?
        forEachActiveDisplaySleepAssertion(in: cfDict) { procName, assertName in
            if let label = matchRemoteControlClient(procName: procName, assertName: assertName) {
                matched = label
                return false
            }
            return true
        }
        return matched
    }

    static func parseDisplaySleepPreventers(_ output: String) -> [String] {
        var owners: [String] = []
        for line in output.components(separatedBy: .newlines) {
            guard line.contains("PreventUserIdleDisplaySleep") || line.contains("NoDisplaySleepAssertion") else {
                continue
            }
            guard let pidRange = line.range(of: "pid "),
                  let lp = line[pidRange.upperBound...].firstIndex(of: "(") else {
                continue
            }
            let afterLP = line.index(after: lp)
            let rp: String.Index?
            if let closeMarker = line.range(of: "): [", range: afterLP..<line.endIndex) {
                rp = closeMarker.lowerBound
            } else if let colon = line[afterLP...].firstIndex(of: ":") {
                rp = line[afterLP..<colon].lastIndex(of: ")")
            } else {
                rp = line[afterLP...].lastIndex(of: ")")
            }
            if let rp, afterLP < rp {
                let name = String(line[afterLP..<rp])
                if !name.isEmpty && !owners.contains(name) {
                    owners.append(name)
                }
            }
        }
        return owners
    }

    static func readSnapshot(includeCustomPmset: Bool) -> SystemPowerSnapshot {
        let sleepDisabled: TriStateBool
        let clamshellClosed: TriStateBool
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        if rootDomain != IO_OBJECT_NULL {
            defer { IOObjectRelease(rootDomain) }
            sleepDisabled = readBoolProperty("SleepDisabled", from: rootDomain)
            clamshellClosed = readBoolProperty("AppleClamshellState", from: rootDomain)
        } else {
            sleepDisabled = .unknown
            clamshellClosed = .unknown
        }
        let powerInfo = readPowerSourceInfo()
        let activeLPM = ProcessInfo.processInfo.isLowPowerModeEnabled
        let thermal = ThermalPressure(processInfoState: ProcessInfo.processInfo.thermalState)
        let custom = includeCustomPmset ? readPmsetCustom() : nil

        return SystemPowerSnapshot(
            sleepDisabled: sleepDisabled,
            clamshellClosed: clamshellClosed,
            powerSource: powerInfo.source,
            batteryPercent: powerInfo.percent,
            isCharging: powerInfo.isCharging,
            activeLowPowerMode: activeLPM,
            customConfig: custom,
            thermalPressure: thermal
        )
    }
}

enum NativeSystemActions {
    /// Request system sleep in-process (console user allowed per IOPMLib.h, no sudo required).
    static func requestSystemSleep() -> Result<Void, PowerEngineError> {
        let port = IOPMFindPowerManagement(kIOMainPortDefault)
        guard port != IO_OBJECT_NULL else {
            return .failure(.systemCallFailed(call: "IOPMFindPowerManagement", code: -1))
        }
        defer { IOServiceClose(port) }
        let ret = IOPMSleepSystem(port)
        guard ret == kIOReturnSuccess else {
            return .failure(.systemCallFailed(call: "IOPMSleepSystem", code: ret))
        }
        return .success(())
    }

    /// Request display sleep now (no sudo required).
    static func requestDisplaySleep() -> Result<Void, PowerEngineError> {
        let res = SafeProcessRunner.run("/usr/bin/pmset", arguments: ["displaysleepnow"], timeout: 5.0)
        guard res.exitCode == 0 else {
            return .failure(.commandFailed(
                command: "pmset displaysleepnow",
                exitCode: res.exitCode,
                detail: res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            ))
        }
        return .success(())
    }

    /// Execute a privileged pmset PowerCommand using passwordless sudo first, then optional admin prompt.
    static func executePowerCommand(
        _ command: PowerCommand,
        allowInteractivePrompt: Bool
    ) -> Result<Void, PowerEngineError> {
        let sudoArgs = ["-n", "/usr/bin/pmset"] + command.pmsetArguments
        let sudoRes = SafeProcessRunner.run("/usr/bin/sudo", arguments: sudoArgs, timeout: 10.0)
        if sudoRes.exitCode == 0 {
            return verifyCommandApplied(command)
        }

        if !allowInteractivePrompt {
            let detail = sudoRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.permissionMissing(
                detail.isEmpty
                    ? "缺少 \(command.humanDescription) 的免密权限，无法后台自动执行。"
                    : "缺少免密权限（\(detail)），请先在菜单中升级一键免密规则。"
            ))
        }

        let osaRes = SafeProcessRunner.runAdminShellScript(command.canonicalCommandLine, timeout: 120.0)
        if osaRes.exitCode != 0 {
            if SafeProcessRunner.isUserCancelled(osaRes) {
                return .failure(.cancelled)
            }
            return .failure(.commandFailed(
                command: command.humanDescription,
                exitCode: osaRes.exitCode,
                detail: osaRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            ))
        }

        return verifyCommandApplied(command)
    }

    static func verifyCommandApplied(
        _ command: PowerCommand,
        retryCount: Int = 3,
        retryDelayMicros: useconds_t = 50_000,
        singleCheck: ((PowerCommand) -> Result<Void, PowerEngineError>)? = nil
    ) -> Result<Void, PowerEngineError> {
        let checker = singleCheck ?? verifyCommandAppliedOnce
        let totalAttempts = max(1, 1 + retryCount)
        var lastResult: Result<Void, PowerEngineError> = .success(())
        for attempt in 0..<totalAttempts {
            lastResult = checker(command)
            if case .success = lastResult {
                return .success(())
            }
            if attempt + 1 < totalAttempts && retryDelayMicros > 0 {
                usleep(retryDelayMicros)
            }
        }
        return lastResult
    }

    private static func verifyCommandAppliedOnce(_ command: PowerCommand) -> Result<Void, PowerEngineError> {
        switch command {
        case .disableSleepOn, .disableSleepOff:
            let expected: TriStateBool = (command == .disableSleepOn) ? .yes : .no
            let actual = HardwarePowerReader.readRootDomainBoolProperty("SleepDisabled")
            guard actual == expected else {
                return .failure(.verificationMismatch(
                    field: "SleepDisabled",
                    expected: expected.rawValue,
                    actual: actual.rawValue
                ))
            }
            return .success(())

        case .batteryLowPowerOn, .batteryLowPowerOff:
            return verifyLowPowerMode(
                expected: command == .batteryLowPowerOn,
                field: "电池低功耗（-b lowpowermode）",
                keyPath: \.batteryLowPowerMode
            )

        case .acLowPowerOn, .acLowPowerOff:
            return verifyLowPowerMode(
                expected: command == .acLowPowerOn,
                field: "插电低功耗（-c lowpowermode）",
                keyPath: \.acLowPowerMode
            )
        }
    }

    private static func verifyLowPowerMode(
        expected: Bool,
        field: String,
        keyPath: KeyPath<PmsetCustomConfig, Bool?>
    ) -> Result<Void, PowerEngineError> {
        guard let custom = HardwarePowerReader.readPmsetCustom(),
              let actual = custom[keyPath: keyPath] else {
            return .failure(.verificationMismatch(
                field: field,
                expected: expected ? "1" : "0",
                actual: "无法读取"
            ))
        }
        guard actual == expected else {
            return .failure(.verificationMismatch(
                field: field,
                expected: expected ? "1" : "0",
                actual: actual ? "1" : "0"
            ))
        }
        return .success(())
    }
}

// MARK: - Real-Time Background System Event Monitor

final class SystemEventMonitor {
    private final class CallbackBox {
        private let lock = NSLock()
        private var active = true
        private weak var monitor: SystemEventMonitor?
        let queue: DispatchQueue
        let generation: UInt64

        init(monitor: SystemEventMonitor, queue: DispatchQueue, generation: UInt64) {
            self.monitor = monitor
            self.queue = queue
            self.generation = generation
        }

        func invalidate() {
            lock.lock()
            active = false
            monitor = nil
            lock.unlock()
        }

        func notifyRootDomain() {
            lock.lock()
            let target = active ? monitor : nil
            let gen = generation
            lock.unlock()
            target?.fireRootDomainChanged(expectedGeneration: gen)
        }

        func notifyPowerSource() {
            lock.lock()
            let target = active ? monitor : nil
            let gen = generation
            lock.unlock()
            guard let target else { return }
            queue.async {
                target.firePowerSourceChanged(expectedGeneration: gen)
            }
        }
    }

    private let queue: DispatchQueue
    private let stateLock = NSLock()
    private var isRunning = false
    private var generation: UInt64 = 0

    private var notifyPort: IONotificationPortRef?
    private var interestNotification: io_object_t = IO_OBJECT_NULL
    private var rootDomainCallbackBox: CallbackBox?
    private var rootDomainBoxPtr: UnsafeMutableRawPointer?

    private var powerRunLoopSource: CFRunLoopSource?
    private var powerSourceCallbackBox: CallbackBox?
    private var powerSourceBoxPtr: UnsafeMutableRawPointer?

    private var powerPlistSource: DispatchSourceFileSystemObject?
    private var notificationObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []

    private static let powerPrefsPlistPath = "/Library/Preferences/com.apple.PowerManagement.plist"

    private var _onRootDomainChanged: (() -> Void)?
    private var _onPowerSourceChanged: (() -> Void)?
    private var _onThermalChanged: ((ThermalPressure) -> Void)?
    private var _onLowPowerStateChanged: (() -> Void)?
    private var _onScreensDidWake: (() -> Void)?
    private var _onSystemDidWake: (() -> Void)?

    var onRootDomainChanged: (() -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onRootDomainChanged }
        set { stateLock.lock(); _onRootDomainChanged = newValue; stateLock.unlock() }
    }
    var onPowerSourceChanged: (() -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onPowerSourceChanged }
        set { stateLock.lock(); _onPowerSourceChanged = newValue; stateLock.unlock() }
    }
    var onThermalChanged: ((ThermalPressure) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onThermalChanged }
        set { stateLock.lock(); _onThermalChanged = newValue; stateLock.unlock() }
    }
    var onLowPowerStateChanged: (() -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onLowPowerStateChanged }
        set { stateLock.lock(); _onLowPowerStateChanged = newValue; stateLock.unlock() }
    }
    var onScreensDidWake: (() -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onScreensDidWake }
        set { stateLock.lock(); _onScreensDidWake = newValue; stateLock.unlock() }
    }
    var onSystemDidWake: (() -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onSystemDidWake }
        set { stateLock.lock(); _onSystemDidWake = newValue; stateLock.unlock() }
    }

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    deinit {
        stop()
    }

    var running: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isRunning
    }

    func start() {
        stateLock.lock()
        if isRunning {
            stateLock.unlock()
            return
        }
        isRunning = true
        generation &+= 1
        let expectedGen = generation
        stateLock.unlock()

        startRootDomainInterestMonitoring(expectedGeneration: expectedGen)
        startPowerPlistMonitoring(expectedGeneration: expectedGen)
        startPowerSourceMonitoring(expectedGeneration: expectedGen)
        startNotificationObservers(expectedGeneration: expectedGen)
    }

    func stop() {
        stateLock.lock()
        isRunning = false
        generation &+= 1

        let plistSrc = powerPlistSource
        powerPlistSource = nil

        let interest = interestNotification
        interestNotification = IO_OBJECT_NULL

        let port = notifyPort
        notifyPort = nil

        let rdBox = rootDomainCallbackBox
        rootDomainCallbackBox = nil
        let rdPtr = rootDomainBoxPtr
        rootDomainBoxPtr = nil

        let psSrc = powerRunLoopSource
        powerRunLoopSource = nil

        let psBox = powerSourceCallbackBox
        powerSourceCallbackBox = nil
        let psPtr = powerSourceBoxPtr
        powerSourceBoxPtr = nil

        let ncObs = notificationObservers
        notificationObservers.removeAll()

        let wsObs = workspaceObservers
        workspaceObservers.removeAll()
        stateLock.unlock()

        rdBox?.invalidate()
        psBox?.invalidate()

        plistSrc?.cancel()
        if interest != IO_OBJECT_NULL {
            IOObjectRelease(interest)
        }
        if let port {
            IONotificationPortDestroy(port)
        }
        if let rdPtr {
            queue.async {
                Unmanaged<CallbackBox>.fromOpaque(rdPtr).release()
            }
        }
        if let psSrc {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), psSrc, .commonModes)
            CFRunLoopSourceInvalidate(psSrc)
        }
        if let psPtr {
            if Thread.isMainThread {
                Unmanaged<CallbackBox>.fromOpaque(psPtr).release()
            } else {
                DispatchQueue.main.async {
                    Unmanaged<CallbackBox>.fromOpaque(psPtr).release()
                }
            }
        }
        for obs in ncObs {
            NotificationCenter.default.removeObserver(obs)
        }
        for obs in wsObs {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    private func isActive(generation expectedGeneration: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isRunning && generation == expectedGeneration
    }

    private func fireRootDomainChanged(expectedGeneration: UInt64) {
        stateLock.lock()
        let callback = (isRunning && generation == expectedGeneration) ? _onRootDomainChanged : nil
        stateLock.unlock()
        callback?()
    }

    private func firePowerSourceChanged(expectedGeneration: UInt64) {
        stateLock.lock()
        let callback = (isRunning && generation == expectedGeneration) ? _onPowerSourceChanged : nil
        stateLock.unlock()
        callback?()
    }

    /// Watches /Library/Preferences/com.apple.PowerManagement.plist via kqueue (~24ms detection)
    /// and re-arms automatically when cfprefsd atomically replaces the file inode.
    private func startPowerPlistMonitoring(expectedGeneration: UInt64, retryAttempt: Int = 0) {
        guard isActive(generation: expectedGeneration) else { return }

        let fd = open(Self.powerPrefsPlistPath, O_EVTONLY)
        guard fd >= 0 else {
            if retryAttempt < 5 {
                queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    guard let self, self.isActive(generation: expectedGeneration) else { return }
                    self.startPowerPlistMonitoring(expectedGeneration: expectedGeneration, retryAttempt: retryAttempt + 1)
                }
            }
            return
        }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .attrib],
            queue: queue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self else { return }
            guard self.isActive(generation: expectedGeneration) else { return }
            let flags = source?.data ?? []
            if flags.contains(.delete) || flags.contains(.rename) {
                self.queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    guard let self, self.isActive(generation: expectedGeneration) else { return }
                    self.startPowerPlistMonitoring(expectedGeneration: expectedGeneration, retryAttempt: 0)
                    self.fireRootDomainChanged(expectedGeneration: expectedGeneration)
                }
            }
            self.fireRootDomainChanged(expectedGeneration: expectedGeneration)
        }
        source.setCancelHandler {
            close(fd)
        }

        stateLock.lock()
        guard isRunning && generation == expectedGeneration else {
            stateLock.unlock()
            source.cancel()
            source.resume()
            return
        }
        let previous = powerPlistSource
        powerPlistSource = source
        stateLock.unlock()

        previous?.cancel()
        source.resume()
    }

    private func startRootDomainInterestMonitoring(expectedGeneration: UInt64) {
        guard isActive(generation: expectedGeneration) else { return }

        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard rootDomain != IO_OBJECT_NULL else { return }
        defer { IOObjectRelease(rootDomain) }

        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        IONotificationPortSetDispatchQueue(port, queue)

        let box = CallbackBox(monitor: self, queue: queue, generation: expectedGeneration)
        let refCon = UnsafeMutableRawPointer(Unmanaged.passRetained(box).toOpaque())
        var notification: io_object_t = IO_OBJECT_NULL
        let kr = IOServiceAddInterestNotification(
            port,
            rootDomain,
            kIOGeneralInterest,
            { refCon, _, _, _ in
                guard let refCon else { return }
                let box = Unmanaged<CallbackBox>.fromOpaque(refCon).takeUnretainedValue()
                box.notifyRootDomain()
            },
            refCon,
            &notification
        )
        guard kr == KERN_SUCCESS else {
            box.invalidate()
            IONotificationPortDestroy(port)
            Unmanaged<CallbackBox>.fromOpaque(refCon).release()
            return
        }

        stateLock.lock()
        guard isRunning && generation == expectedGeneration else {
            stateLock.unlock()
            box.invalidate()
            IOObjectRelease(notification)
            IONotificationPortDestroy(port)
            queue.async {
                Unmanaged<CallbackBox>.fromOpaque(refCon).release()
            }
            return
        }
        notifyPort = port
        interestNotification = notification
        rootDomainCallbackBox = box
        rootDomainBoxPtr = refCon
        stateLock.unlock()
    }

    private func startPowerSourceMonitoring(expectedGeneration: UInt64) {
        guard isActive(generation: expectedGeneration) else { return }

        let box = CallbackBox(monitor: self, queue: queue, generation: expectedGeneration)
        let context = UnsafeMutableRawPointer(Unmanaged.passRetained(box).toOpaque())
        guard let source = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(ctx).takeUnretainedValue()
            box.notifyPowerSource()
        }, context)?.takeRetainedValue() else {
            box.invalidate()
            Unmanaged<CallbackBox>.fromOpaque(context).release()
            return
        }

        stateLock.lock()
        guard isRunning && generation == expectedGeneration else {
            stateLock.unlock()
            box.invalidate()
            CFRunLoopSourceInvalidate(source)
            Unmanaged<CallbackBox>.fromOpaque(context).release()
            return
        }
        powerRunLoopSource = source
        powerSourceCallbackBox = box
        powerSourceBoxPtr = context
        stateLock.unlock()

        // Register in .commonModes so menu tracking / modal panels never stall power events
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        if !isActive(generation: expectedGeneration) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
    }

    private func startNotificationObservers(expectedGeneration: UInt64) {
        guard isActive(generation: expectedGeneration) else { return }

        let nc = NotificationCenter.default
        let wnc = NSWorkspace.shared.notificationCenter

        let newNcObservers: [NSObjectProtocol] = [
            nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                let pressure = ThermalPressure(processInfoState: ProcessInfo.processInfo.thermalState)
                self.queue.async {
                    self.stateLock.lock()
                    let cb = (self.isRunning && self.generation == expectedGeneration) ? self._onThermalChanged : nil
                    self.stateLock.unlock()
                    cb?(pressure)
                }
            },
            nc.addObserver(forName: NSNotification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    self.stateLock.lock()
                    let cb = (self.isRunning && self.generation == expectedGeneration) ? self._onLowPowerStateChanged : nil
                    self.stateLock.unlock()
                    cb?()
                }
            }
        ]

        let newWsObservers: [NSObjectProtocol] = [
            wnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    self.stateLock.lock()
                    let cb = (self.isRunning && self.generation == expectedGeneration) ? self._onScreensDidWake : nil
                    self.stateLock.unlock()
                    cb?()
                }
            },
            wnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    self.stateLock.lock()
                    let cb = (self.isRunning && self.generation == expectedGeneration) ? self._onSystemDidWake : nil
                    self.stateLock.unlock()
                    cb?()
                }
            }
        ]

        stateLock.lock()
        guard isRunning && generation == expectedGeneration else {
            stateLock.unlock()
            for obs in newNcObservers { nc.removeObserver(obs) }
            for obs in newWsObservers { wnc.removeObserver(obs) }
            return
        }
        notificationObservers.append(contentsOf: newNcObservers)
        workspaceObservers.append(contentsOf: newWsObservers)
        stateLock.unlock()
    }
}
