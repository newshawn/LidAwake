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

    private var distributedObserver: NSObjectProtocol?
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
        if distributedObserver == nil {
            let name = NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
            distributedObserver = DistributedNotificationCenter.default().addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.onInputSourceChanged?()
            }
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
        if let token = distributedObserver {
            DistributedNotificationCenter.default().removeObserver(token)
            distributedObserver = nil
        }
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
    static let restoreRetryDelays: [TimeInterval] = [0.15, 0.35, 0.60]

    private let backend: InputSourceGuardBackend
    private let store: InputSourceGuardStore
    private let scheduleTimers: Bool

    private var isStarted = false
    private var previousObservedSource: InputSourceInfo?
    private var recentNonASCIIBeforeSwitch: (source: InputSourceInfo, switchedAt: TimeInterval)?
    private var pendingRestoreSource: InputSourceInfo?
    private var pendingFromSessionResign = false
    private var secureInputWasActive = false
    private var isPerformingInternalRestore = false

    private var activeRestoreTarget: InputSourceInfo?
    private var activeRestoreCountedSuccess = false

    private var probeDeadlineUptime: TimeInterval?
    private var pollTimer: Timer?
    private var retryWorkItems: [DispatchWorkItem] = []

    private(set) var state = InputSourceGuardUIState()
    var onStateChanged: ((InputSourceGuardUIState) -> Void)?

    init(
        backend: InputSourceGuardBackend = LiveInputSourceGuardBackend(),
        store: InputSourceGuardStore = UserDefaultsInputSourceGuardStore(),
        scheduleTimers: Bool = true
    ) {
        self.backend = backend
        self.store = store
        self.scheduleTimers = scheduleTimers

        let enabled = store.loadEnabled()
        let savedNonASCII = store.loadLastNonASCIISourceID().flatMap { backend.inputSourceInfo(forID: $0) }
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
            syncSnapshotState(emitIfChanged: true)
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
            if isStarted {
                activateObservation()
            } else {
                emitStateChanged()
            }
        } else {
            deactivateObservation(clearState: true)
            syncSnapshotState(emitIfChanged: false)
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
        }
        syncSnapshotState(emitIfChanged: true)
        return ok
    }

    /// Refreshes live input source and Secure Input owner info (called when opening menu).
    func refresh() {
        if state.isEnabled && isStarted {
            evaluateSystemState(sourceChangedEvent: false)
        } else {
            syncSnapshotState(emitIfChanged: true)
        }
    }

    // MARK: - Event Handlers (Internal for Unit Testing)

    func handleInputSourceChanged() {
        guard state.isEnabled else { return }
        if isPerformingInternalRestore {
            return
        }
        evaluateSystemState(sourceChangedEvent: true)
    }

    func handleWorkspaceContextChanged() {
        guard state.isEnabled else { return }
        evaluateSystemState(sourceChangedEvent: false)
    }

    func handleSessionWillResign() {
        guard state.isEnabled else { return }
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
        syncSnapshotState(emitIfChanged: true)
    }

    func handleSessionDidBecomeActive() {
        guard state.isEnabled else { return }
        let wasSecureInputActive = secureInputWasActive
        let secureActive = backend.isSecureEventInputEnabled()
        secureInputWasActive = secureActive

        if secureActive {
            // Unlock animation or lock screen password box still holds Secure Input; wait until released.
            ensurePollingActive()
            syncSnapshotState(emitIfChanged: true)
            return
        }

        if (pendingFromSessionResign || wasSecureInputActive), let target = pendingRestoreSource {
            pendingFromSessionResign = false
            beginRestoreFlowIfNeeded(target: target)
        } else {
            evaluateSystemState(sourceChangedEvent: false)
        }
    }

    func handlePollTick() {
        guard state.isEnabled else {
            stopPolling()
            return
        }
        let now = backend.uptime()
        if let deadline = probeDeadlineUptime, now >= deadline, !backend.isSecureEventInputEnabled() {
            // Probe window expired without Secure Input engaging -> user deliberately chose ABC.
            probeDeadlineUptime = nil
            recentNonASCIIBeforeSwitch = nil
        }
        evaluateSystemState(sourceChangedEvent: false)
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
            secureInputWasActive = true
            pendingRestoreSource = target
            cancelPendingRestoreRetries()
            ensurePollingActive()
            syncSnapshotState(emitIfChanged: true)
            return
        }

        guard let current = backend.currentInputSource() else {
            if isFinalAttempt {
                finishRestoreFlow(clearPending: true)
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
                finishRestoreFlow(clearPending: true, forceEmit: didMutateState)
            } else {
                syncSnapshotState(emitIfChanged: true, forceEmit: didMutateState)
            }
            return
        }

        // Respect user if they switched to a different non-ASCII input source.
        if !current.isASCIICapable {
            finishRestoreFlow(clearPending: true)
            return
        }

        // Still stuck on ABC -> retry selecting the target if it still exists.
        guard backend.inputSourceInfo(forID: target.id) != nil else {
            finishRestoreFlow(clearPending: true)
            return
        }

        _ = performSelect(id: target.id)

        if let after = backend.currentInputSource(), after.id == target.id, !activeRestoreCountedSuccess {
            activeRestoreCountedSuccess = true
            state.restoreCount += 1
            didMutateState = true
        }

        if isFinalAttempt {
            finishRestoreFlow(clearPending: true, forceEmit: didMutateState)
        } else {
            syncSnapshotState(emitIfChanged: true, forceEmit: didMutateState)
        }
    }

    // MARK: - Core State Machine

    private func activateObservation() {
        backend.startObserving()
        let current = backend.currentInputSource()
        let secureActive = backend.isSecureEventInputEnabled()
        previousObservedSource = current
        secureInputWasActive = secureActive
        if secureActive {
            ensurePollingActive()
        }
        syncSnapshotState(emitIfChanged: true, forceEmit: true)
    }

    private func deactivateObservation(clearState: Bool) {
        backend.stopObserving()
        stopPolling()
        cancelPendingRestoreRetries()
        probeDeadlineUptime = nil
        if clearState {
            pendingRestoreSource = nil
            pendingFromSessionResign = false
            recentNonASCIIBeforeSwitch = nil
            secureInputWasActive = false
        }
    }

    private func evaluateSystemState(sourceChangedEvent: Bool) {
        let now = backend.uptime()
        let current = backend.currentInputSource()
        let secureActive = backend.isSecureEventInputEnabled()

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
            if let target = pendingRestoreSource {
                pendingFromSessionResign = false
                previousObservedSource = current
                beginRestoreFlowIfNeeded(target: target)
                updatePollingLifecycle()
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
        updatePollingLifecycle()
        syncSnapshotState(emitIfChanged: true)
    }

    private func beginRestoreFlowIfNeeded(target: InputSourceInfo) {
        cancelPendingRestoreRetries()

        // Never switch while Secure Input is still held.
        guard !backend.isSecureEventInputEnabled() else {
            pendingRestoreSource = target
            secureInputWasActive = true
            ensurePollingActive()
            syncSnapshotState(emitIfChanged: true)
            return
        }

        // If already back on the target (or another non-ASCII source), no intervention needed.
        if let current = backend.currentInputSource(), !current.isASCIICapable {
            pendingRestoreSource = nil
            syncSnapshotState(emitIfChanged: true)
            return
        }

        // Verify target source still exists and is selectable.
        guard backend.inputSourceInfo(forID: target.id) != nil else {
            pendingRestoreSource = nil
            syncSnapshotState(emitIfChanged: true)
            return
        }

        activeRestoreTarget = target
        activeRestoreCountedSuccess = false

        _ = performSelect(id: target.id)

        var didMutateState = false
        if let after = backend.currentInputSource(), after.id == target.id {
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

        syncSnapshotState(emitIfChanged: true, forceEmit: didMutateState)
    }

    private func finishRestoreFlow(clearPending: Bool, forceEmit: Bool = false) {
        cancelPendingRestoreRetries()
        if clearPending {
            pendingRestoreSource = nil
            pendingFromSessionResign = false
        }
        previousObservedSource = backend.currentInputSource()
        updatePollingLifecycle()
        syncSnapshotState(emitIfChanged: true, forceEmit: forceEmit)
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

    private func updatePollingLifecycle() {
        let needsPoll = state.isEnabled && (secureInputWasActive || probeDeadlineUptime != nil)
        if needsPoll {
            ensurePollingActive()
        } else {
            stopPolling()
        }
    }

    private func ensurePollingActive() {
        guard scheduleTimers, pollTimer == nil else { return }
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            self?.handlePollTick()
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func syncSnapshotState(emitIfChanged: Bool, forceEmit: Bool = false) {
        let current = backend.currentInputSource()
        let secureActive = backend.isSecureEventInputEnabled()
        let owner = secureActive ? backend.secureInputOwner() : nil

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
