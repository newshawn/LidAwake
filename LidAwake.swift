import AppKit
import Foundation

// MARK: - LaunchAgent Helper

final class LaunchAgentManager {
    static let label = "com.local.lidawake"
    static let installedExecutablePath = "/Applications/LidAwake.app/Contents/MacOS/LidAwake"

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
            let appExecutable: String
            if FileManager.default.isExecutableFile(atPath: installedExecutablePath) {
                appExecutable = installedExecutablePath
            } else {
                appExecutable = Bundle.main.executablePath ?? installedExecutablePath
            }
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

// MARK: - Single-Instance Lock

final class SingleInstanceGuard {
    private var lockFd: Int32 = -1

    func acquire() -> Bool {
        let cachesDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches", isDirectory: true)
        try? FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)

        let lockPath: String
        if FileManager.default.isWritableFile(atPath: cachesDir.path) {
            lockPath = cachesDir.appendingPathComponent("com.local.lidawake.instance.lock").path
        } else {
            lockPath = "/tmp/com.local.lidawake.\(getuid()).instance.lock"
        }

        let fd = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return true }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            close(fd)
            if err == EWOULDBLOCK || err == EAGAIN {
                return false
            }
            return true
        }

        _ = ftruncate(fd, 0)
        let pidText = "\(getpid())\n"
        _ = pidText.withCString { ptr in
            write(fd, ptr, strlen(ptr))
        }
        lockFd = fd
        return true
    }

    deinit {
        if lockFd >= 0 {
            flock(lockFd, LOCK_UN)
            close(lockFd)
            lockFd = -1
        }
    }
}

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let engineQueue = DispatchQueue(label: "com.local.lidawake.engine", qos: .userInitiated)
    private let interactiveQueue = DispatchQueue(label: "com.local.lidawake.interactive", qos: .userInitiated)
    private let toolsQueue = DispatchQueue(label: "com.local.lidawake.tools", qos: .userInitiated)

    private let backend = LivePowerBackend()
    private let storage = UserDefaultsLedgerStorage()
    // Accessed strictly on engineQueue:
    private var controller: SessionController?
    private var eventMonitor: SystemEventMonitor?
    private var displayReconfigObserver: DisplayReconfigurationObserver?
    private let localInputMonitor = LiveLocalHardwareInputMonitor()
    private var localInputMonitorActive = false
    private var lastMonitoredVirtualSpec: VirtualDisplaySpec?
    private var backgroundTimer: DispatchSourceTimer?
    private var backgroundTimerIntervalSeconds: TimeInterval = 0
    private var caffeineGuardTimer: DispatchSourceTimer?
    private var remotePollTimer: DispatchSourceTimer?
    private var signalSources: [DispatchSourceSignal] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var lastEmittedEngineState: SessionUIState?

    private let spacingService = MenuBarSpacingService()
    private let trayItemsService = SystemTrayItemsService()
    private var spacingWindowController: MenuBarSpacingWindowController?
    private let keyboardCleaningController = KeyboardCleaningController()
    private var keyboardCleaningHUDController: KeyboardCleaningHUDController?
    private var keyboardCleaningState = KeyboardCleaningUIState()
    private let inputSourceGuardController = InputSourceGuardController()
    private var inputSourceGuardState = InputSourceGuardUIState()
    private let powerMonitorController = PowerMonitorController()
    private var powerMonitorState = PowerMonitorUIState()
    private let wpsCleanerController = WPSAutoCleanerController()
    private var wpsCleanerState = WPSCleanerUIState()
    private let appUninstallerWindowManager = AppUninstallerWindowManager()
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isTogglingTrayItems = false
    private let interactiveStateLock = NSLock()
    private var isInteractiveActionInFlight = false

    private var statusItem: NSStatusItem!
    private var menu: NSMenu!

    // Single-line compact status header (+ optional alert/wake hint + power card)
    private var bannerItem: NSMenuItem!
    private var detailStatusItem: NSMenuItem!
    private var wakeHintItem: NSMenuItem!
    private var powerCardSeparatorItem: NSMenuItem!
    private var powerCardMenuItem: NSMenuItem!
    private var powerCardView: PowerMenuCardView!

    // 2 Mutually Exclusive Modes
    private var normalModeItem: NSMenuItem!
    private var caffeineModeItem: NSMenuItem!

    // Quick Utilities
    private var timerMenuItem: NSMenuItem!
    private var sleepDisplayNowItem: NSMenuItem!
    private var lowPowerModeItem: NSMenuItem!
    private var cleanKeyboardItem: NSMenuItem!

    // Clamshell Virtual Display Submenu
    private var virtualDisplayMenuItem: NSMenuItem!
    private var virtualDisplayModeItems: [ClamshellVirtualDisplayMode: NSMenuItem] = [:]
    private var virtualDisplayResolutionItems: [VirtualDisplayResolutionPreset: NSMenuItem] = [:]
    private var virtualDisplayRefreshRateItems: [VirtualDisplayRefreshRate: NSMenuItem] = [:]
    private var virtualDisplayStatusItem: NSMenuItem!

    // Grouped Settings Submenu
    private var settingsMenuItem: NSMenuItem!
    private var autoLowPowerItem: NSMenuItem!
    private var criticalThermalProtectItem: NSMenuItem!
    private var lowBatteryProtectItem: NSMenuItem!
    private var launchAtLoginItem: NSMenuItem!
    private var sudoersStatusItem: NSMenuItem!
    private var sudoersActionItem: NSMenuItem!
    private var sudoersRemoveItem: NSMenuItem!

    // Grouped Menu Bar Appearance Submenu
    private var toggleWifiBatteryItem: NSMenuItem!
    private var spacingStatusItem: NSMenuItem!
    private var spacingPresetItems: [SystemMenuBarSpacingPreset: NSMenuItem] = [:]

    // Grouped Input Source Guard Submenu
    private var inputSourceGuardStatusItem: NSMenuItem!
    private var inputSourceGuardToggleItem: NSMenuItem!
    private var inputSourceGuardRestoreNowItem: NSMenuItem!

    // Grouped Power Monitor Submenu
    private var powerMonitorMenuItem: NSMenuItem!
    private var powerMonitorToggleItem: NSMenuItem!
    private var powerBarMetricItems: [PowerBarMetric: NSMenuItem] = [:]
    private var powerBreakdownModeItems: [PowerBreakdownDisplayMode: NSMenuItem] = [:]
    private var powerBreakdownWindowItems: [PowerBreakdownWindow: NSMenuItem] = [:]
    private var powerIntervalItems: [Int: NSMenuItem] = [:]
    private var powerResetHistoryItem: NSMenuItem!
    private var powerSensorStatusItem: NSMenuItem!

    // Grouped WPS Auto Cleaner Submenu
    private var wpsCleanerMenuItem: NSMenuItem!
    private var wpsCleanerStatusItem: NSMenuItem!
    private var wpsCleanerToggleItem: NSMenuItem!
    private var wpsCleanerIdleItems: [Int: NSMenuItem] = [:]
    private var wpsCleanerManualQuitItem: NSMenuItem!
    private var wpsCleanerProtectUnsavedItem: NSMenuItem!
    private var wpsCleanerCleanNowItem: NSMenuItem!

    private var latestState: SessionUIState?
    private var lastLaunchAtLoginState: Bool?
    private var lastStatusVisualKey: String?
    private var lastStatusTooltip: String?
    private var lastPowerSubmenuKey: String?
    private var isMenuCurrentlyOpen = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupInvisibleMainMenuIfNeeded()
        setupTerminationSignalHandlers()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setupMenu()
        statusItem.menu = menu

        keyboardCleaningController.onStateChanged = { [weak self] cleaningState in
            self?.applyKeyboardCleaningState(cleaningState)
        }

        inputSourceGuardController.onStateChanged = { [weak self] guardState in
            self?.applyInputSourceGuardState(guardState)
        }
        inputSourceGuardController.start()
        applyInputSourceGuardState(inputSourceGuardController.state)

        powerMonitorController.onStateChanged = { [weak self] powerState in
            self?.applyPowerMonitorState(powerState)
        }
        wpsCleanerController.onStateChanged = { [weak self] cleanerState in
            self?.applyWPSCleanerState(cleanerState)
        }
        setupWorkspaceObservers()
        powerMonitorController.start()
        applyPowerMonitorState(powerMonitorController.state)
        wpsCleanerController.start()
        applyWPSCleanerState(wpsCleanerController.state)

        engineQueue.async { [weak self] in
            guard let self else { return }
            let ctrl = SessionController(
                backend: self.backend,
                storage: self.storage,
                onVirtualDisplayUnexpectedlyTerminated: { [weak self] in
                    self?.engineQueue.async {
                        self?.controller?.handleVirtualDisplayUnexpectedTermination()
                    }
                }
            )
            ctrl.onScheduleDelayedDisplaySleepConfirm = { [weak self] delay in
                self?.engineQueue.asyncAfter(deadline: .now() + delay) {
                    self?.controller?.confirmPostDisconnectDisplaySleepIfNeeded()
                }
            }
            ctrl.onStateChanged = { [weak self] state in
                guard let self else { return }
                self.updateBackgroundTimerOnEngineQueue(state: state)
                self.updateCaffeineGuardTimerOnEngineQueue(active: state.mode == .caffeine && !state.protectionLocked)
                self.updateRemotePollTimerOnEngineQueue(active: state.shouldPollRemoteControlFast)
                self.updateDisplayReconfigObserverOnEngineQueue(active: state.shouldObserveDisplayReconfiguration)
                self.updateLocalInputMonitorOnEngineQueue(
                    active: state.shouldMonitorLocalInputForRemoteTakeover,
                    spec: state.virtualDisplayStatus.activeSpec
                )
                if self.lastEmittedEngineState == state {
                    return
                }
                self.lastEmittedEngineState = state
                DispatchQueue.main.async {
                    self.applyUIState(state)
                }
            }
            self.controller = ctrl

            let monitor = SystemEventMonitor(queue: self.engineQueue)
            monitor.onRootDomainChanged = { [weak ctrl] in ctrl?.handleRootDomainChanged() }
            monitor.onPowerSourceChanged = { [weak ctrl] in ctrl?.handlePowerSourceChanged() }
            monitor.onThermalChanged = { [weak ctrl] pressure in ctrl?.handleThermalChanged(pressure) }
            monitor.onLowPowerStateChanged = { [weak ctrl] in ctrl?.handleLowPowerStateChanged() }
            monitor.onScreensDidWake = { [weak ctrl] in ctrl?.handleScreensDidWake() }
            monitor.onSystemDidWake = { [weak ctrl] in ctrl?.handleSystemDidWake() }
            monitor.start()
            self.eventMonitor = monitor

            let initial = ctrl.currentUIState()
            self.lastEmittedEngineState = initial
            self.updateBackgroundTimerOnEngineQueue(state: initial)
            self.updateCaffeineGuardTimerOnEngineQueue(active: initial.mode == .caffeine && !initial.protectionLocked)
            self.updateRemotePollTimerOnEngineQueue(active: initial.shouldPollRemoteControlFast)
            self.updateDisplayReconfigObserverOnEngineQueue(active: initial.shouldObserveDisplayReconfiguration)
            self.updateLocalInputMonitorOnEngineQueue(
                active: initial.shouldMonitorLocalInputForRemoteTakeover,
                spec: initial.virtualDisplayStatus.activeSpec
            )

            DispatchQueue.main.async {
                self.applyUIState(initial)
                self.refreshMenuBarToolsUI()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if appUninstallerWindowManager.isExecutingUninstall {
            NSSound.beep()
            return .terminateCancel
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        appUninstallerWindowManager.closeIfOpen()
        for source in signalSources {
            source.cancel()
        }
        signalSources.removeAll()
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        for observer in distributedObservers {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        distributedObservers.removeAll()
        // Restore any suppressed built-in display and tear down virtual display IMMEDIATELY before engineQueue
        // (LiveCGVirtualDisplayDriver uses its own NSLock, never blocked by pmset on engineQueue).
        _ = backend.virtualDisplayDriver.destroy()
        localInputMonitor.stop()
        engineQueue.sync {
            self.backgroundTimer?.cancel()
            self.backgroundTimer = nil
            self.backgroundTimerIntervalSeconds = 0
            self.caffeineGuardTimer?.cancel()
            self.caffeineGuardTimer = nil
            self.remotePollTimer?.cancel()
            self.remotePollTimer = nil
            self.displayReconfigObserver?.stop()
            self.displayReconfigObserver = nil
            self.localInputMonitorActive = false
            self.lastMonitoredVirtualSpec = nil
            self.eventMonitor?.stop()
            self.eventMonitor = nil
            self.controller?.shutdownForTermination()
        }
        // Final stop after engineQueue drains to cancel any queued async start.
        localInputMonitor.stop()
        wpsCleanerController.stop()
        powerMonitorController.stop()
        inputSourceGuardController.stop()
        keyboardCleaningController.stop()
        keyboardCleaningHUDController?.dismiss()
    }

    private func setupTerminationSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                NSApp.terminate(nil)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    /// Runs strictly on engineQueue. Uses a relaxed 30s cadence in idle Normal mode
    /// and a 10s cadence while caffeine, pending restores, protection lock, or remote virtual display is active.
    private func updateBackgroundTimerOnEngineQueue(state: SessionUIState) {
        let isIdleNormal = (state.mode == .normal
            && !state.sleepDisabledPendingClear
            && !state.virtualDisplayStatus.isActive
            && !state.shouldPollRemoteControlFast
            && !state.protectionLocked)
        let desiredInterval: TimeInterval = isIdleNormal ? 30.0 : 10.0
        if backgroundTimer != nil && backgroundTimerIntervalSeconds == desiredInterval {
            return
        }
        backgroundTimerIntervalSeconds = desiredInterval
        let leeway: DispatchTimeInterval = isIdleNormal ? .seconds(2) : .seconds(1)
        if let existing = backgroundTimer {
            existing.schedule(deadline: .now() + desiredInterval, repeating: desiredInterval, leeway: leeway)
        } else {
            let timer = DispatchSource.makeTimerSource(queue: engineQueue)
            timer.schedule(deadline: .now() + desiredInterval, repeating: desiredInterval, leeway: leeway)
            timer.setEventHandler { [weak self] in
                self?.controller?.tick()
            }
            timer.resume()
            backgroundTimer = timer
        }
    }

    /// Runs strictly on engineQueue. Only schedules the 5s guard timer while in active caffeine mode
    /// so Normal mode incurs zero guard wakeups.
    private func updateCaffeineGuardTimerOnEngineQueue(active: Bool) {
        if active {
            guard caffeineGuardTimer == nil else { return }
            let guardTimer = DispatchSource.makeTimerSource(queue: engineQueue)
            guardTimer.schedule(deadline: .now() + 5.0, repeating: 5.0, leeway: .seconds(1))
            guardTimer.setEventHandler { [weak self] in
                guard let self, let ctrl = self.controller,
                      ctrl.ledger.mode == .caffeine,
                      !ctrl.ledger.protectionLocked else {
                    return
                }
                if HardwarePowerReader.readRootDomainBoolProperty("SleepDisabled") == .no {
                    ctrl.handleRootDomainChanged()
                }
            }
            guardTimer.resume()
            caffeineGuardTimer = guardTimer
        } else {
            caffeineGuardTimer?.cancel()
            caffeineGuardTimer = nil
        }
    }

    /// Runs strictly on engineQueue. Schedules 4s remote-session polling ONLY while actively remote-controlled,
    /// locally overridden during an active remote session, or waiting in closed-lid caffeine mode.
    private func updateRemotePollTimerOnEngineQueue(active: Bool) {
        if active {
            guard remotePollTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: engineQueue)
            timer.schedule(deadline: .now() + 4.0, repeating: 4.0, leeway: .milliseconds(500))
            timer.setEventHandler { [weak self] in
                self?.controller?.pollRemoteControlSession()
            }
            timer.resume()
            remotePollTimer = timer
        } else {
            remotePollTimer?.cancel()
            remotePollTimer = nil
        }
    }

    /// Runs strictly on engineQueue. Activates local hardware input takeover monitoring ONLY while
    /// an open-lid remote session has suppressed the physical built-in screen (zero main-thread wakeups when idle).
    private func updateLocalInputMonitorOnEngineQueue(active: Bool, spec: VirtualDisplaySpec?) {
        if active {
            if !localInputMonitorActive {
                localInputMonitorActive = true
                lastMonitoredVirtualSpec = spec
                localInputMonitor.start { [weak self] in
                    self?.engineQueue.async { [weak self] in
                        guard let self, let ctrl = self.controller else { return }
                        ctrl.handleLocalHardwareInputDetected()
                        if ctrl.currentUIState().shouldMonitorLocalInputForRemoteTakeover {
                            self.localInputMonitor.rearmArmingWindow()
                        }
                    }
                }
            } else if spec != lastMonitoredVirtualSpec {
                // Rearm 0.8s cursor-warp guard after hot-switching virtual display resolution/refresh rate.
                lastMonitoredVirtualSpec = spec
                localInputMonitor.rearmArmingWindow()
            }
        } else if localInputMonitorActive {
            localInputMonitorActive = false
            lastMonitoredVirtualSpec = nil
            localInputMonitor.stop()
        }
    }

    /// Runs strictly on engineQueue. Registers CGDisplayReconfigurationCallback only while
    /// virtual display auto/always management is active and not sleeping/locked.
    private func updateDisplayReconfigObserverOnEngineQueue(active: Bool) {
        if active {
            guard displayReconfigObserver == nil else { return }
            let observer = DisplayReconfigurationObserver(targetQueue: engineQueue)
            observer.start { [weak self] in
                self?.controller?.handleDisplayReconfiguration()
            }
            displayReconfigObserver = observer
        } else {
            displayReconfigObserver?.stop()
            displayReconfigObserver = nil
        }
    }

    // MARK: - Menu Setup

    private func menuIcon(_ symbolName: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        img?.isTemplate = true
        return img
    }

    private func setupMenu() {
        menu = NSMenu()
        menu.delegate = self

        // 1. Compact Status Line
        bannerItem = NSMenuItem(title: "", action: #selector(clearBannerAction), keyEquivalent: "")
        bannerItem.target = self
        bannerItem.isHidden = true
        menu.addItem(bannerItem)

        detailStatusItem = NSMenuItem(title: "读取电源与热压力中…", action: nil, keyEquivalent: "")
        detailStatusItem.isEnabled = false
        menu.addItem(detailStatusItem)

        wakeHintItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        wakeHintItem.isEnabled = false
        wakeHintItem.isHidden = true
        menu.addItem(wakeHintItem)

        powerCardSeparatorItem = NSMenuItem.separator()
        powerCardSeparatorItem.isHidden = true
        menu.addItem(powerCardSeparatorItem)

        powerCardView = PowerMenuCardView(frame: .zero)
        powerCardView.onBreakdownWindowSelected = { [weak self] window in
            self?.powerMonitorController.setBreakdownWindow(window)
        }
        powerCardMenuItem = NSMenuItem()
        powerCardMenuItem.view = powerCardView
        powerCardMenuItem.isHidden = true
        menu.addItem(powerCardMenuItem)

        menu.addItem(.separator())

        // 2. Two Core Modes (Radio-style)
        normalModeItem = NSMenuItem(
            title: "正常模式（合盖即睡）",
            action: #selector(selectNormalMode),
            keyEquivalent: ""
        )
        normalModeItem.target = self
        normalModeItem.image = menuIcon("moon.zzz.fill")
        menu.addItem(normalModeItem)

        caffeineModeItem = NSMenuItem(
            title: "咖啡因模式（开盖不休眠 · 离电合盖省电）",
            action: #selector(selectCaffeineMode),
            keyEquivalent: "t"
        )
        caffeineModeItem.target = self
        caffeineModeItem.image = menuIcon("cup.and.saucer.fill")
        menu.addItem(caffeineModeItem)

        menu.addItem(.separator())

        // 3. Quick Utilities
        timerMenuItem = NSMenuItem(title: "定时咖啡因", action: nil, keyEquivalent: "")
        timerMenuItem.image = menuIcon("timer")
        let timerSubmenu = NSMenu()
        let durations: [(String, TimeInterval)] = [
            ("保持 1 小时", 3600),
            ("保持 2 小时", 7200),
            ("保持 4 小时", 14400),
            ("保持 8 小时", 28800),
            ("一直保持（取消定时）", 0)
        ]
        for (title, seconds) in durations {
            let item = NSMenuItem(title: title, action: #selector(startTimedCaffeine(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(seconds)
            timerSubmenu.addItem(item)
        }
        timerMenuItem.submenu = timerSubmenu
        menu.addItem(timerMenuItem)

        sleepDisplayNowItem = NSMenuItem(
            title: "立即熄屏",
            action: #selector(sleepDisplayNow),
            keyEquivalent: "d"
        )
        sleepDisplayNowItem.target = self
        sleepDisplayNowItem.image = menuIcon("display")
        menu.addItem(sleepDisplayNowItem)

        lowPowerModeItem = NSMenuItem(
            title: "低电量模式",
            action: #selector(toggleSystemLowPowerMode),
            keyEquivalent: ""
        )
        lowPowerModeItem.target = self
        lowPowerModeItem.image = menuIcon("battery.25")
        menu.addItem(lowPowerModeItem)

        cleanKeyboardItem = NSMenuItem(
            title: "清理键盘模式",
            action: #selector(toggleKeyboardCleaningMode),
            keyEquivalent: ""
        )
        cleanKeyboardItem.target = self
        cleanKeyboardItem.image = menuIcon("keyboard")
        menu.addItem(cleanKeyboardItem)

        virtualDisplayMenuItem = NSMenuItem(title: "远控虚拟屏", action: nil, keyEquivalent: "")
        virtualDisplayMenuItem.image = menuIcon("display.2")
        let virtualDisplaySubmenu = NSMenu()

        let vdModeHeader = NSMenuItem(title: "触发模式", action: nil, keyEquivalent: "")
        vdModeHeader.isEnabled = false
        virtualDisplaySubmenu.addItem(vdModeHeader)

        for mode in ClamshellVirtualDisplayMode.allCases {
            let item = NSMenuItem(
                title: mode.menuTitle,
                action: #selector(selectVirtualDisplayMode(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = mode.rawValue
            virtualDisplayModeItems[mode] = item
            virtualDisplaySubmenu.addItem(item)
        }

        virtualDisplaySubmenu.addItem(.separator())

        let vdResHeader = NSMenuItem(title: "分辨率（HiDPI）", action: nil, keyEquivalent: "")
        vdResHeader.isEnabled = false
        virtualDisplaySubmenu.addItem(vdResHeader)

        for preset in VirtualDisplayResolutionPreset.allCases {
            let item = NSMenuItem(
                title: preset.menuTitle,
                action: #selector(selectVirtualDisplayResolution(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = preset.rawValue
            virtualDisplayResolutionItems[preset] = item
            virtualDisplaySubmenu.addItem(item)
        }

        virtualDisplaySubmenu.addItem(.separator())

        let vdHzHeader = NSMenuItem(title: "刷新率", action: nil, keyEquivalent: "")
        vdHzHeader.isEnabled = false
        virtualDisplaySubmenu.addItem(vdHzHeader)

        for rate in VirtualDisplayRefreshRate.allCases {
            let item = NSMenuItem(
                title: rate.menuTitle,
                action: #selector(selectVirtualDisplayRefreshRate(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = rate.rawValue
            virtualDisplayRefreshRateItems[rate] = item
            virtualDisplaySubmenu.addItem(item)
        }

        virtualDisplaySubmenu.addItem(.separator())

        virtualDisplayStatusItem = NSMenuItem(title: "当前状态：已关闭", action: nil, keyEquivalent: "")
        virtualDisplayStatusItem.isEnabled = false
        virtualDisplaySubmenu.addItem(virtualDisplayStatusItem)

        virtualDisplayMenuItem.submenu = virtualDisplaySubmenu
        menu.addItem(virtualDisplayMenuItem)

        menu.addItem(.separator())

        // 4. Settings & Protection Submenu
        settingsMenuItem = NSMenuItem(title: "设置与保护", action: nil, keyEquivalent: "")
        settingsMenuItem.image = menuIcon("gearshape")
        let settingsSubmenu = NSMenu()

        autoLowPowerItem = NSMenuItem(
            title: "离电合盖时自动开启低功耗（开盖或插电恢复）",
            action: #selector(toggleAutoLowPower),
            keyEquivalent: ""
        )
        autoLowPowerItem.target = self
        settingsSubmenu.addItem(autoLowPowerItem)

        criticalThermalProtectItem = NSMenuItem(
            title: "危急过热时自动休眠保命",
            action: #selector(toggleCriticalThermalProtect),
            keyEquivalent: ""
        )
        criticalThermalProtectItem.target = self
        settingsSubmenu.addItem(criticalThermalProtectItem)

        lowBatteryProtectItem = NSMenuItem(
            title: "电池低于 20% 时自动休眠",
            action: #selector(toggleLowBatteryProtect),
            keyEquivalent: ""
        )
        lowBatteryProtectItem.target = self
        settingsSubmenu.addItem(lowBatteryProtectItem)

        settingsSubmenu.addItem(.separator())

        launchAtLoginItem = NSMenuItem(
            title: "开机登录后自动启动",
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: ""
        )
        launchAtLoginItem.target = self
        settingsSubmenu.addItem(launchAtLoginItem)

        let sudoersMenuItem = NSMenuItem(title: "免密切换权限", action: nil, keyEquivalent: "")
        let sudoersSubmenu = NSMenu()
        sudoersStatusItem = NSMenuItem(title: "当前：读取中…", action: nil, keyEquivalent: "")
        sudoersStatusItem.isEnabled = false
        sudoersSubmenu.addItem(sudoersStatusItem)
        sudoersSubmenu.addItem(.separator())

        sudoersActionItem = NSMenuItem(title: "配置一键免密规则…", action: #selector(installOrUpgradeSudoers), keyEquivalent: "")
        sudoersActionItem.target = self
        sudoersSubmenu.addItem(sudoersActionItem)

        sudoersRemoveItem = NSMenuItem(title: "移除一键免密规则…", action: #selector(removeSudoers), keyEquivalent: "")
        sudoersRemoveItem.target = self
        sudoersSubmenu.addItem(sudoersRemoveItem)
        sudoersMenuItem.submenu = sudoersSubmenu
        settingsSubmenu.addItem(sudoersMenuItem)

        settingsMenuItem.submenu = settingsSubmenu
        menu.addItem(settingsMenuItem)

        // 5. Menu Bar Appearance Submenu
        let appearanceMenuItem = NSMenuItem(title: "菜单栏外观", action: nil, keyEquivalent: "")
        appearanceMenuItem.image = menuIcon("menubar.rectangle")
        let appearanceSubmenu = NSMenu()

        toggleWifiBatteryItem = NSMenuItem(
            title: "隐藏系统 Wi-Fi 与电池",
            action: #selector(toggleWifiAndBattery),
            keyEquivalent: ""
        )
        toggleWifiBatteryItem.target = self
        appearanceSubmenu.addItem(toggleWifiBatteryItem)

        appearanceSubmenu.addItem(.separator())

        spacingStatusItem = NSMenuItem(title: "当前间距：读取中…", action: nil, keyEquivalent: "")
        spacingStatusItem.isEnabled = false
        appearanceSubmenu.addItem(spacingStatusItem)

        for preset in SystemMenuBarSpacingPreset.allCases {
            let item = NSMenuItem(title: preset.menuTitle, action: #selector(selectSpacingPreset(_:)), keyEquivalent: "")
            item.target = self
            item.tag = preset.rawValue
            spacingPresetItems[preset] = item
            appearanceSubmenu.addItem(item)
        }

        appearanceSubmenu.addItem(.separator())
        let customSpacingItem = NSMenuItem(title: "自定义间距滑块…", action: #selector(openSpacingWindow), keyEquivalent: "")
        customSpacingItem.target = self
        appearanceSubmenu.addItem(customSpacingItem)

        appearanceMenuItem.submenu = appearanceSubmenu
        menu.addItem(appearanceMenuItem)

        // 5b. Input Source Guard Submenu
        let inputGuardMenuItem = NSMenuItem(title: "输入法保护", action: nil, keyEquivalent: "")
        inputGuardMenuItem.image = menuIcon("globe")
        let inputGuardSubmenu = NSMenu()

        inputSourceGuardStatusItem = NSMenuItem(title: "当前输入法：读取中…", action: nil, keyEquivalent: "")
        inputSourceGuardStatusItem.isEnabled = false
        inputGuardSubmenu.addItem(inputSourceGuardStatusItem)

        inputGuardSubmenu.addItem(.separator())

        inputSourceGuardToggleItem = NSMenuItem(
            title: "密码框 / 锁屏后自动切回原输入法",
            action: #selector(toggleInputSourceGuard),
            keyEquivalent: ""
        )
        inputSourceGuardToggleItem.target = self
        inputGuardSubmenu.addItem(inputSourceGuardToggleItem)

        inputSourceGuardRestoreNowItem = NSMenuItem(
            title: "立即切回最近中文输入法",
            action: #selector(restoreLastNonASCIIInputSource),
            keyEquivalent: ""
        )
        inputSourceGuardRestoreNowItem.target = self
        inputGuardSubmenu.addItem(inputSourceGuardRestoreNowItem)

        inputGuardMenuItem.submenu = inputGuardSubmenu
        menu.addItem(inputGuardMenuItem)

        // 5c. Power Monitor Submenu
        powerMonitorMenuItem = NSMenuItem(title: "功耗监测", action: nil, keyEquivalent: "")
        powerMonitorMenuItem.image = menuIcon("bolt.fill")
        let powerSubmenu = NSMenu()

        powerMonitorToggleItem = NSMenuItem(
            title: "开启功耗监测（屏幕 + 屏幕外）",
            action: #selector(togglePowerMonitor),
            keyEquivalent: ""
        )
        powerMonitorToggleItem.target = self
        powerSubmenu.addItem(powerMonitorToggleItem)

        powerSubmenu.addItem(.separator())

        let barMetricHeader = NSMenuItem(title: "菜单栏双行显示口径", action: nil, keyEquivalent: "")
        barMetricHeader.isEnabled = false
        powerSubmenu.addItem(barMetricHeader)

        for metric in PowerBarMetric.allCases {
            let item = NSMenuItem(title: metric.menuTitle, action: #selector(selectPowerBarMetric(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = metric.rawValue
            powerBarMetricItems[metric] = item
            powerSubmenu.addItem(item)
        }

        powerSubmenu.addItem(.separator())

        let breakdownHeader = NSMenuItem(title: "屏幕外构成显示", action: nil, keyEquivalent: "")
        breakdownHeader.isEnabled = false
        powerSubmenu.addItem(breakdownHeader)

        for mode in PowerBreakdownDisplayMode.allCases {
            let item = NSMenuItem(title: mode.menuTitle, action: #selector(selectPowerBreakdownMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            powerBreakdownModeItems[mode] = item
            powerSubmenu.addItem(item)
        }

        powerSubmenu.addItem(.separator())

        let breakdownWindowHeader = NSMenuItem(title: "屏幕外构成统计口径", action: nil, keyEquivalent: "")
        breakdownWindowHeader.isEnabled = false
        powerSubmenu.addItem(breakdownWindowHeader)

        for win in PowerBreakdownWindow.allCases {
            let item = NSMenuItem(title: win.menuTitle, action: #selector(selectPowerBreakdownWindow(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = win.rawValue
            powerBreakdownWindowItems[win] = item
            powerSubmenu.addItem(item)
        }

        powerSubmenu.addItem(.separator())

        let intervalHeader = NSMenuItem(title: "后台采样频率", action: nil, keyEquivalent: "")
        intervalHeader.isEnabled = false
        powerSubmenu.addItem(intervalHeader)

        let intervalTitles: [(Int, String)] = [
            (1, "1 秒（实时）"),
            (2, "2 秒（推荐）"),
            (5, "5 秒（省电）")
        ]
        for (sec, title) in intervalTitles {
            let item = NSMenuItem(title: title, action: #selector(selectPowerRefreshInterval(_:)), keyEquivalent: "")
            item.target = self
            item.tag = sec
            powerIntervalItems[sec] = item
            powerSubmenu.addItem(item)
        }

        powerSubmenu.addItem(.separator())

        powerResetHistoryItem = NSMenuItem(
            title: "清空统计重新累计",
            action: #selector(resetPowerMonitorHistory),
            keyEquivalent: ""
        )
        powerResetHistoryItem.target = self
        powerSubmenu.addItem(powerResetHistoryItem)

        powerSubmenu.addItem(.separator())

        powerSensorStatusItem = NSMenuItem(title: "未开启（关闭时不采样，零后台开销）", action: nil, keyEquivalent: "")
        powerSensorStatusItem.isEnabled = false
        powerSubmenu.addItem(powerSensorStatusItem)

        powerMonitorMenuItem.submenu = powerSubmenu
        menu.addItem(powerMonitorMenuItem)

        // 5d. WPS Background Auto Cleaner Submenu
        wpsCleanerMenuItem = NSMenuItem(title: "WPS 后台清理", action: nil, keyEquivalent: "")
        wpsCleanerMenuItem.image = menuIcon("leaf.fill")
        let wpsSubmenu = NSMenu()

        wpsCleanerStatusItem = NSMenuItem(title: "状态：读取中…", action: nil, keyEquivalent: "")
        wpsCleanerStatusItem.isEnabled = false
        wpsSubmenu.addItem(wpsCleanerStatusItem)

        wpsSubmenu.addItem(.separator())

        wpsCleanerToggleItem = NSMenuItem(
            title: "离开前台自动清理 WPS",
            action: #selector(toggleWPSCleaner),
            keyEquivalent: ""
        )
        wpsCleanerToggleItem.target = self
        wpsSubmenu.addItem(wpsCleanerToggleItem)

        wpsSubmenu.addItem(.separator())

        let wpsDelayHeader = NSMenuItem(title: "离开前台自动清理时长", action: nil, keyEquivalent: "")
        wpsDelayHeader.isEnabled = false
        wpsSubmenu.addItem(wpsDelayHeader)

        let wpsMinutesOptions: [(Int, String)] = [
            (5, "5 分钟"),
            (15, "15 分钟（推荐）"),
            (30, "30 分钟"),
            (60, "60 分钟")
        ]
        for (mins, title) in wpsMinutesOptions {
            let item = NSMenuItem(title: title, action: #selector(selectWPSIdleMinutes(_:)), keyEquivalent: "")
            item.target = self
            item.tag = mins
            wpsCleanerIdleItems[mins] = item
            wpsSubmenu.addItem(item)
        }

        wpsSubmenu.addItem(.separator())

        wpsCleanerManualQuitItem = NSMenuItem(
            title: "手动退出 WPS 时一并清光后台云进程",
            action: #selector(toggleWPSCleanOnManualQuit),
            keyEquivalent: ""
        )
        wpsCleanerManualQuitItem.target = self
        wpsSubmenu.addItem(wpsCleanerManualQuitItem)

        wpsCleanerProtectUnsavedItem = NSMenuItem(
            title: "未保存文档保护（优先优雅退出，防丢稿）",
            action: #selector(toggleWPSProtectUnsaved),
            keyEquivalent: ""
        )
        wpsCleanerProtectUnsavedItem.target = self
        wpsSubmenu.addItem(wpsCleanerProtectUnsavedItem)

        wpsSubmenu.addItem(.separator())

        wpsCleanerCleanNowItem = NSMenuItem(
            title: "立即清理 WPS 全部后台进程",
            action: #selector(cleanWPSNow),
            keyEquivalent: ""
        )
        wpsCleanerCleanNowItem.target = self
        wpsSubmenu.addItem(wpsCleanerCleanNowItem)

        wpsCleanerMenuItem.submenu = wpsSubmenu
        menu.addItem(wpsCleanerMenuItem)

        // 5e. Thorough App Uninstaller (on-demand window, zero idle overhead)
        let appUninstallerItem = NSMenuItem(
            title: "彻底卸载软件…",
            action: #selector(openAppUninstaller),
            keyEquivalent: ""
        )
        appUninstallerItem.target = self
        appUninstallerItem.image = menuIcon("trash")
        menu.addItem(appUninstallerItem)

        menu.addItem(.separator())

        // 6. Guide & Quit
        let guideItem = NSMenuItem(title: "使用说明…", action: #selector(showUsageGuide), keyEquivalent: "")
        guideItem.target = self
        guideItem.image = menuIcon("questionmark.circle")
        menu.addItem(guideItem)

        let quitItem = NSMenuItem(title: "退出 LidAwake", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isMenuCurrentlyOpen = true
        let launchAtLogin = LaunchAgentManager.isEnabled()
        lastLaunchAtLoginState = launchAtLogin
        if let state = latestState {
            updateMenuItems(state, launchAtLogin: launchAtLogin)
        } else {
            launchAtLoginItem.state = launchAtLogin ? .on : .off
        }
        inputSourceGuardController.refresh()
        refreshMenuBarToolsUI()
        if powerMonitorState.isEnabled {
            powerCardView.update(state: powerMonitorState)
        }
        wpsCleanerStatusItem.title = "状态：\(wpsCleanerState.statusLine())"
        powerMonitorController.setMenuOpen(true)
        engineQueue.async { [weak self] in
            self?.controller?.refresh(includeCustomPmset: true)
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isMenuCurrentlyOpen = false
        powerMonitorController.setMenuOpen(false)
    }

    // MARK: - UI State Binding

    private func applyUIState(_ state: SessionUIState) {
        let launchAtLogin = isMenuCurrentlyOpen
            ? LaunchAgentManager.isEnabled()
            : (lastLaunchAtLoginState ?? LaunchAgentManager.isEnabled())
        if latestState == state && lastLaunchAtLoginState == launchAtLogin {
            return
        }
        latestState = state
        lastLaunchAtLoginState = launchAtLogin
        updateStatusButton(state)
        if isMenuCurrentlyOpen {
            updateMenuItems(state, launchAtLogin: launchAtLogin)
        }
    }

    private func updateStatusButton(_ state: SessionUIState) {
        guard let button = statusItem.button else { return }

        let symbolName: String
        let pointSize: CGFloat
        let tooltip: String

        if state.isAlertVisual {
            symbolName = "exclamationmark.triangle.fill"
            pointSize = 14
            tooltip = "LidAwake：\(state.bannerText ?? "热压力或电量告警")"
        } else if keyboardCleaningState.isActive {
            symbolName = "keyboard"
            pointSize = 15
            tooltip = "LidAwake：清理键盘模式（键盘已锁定 · 触控板可用）"
        } else if state.mode == .caffeine {
            symbolName = "cup.and.saucer.fill"
            pointSize = 15
            tooltip = "LidAwake：咖啡因模式（开盖与插电满血 · 离电合盖低功耗）"
        } else if state.externalSleepDisabledDetected {
            symbolName = "exclamationmark.circle.fill"
            pointSize = 14
            tooltip = "LidAwake：检测到外部程序开启合盖不休眠（未受咖啡因保护）"
        } else {
            symbolName = "moon.zzz.fill"
            pointSize = 14
            tooltip = "LidAwake：正常模式（合盖即睡）"
        }

        let showPowerInBar = powerMonitorState.showsInMenuBar
        if showPowerInBar && powerMonitorState.isDisplayAsleep {
            // Skip menu bar image redraws while display is asleep / lid closed
            return
        }

        var effectiveTooltip: String
        if showPowerInBar, let vals = powerMonitorState.activeBarValues {
            if let d = vals.display, let o = vals.other {
                effectiveTooltip = "\(tooltip) · 功耗 \(PowerFormatters.watts(vals.total))（屏 \(PowerFormatters.watts(d)) + 余 \(PowerFormatters.watts(o))）"
            } else {
                effectiveTooltip = "\(tooltip) · 功耗 \(PowerFormatters.watts(vals.total))"
            }
        } else {
            effectiveTooltip = tooltip
        }
        if powerMonitorState.isEnabled, let batt = powerMonitorState.batteryEstimate {
            switch batt.mode {
            case .discharging:
                if let mins = batt.primaryRuntimeMinutes {
                    effectiveTooltip += " · 预计续航 \(PowerFormatters.runtimeLong(mins, cappedLow: batt.isCappedLow, cappedHigh: batt.isCappedHigh))"
                }
            case .charging:
                if let chg = batt.chargeToFullMinutes {
                    effectiveTooltip += " · 约 \(PowerFormatters.runtimeLong(chg)) 充满"
                }
            case .pluggedHold:
                if let unp = batt.unpluggedRuntimeMinutes {
                    effectiveTooltip += " · 拔电约可用 \(PowerFormatters.runtimeLong(unp, cappedLow: batt.isCappedLow, cappedHigh: batt.isCappedHigh))"
                }
            }
        }

        let powerVisualKey = powerMonitorState.barVisualCacheKey
        let visualKey = "\(symbolName)|\(pointSize)|\(showPowerInBar)|\(powerVisualKey)"
        if lastStatusVisualKey != visualKey {
            lastStatusVisualKey = visualKey

            if showPowerInBar {
                let lines = PowerStatusBarRenderer.twoLineTexts(for: powerMonitorState)
                let composite = PowerStatusBarRenderer.renderCompositeImage(
                    symbolName: symbolName,
                    symbolPointSize: pointSize,
                    topLine: lines.top,
                    bottomLine: lines.bottom
                )
                button.image = composite
                button.title = ""
            } else {
                let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
                if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: effectiveTooltip)?
                    .withSymbolConfiguration(config) {
                    img.isTemplate = true
                    button.image = img
                    button.title = ""
                } else {
                    if keyboardCleaningState.isActive {
                        button.title = "⌨"
                    } else if state.mode == .caffeine {
                        button.title = "☕"
                    } else if state.externalSleepDisabledDetected {
                        button.title = "!"
                    } else {
                        button.title = "🌙"
                    }
                }
            }
            button.alphaValue = 1.0
        }

        if lastStatusTooltip != effectiveTooltip {
            lastStatusTooltip = effectiveTooltip
            button.toolTip = effectiveTooltip
        }
    }

    private func updateMenuItems(_ state: SessionUIState, launchAtLogin: Bool) {
        if let banner = state.bannerText, !banner.isEmpty {
            let dismissHint = state.protectionLocked ? "" : "（点击关闭）"
            bannerItem.title = "⚠️ \(banner)\(dismissHint)"
            bannerItem.isHidden = false
            bannerItem.isEnabled = !state.protectionLocked
        } else {
            bannerItem.isHidden = true
        }

        // Never disguise unmanaged external SleepDisabled=1 or unrestored SleepDisabled=1 as active Normal/Caffeine mode
        normalModeItem.state = (state.mode == .normal && !state.externalSleepDisabledDetected && !state.sleepDisabledPendingClear) ? .on : .off
        if state.sleepDisabledPendingClear {
            normalModeItem.title = "正常模式（重试关闭禁睡，恢复合盖即睡）"
        } else if state.externalSleepDisabledDetected {
            normalModeItem.title = "正常模式（关闭外部禁睡，恢复合盖即睡）"
        } else {
            normalModeItem.title = "正常模式（合盖即睡）"
        }
        caffeineModeItem.state = (state.mode == .caffeine) ? .on : .off

        if state.mode == .caffeine, let remaining = state.remainingSeconds {
            let hours = remaining / 3600
            let mins = (remaining % 3600) / 60
            let timeStr = hours > 0 ? "\(hours)小时\(mins)分" : "\(max(1, mins))分钟"
            caffeineModeItem.title = "咖啡因模式（剩余 \(timeStr)）"
        } else if state.externalSleepDisabledDetected {
            caffeineModeItem.title = "接管为咖啡因模式（开启温控与低电保护）"
        } else {
            caffeineModeItem.title = "咖啡因模式（开盖不休眠 · 离电合盖省电）"
        }

        let powerLabel: String
        switch state.snapshot.powerSource {
        case .ac:
            if let pct = state.snapshot.batteryPercent {
                powerLabel = (state.snapshot.isCharging == true) ? "插电 \(pct)%（充电中）" : "插电 \(pct)%"
            } else {
                powerLabel = "已插电"
            }
        case .battery:
            powerLabel = state.snapshot.batteryPercent.map { "电池 \($0)%" } ?? "使用电池"
        case .ups:
            powerLabel = "UPS 供电"
        case .unknown:
            powerLabel = "电源未知"
        }
        let lpmText = state.snapshot.activeLowPowerMode ? "低功耗已开" : "低功耗关闭"
        if let vdSpec = state.virtualDisplayStatus.activeSpec {
            detailStatusItem.title = "\(powerLabel) · 热压力\(state.snapshot.thermalPressure.displayText) · \(lpmText) · 虚拟屏 \(vdSpec.resolution.shortLabel)"
        } else {
            detailStatusItem.title = "\(powerLabel) · 热压力\(state.snapshot.thermalPressure.displayText) · \(lpmText)"
        }

        let vdMode = state.preferences.clamshellVirtualDisplayMode
        for (mode, item) in virtualDisplayModeItems {
            item.state = (mode == vdMode) ? .on : .off
        }
        if case .active = state.virtualDisplayStatus {
            virtualDisplayMenuItem.title = "远控虚拟屏（已挂载）"
        } else if case .standbyLocalInputOverride = state.virtualDisplayStatus {
            virtualDisplayMenuItem.title = "远控虚拟屏（本地接管）"
        } else if case .failed = state.virtualDisplayStatus {
            virtualDisplayMenuItem.title = "远控虚拟屏（异常）"
        } else if vdMode == .autoOnRemote {
            virtualDisplayMenuItem.title = "远控虚拟屏（远控自动）"
        } else if vdMode == .alwaysOnClosed {
            virtualDisplayMenuItem.title = "远控虚拟屏（合盖常开）"
        } else {
            virtualDisplayMenuItem.title = "远控虚拟屏"
        }
        for (preset, item) in virtualDisplayResolutionItems {
            item.state = (preset == state.preferences.virtualDisplayResolution) ? .on : .off
        }
        for (rate, item) in virtualDisplayRefreshRateItems {
            item.state = (rate == state.preferences.virtualDisplayRefreshRate) ? .on : .off
        }
        virtualDisplayStatusItem.title = state.virtualDisplayStatus.menuStatusText(
            openLidTakeoverActive: state.shouldMonitorLocalInputForRemoteTakeover,
            keyboardTakeoverRequiresAccessibility: LiveLocalHardwareInputMonitor.keyboardTakeoverRequiresAccessibility
        )

        lowPowerModeItem.state = state.snapshot.activeLowPowerMode ? .on : .off
        if state.snapshot.activeLowPowerMode {
            switch state.snapshot.powerSource {
            case .battery:
                lowPowerModeItem.title = "低电量模式（电池已开）"
            case .ac:
                lowPowerModeItem.title = "低电量模式（插电已开）"
            case .ups, .unknown:
                lowPowerModeItem.title = "低电量模式（已开）"
            }
        } else {
            lowPowerModeItem.title = "低电量模式"
        }

        if let hint = state.lastDisplayWakeHint, !hint.isEmpty {
            wakeHintItem.title = "ℹ️ \(hint)"
            wakeHintItem.isHidden = false
        } else {
            wakeHintItem.isHidden = true
        }

        autoLowPowerItem.state = state.preferences.autoLowPower ? .on : .off
        criticalThermalProtectItem.state = state.preferences.protectOnCriticalThermal ? .on : .off
        lowBatteryProtectItem.state = state.preferences.protectOnLowBattery ? .on : .off
        launchAtLoginItem.state = launchAtLogin ? .on : .off

        switch state.sudoers.state {
        case .notConfigured:
            settingsMenuItem.title = "设置与保护（待配置免密）"
            sudoersStatusItem.title = "当前：未配置"
            sudoersActionItem.title = "配置一键免密规则（6 条最小权限）…"
            sudoersActionItem.isHidden = false
            sudoersActionItem.isEnabled = true
            sudoersRemoveItem.isHidden = true
        case .legacyNeedsUpgrade, .partial:
            settingsMenuItem.title = "设置与保护（待升级免密）"
            sudoersStatusItem.title = "当前：\(state.sudoers.state.summaryText)"
            sudoersActionItem.title = "升级一键免密规则（补齐低功耗免密）…"
            sudoersActionItem.isHidden = false
            sudoersActionItem.isEnabled = true
            sudoersRemoveItem.isHidden = !state.sudoers.managedEntryPresent
            sudoersRemoveItem.isEnabled = state.canRemoveSudoers
            sudoersRemoveItem.title = state.canRemoveSudoers
                ? "移除一键免密规则…"
                : "移除一键免密规则（请先切回正常模式）"
        case .configured:
            settingsMenuItem.title = "设置与保护"
            sudoersStatusItem.title = "当前：已完整配置（6 条规则）"
            sudoersActionItem.isHidden = true
            sudoersRemoveItem.isHidden = false
            sudoersRemoveItem.isEnabled = state.canRemoveSudoers
            sudoersRemoveItem.title = state.canRemoveSudoers
                ? "移除一键免密规则…"
                : "移除一键免密规则（请先切回正常模式）"
        case .externallyManaged:
            settingsMenuItem.title = "设置与保护"
            sudoersStatusItem.title = state.sudoers.managedEntryPresent
                ? "当前：由外部 sudoers 放行（存在残留规则文件）"
                : "当前：由外部 sudoers 放行"
            sudoersActionItem.isHidden = true
            sudoersRemoveItem.isHidden = !state.sudoers.managedEntryPresent
            sudoersRemoveItem.isEnabled = state.canRemoveSudoers
            sudoersRemoveItem.title = state.canRemoveSudoers
                ? "移除残留的 LidAwake 免密文件…"
                : "移除残留免密文件（请先切回正常模式）"
        }
    }

    private func refreshMenuBarToolsUI() {
        let traySvc = trayItemsService
        let spacingSvc = spacingService
        toolsQueue.async { [weak self] in
            let wifiBatteryHidden = traySvc.isWifiAndBatteryHidden()
            let current = spacingSvc.current()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.toggleWifiBatteryItem.title = wifiBatteryHidden ? "复原系统 Wi-Fi 与电池" : "隐藏系统 Wi-Fi 与电池"
                self.spacingStatusItem.title = "当前间距：\(current.summaryText)"
                let matched = current.matchingPreset
                for (preset, item) in self.spacingPresetItems {
                    item.state = (preset == matched) ? .on : .off
                }
            }
        }
    }

    // MARK: - Actions

    @objc private func clearBannerAction() {
        engineQueue.async { [weak self] in
            self?.controller?.clearBanner()
        }
    }

    private func beginInteractiveAction() -> Bool {
        interactiveStateLock.lock()
        defer { interactiveStateLock.unlock() }
        guard !isInteractiveActionInFlight else { return false }
        isInteractiveActionInFlight = true
        return true
    }

    private func endInteractiveAction() {
        interactiveStateLock.lock()
        isInteractiveActionInFlight = false
        interactiveStateLock.unlock()
    }

    @objc private func selectNormalMode() {
        guard beginInteractiveAction() else { return }
        interactiveQueue.async { [weak self] in
            guard let self else { return }
            defer { self.endInteractiveAction() }

            let firstRes: Result<Void, PowerEngineError>? = self.engineQueue.sync {
                self.controller?.stopToNormal(allowInteractivePrompt: false)
            }
            guard let firstRes else { return }

            var finalRes = firstRes
            if case .failure(.permissionMissing) = firstRes {
                let needsDisableSleepOff: Bool = self.engineQueue.sync {
                    self.controller?.needsInteractiveSleepDisableOff() ?? false
                }
                if needsDisableSleepOff {
                    let authRes = NativeSystemActions.executePowerCommand(.disableSleepOff, allowInteractivePrompt: true)
                    switch authRes {
                    case .success:
                        finalRes = self.engineQueue.sync {
                            self.controller?.recordInteractiveCommandSuccess(.disableSleepOff)
                            return self.controller?.stopToNormal(allowInteractivePrompt: false) ?? .success(())
                        }
                    case .failure(let err):
                        let reconciled: Result<Void, PowerEngineError> = self.engineQueue.sync {
                            guard let ctrl = self.controller else { return .failure(err) }
                            let rec = ctrl.reconcileInteractiveCommandFailure(.disableSleepOff, error: err)
                            if case .success = rec {
                                return ctrl.stopToNormal(allowInteractivePrompt: false)
                            }
                            return rec
                        }
                        finalRes = reconciled
                    }
                }
            }

            if case .success = finalRes {
                let pendingLpm: [PowerCommand] = self.engineQueue.sync {
                    self.controller?.pendingInteractiveLowPowerRestoreCommands() ?? []
                }
                for cmd in pendingLpm {
                    let lpmRes = NativeSystemActions.executePowerCommand(cmd, allowInteractivePrompt: true)
                    switch lpmRes {
                    case .success:
                        self.engineQueue.sync {
                            self.controller?.recordInteractiveCommandSuccess(cmd)
                        }
                    case .failure(.cancelled):
                        break
                    case .failure(let err):
                        let reconciled: Result<Void, PowerEngineError> = self.engineQueue.sync {
                            self.controller?.reconcileInteractiveCommandFailure(cmd, error: err) ?? .failure(err)
                        }
                        if case .failure(let realErr) = reconciled {
                            finalRes = .failure(realErr)
                        }
                    }
                    if case .failure(.cancelled) = lpmRes {
                        break
                    }
                }
            }

            self.handleActionError(finalRes, title: "切回正常模式失败")
        }
    }

    @objc private func selectCaffeineMode() {
        runCaffeineActivation(duration: nil, preserveExistingTimer: true, errorTitle: "开启咖啡因模式失败")
    }

    @objc private func startTimedCaffeine(_ sender: NSMenuItem) {
        let seconds = TimeInterval(sender.tag)
        let duration: TimeInterval? = (seconds > 0) ? seconds : nil
        runCaffeineActivation(duration: duration, preserveExistingTimer: false, errorTitle: "设置定时咖啡因失败")
    }

    /// Runs passwordless attempt on engineQueue first; only falls back to interactive osascript
    /// on interactiveQueue so engineQueue (thermal/battery protection & tick) is never blocked.
    private func runCaffeineActivation(
        duration: TimeInterval?,
        preserveExistingTimer: Bool,
        errorTitle: String
    ) {
        guard beginInteractiveAction() else { return }
        interactiveQueue.async { [weak self] in
            guard let self else { return }
            defer { self.endInteractiveAction() }

            let firstRes: Result<Void, PowerEngineError>? = self.engineQueue.sync {
                self.controller?.startCaffeine(
                    durationSeconds: duration,
                    preserveExistingTimerIfActive: preserveExistingTimer,
                    allowInteractivePrompt: false
                )
            }
            guard let firstRes else { return }

            var finalRes = firstRes
            if case .failure(.permissionMissing) = firstRes {
                let needsInteractive: Bool = self.engineQueue.sync {
                    self.controller?.needsInteractiveSleepDisableOn() ?? false
                }
                if needsInteractive {
                    let authRes = NativeSystemActions.executePowerCommand(.disableSleepOn, allowInteractivePrompt: true)
                    switch authRes {
                    case .success:
                        finalRes = self.engineQueue.sync {
                            self.controller?.startCaffeine(
                                durationSeconds: duration,
                                preserveExistingTimerIfActive: preserveExistingTimer,
                                allowInteractivePrompt: false,
                                preauthorizedSleepDisabledOn: true
                            ) ?? .success(())
                        }
                    case .failure(let err):
                        finalRes = self.engineQueue.sync {
                            self.controller?.reconcileInteractiveCommandFailure(.disableSleepOn, error: err) ?? .failure(err)
                        }
                    }
                }
            }

            self.handleActionError(finalRes, title: errorTitle)
        }
    }

    @objc private func sleepDisplayNow() {
        engineQueue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, let ctrl = self.controller else { return }
            let result = ctrl.requestDisplaySleepNow()
            self.handleActionError(result, title: "熄屏失败")
        }
    }

    @objc private func toggleSystemLowPowerMode() {
        guard beginInteractiveAction() else { return }
        interactiveQueue.async { [weak self] in
            guard let self else { return }
            defer { self.endInteractiveAction() }

            let attempt: (targetEnabled: Bool, command: PowerCommand?, result: Result<Void, PowerEngineError>)? = self.engineQueue.sync {
                self.controller?.toggleSystemLowPowerMode(allowInteractivePrompt: false)
            }
            guard let attempt else { return }

            var finalRes = attempt.result
            if case .failure(.permissionMissing) = attempt.result, let cmd = attempt.command {
                let authRes = NativeSystemActions.executePowerCommand(cmd, allowInteractivePrompt: true)
                switch authRes {
                case .success:
                    self.engineQueue.sync {
                        self.controller?.recordManualLowPowerCommandSuccess(cmd)
                    }
                    finalRes = .success(())
                case .failure(let err):
                    finalRes = self.engineQueue.sync {
                        self.controller?.reconcileManualLowPowerCommandFailure(cmd, error: err) ?? .failure(err)
                    }
                }
            }

            self.handleActionError(
                finalRes,
                title: attempt.targetEnabled ? "开启低电量模式失败" : "关闭低电量模式失败"
            )
        }
    }

    @objc private func toggleKeyboardCleaningMode() {
        if keyboardCleaningState.isActive {
            keyboardCleaningController.stop()
            return
        }

        switch keyboardCleaningController.start() {
        case .success:
            break
        case .failure(.accessibilityPermissionDenied):
            presentAccessibilityPermissionAlert()
        case .failure(let error):
            showAlert(title: "无法开启清理键盘模式", message: error.localizedDescription)
        }
    }

    private func applyKeyboardCleaningState(_ newState: KeyboardCleaningUIState) {
        let wasActive = keyboardCleaningState.isActive
        keyboardCleaningState = newState

        cleanKeyboardItem.state = newState.isActive ? .on : .off
        cleanKeyboardItem.title = newState.isActive ? "退出清理键盘模式（键盘已锁定）" : "清理键盘模式"

        if let state = latestState {
            updateStatusButton(state)
        }

        if newState.isActive {
            let hud: KeyboardCleaningHUDController
            if let existing = keyboardCleaningHUDController {
                hud = existing
            } else {
                let created = KeyboardCleaningHUDController(onExitRequested: { [weak self] in
                    self?.keyboardCleaningController.stop()
                })
                keyboardCleaningHUDController = created
                hud = created
            }

            if !wasActive {
                hud.present(state: newState)
                DispatchQueue.main.async { [weak self] in
                    self?.keyboardCleaningController.refreshSecureInputStatus()
                }
            } else {
                hud.update(state: newState)
            }
        } else {
            keyboardCleaningHUDController?.dismiss()
        }
    }

    private func presentAccessibilityPermissionAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "需要授予「辅助功能」权限"
        alert.informativeText = "清理键盘模式需要系统「辅助功能」权限来临时拦截按键（仅在清理期间生效，不会记录任何按键内容）。\n\n点击「打开系统设置」后，在「隐私与安全性 → 辅助功能」中勾选 LidAwake，然后再次点击「清理键盘模式」即可。"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            _ = keyboardCleaningController.isAccessibilityTrusted(prompt: true)
            LiveKeyboardBlockerBackend.openAccessibilitySettings()
        }
    }

    @objc private func toggleInputSourceGuard() {
        inputSourceGuardController.setEnabled(!inputSourceGuardState.isEnabled)
    }

    @objc private func restoreLastNonASCIIInputSource() {
        _ = inputSourceGuardController.restoreLastNonASCIIManually()
    }

    // MARK: - Power Monitor & WPS Cleaner Workspace Integration

    private func setupWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                self?.powerMonitorController.setDisplayAsleep(true)
            }
        )
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.powerMonitorController.setDisplayAsleep(false)
            }
        )
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.powerMonitorController.setSystemAsleep(true)
                // Restore physical display immediately without waiting for any in-flight pmset on engineQueue.
                _ = self.backend.virtualDisplayDriver.destroy()
                self.localInputMonitor.stop()
                self.engineQueue.async {
                    self.controller?.handleSystemWillSleep()
                }
            }
        )
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.powerMonitorController.setSystemAsleep(false)
                self?.wpsCleanerController.handleSystemDidWake()
            }
        )
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                self?.wpsCleanerController.handleApplicationActivated(bundleIdentifier: app?.bundleIdentifier)
            }
        )
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                self?.wpsCleanerController.handleApplicationLaunched(bundleIdentifier: app?.bundleIdentifier)
            }
        )
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                self?.wpsCleanerController.handleApplicationTerminated(bundleIdentifier: app?.bundleIdentifier)
            }
        )
        let dnc = DistributedNotificationCenter.default()
        for name in [Notification.Name("com.apple.screenIsLocked"), Notification.Name("com.apple.screenIsUnlocked")] {
            distributedObservers.append(
                dnc.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.engineQueue.async {
                        self?.controller?.handleScreenLockStateChanged()
                    }
                }
            )
        }
    }

    @objc private func toggleWPSCleaner() {
        wpsCleanerController.setEnabled(!wpsCleanerState.preferences.isEnabled)
    }

    @objc private func selectWPSIdleMinutes(_ sender: NSMenuItem) {
        wpsCleanerController.setIdleMinutes(sender.tag)
    }

    @objc private func toggleWPSCleanOnManualQuit() {
        wpsCleanerController.setCleanOnManualQuit(!wpsCleanerState.preferences.cleanOnManualQuit)
    }

    @objc private func toggleWPSProtectUnsaved() {
        wpsCleanerController.setProtectUnsavedDocuments(!wpsCleanerState.preferences.protectUnsavedDocuments)
    }

    @objc private func cleanWPSNow() {
        wpsCleanerController.cleanNow()
    }

    private func applyWPSCleanerState(_ newState: WPSCleanerUIState) {
        wpsCleanerState = newState
        wpsCleanerStatusItem.title = "状态：\(newState.statusLine())"
        let enabled = newState.preferences.isEnabled
        wpsCleanerToggleItem.state = enabled ? .on : .off
        wpsCleanerManualQuitItem.state = newState.preferences.cleanOnManualQuit ? .on : .off
        wpsCleanerManualQuitItem.isEnabled = enabled
        wpsCleanerProtectUnsavedItem.state = newState.preferences.protectUnsavedDocuments ? .on : .off
        wpsCleanerProtectUnsavedItem.isEnabled = enabled
        for (mins, item) in wpsCleanerIdleItems {
            item.state = (mins == newState.preferences.clampedIdleMinutes) ? .on : .off
            item.isEnabled = enabled
        }
        switch newState.phase {
        case .backgroundCountdown:
            wpsCleanerMenuItem.title = "WPS 后台清理（计时中）"
        case .skippedUnsaved:
            wpsCleanerMenuItem.title = "WPS 后台清理（有未保存文档）"
        default:
            wpsCleanerMenuItem.title = "WPS 后台清理"
        }
    }

    @objc private func togglePowerMonitor() {
        powerMonitorController.setEnabled(!powerMonitorState.isEnabled)
    }

    @objc private func selectPowerBarMetric(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let metric = PowerBarMetric(rawValue: raw) else { return }
        powerMonitorController.setBarMetric(metric)
    }

    @objc private func selectPowerBreakdownMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = PowerBreakdownDisplayMode(rawValue: raw) else { return }
        powerMonitorController.setBreakdownMode(mode)
    }

    @objc private func selectPowerBreakdownWindow(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let window = PowerBreakdownWindow(rawValue: raw) else { return }
        powerMonitorController.setBreakdownWindow(window)
    }

    @objc private func selectPowerRefreshInterval(_ sender: NSMenuItem) {
        powerMonitorController.setRefreshInterval(sender.tag)
    }

    @objc private func resetPowerMonitorHistory() {
        powerMonitorController.resetHistory()
    }

    private func applyPowerMonitorState(_ newState: PowerMonitorUIState) {
        let wasShowingInBar = powerMonitorState.showsInMenuBar
        let prevBreakdownMode = powerMonitorState.preferences.breakdownMode
        powerMonitorState = newState

        powerCardMenuItem.isHidden = !newState.isEnabled
        powerCardSeparatorItem.isHidden = !newState.isEnabled

        // Keep card size pre-synchronized when mode changes while closed so NSMenu never clips on next open
        if newState.isEnabled && (newState.isMenuOpen || prevBreakdownMode != newState.preferences.breakdownMode) {
            powerCardView.update(state: newState)
        }

        let submenuKey = "\(newState.isEnabled)|\(newState.preferences.barMetric.rawValue)|\(newState.preferences.breakdownMode.rawValue)|\(newState.preferences.breakdownWindow.rawValue)|\(newState.preferences.clampedIntervalSeconds)|\(newState.sensorDescription)"
        if lastPowerSubmenuKey != submenuKey {
            lastPowerSubmenuKey = submenuKey
            powerMonitorMenuItem.title = newState.isEnabled ? "功耗监测（已开启）" : "功耗监测"
            powerMonitorToggleItem.state = newState.isEnabled ? .on : .off
            for (metric, item) in powerBarMetricItems {
                item.state = (metric == newState.preferences.barMetric) ? .on : .off
                item.isEnabled = newState.isEnabled
            }
            for (mode, item) in powerBreakdownModeItems {
                item.state = (mode == newState.preferences.breakdownMode) ? .on : .off
                item.isEnabled = newState.isEnabled
            }
            for (win, item) in powerBreakdownWindowItems {
                item.state = (win == newState.preferences.breakdownWindow) ? .on : .off
                item.isEnabled = newState.isEnabled
            }
            for (sec, item) in powerIntervalItems {
                item.state = (sec == newState.preferences.clampedIntervalSeconds) ? .on : .off
                item.isEnabled = newState.isEnabled
            }
            powerResetHistoryItem.isEnabled = newState.isEnabled
            powerSensorStatusItem.title = newState.isEnabled
                ? "传感器：\(newState.sensorDescription)"
                : newState.sensorDescription
        }

        if let state = latestState, (!newState.isDisplayAsleep || wasShowingInBar != newState.showsInMenuBar) {
            updateStatusButton(state)
        }
    }

    private func applyInputSourceGuardState(_ newState: InputSourceGuardUIState) {
        inputSourceGuardState = newState
        inputSourceGuardToggleItem.state = newState.isEnabled ? .on : .off

        let currentName = newState.currentSource?.localizedName ?? "未知"
        if newState.secureInputActive {
            let ownerDesc: String
            if let name = newState.secureInputOwnerName, !name.isEmpty {
                ownerDesc = "（占用：\(name)）"
            } else if let pid = newState.secureInputOwnerPID {
                ownerDesc = "（占用 PID \(pid)）"
            } else {
                ownerDesc = "（密码框）"
            }
            if newState.isEnabled, let target = newState.pendingRestoreSource {
                inputSourceGuardStatusItem.title = "⚠️ 安全输入锁定中\(ownerDesc) · 离开后切回\(target.localizedName)"
            } else {
                inputSourceGuardStatusItem.title = "⚠️ 安全输入锁定中\(ownerDesc)"
            }
        } else if !newState.isEnabled {
            inputSourceGuardStatusItem.title = "当前：\(currentName)（自动切回已关闭）"
        } else if newState.restoreCount > 0 {
            inputSourceGuardStatusItem.title = "当前：\(currentName) · 已自动切回 \(newState.restoreCount) 次"
        } else {
            inputSourceGuardStatusItem.title = "当前：\(currentName) · 平时手动切 ABC 不干预"
        }

        if newState.secureInputActive {
            inputSourceGuardRestoreNowItem.title = "安全输入锁定中（暂不可切换）"
            inputSourceGuardRestoreNowItem.isEnabled = false
        } else if let target = newState.lastNonASCIISource, newState.currentSource?.isASCIICapable == true {
            inputSourceGuardRestoreNowItem.title = "立即切回 \(target.localizedName)"
            inputSourceGuardRestoreNowItem.isEnabled = true
        } else if let current = newState.currentSource, !current.isASCIICapable {
            inputSourceGuardRestoreNowItem.title = "当前已是 \(current.localizedName)"
            inputSourceGuardRestoreNowItem.isEnabled = false
        } else {
            inputSourceGuardRestoreNowItem.title = "立即切回最近中文输入法（暂无记录）"
            inputSourceGuardRestoreNowItem.isEnabled = false
        }
    }

    @objc private func toggleAutoLowPower() {
        engineQueue.async { [weak self] in
            self?.controller?.updatePreferences { $0.autoLowPower.toggle() }
        }
    }

    @objc private func toggleCriticalThermalProtect() {
        engineQueue.async { [weak self] in
            self?.controller?.updatePreferences { $0.protectOnCriticalThermal.toggle() }
        }
    }

    @objc private func toggleLowBatteryProtect() {
        engineQueue.async { [weak self] in
            self?.controller?.updatePreferences { $0.protectOnLowBattery.toggle() }
        }
    }

    @objc private func selectVirtualDisplayMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = ClamshellVirtualDisplayMode(rawValue: raw) else { return }
        engineQueue.async { [weak self] in
            self?.controller?.updatePreferences { $0.clamshellVirtualDisplayMode = mode }
        }
    }

    @objc private func selectVirtualDisplayResolution(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let preset = VirtualDisplayResolutionPreset(rawValue: raw) else { return }
        engineQueue.async { [weak self] in
            self?.controller?.updatePreferences { $0.virtualDisplayResolution = preset }
        }
    }

    @objc private func selectVirtualDisplayRefreshRate(_ sender: NSMenuItem) {
        guard let rate = VirtualDisplayRefreshRate(rawValue: sender.tag) else { return }
        engineQueue.async { [weak self] in
            self?.controller?.updatePreferences { $0.virtualDisplayRefreshRate = rate }
        }
    }

    @objc private func toggleLaunchAtLogin() {
        let target = !LaunchAgentManager.isEnabled()
        do {
            try LaunchAgentManager.setEnabled(target)
        } catch {
            showAlert(title: "设置登录自启失败", message: error.localizedDescription)
        }
        let nowEnabled = LaunchAgentManager.isEnabled()
        lastLaunchAtLoginState = nowEnabled
        launchAtLoginItem.state = nowEnabled ? .on : .off
    }

    @objc private func installOrUpgradeSudoers() {
        guard beginInteractiveAction() else { return }
        interactiveQueue.async { [weak self] in
            guard let self else { return }
            defer { self.endInteractiveAction() }
            let result = SudoersInspector.installManagedRule()
            self.engineQueue.async { [weak self] in
                self?.controller?.refresh(includeCustomPmset: true)
            }
            DispatchQueue.main.async {
                switch result {
                case .success:
                    self.showAlert(
                        title: "免密切换已就绪",
                        message: "已写入 6 条最小权限规则到 \(SudoersInspector.managedPath)（仅放行 disablesleep 0/1 与 -b/-c lowpowermode 0/1），之后切换与合盖自动低功耗均免输密码。"
                    )
                case .failure(let err):
                    if case .cancelled = err { return }
                    self.showAlert(title: "配置免密失败", message: err.localizedDescription)
                }
            }
        }
    }

    @objc private func removeSudoers() {
        guard latestState?.canRemoveSudoers == true else {
            showAlert(title: "无法移除免密规则", message: "请先切回正常模式并完成系统设置恢复，再移除免密规则。")
            return
        }
        let alert = NSAlert()
        alert.messageText = "移除一键免密规则？"
        alert.informativeText = "移除后将删除 \(SudoersInspector.managedPath)，以后切换咖啡因模式与合盖自动低功耗需要手动输入管理员密码。"
        alert.addButton(withTitle: "移除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        guard beginInteractiveAction() else { return }
        interactiveQueue.async { [weak self] in
            guard let self else { return }
            defer { self.endInteractiveAction() }
            // Re-validate atomically on engineQueue right before deleting sudoers (prevents TOCTOU)
            let allowed: Bool = self.engineQueue.sync {
                self.controller?.beginSudoersRemoval() ?? false
            }
            guard allowed else {
                DispatchQueue.main.async {
                    self.showAlert(title: "无法移除免密规则", message: "当前状态已变化，请先切回正常模式并完成系统设置恢复后再移除。")
                }
                return
            }

            let result = SudoersInspector.removeManagedRule()
            self.engineQueue.async { [weak self] in
                self?.controller?.endSudoersRemoval()
                self?.controller?.refresh(includeCustomPmset: false)
            }
            DispatchQueue.main.async {
                if case .failure(let err) = result {
                    if case .cancelled = err { return }
                    self.showAlert(title: "移除失败", message: err.localizedDescription)
                }
            }
        }
    }

    @objc private func toggleWifiAndBattery() {
        guard !isTogglingTrayItems else { return }
        isTogglingTrayItems = true
        let service = trayItemsService
        toolsQueue.async { [weak self] in
            let targetHidden = !service.isWifiAndBatteryHidden()
            let result: Result<Void, Error>
            do {
                try service.setWifiAndBatteryHidden(targetHidden)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isTogglingTrayItems = false
                self.refreshMenuBarToolsUI()
                if case .failure(let error) = result {
                    self.showAlert(
                        title: targetHidden ? "隐藏系统 Wi-Fi 与电池失败" : "复原系统 Wi-Fi 与电池失败",
                        message: error.localizedDescription
                    )
                }
            }
        }
    }

    @objc private func selectSpacingPreset(_ sender: NSMenuItem) {
        guard let preset = SystemMenuBarSpacingPreset(rawValue: sender.tag) else { return }
        let service = spacingService
        toolsQueue.async { [weak self] in
            let result: Result<SystemMenuBarSpacing, Error>
            do {
                result = .success(try service.apply(preset.value))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.refreshMenuBarToolsUI()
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
                self?.refreshMenuBarToolsUI()
            },
            onClosed: { [weak self] in
                self?.spacingWindowController = nil
            }
        )
        spacingWindowController = controller
        controller.present()
    }

    @objc private func showUsageGuide() {
        showAlert(
            title: "LidAwake 极简使用说明",
            message: """
            【只有 2 种模式】
            • 月亮（正常模式）：系统默认，合盖就睡。
            • 咖啡杯（咖啡因模式）：
              - 开盖时：不休眠、保持满血正常用（放桌面想黑屏可点「立即熄屏」，摸触控板即亮）。
              - 合盖时：自动保持不休眠与熄屏（挂载外接/虚拟屏时跳过熄屏）；使用电池合盖自动开启低功耗，插电合盖保持正常满血；重新开盖或插电瞬间自动恢复。

            【快捷按钮】
            • 定时咖啡因：保持 1/2/4/8 小时，到点自动切回正常模式。
            • 立即熄屏：开盖放桌面时点一下黑屏省电，摸触控板或按任意键即亮。
            • 低电量模式：直接切换当前电源（电池或插电）对应的 macOS 系统低电量模式，与系统设置双向同步。
            • 清理键盘模式：临时屏蔽键盘与顶部功能键，仅保留触控板可用，擦完后用触控板点悬浮条按钮或菜单栏一键恢复（首次使用需授予「辅助功能」权限）。
            • 输入法保护：在密码框或锁屏触发系统强制切到 ABC 且未自动切回时，离开后立即自动恢复原输入法；平时手动切 ABC 绝不干预。
            • 功耗监测：显式开启后在菜单栏以双行小字实时拆解「屏幕 + 屏幕外」功耗（或切为「剩余续航 + 整机功耗」），展开菜单展示实时 / 近 1 分钟 / 近 5 分钟均耗、电池剩余能量与续航/充电时长估算、双色 5 分钟折线图、多子轨硬件占比与 Top 3 活跃应用；关闭后零后台采样。
            • WPS 后台清理：离开前台满 15 分钟自动优雅退出 WPS 并清光 wpscloudsvr / wpsbackend 等后台云进程（默认保护未保存文档不丢稿）；手动 ⌘Q 退出 WPS 时也会自动一并清光残留后台。
            • 远控虚拟屏：默认「远控时自动开启」——在正常模式和咖啡因模式下、无论开盖还是合盖，只要检测到 UU 远程等远控连入，自动挂载 HiDPI 虚拟屏（默认 1440×900 @ 60Hz，可切分辨率与 60/30Hz）并临时下线物理内置屏（省电且防窥）；开盖时本地点击、滚轮或按键（自动过滤远控注入事件；纯按键接管需授予「辅助功能」权限）或掀开盖子，立刻恢复物理屏且本轮远控不再切黑；远控自行断开（缓冲 20 秒）后自动恢复并补发熄屏。也可切换为「合盖始终开启」或「关闭」。

            【安全底线】
            拔电不会中断咖啡因模式；仅在危急过热或电池 ≤ 20% 时才会自动保护休眠。

            【免密设置（只需 1 次）】
            点「设置与保护 → 免密切换权限」升级 6 条最小权限规则，之后全自动免输密码。
            """
        )
    }

    @objc private func openAppUninstaller() {
        appUninstallerWindowManager.show()
    }

    private func setupInvisibleMainMenuIfNeeded() {
        guard NSApp.mainMenu == nil else { return }
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(withTitle: "退出 LidAwake", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }

    private func handleActionError(_ result: Result<Void, PowerEngineError>, title: String) {
        if case .failure(let err) = result {
            if case .cancelled = err { return }
            DispatchQueue.main.async { [weak self] in
                self?.showAlert(title: title, message: err.localizedDescription)
            }
        }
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
    private static let instanceGuard = SingleInstanceGuard()

    static func main() {
        guard instanceGuard.acquire() else {
            exit(0)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let appDelegate = AppDelegate()
        delegate = appDelegate
        app.delegate = appDelegate
        app.run()
    }
}
