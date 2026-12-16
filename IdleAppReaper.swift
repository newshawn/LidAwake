import AppKit
import Darwin
import Foundation

// MARK: - WPS Auto Cleaner Models & Preferences

struct WPSCleanerPreferences: Codable, Equatable {
    static let allowedIdleMinutes: [Int] = [5, 15, 30, 60]

    var isEnabled: Bool = true
    var idleMinutes: Int = 15
    var cleanOnManualQuit: Bool = true
    var protectUnsavedDocuments: Bool = true

    var clampedIdleMinutes: Int {
        if Self.allowedIdleMinutes.contains(idleMinutes) {
            return idleMinutes
        }
        return 15
    }
}

enum WPSCleanerPhase: Equatable {
    case disabled
    case notRunning
    case activeInForeground
    case backgroundCountdown(deadline: Date)
    case waitingManualQuitCleanup
    case waitingGracefulExit
    case skippedUnsaved
}

struct WPSCleanerUIState: Equatable {
    var preferences: WPSCleanerPreferences = WPSCleanerPreferences()
    var phase: WPSCleanerPhase = .notRunning
    var cleanedCount: Int = 0
    var lastCleanedAt: Date? = nil
    var isTimerScheduled: Bool = false

    func statusLine(now: Date = Date()) -> String {
        switch phase {
        case .disabled:
            return "已关闭（不监听、零后台开销）"
        case .notRunning:
            if cleanedCount > 0 {
                return "未运行 · 已自动清理 \(cleanedCount) 次"
            }
            return "未运行（零后台开销）"
        case .activeInForeground:
            return "使用中（前台活跃，不计时）"
        case .backgroundCountdown(let deadline):
            let remainSec = max(0, Int(ceil(deadline.timeIntervalSince(now))))
            let remainMins = max(1, (remainSec + 59) / 60)
            return "后台闲置中 · 约 \(remainMins) 分钟后自动清理"
        case .waitingManualQuitCleanup:
            return "WPS 已退出 · 正在清理残留后台云进程…"
        case .waitingGracefulExit:
            return "正在优雅退出 WPS 并清理后台…"
        case .skippedUnsaved:
            return "⚠️ 检测到未保存文档，已保留 WPS 防丢稿"
        }
    }
}

// MARK: - Precise Path Matcher

enum WPSProcessMatcher {
    static let bundleIdentifier = "com.kingsoft.wpsoffice.mac"
    static let fallbackBundlePath = "/Applications/wpsoffice.app"

    /// Ensures the prefix always ends with `/` so `/Applications/wpsoffice.app/` never
    /// accidentally matches `/Applications/wpsoffice2.app/...`.
    static func normalizedPrefixes(bundlePath: String?) -> [String] {
        var prefixes: [String] = []
        func add(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let clean = trimmed.hasSuffix("/") ? trimmed : (trimmed + "/")
            if !prefixes.contains(clean) {
                prefixes.append(clean)
            }
            let resolved = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().path
            if !resolved.isEmpty {
                let resolvedClean = resolved.hasSuffix("/") ? resolved : (resolved + "/")
                if !prefixes.contains(resolvedClean) {
                    prefixes.append(resolvedClean)
                }
            }
        }
        if let bundlePath, !bundlePath.isEmpty {
            add(bundlePath)
        }
        add(fallbackBundlePath)
        return prefixes
    }

    static func matches(
        executablePath: String,
        processUID: uid_t,
        currentUID: uid_t,
        pid: Int32,
        selfPID: Int32,
        allowedPrefixes: [String]
    ) -> Bool {
        guard pid > 0, pid != selfPID, processUID == currentUID else { return false }
        guard !executablePath.isEmpty else { return false }
        for prefix in allowedPrefixes where executablePath.hasPrefix(prefix) {
            return true
        }
        return false
    }
}

// MARK: - Process Backend Protocol & Live Implementation

struct ManagedProcessInfo: Equatable {
    var pid: Int32
    var executablePath: String
    var uid: uid_t
}

protocol WPSProcessBackend: AnyObject {
    var currentUID: uid_t { get }
    var selfPID: Int32 { get }
    func resolvedBundlePath() -> String?
    func isAppInstalled() -> Bool
    func isMainAppRunning() -> Bool
    func isMainAppActive() -> Bool
    func requestMainAppGracefulTerminate() -> Bool
    func listOwnedProcessesMatching(prefixes: [String]) -> [ManagedProcessInfo]
    func sendSignal(_ signal: Int32, to pid: Int32) -> Bool
}

