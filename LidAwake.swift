import AppKit
import Foundation
import IOKit.ps

// MARK: - Power & pmset Controller

final class PowerManager {
    enum PowerError: LocalizedError {
        case commandFailed(String)
        case verificationMismatch(expected: Bool, actual: Bool)
        case cancelled

        var errorDescription: String? {
            switch self {
            case .commandFailed(let msg):
                return "命令执行失败：\(msg)"
            case .verificationMismatch(let expected, let actual):
                return "系统状态校验不一致（期望：\(expected ? "不休眠" : "正常休眠")，实际：\(actual ? "不休眠" : "正常休眠")）"
            case .cancelled:
                return "已取消管理员授权"
            }
        }
    }

    static let sudoersPath = "/etc/sudoers.d/lidawake"

    /// Read actual `SleepDisabled` value from `pmset -g`
    static func isSleepDisabled() -> Bool {
        let result = runProcess("/usr/bin/pmset", arguments: ["-g"])
        guard result.exitCode == 0 else { return false }
        for line in result.stdout.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("SleepDisabled") {
                let parts = trimmed.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                if parts.count >= 2, parts[1] == "1" {
                    return true
                }
                return false
            }
        }
        return false
    }

    /// Check if Mac is currently on AC power
    static func isOnACPower() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeRetainedValue() as? String else {
            return true
        }
        return type == kIOPSACPowerValue
    }

    /// Check if passwordless sudo rule for `pmset -a disablesleep` is active
    static func isNoPasswdConfigured() -> Bool {
        // `sudo -l -n` checks without prompting; verify both exact commands are allowed
        let res = runProcess("/usr/bin/sudo", arguments: ["-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", "0"])
        return res.exitCode == 0
    }

    /// Toggle SleepDisabled using passwordless sudo first; falls back to macOS admin prompt if not configured
    static func setSleepDisabled(_ disable: Bool, allowInteractivePrompt: Bool = true) -> Result<Bool, PowerError> {
        let value = disable ? "1" : "0"

        // 1. Try passwordless sudo
        let sudoRes = runProcess("/usr/bin/sudo", arguments: ["-n", "/usr/bin/pmset", "-a", "disablesleep", value])
        if sudoRes.exitCode != 0 {
            if !allowInteractivePrompt {
                return .failure(.commandFailed("未配置免密权限，无法后台自动切换。请点击菜单栏「配置免密切换…」。"))
            }
            // 2. Fallback to native macOS administrator authorization dialog
            let script = "do shell script \"/usr/bin/pmset -a disablesleep \(value)\" with administrator privileges"
            let osaRes = runProcess("/usr/bin/osascript", arguments: ["-e", script])
            if osaRes.exitCode != 0 {
                if osaRes.stderr.contains("-128") || osaRes.stderr.localizedCaseInsensitiveContains("User canceled") {
                    return .failure(.cancelled)
                }
                let errMsg = osaRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .failure(.commandFailed(errMsg.isEmpty ? "授权或执行失败" : errMsg))
            }
        }

        // 3. Verify actual system state
        let actual = isSleepDisabled()
        if actual != disable {
            return .failure(.verificationMismatch(expected: disable, actual: actual))
        }
        return .success(actual)
    }

    /// Configure /etc/sudoers.d/lidawake with minimal scope and visudo validation
    static func installNoPasswdRule() -> Result<Void, PowerError> {
        let user = NSUserName()
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
        let cmd = """
        set -e
        TMP=$(mktemp /tmp/lidawake_sudoers.XXXXXX)
        trap 'rm -f "$TMP"' EXIT
        printf '%s\\n' '\(rule)' > "$TMP"
        /usr/sbin/visudo -cf "$TMP" >/dev/null
        /usr/bin/install -o root -g wheel -m 0440 "$TMP" '\(sudoersPath)'
        """
        let escapedCmd = cmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escapedCmd)\" with administrator privileges"
        let res = runProcess("/usr/bin/osascript", arguments: ["-e", script])
        if res.exitCode != 0 {
            if res.stderr.contains("-128") || res.stderr.localizedCaseInsensitiveContains("User canceled") {
                return .failure(.cancelled)
            }
            let errMsg = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.commandFailed(errMsg.isEmpty ? "写入免密配置失败" : errMsg))
        }
        return .success(())
    }

    /// Remove /etc/sudoers.d/lidawake
    static func removeNoPasswdRule() -> Result<Void, PowerError> {
        let script = "do shell script \"/bin/rm -f '\(sudoersPath)'\" with administrator privileges"
        let res = runProcess("/usr/bin/osascript", arguments: ["-e", script])
        if res.exitCode != 0 {
            if res.stderr.contains("-128") || res.stderr.localizedCaseInsensitiveContains("User canceled") {
                return .failure(.cancelled)
            }
            return .failure(.commandFailed(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return .success(())
    }

    private static func runProcess(_ path: String, arguments: [String]) -> (exitCode: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return (-1, "", error.localizedDescription)
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let stdout = String(data: outData, encoding: .utf8) ?? ""
        let stderr = String(data: errData, encoding: .utf8) ?? ""
        return (process.terminationStatus, stdout, stderr)
    }
}

// MARK: - LaunchAgent Helper

final class LaunchAgentManager {
    static let label = "com.local.lidawake"
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static func isEnabled() -> Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            let dir = plistURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let appExecutable = Bundle.main.executablePath ?? "/Applications/LidAwake.app/Contents/MacOS/LidAwake"
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [appExecutable],
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
        } else {
            if FileManager.default.fileExists(atPath: plistURL.path) {
                try FileManager.default.removeItem(at: plistURL)
            }
        }
    }
}

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!

    private var statusTitleItem: NSMenuItem!
    private var powerInfoItem: NSMenuItem!
    private var toggleItem: NSMenuItem!
    private var timerMenuItem: NSMenuItem!
    private var autoRestoreOnUnplugItem: NSMenuItem!
    private var launchAtLoginItem: NSMenuItem!
    private var noPasswdItem: NSMenuItem!
    private var spacingStatusItem: NSMenuItem!
    private var spacingPresetItems: [SystemMenuBarSpacingPreset: NSMenuItem] = [:]

    private let spacingService = MenuBarSpacingService()
    private var spacingWindowController: MenuBarSpacingWindowController?

    private var sleepDisabled: Bool = false
    private var lastOnACPower: Bool = true
    private var autoRestoreOnUnplug: Bool {
        get {
            if UserDefaults.standard.object(forKey: "autoRestoreOnUnplug") == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: "autoRestoreOnUnplug")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "autoRestoreOnUnplug")
        }
    }

    private var restoreDeadline: Date?
    private var syncTimer: Timer?
    private var powerRunLoopSource: CFRunLoopSource?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setupMenu()
        statusItem.menu = menu

        lastOnACPower = PowerManager.isOnACPower()
        refreshState()
        startPowerMonitoring()

        syncTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        syncTimer?.invalidate()
        if let source = powerRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
        }
    }

    // MARK: - Menu Setup

    private func setupMenu() {
        menu = NSMenu()
        menu.delegate = self

        statusTitleItem = NSMenuItem(title: "状态：读取中…", action: nil, keyEquivalent: "")
        statusTitleItem.isEnabled = false
        menu.addItem(statusTitleItem)

        powerInfoItem = NSMenuItem(title: "电源：读取中…", action: nil, keyEquivalent: "")
        powerInfoItem.isEnabled = false
        menu.addItem(powerInfoItem)

        menu.addItem(.separator())

        toggleItem = NSMenuItem(title: "开启合盖不休眠", action: #selector(toggleSleepDisabled), keyEquivalent: "t")
        toggleItem.target = self
        menu.addItem(toggleItem)

        // Timed keep-awake submenu
        timerMenuItem = NSMenuItem(title: "定时合盖不休眠", action: nil, keyEquivalent: "")
        let timerSubmenu = NSMenu()
        let durations: [(String, TimeInterval)] = [
            ("保持 1 小时", 3600),
            ("保持 2 小时", 7200),
            ("保持 4 小时", 14400),
            ("保持 8 小时", 28800),
            ("一直保持（取消定时）", 0)
        ]
        for (title, seconds) in durations {
            let item = NSMenuItem(title: title, action: #selector(startTimedAwake(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(seconds)
            timerSubmenu.addItem(item)
        }
        timerMenuItem.submenu = timerSubmenu
        menu.addItem(timerMenuItem)

        menu.addItem(.separator())

        autoRestoreOnUnplugItem = NSMenuItem(
            title: "拔掉电源时自动恢复休眠",
            action: #selector(toggleAutoRestoreOnUnplug),
            keyEquivalent: ""
        )
        autoRestoreOnUnplugItem.target = self
        menu.addItem(autoRestoreOnUnplugItem)

        launchAtLoginItem = NSMenuItem(
            title: "登录时自动启动",
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: ""
        )
        launchAtLoginItem.target = self
        menu.addItem(launchAtLoginItem)

        menu.addItem(.separator())

        noPasswdItem = NSMenuItem(
            title: "配置一键免密切换…",
            action: #selector(configureNoPasswd),
            keyEquivalent: ""
        )
        noPasswdItem.target = self
        menu.addItem(noPasswdItem)

        let spacingMenuItem = NSMenuItem(title: "菜单栏间距", action: nil, keyEquivalent: "")
        let spacingSubmenu = NSMenu()
        spacingStatusItem = NSMenuItem(title: "当前：读取中…", action: nil, keyEquivalent: "")
        spacingStatusItem.isEnabled = false
        spacingSubmenu.addItem(spacingStatusItem)
        spacingSubmenu.addItem(.separator())

        for preset in SystemMenuBarSpacingPreset.allCases {
            let item = NSMenuItem(title: preset.menuTitle, action: #selector(selectSpacingPreset(_:)), keyEquivalent: "")
            item.target = self
            item.tag = preset.rawValue
            spacingPresetItems[preset] = item
            spacingSubmenu.addItem(item)
        }

        spacingSubmenu.addItem(.separator())
        let customSpacingItem = NSMenuItem(title: "自定义调节…", action: #selector(openSpacingWindow), keyEquivalent: "")
        customSpacingItem.target = self
        spacingSubmenu.addItem(customSpacingItem)
        spacingMenuItem.submenu = spacingSubmenu
        menu.addItem(spacingMenuItem)

        let refreshItem = NSMenuItem(title: "立即刷新状态", action: #selector(manualRefresh), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 LidAwake", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshState()
    }

    // MARK: - State & UI

    private func tick() {
        if let deadline = restoreDeadline, Date() >= deadline {
            restoreDeadline = nil
            if PowerManager.isSleepDisabled() {
                let result = PowerManager.setSleepDisabled(false, allowInteractivePrompt: false)
                if case .failure(let err) = result {
                    showAlert(title: "定时恢复休眠失败", message: err.localizedDescription)
                }
            }
        }
        refreshState()
    }

    private func refreshState() {
        sleepDisabled = PowerManager.isSleepDisabled()
        if !sleepDisabled {
            restoreDeadline = nil
        }

        let onAC = PowerManager.isOnACPower()
        lastOnACPower = onAC

        updateStatusButton()
        updateMenuItems(onAC: onAC)
    }

    private func updateStatusButton() {
        guard let button = statusItem.button else { return }

        if sleepDisabled {
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            if let img = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: "合盖不休眠中")?
                .withSymbolConfiguration(config) {
                img.isTemplate = true
                button.image = img
                button.title = ""
            } else {
                button.title = "☕"
            }
            button.alphaValue = 1.0
            button.toolTip = "LidAwake：合盖不休眠已开启"
        } else {
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            if let img = NSImage(systemSymbolName: "cup.and.saucer", accessibilityDescription: "正常休眠")?
                .withSymbolConfiguration(config) {
                img.isTemplate = true
                button.image = img
                button.title = ""
            } else {
                button.title = "🌙"
            }
            button.alphaValue = 1.0
            button.toolTip = "LidAwake：正常休眠模式"
        }
    }

    private func updateMenuItems(onAC: Bool) {
        if sleepDisabled {
            if let deadline = restoreDeadline {
                let remaining = max(0, Int(deadline.timeIntervalSinceNow))
                let hours = remaining / 3600
                let mins = (remaining % 3600) / 60
                let timeStr = hours > 0 ? "\(hours)小时\(mins)分" : "\(max(1, mins))分钟"
                statusTitleItem.title = "状态：合盖不休眠中（剩余 \(timeStr)）"
            } else {
                statusTitleItem.title = "状态：合盖不休眠中（一直保持）"
            }
            toggleItem.title = "关闭合盖不休眠（恢复正常）"
        } else {
            statusTitleItem.title = "状态：正常休眠（合盖即睡）"
            toggleItem.title = "开启合盖不休眠"
        }

        powerInfoItem.title = onAC ? "电源：已接通电源（AC）" : "电源：使用电池"
        autoRestoreOnUnplugItem.state = autoRestoreOnUnplug ? .on : .off
        launchAtLoginItem.state = LaunchAgentManager.isEnabled() ? .on : .off

        let noPasswd = PowerManager.isNoPasswdConfigured()
        noPasswdItem.title = noPasswd ? "免密切换：已启用（点此移除）" : "配置一键免密切换…"

        updateSpacingMenuItems()
    }

    private func updateSpacingMenuItems() {
        let current = spacingService.current()
        spacingStatusItem.title = "当前：\(current.summaryText)"
        let matched = current.matchingPreset
        for (preset, item) in spacingPresetItems {
            item.state = (preset == matched) ? .on : .off
        }
    }

    // MARK: - Power Change Monitoring

    private func startPowerMonitoring() {
        let context = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        if let source = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx = ctx else { return }
            let appDelegate = Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async {
                appDelegate.handlePowerSourceChanged()
            }
        }, context)?.takeRetainedValue() {
            powerRunLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        }
    }

    private func handlePowerSourceChanged() {
        let nowOnAC = PowerManager.isOnACPower()
        let wasOnAC = lastOnACPower
        lastOnACPower = nowOnAC

        // Trigger only on AC -> Battery transition
        if wasOnAC && !nowOnAC && autoRestoreOnUnplug && PowerManager.isSleepDisabled() {
            restoreDeadline = nil
            let result = PowerManager.setSleepDisabled(false, allowInteractivePrompt: false)
            if case .failure(let err) = result {
                showAlert(title: "拔电自动恢复休眠失败", message: err.localizedDescription)
            }
        }
        refreshState()
    }

    // MARK: - Actions

    @objc private func toggleSleepDisabled() {
        let target = !sleepDisabled
        if !target {
            restoreDeadline = nil
        }
        switch PowerManager.setSleepDisabled(target, allowInteractivePrompt: true) {
        case .success:
            refreshState()
        case .failure(let err):
            if case .cancelled = err { return }
            showAlert(title: "切换失败", message: err.localizedDescription)
            refreshState()
        }
    }

    @objc private func startTimedAwake(_ sender: NSMenuItem) {
        let seconds = TimeInterval(sender.tag)
        if seconds > 0 {
            restoreDeadline = Date().addingTimeInterval(seconds)
        } else {
            restoreDeadline = nil
        }

        if !sleepDisabled {
            switch PowerManager.setSleepDisabled(true, allowInteractivePrompt: true) {
            case .success:
                refreshState()
            case .failure(let err):
                restoreDeadline = nil
                if case .cancelled = err { return }
                showAlert(title: "开启失败", message: err.localizedDescription)
                refreshState()
            }
        } else {
            refreshState()
        }
    }

    @objc private func toggleAutoRestoreOnUnplug() {
        autoRestoreOnUnplug.toggle()
        refreshState()
    }

    @objc private func toggleLaunchAtLogin() {
        let target = !LaunchAgentManager.isEnabled()
        do {
            try LaunchAgentManager.setEnabled(target)
        } catch {
            showAlert(title: "设置登录自启失败", message: error.localizedDescription)
        }
        refreshState()
    }

    @objc private func configureNoPasswd() {
        if PowerManager.isNoPasswdConfigured() {
            let alert = NSAlert()
            alert.messageText = "移除免密切换配置？"
            alert.informativeText = "移除后将删除 \(PowerManager.sudoersPath)，以后每次切换休眠状态需要输入管理员密码。"
            alert.addButton(withTitle: "移除")
            alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn {
                switch PowerManager.removeNoPasswdRule() {
                case .success:
                    refreshState()
                case .failure(let err):
                    if case .cancelled = err { return }
                    showAlert(title: "移除失败", message: err.localizedDescription)
                }
            }
        } else {
            switch PowerManager.installNoPasswdRule() {
            case .success:
                refreshState()
                showAlert(
                    title: "免密切换已启用",
                    message: "已写入最小权限规则到 \(PowerManager.sudoersPath)（仅放行 pmset -a disablesleep 0/1）。现在点一下即可秒切，且支持拔电/定时自动恢复休眠。"
                )
            case .failure(let err):
                if case .cancelled = err { return }
                showAlert(title: "配置免密失败", message: err.localizedDescription)
            }
        }
    }

    @objc private func selectSpacingPreset(_ sender: NSMenuItem) {
        guard let preset = SystemMenuBarSpacingPreset(rawValue: sender.tag) else { return }
        let service = spacingService
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<SystemMenuBarSpacing, Error>
            do {
                result = .success(try service.apply(preset.value))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.updateSpacingMenuItems()
                if case .failure(let error) = result {
                    self.showAlert(title: "调整菜单栏间距失败", message: error.localizedDescription)
                }
            }
        }
    }

    @objc private func openSpacingWindow() {
        if let controller = spacingWindowController {
            controller.present()
            return
        }
        let controller = MenuBarSpacingWindowController(
            service: spacingService,
            onApplied: { [weak self] in
                self?.updateSpacingMenuItems()
            },
            onClosed: { [weak self] in
                self?.spacingWindowController = nil
            }
        )
        spacingWindowController = controller
        controller.present()
    }

    @objc private func manualRefresh() {
        refreshState()
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }

    private func showAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.runModal()
    }
}

// MARK: - Entry Point

@main
enum LidAwakeMain {
    private static var delegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let appDelegate = AppDelegate()
        delegate = appDelegate
        app.delegate = appDelegate
        app.run()
    }
}
