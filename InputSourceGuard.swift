import AppKit
import Carbon.HIToolbox
import Foundation
import IOKit

// MARK: - Input Source Model & UI State

struct InputSourceInfo: Equatable {
    let id: String
    let localizedName: String
    let isASCIICapable: Bool
}

struct InputSourceGuardUIState: Equatable {
    var isEnabled: Bool = true
    var currentSource: InputSourceInfo?
    var lastNonASCIISource: InputSourceInfo?
    var secureInputActive: Bool = false
    var secureInputOwnerName: String?
    var secureInputOwnerPID: Int32?
    var pendingRestoreSource: InputSourceInfo?
    var restoreCount: Int = 0
}

// MARK: - Protocols (Testable Boundary)

protocol InputSourceGuardStore: AnyObject {
    func loadEnabled() -> Bool
    func saveEnabled(_ enabled: Bool)
    func loadLastNonASCIISourceID() -> String?
    func saveLastNonASCIISourceID(_ id: String?)
}

final class UserDefaultsInputSourceGuardStore: InputSourceGuardStore {
    static let enabledKey = "com.local.lidawake.inputSourceGuard.enabled"
    static let lastNonASCIIIDKey = "com.local.lidawake.inputSourceGuard.lastNonASCIISourceID"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func loadEnabled() -> Bool {
        if defaults.object(forKey: Self.enabledKey) == nil {
            return true
        }
        return defaults.bool(forKey: Self.enabledKey)
    }

    func saveEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.enabledKey)
    }

    func loadLastNonASCIISourceID() -> String? {
        defaults.string(forKey: Self.lastNonASCIIIDKey)
    }

    func saveLastNonASCIISourceID(_ id: String?) {
        if let id, !id.isEmpty {
            defaults.set(id, forKey: Self.lastNonASCIIIDKey)
        } else {
            defaults.removeObject(forKey: Self.lastNonASCIIIDKey)
        }
    }
}

protocol InputSourceGuardBackend: AnyObject {
    var onInputSourceChanged: (() -> Void)? { get set }
    var onWorkspaceContextChanged: (() -> Void)? { get set }
    var onSessionWillResign: (() -> Void)? { get set }
    var onSessionDidBecomeActive: (() -> Void)? { get set }

    func currentInputSource() -> InputSourceInfo?
    func inputSourceInfo(forID id: String) -> InputSourceInfo?
    func isSecureEventInputEnabled() -> Bool
    func secureInputOwner() -> (pid: Int32, name: String?)?
    @discardableResult
    func selectInputSource(id: String) -> Bool
    func uptime() -> TimeInterval

    func startObserving()
    func stopObserving()
}

// MARK: - Live Carbon TIS + IOKit Backend (Main Thread Only)

final class LiveInputSourceGuardBackend: InputSourceGuardBackend {
    var onInputSourceChanged: (() -> Void)?
    var onWorkspaceContextChanged: (() -> Void)?
    var onSessionWillResign: (() -> Void)?
    var onSessionDidBecomeActive: (() -> Void)?

    private var distributedObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []

    deinit {
        stopObserving()
    }

    func currentInputSource() -> InputSourceInfo? {
        guard let unmanaged = TISCopyCurrentKeyboardInputSource() else {
            return nil
        }
        return makeInfo(from: unmanaged.takeRetainedValue())
    }

    func inputSourceInfo(forID id: String) -> InputSourceInfo? {
        guard let source = findSelectableSource(id: id) else {
            return nil
        }
        return makeInfo(from: source)
    }