extension WPSProcessBackend {
    func isAppInstalled() -> Bool {
        resolvedBundlePath() != nil
    }
}

final class LiveWPSProcessBackend: WPSProcessBackend {
    var currentUID: uid_t { getuid() }
    var selfPID: Int32 { getpid() }

    private func runOnMainSync<T>(_ block: () -> T) -> T {
        if Thread.isMainThread {
            return block()
        }
        return DispatchQueue.main.sync(execute: block)
    }

    func resolvedBundlePath() -> String? {
        runOnMainSync {
            if let running = NSRunningApplication.runningApplications(
                withBundleIdentifier: WPSProcessMatcher.bundleIdentifier
            ).first, let url = running.bundleURL {
                return url.path
            }
            if let url = NSWorkspace.shared.urlForApplication(
                withBundleIdentifier: WPSProcessMatcher.bundleIdentifier
            ) {
                return url.path
            }
            return nil
        }
    }

    func isAppInstalled() -> Bool {
        runOnMainSync {
            NSWorkspace.shared.urlForApplication(
                withBundleIdentifier: WPSProcessMatcher.bundleIdentifier
            ) != nil
        }
    }

    func isMainAppRunning() -> Bool {
        runOnMainSync {
            !NSRunningApplication.runningApplications(
                withBundleIdentifier: WPSProcessMatcher.bundleIdentifier
            ).filter { !$0.isTerminated }.isEmpty
        }
    }

    func isMainAppActive() -> Bool {
        runOnMainSync {
            if let front = NSWorkspace.shared.frontmostApplication,
               front.bundleIdentifier == WPSProcessMatcher.bundleIdentifier {
                return true
            }
            return NSRunningApplication.runningApplications(
                withBundleIdentifier: WPSProcessMatcher.bundleIdentifier
            ).contains { $0.isActive && !$0.isTerminated }
        }
    }

    func requestMainAppGracefulTerminate() -> Bool {
        runOnMainSync {
            let apps = NSRunningApplication.runningApplications(
                withBundleIdentifier: WPSProcessMatcher.bundleIdentifier
            ).filter { !$0.isTerminated }
            guard !apps.isEmpty else { return false }
            var requested = false
            for app in apps {
                if app.terminate() {
                    requested = true
                }
            }
            return requested
        }
    }

    func listOwnedProcessesMatching(prefixes: [String]) -> [ManagedProcessInfo] {
        let pids = SystemProcessLister.listAllPIDs()
        guard !pids.isEmpty else { return [] }

        let myUID = currentUID
        let myPID = selfPID
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        var matched: [ManagedProcessInfo] = []

        for pid in pids {
            if pid <= 0 || pid == myPID { continue }

            var bsdInfo = proc_bsdinfo()
            let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, infoSize)
            guard got == infoSize, bsdInfo.pbi_uid == myUID else { continue }

            pathBuf[0] = 0
            let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
            guard pathLen > 0 else { continue }
            let path = String(cString: pathBuf)

            if WPSProcessMatcher.matches(
                executablePath: path,
                processUID: bsdInfo.pbi_uid,
                currentUID: myUID,
                pid: pid,
                selfPID: myPID,
                allowedPrefixes: prefixes
            ) {
                matched.append(ManagedProcessInfo(pid: pid, executablePath: path, uid: bsdInfo.pbi_uid))
            }
        }
        return matched
    }

    func sendSignal(_ signal: Int32, to pid: Int32) -> Bool {
        guard pid > 0, pid != selfPID else { return false }
        return Darwin.kill(pid, signal) == 0
    }
}

// MARK: - Persistence Store

protocol WPSCleanerPreferencesStore {
    func load() -> WPSCleanerPreferences?
    func save(_ prefs: WPSCleanerPreferences)
}

final class UserDefaultsWPSCleanerStore: WPSCleanerPreferencesStore {
    private let defaults: UserDefaults
    private let key = "lidawake.wpsCleaner.preferences.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> WPSCleanerPreferences? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(WPSCleanerPreferences.self, from: data)
    }

    func save(_ prefs: WPSCleanerPreferences) {
        if let data = try? JSONEncoder().encode(prefs) {
            defaults.set(data, forKey: key)
        }
    }
}