    func isSecureEventInputEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }

    func secureInputOwner() -> (pid: Int32, name: String?)? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }

        guard let prop = IORegistryEntryCreateCFProperty(
            root,
            "IOConsoleUsers" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? [[String: Any]] else {
            return nil
        }

        for user in prop {
            if let pidNum = user["kCGSSessionSecureInputPID"] as? NSNumber {
                let pid = pidNum.int32Value
                if pid > 0 {
                    let appName = NSRunningApplication(processIdentifier: pid)?.localizedName
                    return (pid: pid, name: appName)
                }
            }
        }
        return nil
    }

    @discardableResult
    func selectInputSource(id: String) -> Bool {
        guard let source = findSelectableSource(id: id) else {
            return false
        }
        return TISSelectInputSource(source) == noErr
    }

    func uptime() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    func startObserving() {
        if distributedObservers.isEmpty {
            let dnc = DistributedNotificationCenter.default()
            let inputSourceName = NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
            distributedObservers.append(
                dnc.addObserver(
                    forName: inputSourceName,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    self?.onInputSourceChanged?()
                }
            )
            distributedObservers.append(
                dnc.addObserver(
                    forName: NSNotification.Name("com.apple.screenIsLocked"),
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    self?.onSessionWillResign?()
                }
            )
            distributedObservers.append(
                dnc.addObserver(
                    forName: NSNotification.Name("com.apple.screenIsUnlocked"),
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    self?.onSessionDidBecomeActive?()
                }
            )
        }

        if workspaceObservers.isEmpty {
            let nc = NSWorkspace.shared.notificationCenter
            workspaceObservers.append(
                nc.addObserver(
                    forName: NSWorkspace.didActivateApplicationNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    self?.onWorkspaceContextChanged?()
                }
            )

            for resignName in [
                NSWorkspace.sessionDidResignActiveNotification,
                NSWorkspace.willSleepNotification
            ] {
                workspaceObservers.append(
                    nc.addObserver(
                        forName: resignName,
                        object: nil,
                        queue: .main
                    ) { [weak self] _ in
                        self?.onSessionWillResign?()
                    }
                )
            }

            for activeName in [
                NSWorkspace.sessionDidBecomeActiveNotification,
                NSWorkspace.didWakeNotification
            ] {
                workspaceObservers.append(
                    nc.addObserver(
                        forName: activeName,
                        object: nil,
                        queue: .main
                    ) { [weak self] _ in
                        self?.onSessionDidBecomeActive?()
                    }
                )
            }
        }
    }

    func stopObserving() {
        let dnc = DistributedNotificationCenter.default()
        for token in distributedObservers {
            dnc.removeObserver(token)
        }
        distributedObservers.removeAll()
        let nc = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            nc.removeObserver(token)
        }
        workspaceObservers.removeAll()
    }

    private func findSelectableSource(id: String) -> TISInputSource? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let unmanaged = TISCreateInputSourceList(filter, false),
              let list = unmanaged.takeRetainedValue() as? [TISInputSource] else {
            return nil
        }
        // Filter out non-selectable IME container entries (e.g. WeType parent bundle entry)
        return list.first { src in
            boolProperty(src, kTISPropertyInputSourceIsSelectCapable)
                && boolProperty(src, kTISPropertyInputSourceIsEnabled)
        }
    }

    private func makeInfo(from source: TISInputSource) -> InputSourceInfo? {
        guard let id = stringProperty(source, kTISPropertyInputSourceID) else {
            return nil
        }
        let localizedName = stringProperty(source, kTISPropertyLocalizedName) ?? id
        let isASCII = boolProperty(source, kTISPropertyInputSourceIsASCIICapable)
        return InputSourceInfo(id: id, localizedName: localizedName, isASCIICapable: isASCII)
    }

    private func stringProperty(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    private func boolProperty(_ source: TISInputSource, _ key: CFString) -> Bool {
        guard let raw = TISGetInputSourceProperty(source, key) else { return false }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue())
    }
}

// MARK: - Input Source Guard Controller (Main Thread Only)

/// Restores a non-ASCII input source (such as WeType) when macOS forces a fallback to ABC
/// during Secure Event Input (password fields) or lock/sleep sessions and fails to switch back.
/// Never interferes with deliberate manual switches to ABC.
final class InputSourceGuardController {
    /// Window after a non-ASCII -> ASCII transition during which an observed Secure Input lock
    /// is attributed to that transition (handles event-ordering race where ABC switches slightly
    /// before IsSecureEventInputEnabled flips true).
    static let secureInputCorrelationWindow: TimeInterval = 1.5
    static let pollInterval: TimeInterval = 0.25
    static let sustainedSecureInputBackoffDelay: TimeInterval = 5.0
    static let sustainedPollInterval: TimeInterval = 1.5
    static let restoreRetryDelays: [TimeInterval] = [0.15, 0.35, 0.60]

    private let backend: InputSourceGuardBackend
    private let store: InputSourceGuardStore
    private let scheduleTimers: Bool