// MARK: - Event-Driven WPS Auto Cleaner Controller

final class WPSAutoCleanerController {
    private let queue = DispatchQueue(label: "com.local.lidawake.wpscleaner", qos: .utility)
    private let backend: WPSProcessBackend
    private let store: WPSCleanerPreferencesStore
    private let nowDate: () -> Date
    private let scheduleTimers: Bool
    private let deliverOnMainQueue: Bool
    private let gracefulWaitSeconds: TimeInterval
    private let manualQuitDelaySeconds: TimeInterval
    private let killFollowUpSeconds: TimeInterval

    // Strictly accessed on `queue`:
    private var preferences: WPSCleanerPreferences
    private var phase: WPSCleanerPhase = .notRunning
    private var backgroundSince: Date?
    private var cleanedCount = 0
    private var lastCleanedAt: Date?

    private var idleDeadlineTimer: DispatchSourceTimer?
    private var pendingCleanupWork: DispatchWorkItem?
    private var pendingForceKillWork: DispatchWorkItem?
    private var generation: UInt64 = 0

    // Synchronous test hooks (used only when scheduleTimers == false)
    private var scheduledDeadlineForTesting: Date?
    private var pendingStepActionForTesting: (() -> Void)?
    private var pendingForceKillActionForTesting: (() -> Void)?