    private var isStarted = false
    private var isSessionInactive = false
    private var previousObservedSource: InputSourceInfo?
    private var recentNonASCIIBeforeSwitch: (source: InputSourceInfo, switchedAt: TimeInterval)?
    private var pendingRestoreSource: InputSourceInfo?
    private var pendingFromSessionResign = false
    private var secureInputWasActive = false
    private var secureInputStartedUptime: TimeInterval?
    private var cachedSecureInputOwner: (pid: Int32, name: String?)?
    private var isPerformingInternalRestore = false

    private var activeRestoreTarget: InputSourceInfo?
    private var activeRestoreCountedSuccess = false

    private var probeDeadlineUptime: TimeInterval?
    private var pollTimer: Timer?
    private var currentPollInterval: TimeInterval?
    private var retryWorkItems: [DispatchWorkItem] = []

    private(set) var state = InputSourceGuardUIState()
    var onStateChanged: ((InputSourceGuardUIState) -> Void)?

    var isPollingActiveForTesting: Bool { pollTimer != nil }
    var currentPollIntervalForTesting: TimeInterval? { currentPollInterval }

    init(
        backend: InputSourceGuardBackend = LiveInputSourceGuardBackend(),
        store: InputSourceGuardStore = UserDefaultsInputSourceGuardStore(),
        scheduleTimers: Bool = true
    ) {
        self.backend = backend
        self.store = store
        self.scheduleTimers = scheduleTimers

        let enabled = store.loadEnabled()
        let savedNonASCII = enabled
            ? store.loadLastNonASCIISourceID().flatMap { backend.inputSourceInfo(forID: $0) }
            : nil
        self.state = InputSourceGuardUIState(
            isEnabled: enabled,
            lastNonASCIISource: (savedNonASCII?.isASCIICapable == false) ? savedNonASCII : nil
        )

        self.backend.onInputSourceChanged = { [weak self] in
            self?.handleInputSourceChanged()
        }
        self.backend.onWorkspaceContextChanged = { [weak self] in
            self?.handleWorkspaceContextChanged()
        }
        self.backend.onSessionWillResign = { [weak self] in
            self?.handleSessionWillResign()
        }
        self.backend.onSessionDidBecomeActive = { [weak self] in
            self?.handleSessionDidBecomeActive()
        }
    }

    deinit {
        stop()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        if state.isEnabled {
            activateObservation()
        } else {
            syncSnapshotState(
                current: backend.currentInputSource(),
                secureActive: backend.isSecureEventInputEnabled(),
                includeOwner: false,
                emitIfChanged: true
            )
        }
    }

    func stop() {
        isStarted = false
        deactivateObservation(clearState: false)
    }

    func setEnabled(_ enabled: Bool) {
        guard state.isEnabled != enabled else { return }
        store.saveEnabled(enabled)
        state.isEnabled = enabled

        if enabled {
            if state.lastNonASCIISource == nil,
               let saved = store.loadLastNonASCIISourceID().flatMap({ backend.inputSourceInfo(forID: $0) }),
               !saved.isASCIICapable {
                state.lastNonASCIISource = saved
            }
            if isStarted {
                activateObservation()
            } else {
                emitStateChanged()
            }
        } else {
            deactivateObservation(clearState: true)
            syncSnapshotState(
                current: backend.currentInputSource(),
                secureActive: backend.isSecureEventInputEnabled(),
                includeOwner: false,
                emitIfChanged: false
            )
            emitStateChanged()
        }
    }

    /// Manually restore the last seen non-ASCII input source (e.g. menu fallback action).
    @discardableResult
    func restoreLastNonASCIIManually() -> Bool {
        guard let target = state.lastNonASCIISource,
              !target.isASCIICapable,
              !backend.isSecureEventInputEnabled(),
              backend.inputSourceInfo(forID: target.id) != nil else {
            return false
        }
        let ok = performSelect(id: target.id)
        if ok {
            pendingRestoreSource = nil
            pendingFromSessionResign = false
            cancelPendingRestoreRetries()
            recentNonASCIIBeforeSwitch = nil
            updatePollingLifecycle()
        }
        syncSnapshotState(
            current: previousObservedSource,
            secureActive: false,
            includeOwner: false,
            emitIfChanged: true
        )
        return ok
    }

    /// Refreshes live input source and Secure Input owner info (called when opening menu).
    func refresh() {
        if state.isEnabled && isStarted {
            evaluateSystemState(sourceChangedEvent: false, allowOwnerLookup: true, includeOwner: true)
        } else {
            syncSnapshotState(
                current: backend.currentInputSource(),
                secureActive: backend.isSecureEventInputEnabled(),
                includeOwner: true,
                emitIfChanged: true
            )
        }
    }

    // MARK: - Event Handlers (Internal for Unit Testing)

    func handleInputSourceChanged() {
        guard state.isEnabled else { return }
        if isPerformingInternalRestore {
            return
        }
        evaluateSystemState(sourceChangedEvent: true, allowOwnerLookup: true, includeOwner: false)
    }

    func handleWorkspaceContextChanged() {
        guard state.isEnabled else { return }
        evaluateSystemState(sourceChangedEvent: false, allowOwnerLookup: true, includeOwner: false)
    }

    func handleSessionWillResign() {
        guard state.isEnabled else { return }
        isSessionInactive = true
        stopPolling()

        let preservedPending = pendingRestoreSource ?? activeRestoreTarget
        if activeRestoreTarget != nil {
            cancelPendingRestoreRetries()
        }
        let current = backend.currentInputSource()
        if let current, !current.isASCIICapable {
            pendingRestoreSource = current
            pendingFromSessionResign = true
        } else if let preservedPending, !preservedPending.isASCIICapable {
            pendingRestoreSource = preservedPending
            pendingFromSessionResign = true
        } else if let candidate = validRecentNonASCII(now: backend.uptime()) {
            pendingRestoreSource = candidate
            pendingFromSessionResign = true
        }
        probeDeadlineUptime = nil
        recentNonASCIIBeforeSwitch = nil
        previousObservedSource = current
        let secureActive = backend.isSecureEventInputEnabled()
        syncSnapshotState(
            current: current,
            secureActive: secureActive,
            includeOwner: false,
            emitIfChanged: true
        )
    }

    func handleSessionDidBecomeActive() {
        guard state.isEnabled else { return }
        isSessionInactive = false
        let now = backend.uptime()
        let wasSecureInputActive = secureInputWasActive
        let secureActive = backend.isSecureEventInputEnabled()
        secureInputWasActive = secureActive

        if secureActive {
            let current = backend.currentInputSource()
            previousObservedSource = current
            probeDeadlineUptime = nil
            recentNonASCIIBeforeSwitch = nil
            if !wasSecureInputActive || secureInputStartedUptime == nil {
                secureInputStartedUptime = now
            }
            if !wasSecureInputActive {
                cachedSecureInputOwner = backend.secureInputOwner()
            }
            // Unlock animation or lock screen password box still holds Secure Input; wait until released.
            updatePollingLifecycle(now: now)
            syncSnapshotState(
                current: current,
                secureActive: true,
                includeOwner: false,
                emitIfChanged: true
            )
            return
        }

        secureInputStartedUptime = nil
        cachedSecureInputOwner = nil

        if (pendingFromSessionResign || wasSecureInputActive), let target = pendingRestoreSource {
            pendingFromSessionResign = false
            beginRestoreFlowIfNeeded(target: target, current: nil, secureActive: false)
            updatePollingLifecycle(now: now)
        } else {
            evaluateSystemState(
                sourceChangedEvent: false,
                allowOwnerLookup: true,
                includeOwner: false,
                preReadNow: now,
                preReadSecureActive: false
            )
        }
    }

    func handlePollTick() {
        guard state.isEnabled, !isSessionInactive else {
            stopPolling()
            return
        }
        let now = backend.uptime()
        let secureActive = backend.isSecureEventInputEnabled()
        if let deadline = probeDeadlineUptime, now >= deadline, !secureActive {
            // Probe window expired without Secure Input engaging -> user deliberately chose ABC.
            probeDeadlineUptime = nil
            recentNonASCIIBeforeSwitch = nil
        }
        evaluateSystemState(
            sourceChangedEvent: false,
            allowOwnerLookup: false,
            includeOwner: false,
            preReadNow: now,
            preReadSecureActive: secureActive
        )
    }