    private let stateLock = NSLock()
    private var _isStopped = false
    private var cachedState: WPSCleanerUIState

    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isStopped
    }

    var onStateChanged: ((WPSCleanerUIState) -> Void)?

    init(
        backend: WPSProcessBackend = LiveWPSProcessBackend(),
        store: WPSCleanerPreferencesStore = UserDefaultsWPSCleanerStore(),
        nowDate: @escaping () -> Date = { Date() },
        scheduleTimers: Bool = true,
        deliverOnMainQueue: Bool = true,
        gracefulWaitSeconds: TimeInterval = 5.0,
        manualQuitDelaySeconds: TimeInterval = 2.0,
        killFollowUpSeconds: TimeInterval = 2.0
    ) {
        self.backend = backend
        self.store = store
        self.nowDate = nowDate
        self.scheduleTimers = scheduleTimers
        self.deliverOnMainQueue = deliverOnMainQueue
        self.gracefulWaitSeconds = gracefulWaitSeconds
        self.manualQuitDelaySeconds = manualQuitDelaySeconds
        self.killFollowUpSeconds = killFollowUpSeconds

        var loaded = store.load() ?? WPSCleanerPreferences()
        loaded.idleMinutes = loaded.clampedIdleMinutes
        self.preferences = loaded
        self.cachedState = WPSCleanerUIState(
            preferences: loaded,
            phase: loaded.isEnabled ? .notRunning : .disabled
        )
    }

    deinit {
        stateLock.lock()
        _isStopped = true
        stateLock.unlock()
        idleDeadlineTimer?.cancel()
        idleDeadlineTimer = nil
        pendingCleanupWork?.cancel()
        pendingCleanupWork = nil
        pendingForceKillWork?.cancel()
        pendingForceKillWork = nil
    }

    var state: WPSCleanerUIState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedState
    }

    func start() {
        queue.async { [weak self] in
            self?.reconcileInitialStateOnQueue()
        }
    }

    func stop() {
        stateLock.lock()
        _isStopped = true
        stateLock.unlock()

        // Avoid blocking main thread on queue.sync while LiveWPSProcessBackend may be
        // hopping to DispatchQueue.main.sync from `queue` (prevents ABBA shutdown deadlock).
        if Thread.isMainThread {
            queue.async { [weak self] in
                guard let self else { return }
                self.cancelAllPendingWorkOnQueue()
                self.emitStateOnQueue(notify: false)
            }
        } else {
            queue.sync {
                self.cancelAllPendingWorkOnQueue()
                self.emitStateOnQueue(notify: false)
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            self?.setEnabledOnQueue(enabled)
        }
    }

    func setIdleMinutes(_ minutes: Int) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            let clamped = WPSCleanerPreferences.allowedIdleMinutes.contains(minutes) ? minutes : 15
            guard self.preferences.idleMinutes != clamped else { return }
            self.preferences.idleMinutes = clamped
            self.store.save(self.preferences)
            if self.preferences.isEnabled, let since = self.backgroundSince, self.backend.isMainAppRunning(), !self.backend.isMainAppActive() {
                self.armIdleTimerOnQueue(since: since)
            } else {
                self.emitStateOnQueue()
            }
        }
    }

    func setCleanOnManualQuit(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            guard self.preferences.cleanOnManualQuit != enabled else { return }
            self.preferences.cleanOnManualQuit = enabled
            self.store.save(self.preferences)
            self.emitStateOnQueue()
        }
    }

    func setProtectUnsavedDocuments(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            guard self.preferences.protectUnsavedDocuments != enabled else { return }
            self.preferences.protectUnsavedDocuments = enabled
            self.store.save(self.preferences)
            self.emitStateOnQueue()
        }
    }

    /// Manually triggered from menu: runs the exact same safe cleanup immediately.
    func cleanNow() {
        queue.async { [weak self] in
            self?.cleanNowOnQueue()
        }
    }

    func handleApplicationActivated(bundleIdentifier: String?) {
        queue.async { [weak self] in
            self?.handleApplicationActivatedOnQueue(bundleIdentifier: bundleIdentifier)
        }
    }

    func handleApplicationLaunched(bundleIdentifier: String?) {
        queue.async { [weak self] in
            self?.handleApplicationLaunchedOnQueue(bundleIdentifier: bundleIdentifier)
        }
    }

    func handleApplicationTerminated(bundleIdentifier: String?) {
        queue.async { [weak self] in
            self?.handleApplicationTerminatedOnQueue(bundleIdentifier: bundleIdentifier)
        }
    }

    func handleSystemDidWake() {
        queue.async { [weak self] in
            self?.handleSystemDidWakeOnQueue()
        }
    }

    // MARK: - Synchronous Testing Helpers

    func performSyncForTesting(_ block: (WPSAutoCleanerController) -> Void) {
        queue.sync { block(self) }
    }

    func reconcileInitialStateSyncForTesting() { reconcileInitialStateOnQueue() }
    func setEnabledSyncForTesting(_ enabled: Bool) { setEnabledOnQueue(enabled) }
    func setProtectUnsavedSyncForTesting(_ enabled: Bool) {
        preferences.protectUnsavedDocuments = enabled
        store.save(preferences)
        emitStateOnQueue()
    }
    func handleActivatedSyncForTesting(_ bundleID: String?) { handleApplicationActivatedOnQueue(bundleIdentifier: bundleID) }
    func handleLaunchedSyncForTesting(_ bundleID: String?) { handleApplicationLaunchedOnQueue(bundleIdentifier: bundleID) }
    func handleTerminatedSyncForTesting(_ bundleID: String?) { handleApplicationTerminatedOnQueue(bundleIdentifier: bundleID) }
    func handleWakeSyncForTesting() { handleSystemDidWakeOnQueue() }
    func cleanNowSyncForTesting() { cleanNowOnQueue() }

    func fireIdleDeadlineIfDueForTesting() {
        guard let deadline = scheduledDeadlineForTesting, nowDate() >= deadline else { return }
        scheduledDeadlineForTesting = nil
        triggerIdleExpirationOnQueue()
    }

    func runPendingStepForTesting() {
        if let step = pendingStepActionForTesting {
            pendingStepActionForTesting = nil
            step()
        }
    }

    func runPendingForceKillForTesting() {
        if let step = pendingForceKillActionForTesting {
            pendingForceKillActionForTesting = nil
            step()
        }
    }

    // MARK: - Core State Machine (Strictly on `queue`)

    private func reconcileInitialStateOnQueue() {
        guard !isStopped else { return }
        cancelAllPendingWorkOnQueue()
        guard preferences.isEnabled else {
            phase = .disabled
            backgroundSince = nil
            emitStateOnQueue()
            return
        }

        if backend.isMainAppRunning() {
            if backend.isMainAppActive() {
                backgroundSince = nil
                phase = .activeInForeground
                emitStateOnQueue()
            } else {
                let now = nowDate()
                backgroundSince = now
                armIdleTimerOnQueue(since: now)
            }
        } else if !backend.isAppInstalled() {
            // Skip cold-launch full-PID scan completely when WPS is not installed.
            backgroundSince = nil
            phase = .notRunning
            emitStateOnQueue()
        } else {
            // Check once on startup if orphan WPS background daemons were left running
            let prefixes = currentPrefixesOnQueue()
            let orphans = backend.listOwnedProcessesMatching(prefixes: prefixes)
            if !orphans.isEmpty && preferences.cleanOnManualQuit {
                scheduleManualQuitOrphanCleanupOnQueue()
            } else {
                backgroundSince = nil
                phase = .notRunning
                emitStateOnQueue()
            }
        }
    }

    private func setEnabledOnQueue(_ enabled: Bool) {
        guard !isStopped else { return }
        guard preferences.isEnabled != enabled else {
            emitStateOnQueue()
            return
        }
        preferences.isEnabled = enabled
        store.save(preferences)

        if enabled {
            reconcileInitialStateOnQueue()
        } else {
            cancelAllPendingWorkOnQueue()
            backgroundSince = nil
            phase = .disabled
            emitStateOnQueue()
        }
    }

    private func handleApplicationLaunchedOnQueue(bundleIdentifier: String?) {
        guard !isStopped, preferences.isEnabled else { return }
        guard bundleIdentifier == WPSProcessMatcher.bundleIdentifier else { return }
        // User intentionally launched WPS: abort any pending manual-quit cleanup immediately
        cancelAllPendingWorkOnQueue()
        if backend.isMainAppActive() {
            backgroundSince = nil
            phase = .activeInForeground
            emitStateOnQueue()
        } else {
            let now = nowDate()
            backgroundSince = now
            armIdleTimerOnQueue(since: now)
        }
    }

    private func handleApplicationActivatedOnQueue(bundleIdentifier: String?) {
        guard !isStopped, preferences.isEnabled else { return }

        if bundleIdentifier == WPSProcessMatcher.bundleIdentifier {
            // WPS returned to foreground: cancel idle countdown & any in-flight graceful cleanup!
            cancelAllPendingWorkOnQueue()
            backgroundSince = nil
            phase = .activeInForeground
            emitStateOnQueue()
            return
        }

        // Short-circuit when WPS is not running or disabled (launch events handle .notRunning transitions).
        if phase == .notRunning || phase == .disabled {
            return
        }

        // Another app became frontmost: if WPS main app is running in background, start countdown if not already running
        guard backend.isMainAppRunning() else {
            if case .activeInForeground = phase {
                phase = .notRunning
                emitStateOnQueue()
            }
            return
        }

        switch phase {
        case .backgroundCountdown, .waitingGracefulExit, .skippedUnsaved:
            // Preserve existing countdown / skipped state without extending deadline on unrelated app switches
            return
        case .disabled, .notRunning, .activeInForeground, .waitingManualQuitCleanup:
            let now = nowDate()
            backgroundSince = now
            armIdleTimerOnQueue(since: now)
        }
    }

    private func handleApplicationTerminatedOnQueue(bundleIdentifier: String?) {
        guard !isStopped, preferences.isEnabled else { return }
        guard bundleIdentifier == WPSProcessMatcher.bundleIdentifier else { return }

        // If another WPS instance is still alive, ignore
        guard !backend.isMainAppRunning() else { return }

        let wasAutoGraceful = (phase == .waitingGracefulExit)
        cancelAllPendingWorkOnQueue()
        backgroundSince = nil

        if wasAutoGraceful || preferences.cleanOnManualQuit {
            scheduleManualQuitOrphanCleanupOnQueue()
        } else {
            phase = .notRunning
            emitStateOnQueue()
        }
    }

    private func handleSystemDidWakeOnQueue() {
        guard !isStopped, preferences.isEnabled else { return }
        guard backend.isMainAppRunning() else {
            if case .backgroundCountdown = phase {
                cancelAllPendingWorkOnQueue()
                backgroundSince = nil
                phase = .notRunning
                emitStateOnQueue()
            }
            return
        }
        guard !backend.isMainAppActive() else {
            cancelAllPendingWorkOnQueue()
            backgroundSince = nil
            phase = .activeInForeground
            emitStateOnQueue()
            return
        }
        if let since = backgroundSince {
            let targetDeadline = since.addingTimeInterval(TimeInterval(preferences.clampedIdleMinutes * 60))
            if nowDate() >= targetDeadline {
                triggerIdleExpirationOnQueue()
            } else {
                armIdleTimerOnQueue(since: since)
            }
        }
    }

    private func cleanNowOnQueue() {
        guard !isStopped else { return }
        cancelAllPendingWorkOnQueue()

        if backend.isMainAppRunning() {
            beginMainAndBackgroundCleanupOnQueue(allowEvenIfActive: true)
        } else {
            terminateMatchedBackgroundProcessesOnQueue(countAsCleanupEvent: true)
            backgroundSince = nil
            phase = preferences.isEnabled ? .notRunning : .disabled
            emitStateOnQueue()
        }
    }

    private func armIdleTimerOnQueue(since: Date) {
        cancelIdleTimerOnlyOnQueue()
        let deadline = since.addingTimeInterval(TimeInterval(preferences.clampedIdleMinutes * 60))
        let remaining = deadline.timeIntervalSince(nowDate())
        if remaining <= 0 {
            triggerIdleExpirationOnQueue()
            return
        }

        phase = .backgroundCountdown(deadline: deadline)
        scheduledDeadlineForTesting = deadline

        if scheduleTimers {
            let currentGen = generation
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + remaining, repeating: .never, leeway: .seconds(5))
            timer.setEventHandler { [weak self] in
                guard let self, !self.isStopped, self.generation == currentGen else { return }
                self.idleDeadlineTimer?.cancel()
                self.idleDeadlineTimer = nil
                self.scheduledDeadlineForTesting = nil
                self.triggerIdleExpirationOnQueue()
            }
            timer.resume()
            idleDeadlineTimer = timer
        }
        emitStateOnQueue()
    }

    private func triggerIdleExpirationOnQueue() {
        guard !isStopped, preferences.isEnabled else { return }
        cancelIdleTimerOnlyOnQueue()

        guard backend.isMainAppRunning() else {
            backgroundSince = nil
            if preferences.cleanOnManualQuit {
                terminateMatchedBackgroundProcessesOnQueue(countAsCleanupEvent: false)
            }
            phase = .notRunning
            emitStateOnQueue()
            return
        }

        // Guard against race where user just activated WPS
        if backend.isMainAppActive() {
            backgroundSince = nil
            phase = .activeInForeground
            emitStateOnQueue()
            return
        }

        beginMainAndBackgroundCleanupOnQueue(allowEvenIfActive: false)
    }

    private func beginMainAndBackgroundCleanupOnQueue(allowEvenIfActive: Bool) {
        generation &+= 1
        let expectedGen = generation
        phase = .waitingGracefulExit
        _ = backend.requestMainAppGracefulTerminate()

        let verifyBlock: () -> Void = { [weak self] in
            guard let self, !self.isStopped, self.generation == expectedGen else { return }

            // If user brought WPS back to foreground during graceful wait (for auto-clean), abort safely
            if !allowEvenIfActive && self.backend.isMainAppActive() {
                self.backgroundSince = nil
                self.phase = .activeInForeground
                self.emitStateOnQueue()
                return
            }

            if self.backend.isMainAppRunning() && self.preferences.protectUnsavedDocuments {
                // Main app declined terminate() -> likely unsaved document prompt; do NOT SIGKILL
                self.phase = .skippedUnsaved
                self.emitStateOnQueue()
                return
            }

            // Main app exited cleanly (or user opted into force termination) -> sweep matching processes
            self.terminateMatchedBackgroundProcessesOnQueue(countAsCleanupEvent: true)
            self.backgroundSince = nil
            self.phase = self.preferences.isEnabled ? .notRunning : .disabled
            self.emitStateOnQueue()
        }

        scheduleDelayedStepOnQueue(after: gracefulWaitSeconds, action: verifyBlock)
        emitStateOnQueue()
    }

    private func scheduleManualQuitOrphanCleanupOnQueue() {
        generation &+= 1
        let expectedGen = generation
        phase = .waitingManualQuitCleanup

        let cleanBlock: () -> Void = { [weak self] in
            guard let self, !self.isStopped, self.generation == expectedGen else { return }
            // Abort if user relaunched WPS during the 2s grace period
            if self.backend.isMainAppRunning() {
                if self.backend.isMainAppActive() {
                    self.backgroundSince = nil
                    self.phase = .activeInForeground
                    self.emitStateOnQueue()
                } else {
                    let now = self.nowDate()
                    self.backgroundSince = now
                    self.armIdleTimerOnQueue(since: now)
                }
                return
            }
            self.terminateMatchedBackgroundProcessesOnQueue(countAsCleanupEvent: true)
            self.backgroundSince = nil
            self.phase = self.preferences.isEnabled ? .notRunning : .disabled
            self.emitStateOnQueue()
        }

        scheduleDelayedStepOnQueue(after: manualQuitDelaySeconds, action: cleanBlock)
        emitStateOnQueue()
    }

    private func terminateMatchedBackgroundProcessesOnQueue(countAsCleanupEvent: Bool) {
        let prefixes = currentPrefixesOnQueue()
        let victims = backend.listOwnedProcessesMatching(prefixes: prefixes)
        if victims.isEmpty {
            return
        }

        var signaledPIDs: [Int32] = []
        for proc in victims {
            if backend.sendSignal(SIGTERM, to: proc.pid) {
                signaledPIDs.append(proc.pid)
            }
        }

        if countAsCleanupEvent {
            cleanedCount += 1
            lastCleanedAt = nowDate()
        }

        guard !signaledPIDs.isEmpty else { return }
        let expectedGen = generation
        let victimSet = Set(signaledPIDs)
        let followUpBlock: () -> Void = { [weak self] in
            guard let self, !self.isStopped, self.generation == expectedGen else { return }
            // Re-list by exact path prefix so we NEVER SIGKILL a recycled PID belonging to another app
            let stillAlive = self.backend.listOwnedProcessesMatching(prefixes: prefixes)
            for proc in stillAlive where victimSet.contains(proc.pid) {
                _ = self.backend.sendSignal(SIGKILL, to: proc.pid)
            }
        }

        if scheduleTimers {
            pendingForceKillWork?.cancel()
            let item = DispatchWorkItem(block: followUpBlock)
            pendingForceKillWork = item
            queue.asyncAfter(deadline: .now() + killFollowUpSeconds, execute: item)
        } else {
            pendingForceKillActionForTesting = followUpBlock
        }
    }

    private func scheduleDelayedStepOnQueue(after delay: TimeInterval, action: @escaping () -> Void) {
        pendingCleanupWork?.cancel()
        pendingCleanupWork = nil
        pendingStepActionForTesting = nil

        if scheduleTimers {
            let item = DispatchWorkItem(block: action)
            pendingCleanupWork = item
            queue.asyncAfter(deadline: .now() + delay, execute: item)
        } else {
            pendingStepActionForTesting = action
        }
    }

    private func currentPrefixesOnQueue() -> [String] {
        WPSProcessMatcher.normalizedPrefixes(bundlePath: backend.resolvedBundlePath())
    }

    private func cancelIdleTimerOnlyOnQueue() {
        idleDeadlineTimer?.cancel()
        idleDeadlineTimer = nil
        scheduledDeadlineForTesting = nil
    }

    private func cancelAllPendingWorkOnQueue() {
        generation &+= 1
        cancelIdleTimerOnlyOnQueue()
        pendingCleanupWork?.cancel()
        pendingCleanupWork = nil
        pendingForceKillWork?.cancel()
        pendingForceKillWork = nil
        pendingStepActionForTesting = nil
        pendingForceKillActionForTesting = nil
    }

    private func emitStateOnQueue(notify: Bool = true) {
        let hasTimer = (idleDeadlineTimer != nil)
            || (scheduledDeadlineForTesting != nil)
            || (pendingCleanupWork != nil)
            || (pendingStepActionForTesting != nil)
        let next = WPSCleanerUIState(
            preferences: preferences,
            phase: phase,
            cleanedCount: cleanedCount,
            lastCleanedAt: lastCleanedAt,
            isTimerScheduled: hasTimer
        )
        stateLock.lock()
        cachedState = next
        stateLock.unlock()

        guard notify, let callback = onStateChanged else { return }
        if deliverOnMainQueue {
            DispatchQueue.main.async {
                callback(next)
            }
        } else {
            callback(next)
        }
    }
}