    func handleRestoreRetryStep(expectedTargetID: String, isFinalAttempt: Bool) {
        guard state.isEnabled,
              let target = activeRestoreTarget,
              target.id == expectedTargetID else {
            return
        }

        // If user tabbed directly into a second password field (e.g. Confirm Password),
        // re-arm pendingRestoreSource instead of abandoning it.
        if backend.isSecureEventInputEnabled() {
            let now = backend.uptime()
            let wasSecure = secureInputWasActive
            secureInputWasActive = true
            if !wasSecure || secureInputStartedUptime == nil {
                secureInputStartedUptime = now
            }
            if !wasSecure {
                cachedSecureInputOwner = backend.secureInputOwner()
            }
            pendingRestoreSource = target
            cancelPendingRestoreRetries()
            updatePollingLifecycle(now: now)
            syncSnapshotState(
                current: backend.currentInputSource(),
                secureActive: true,
                includeOwner: false,
                emitIfChanged: true
            )
            return
        }

        guard let current = backend.currentInputSource() else {
            if isFinalAttempt {
                finishRestoreFlow(clearPending: true, current: nil, secureActive: false)
            }
            return
        }

        var didMutateState = false
        if current.id == target.id {
            if !activeRestoreCountedSuccess {
                activeRestoreCountedSuccess = true
                state.restoreCount += 1
                didMutateState = true
            }
            if isFinalAttempt {
                finishRestoreFlow(clearPending: true, current: current, secureActive: false, forceEmit: didMutateState)
            } else {
                syncSnapshotState(
                    current: current,
                    secureActive: false,
                    includeOwner: false,
                    emitIfChanged: true,
                    forceEmit: didMutateState
                )
            }
            return
        }

        // Respect user if they switched to a different non-ASCII input source.
        if !current.isASCIICapable {
            finishRestoreFlow(clearPending: true, current: current, secureActive: false)
            return
        }

        // Still stuck on ABC -> retry selecting the target if it still exists.
        guard backend.inputSourceInfo(forID: target.id) != nil else {
            finishRestoreFlow(clearPending: true, current: current, secureActive: false)
            return
        }

        _ = performSelect(id: target.id)
        let after = previousObservedSource

        if let after, after.id == target.id, !activeRestoreCountedSuccess {
            activeRestoreCountedSuccess = true
            state.restoreCount += 1
            didMutateState = true
        }

        if isFinalAttempt {
            finishRestoreFlow(clearPending: true, current: after, secureActive: false, forceEmit: didMutateState)
        } else {
            syncSnapshotState(
                current: after,
                secureActive: false,
                includeOwner: false,
                emitIfChanged: true,
                forceEmit: didMutateState
            )
        }
    }

    // MARK: - Core State Machine

    private func activateObservation() {
        isSessionInactive = false
        backend.startObserving()
        let now = backend.uptime()
        let current = backend.currentInputSource()
        let secureActive = backend.isSecureEventInputEnabled()
        previousObservedSource = current
        secureInputWasActive = secureActive
        if secureActive {
            secureInputStartedUptime = now
            cachedSecureInputOwner = backend.secureInputOwner()
        } else {
            secureInputStartedUptime = nil
            cachedSecureInputOwner = nil
        }
        updatePollingLifecycle(now: now)
        syncSnapshotState(
            current: current,
            secureActive: secureActive,
            includeOwner: false,
            emitIfChanged: true,
            forceEmit: true
        )
    }

    private func deactivateObservation(clearState: Bool) {
        backend.stopObserving()
        stopPolling()
        cancelPendingRestoreRetries()
        probeDeadlineUptime = nil
        if clearState {
            isSessionInactive = false
            pendingRestoreSource = nil
            pendingFromSessionResign = false
            recentNonASCIIBeforeSwitch = nil
            secureInputWasActive = false
            secureInputStartedUptime = nil
            cachedSecureInputOwner = nil
        }
    }

    private func evaluateSystemState(
        sourceChangedEvent: Bool,
        allowOwnerLookup: Bool,
        includeOwner: Bool,
        preReadNow: TimeInterval? = nil,
        preReadSecureActive: Bool? = nil
    ) {
        let now = preReadNow ?? backend.uptime()
        let current = backend.currentInputSource()
        let secureActive = preReadSecureActive ?? backend.isSecureEventInputEnabled()

        // Detect transition from a non-ASCII source to an ASCII source.
        if let prev = previousObservedSource,
           !prev.isASCIICapable,
           let cur = current,
           cur.isASCIICapable {
            if secureActive {
                if pendingRestoreSource == nil {
                    pendingRestoreSource = prev
                }
                recentNonASCIIBeforeSwitch = nil
                probeDeadlineUptime = nil
            } else if activeRestoreTarget == nil {
                // Start short correlation window to catch Secure Input activating slightly after ABC switch.
                recentNonASCIIBeforeSwitch = (source: prev, switchedAt: now)
                probeDeadlineUptime = now + Self.secureInputCorrelationWindow
            }
        } else if let cur = current, !cur.isASCIICapable {
            // Back on a non-ASCII input source.
            recentNonASCIIBeforeSwitch = nil
            probeDeadlineUptime = nil
            if !secureActive && activeRestoreTarget == nil {
                pendingRestoreSource = nil
                pendingFromSessionResign = false
            }
        }

        // Handle Secure Event Input edge transitions.
        if secureActive && !secureInputWasActive {
            secureInputWasActive = true
            secureInputStartedUptime = now
            if allowOwnerLookup && !includeOwner {
                cachedSecureInputOwner = backend.secureInputOwner()
            }
            probeDeadlineUptime = nil
            let preservedTarget = pendingRestoreSource ?? activeRestoreTarget
            if activeRestoreTarget != nil {
                cancelPendingRestoreRetries()
            }
            if let preservedTarget {
                pendingRestoreSource = preservedTarget
            } else if let cur = current, !cur.isASCIICapable {
                pendingRestoreSource = cur
            } else if let recent = validRecentNonASCII(now: now) {
                pendingRestoreSource = recent
            }
            recentNonASCIIBeforeSwitch = nil
        } else if !secureActive && secureInputWasActive {
            secureInputWasActive = false
            secureInputStartedUptime = nil
            cachedSecureInputOwner = nil
            if let target = pendingRestoreSource {
                pendingFromSessionResign = false
                previousObservedSource = current
                beginRestoreFlowIfNeeded(target: target, current: current, secureActive: false)
                updatePollingLifecycle(now: now)
                return
            }
        } else if !secureActive,
                  sourceChangedEvent,
                  activeRestoreTarget == nil,
                  pendingRestoreSource == nil,
                  let cur = current,
                  cur.isASCIICapable,
                  let recent = recentNonASCIIBeforeSwitch,
                  (now - recent.switchedAt) >= Self.secureInputCorrelationWindow {
            recentNonASCIIBeforeSwitch = nil
            probeDeadlineUptime = nil
        }

        previousObservedSource = current
        updatePollingLifecycle(now: now)
        syncSnapshotState(
            current: current,
            secureActive: secureActive,
            includeOwner: includeOwner,
            emitIfChanged: true
        )
    }

    private func beginRestoreFlowIfNeeded(
        target: InputSourceInfo,
        current preReadCurrent: InputSourceInfo?,
        secureActive preReadSecureActive: Bool?
    ) {
        cancelPendingRestoreRetries()

        // Never switch while Secure Input is still held.
        let isSecure = preReadSecureActive ?? backend.isSecureEventInputEnabled()
        guard !isSecure else {
            let now = backend.uptime()
            let wasSecure = secureInputWasActive
            pendingRestoreSource = target
            secureInputWasActive = true
            if !wasSecure || secureInputStartedUptime == nil {
                secureInputStartedUptime = now
            }
            if !wasSecure {
                cachedSecureInputOwner = backend.secureInputOwner()
            }
            updatePollingLifecycle(now: now)
            syncSnapshotState(
                current: preReadCurrent ?? backend.currentInputSource(),
                secureActive: true,
                includeOwner: false,
                emitIfChanged: true
            )
            return
        }

        probeDeadlineUptime = nil
        recentNonASCIIBeforeSwitch = nil
        let current = preReadCurrent ?? backend.currentInputSource()

        // If already back on the target (or another non-ASCII source), no intervention needed.
        if let current, !current.isASCIICapable {
            pendingRestoreSource = nil
            syncSnapshotState(
                current: current,
                secureActive: false,
                includeOwner: false,
                emitIfChanged: true
            )
            return
        }

        // Verify target source still exists and is selectable.
        guard backend.inputSourceInfo(forID: target.id) != nil else {
            pendingRestoreSource = nil
            syncSnapshotState(
                current: current,
                secureActive: false,
                includeOwner: false,
                emitIfChanged: true
            )
            return
        }

        activeRestoreTarget = target
        activeRestoreCountedSuccess = false

        _ = performSelect(id: target.id)
        let after = previousObservedSource

        var didMutateState = false
        if let after, after.id == target.id {
            activeRestoreCountedSuccess = true
            state.restoreCount += 1
            didMutateState = true
        }

        if scheduleTimers {
            let delays = Self.restoreRetryDelays
            for (index, delay) in delays.enumerated() {
                let isFinal = (index == delays.count - 1)
                let targetID = target.id
                let item = DispatchWorkItem { [weak self] in
                    self?.handleRestoreRetryStep(expectedTargetID: targetID, isFinalAttempt: isFinal)
                }
                retryWorkItems.append(item)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            }
        }

        syncSnapshotState(
            current: after,
            secureActive: false,
            includeOwner: false,
            emitIfChanged: true,
            forceEmit: didMutateState
        )
    }

    private func finishRestoreFlow(
        clearPending: Bool,
        current preReadCurrent: InputSourceInfo?,
        secureActive: Bool,
        forceEmit: Bool = false
    ) {
        cancelPendingRestoreRetries()
        if clearPending {
            pendingRestoreSource = nil
            pendingFromSessionResign = false
        }
        probeDeadlineUptime = nil
        recentNonASCIIBeforeSwitch = nil
        let current = preReadCurrent ?? backend.currentInputSource()
        previousObservedSource = current
        updatePollingLifecycle()
        syncSnapshotState(
            current: current,
            secureActive: secureActive,
            includeOwner: false,
            emitIfChanged: true,
            forceEmit: forceEmit
        )
    }

    private func cancelPendingRestoreRetries() {
        for item in retryWorkItems {
            item.cancel()
        }
        retryWorkItems.removeAll()
        activeRestoreTarget = nil
        activeRestoreCountedSuccess = false
    }

    private func performSelect(id: String) -> Bool {
        isPerformingInternalRestore = true
        defer { isPerformingInternalRestore = false }
        let ok = backend.selectInputSource(id: id)
        previousObservedSource = backend.currentInputSource()
        return ok
    }

    private func validRecentNonASCII(now: TimeInterval) -> InputSourceInfo? {
        guard let recent = recentNonASCIIBeforeSwitch else { return nil }
        guard (now - recent.switchedAt) <= Self.secureInputCorrelationWindow else {
            recentNonASCIIBeforeSwitch = nil
            return nil
        }
        return recent.source
    }

    private func desiredPollInterval(now: TimeInterval) -> TimeInterval? {
        guard state.isEnabled, !isSessionInactive else { return nil }
        if probeDeadlineUptime != nil {
            return Self.pollInterval
        }
        if secureInputWasActive && pendingRestoreSource != nil {
            if let started = secureInputStartedUptime,
               (now - started) >= Self.sustainedSecureInputBackoffDelay {
                return Self.sustainedPollInterval
            }
            return Self.pollInterval
        }
        return nil
    }

    private func updatePollingLifecycle(now: TimeInterval? = nil) {
        guard let desired = desiredPollInterval(now: now ?? backend.uptime()) else {
            stopPolling()
            return
        }
        ensurePollingActive(interval: desired)
    }

    private func ensurePollingActive(interval: TimeInterval) {
        guard scheduleTimers else {
            currentPollInterval = interval
            return
        }
        if pollTimer != nil, currentPollInterval == interval {
            return
        }
        stopPolling()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.handlePollTick()
        }
        timer.tolerance = (interval >= Self.sustainedPollInterval) ? 0.25 : 0.05
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        currentPollInterval = interval
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        currentPollInterval = nil
    }

    private func syncSnapshotState(
        current: InputSourceInfo?,
        secureActive: Bool,
        includeOwner: Bool,
        emitIfChanged: Bool,
        forceEmit: Bool = false
    ) {
        if secureActive {
            if includeOwner {
                cachedSecureInputOwner = backend.secureInputOwner()
            }
        } else {
            cachedSecureInputOwner = nil
        }
        let owner = secureActive ? cachedSecureInputOwner : nil

        var next = state
        next.currentSource = current
        if let current, !current.isASCIICapable {
            if next.lastNonASCIISource?.id != current.id {
                store.saveLastNonASCIISourceID(current.id)
            }
            next.lastNonASCIISource = current
        }
        next.secureInputActive = secureActive
        next.secureInputOwnerPID = owner?.pid
        next.secureInputOwnerName = owner?.name
        next.pendingRestoreSource = pendingRestoreSource ?? activeRestoreTarget

        let changed = (next != state)
        state = next
        if forceEmit || (emitIfChanged && changed) {
            emitStateChanged()
        }
    }

    private func emitStateChanged() {
        onStateChanged?(state)
    }
}
