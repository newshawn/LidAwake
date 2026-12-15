import Foundation

// MARK: - Persistent Ledger & Preferences

enum AwakeMode: String, Codable, Equatable {
    case normal   // System default (lid close sleeps natively)
    case caffeine // Open lid or AC: full speed & no idle sleep; Closed lid on battery: display off + no sleep + auto low power

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? "normal"
        switch raw {
        case "caffeine", "lidAwake":
            self = .caffeine
        default:
            self = .normal
        }
    }
}

struct ManagedResourceRecord: Codable, Equatable {
    var ownedByApp: Bool = false
    var originalValue: Bool? = nil
    var appliedValue: Bool? = nil
    var lastVerifiedValue: Bool? = nil
    var pendingRestore: Bool = false
}

struct SessionLedger: Codable, Equatable {
    static let currentSchemaVersion = 2

    var schemaVersion: Int = currentSchemaVersion
    var sessionID: UUID = UUID()
    var mode: AwakeMode = .normal
    var deadlineEpoch: TimeInterval? = nil

    var sleepDisabled: ManagedResourceRecord = ManagedResourceRecord()
    var batteryLowPower: ManagedResourceRecord = ManagedResourceRecord()
    var acLowPower: ManagedResourceRecord = ManagedResourceRecord()

    var pendingCooldownLowPowerRestore: Bool = false
    var cooldownStartedEpoch: TimeInterval? = nil
    var pendingEmergencySleep: Bool = false
    var protectionLocked: Bool = false
    var protectionReason: String? = nil
    var conflictNotice: String? = nil
    var builtInSuppression: BuiltInDisplaySuppressionRecord? = nil

    var disabledBuiltInDisplayID: UInt32? {
        get { builtInSuppression?.displayID }
        set {
            if let id = newValue {
                builtInSuppression = BuiltInDisplaySuppressionRecord(displayID: id, kind: .cgsDisabled, previousBrightness: nil)
            } else {
                builtInSuppression = nil
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case sessionID
        case mode
        case deadlineEpoch
        case sleepDisabled
        case batteryLowPower
        case acLowPower
        case pendingCooldownLowPowerRestore
        case cooldownStartedEpoch
        case pendingEmergencySleep
        case protectionLocked
        case protectionReason
        case conflictNotice
        case builtInSuppression
        case disabledBuiltInDisplayID
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? Self.currentSchemaVersion
        sessionID = (try? c.decodeIfPresent(UUID.self, forKey: .sessionID)) ?? UUID()
        mode = (try? c.decodeIfPresent(AwakeMode.self, forKey: .mode)) ?? .normal
        deadlineEpoch = try? c.decodeIfPresent(TimeInterval.self, forKey: .deadlineEpoch)
        sleepDisabled = (try? c.decodeIfPresent(ManagedResourceRecord.self, forKey: .sleepDisabled)) ?? ManagedResourceRecord()
        batteryLowPower = (try? c.decodeIfPresent(ManagedResourceRecord.self, forKey: .batteryLowPower)) ?? ManagedResourceRecord()
        acLowPower = (try? c.decodeIfPresent(ManagedResourceRecord.self, forKey: .acLowPower)) ?? ManagedResourceRecord()
        pendingCooldownLowPowerRestore = (try? c.decodeIfPresent(Bool.self, forKey: .pendingCooldownLowPowerRestore)) ?? false
        cooldownStartedEpoch = try? c.decodeIfPresent(TimeInterval.self, forKey: .cooldownStartedEpoch)
        pendingEmergencySleep = (try? c.decodeIfPresent(Bool.self, forKey: .pendingEmergencySleep)) ?? false
        protectionLocked = (try? c.decodeIfPresent(Bool.self, forKey: .protectionLocked)) ?? false
        protectionReason = try? c.decodeIfPresent(String.self, forKey: .protectionReason)
        conflictNotice = try? c.decodeIfPresent(String.self, forKey: .conflictNotice)
        if let rec = try? c.decodeIfPresent(BuiltInDisplaySuppressionRecord.self, forKey: .builtInSuppression) {
            builtInSuppression = rec
        } else if let legacyID = try? c.decodeIfPresent(UInt32.self, forKey: .disabledBuiltInDisplayID) {
            builtInSuppression = BuiltInDisplaySuppressionRecord(displayID: legacyID, kind: .cgsDisabled, previousBrightness: nil)
        } else {
            builtInSuppression = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(mode, forKey: .mode)
        try c.encodeIfPresent(deadlineEpoch, forKey: .deadlineEpoch)
        try c.encode(sleepDisabled, forKey: .sleepDisabled)
        try c.encode(batteryLowPower, forKey: .batteryLowPower)
        try c.encode(acLowPower, forKey: .acLowPower)
        try c.encode(pendingCooldownLowPowerRestore, forKey: .pendingCooldownLowPowerRestore)
        try c.encodeIfPresent(cooldownStartedEpoch, forKey: .cooldownStartedEpoch)
        try c.encode(pendingEmergencySleep, forKey: .pendingEmergencySleep)
        try c.encode(protectionLocked, forKey: .protectionLocked)
        try c.encodeIfPresent(protectionReason, forKey: .protectionReason)
        try c.encodeIfPresent(conflictNotice, forKey: .conflictNotice)
        try c.encodeIfPresent(builtInSuppression, forKey: .builtInSuppression)
    }

    var hasAnyPendingRestore: Bool {
        sleepDisabled.ownedByApp || sleepDisabled.pendingRestore
            || batteryLowPower.ownedByApp || batteryLowPower.pendingRestore
            || acLowPower.ownedByApp || acLowPower.pendingRestore
            || pendingCooldownLowPowerRestore
            || pendingEmergencySleep
    }
}

struct LidAwakePreferences: Codable, Equatable {
    var autoLowPower: Bool = true // Auto enable low power when lid closes on battery in caffeine mode, restore on lid open or AC plug-in
    var protectOnCriticalThermal: Bool = true
    var protectOnLowBattery: Bool = true
    var lowBatteryThreshold: Int = 20
    var lowBatteryWarningThreshold: Int = 25
    var clamshellVirtualDisplayMode: ClamshellVirtualDisplayMode = .autoOnRemote
    var virtualDisplayResolution: VirtualDisplayResolutionPreset = .balanced1440x900
    var virtualDisplayRefreshRate: VirtualDisplayRefreshRate = .hz60

    var clamshellVirtualDisplayEnabled: Bool {
        get { clamshellVirtualDisplayMode.isEnabled }
        set { clamshellVirtualDisplayMode = newValue ? .alwaysOnClosed : .off }
    }

    var virtualDisplaySpec: VirtualDisplaySpec {
        VirtualDisplaySpec(resolution: virtualDisplayResolution, refreshRate: virtualDisplayRefreshRate)
    }

    private enum CodingKeys: String, CodingKey {
        case autoLowPower
        case protectOnCriticalThermal
        case protectOnLowBattery
        case lowBatteryThreshold
        case lowBatteryWarningThreshold
        case clamshellVirtualDisplayMode
        case clamshellVirtualDisplayEnabled
        case virtualDisplayResolution
        case virtualDisplayRefreshRate
    }

    init(
        autoLowPower: Bool = true,
        protectOnCriticalThermal: Bool = true,
        protectOnLowBattery: Bool = true,
        lowBatteryThreshold: Int = 20,
        lowBatteryWarningThreshold: Int = 25,
        clamshellVirtualDisplayMode: ClamshellVirtualDisplayMode = .autoOnRemote,
        clamshellVirtualDisplayEnabled: Bool? = nil,
        virtualDisplayResolution: VirtualDisplayResolutionPreset = .balanced1440x900,
        virtualDisplayRefreshRate: VirtualDisplayRefreshRate = .hz60
    ) {
        self.autoLowPower = autoLowPower
        self.protectOnCriticalThermal = protectOnCriticalThermal
        self.protectOnLowBattery = protectOnLowBattery
        self.lowBatteryThreshold = lowBatteryThreshold
        self.lowBatteryWarningThreshold = lowBatteryWarningThreshold
        if let legacyEnabled = clamshellVirtualDisplayEnabled {
            self.clamshellVirtualDisplayMode = legacyEnabled ? .alwaysOnClosed : .off
        } else {
            self.clamshellVirtualDisplayMode = clamshellVirtualDisplayMode
        }
        self.virtualDisplayResolution = virtualDisplayResolution
        self.virtualDisplayRefreshRate = virtualDisplayRefreshRate
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        autoLowPower = (try? c.decodeIfPresent(Bool.self, forKey: .autoLowPower)) ?? true
        protectOnCriticalThermal = (try? c.decodeIfPresent(Bool.self, forKey: .protectOnCriticalThermal)) ?? true
        protectOnLowBattery = (try? c.decodeIfPresent(Bool.self, forKey: .protectOnLowBattery)) ?? true
        lowBatteryThreshold = (try? c.decodeIfPresent(Int.self, forKey: .lowBatteryThreshold)) ?? 20
        lowBatteryWarningThreshold = (try? c.decodeIfPresent(Int.self, forKey: .lowBatteryWarningThreshold)) ?? 25
        if let mode = try? c.decodeIfPresent(ClamshellVirtualDisplayMode.self, forKey: .clamshellVirtualDisplayMode) {
            clamshellVirtualDisplayMode = mode
        } else if let legacyEnabled = try? c.decodeIfPresent(Bool.self, forKey: .clamshellVirtualDisplayEnabled) {
            clamshellVirtualDisplayMode = legacyEnabled ? .alwaysOnClosed : .off
        } else {
            clamshellVirtualDisplayMode = .autoOnRemote
        }
        virtualDisplayResolution = (try? c.decodeIfPresent(VirtualDisplayResolutionPreset.self, forKey: .virtualDisplayResolution)) ?? .balanced1440x900
        virtualDisplayRefreshRate = (try? c.decodeIfPresent(VirtualDisplayRefreshRate.self, forKey: .virtualDisplayRefreshRate)) ?? .hz60
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(autoLowPower, forKey: .autoLowPower)
        try c.encode(protectOnCriticalThermal, forKey: .protectOnCriticalThermal)
        try c.encode(protectOnLowBattery, forKey: .protectOnLowBattery)
        try c.encode(lowBatteryThreshold, forKey: .lowBatteryThreshold)
        try c.encode(lowBatteryWarningThreshold, forKey: .lowBatteryWarningThreshold)
        try c.encode(clamshellVirtualDisplayMode, forKey: .clamshellVirtualDisplayMode)
        try c.encode(clamshellVirtualDisplayMode.isEnabled, forKey: .clamshellVirtualDisplayEnabled)
        try c.encode(virtualDisplayResolution, forKey: .virtualDisplayResolution)
        try c.encode(virtualDisplayRefreshRate, forKey: .virtualDisplayRefreshRate)
    }
}

// MARK: - Persistence & Backend Protocols (Testable)

protocol LedgerStorage {
    func loadLedger() -> SessionLedger?
    func saveLedger(_ ledger: SessionLedger)
    func loadPreferences() -> LidAwakePreferences?
    func savePreferences(_ prefs: LidAwakePreferences)
}

final class UserDefaultsLedgerStorage: LedgerStorage {
    private let defaults: UserDefaults
    private let ledgerKey = "lidawake.sessionLedger.v2"
    private let prefsKey = "lidawake.preferences.v2"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func loadLedger() -> SessionLedger? {
        guard let data = defaults.data(forKey: ledgerKey) else { return nil }
        return try? JSONDecoder().decode(SessionLedger.self, from: data)
    }

    func saveLedger(_ ledger: SessionLedger) {
        if let data = try? JSONEncoder().encode(ledger) {
            defaults.set(data, forKey: ledgerKey)
            defaults.synchronize()
        }
    }

    func loadPreferences() -> LidAwakePreferences? {
        guard let data = defaults.data(forKey: prefsKey) else { return nil }
        return try? JSONDecoder().decode(LidAwakePreferences.self, from: data)
    }

    func savePreferences(_ prefs: LidAwakePreferences) {
        if let data = try? JSONEncoder().encode(prefs) {
            defaults.set(data, forKey: prefsKey)
            defaults.synchronize()
        }
    }
}

protocol SessionBackend: AnyObject {
    var virtualDisplayDriver: VirtualDisplayDriver { get }
    func readSnapshot(includeCustomPmset: Bool) -> SystemPowerSnapshot
    func inspectSudoers() -> SudoersInspection
    func executePowerCommand(_ command: PowerCommand, allowInteractivePrompt: Bool) -> Result<Void, PowerEngineError>
    func requestDisplaySleep() -> Result<Void, PowerEngineError>
    func requestSystemSleep() -> Result<Void, PowerEngineError>
    func readDisplaySleepPreventers() -> [String]
    func readActiveRemoteControlClient() -> String?
    func isScreenLocked() -> Bool
    func secondsSinceLastHIDInput() -> TimeInterval
    func nowDate() -> Date
    func monotonicUptime() -> TimeInterval
}

extension SessionBackend {
    func secondsSinceLastHIDInput() -> TimeInterval {
        999.0
    }
}

final class LivePowerBackend: SessionBackend {
    let virtualDisplayDriver: VirtualDisplayDriver = LiveCGVirtualDisplayDriver()

    func readSnapshot(includeCustomPmset: Bool) -> SystemPowerSnapshot {
        HardwarePowerReader.readSnapshot(includeCustomPmset: includeCustomPmset)
    }

    func inspectSudoers() -> SudoersInspection {
        SudoersInspector.inspect()
    }

    func executePowerCommand(_ command: PowerCommand, allowInteractivePrompt: Bool) -> Result<Void, PowerEngineError> {
        NativeSystemActions.executePowerCommand(command, allowInteractivePrompt: allowInteractivePrompt)
    }

    func requestDisplaySleep() -> Result<Void, PowerEngineError> {
        NativeSystemActions.requestDisplaySleep()
    }

    func requestSystemSleep() -> Result<Void, PowerEngineError> {
        NativeSystemActions.requestSystemSleep()
    }

    func readDisplaySleepPreventers() -> [String] {
        HardwarePowerReader.readDisplaySleepPreventers()
    }

    func readActiveRemoteControlClient() -> String? {
        HardwarePowerReader.readActiveRemoteControlClient()
    }

    func isScreenLocked() -> Bool {
        HardwarePowerReader.isSessionScreenLocked()
    }

    func secondsSinceLastHIDInput() -> TimeInterval {
        HardwarePowerReader.secondsSinceLastHIDInput()
    }

    func nowDate() -> Date {
        Date()
    }

    func monotonicUptime() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
}

// MARK: - View State Presented to UI

struct SessionUIState: Equatable {
    var mode: AwakeMode
    var snapshot: SystemPowerSnapshot
    var sudoers: SudoersInspection
    var preferences: LidAwakePreferences
    var remainingSeconds: Int?
    var externalSleepDisabledDetected: Bool
    var sleepDisabledPendingClear: Bool
    var protectionLocked: Bool
    var bannerText: String?
    var isAlertVisual: Bool
    var canRemoveSudoers: Bool
    var lastDisplayWakeHint: String?
    var virtualDisplayStatus: VirtualDisplayRuntimeStatus
    var shouldMonitorLocalInputForRemoteTakeover: Bool = false
    var shouldPollRemoteControlFast: Bool = false
    var shouldObserveDisplayReconfiguration: Bool = false
}

// MARK: - Session Controller (2-Mode State Machine)

final class SessionController {
    private let backend: SessionBackend
    private let storage: LedgerStorage

    private(set) var ledger: SessionLedger
    private(set) var preferences: LidAwakePreferences
    private(set) var snapshot: SystemPowerSnapshot
    private(set) var sudoers: SudoersInspection

    private var monotonicDeadline: TimeInterval?
    private var lastClamshellClosed: TriStateBool = .unknown
    private var lastLidCloseDisplaySleepUptime: TimeInterval = -100
    private var lastDisplaySleepRequestUptime: TimeInterval = -100
    private var lastDisplayWakeHint: String?
    private var thermalWarningBanner: String?
    private var lowBatteryWarningBanner: String?
    private var externalResetHealUptimes: [TimeInterval] = []
    private var isRemovingSudoers = false
    private var virtualDisplayStatus: VirtualDisplayRuntimeStatus = .disabled
    private var suppressVirtualDisplayRetryUntilReset = false
    private var activeRemoteControlClient: String? = nil
    private var lastRemoteControlSeenUptime: TimeInterval? = nil
    private var localInputOverrideActive = false
    private var isSystemSleeping = false
    private var cachedScreenLocked = false
    private var pendingPostDisconnectSleepConfirm = false

    var onStateChanged: ((SessionUIState) -> Void)?
    var onVirtualDisplayUnexpectedlyTerminated: (() -> Void)?
    var onScheduleDelayedDisplaySleepConfirm: ((TimeInterval) -> Void)?

    static let cooldownRestoreDelay: TimeInterval = 5 * 60
    static let maxHealsPerMinute = 3
    static let remoteDisconnectGraceSeconds: TimeInterval = 20.0

    init(
        backend: SessionBackend,
        storage: LedgerStorage,
        onVirtualDisplayUnexpectedlyTerminated: (() -> Void)? = nil
    ) {
        self.backend = backend
        self.storage = storage
        self.onVirtualDisplayUnexpectedlyTerminated = onVirtualDisplayUnexpectedlyTerminated
        self.preferences = storage.loadPreferences() ?? LidAwakePreferences()
        self.ledger = storage.loadLedger() ?? SessionLedger()
        self.snapshot = backend.readSnapshot(includeCustomPmset: true)
        self.sudoers = backend.inspectSudoers()
        self.lastClamshellClosed = self.snapshot.clamshellClosed
        self.cachedScreenLocked = backend.isScreenLocked()

        reconcileOnLaunch()
    }

    // MARK: - Launch Reconciliation

    private func reconcileOnLaunch() {
        if let notice = ledger.conflictNotice, notice.hasPrefix("已拦截外部程序") {
            ledger.conflictNotice = nil
            storage.saveLedger(ledger)
        }

        if let deadline = ledger.deadlineEpoch {
            let remaining = deadline - backend.nowDate().timeIntervalSince1970
            monotonicDeadline = backend.monotonicUptime() + max(0, remaining)
        }

        // If SleepDisabled was externally turned off while ledger thought caffeine was active
        if ledger.mode == .caffeine && snapshot.sleepDisabled == .no {
            ledger.mode = .normal
            ledger.deadlineEpoch = nil
            monotonicDeadline = nil
            ledger.sleepDisabled = ManagedResourceRecord()
            _ = restoreManagedLowPowerModes(allowInteractivePrompt: false)
            storage.saveLedger(ledger)
        }

        // If we are not supposed to hold LPM (normal mode, open lid, AC power, or autoLowPower off) and not waiting for cooldown,
        // restore any leftover app-owned or pending-restore LPM immediately on cold start.
        if !shouldHoldManagedLowPower {
            if hasManagedOrPendingLowPower {
                _ = restoreManagedLowPowerModes(allowInteractivePrompt: false)
                storage.saveLedger(ledger)
            }
        } else if !ledger.pendingCooldownLowPowerRestore && hasManagedOrPendingACLowPower {
            // Upgrade safety: clear any legacy app-owned AC LPM record even while battery closed-lid LPM stays held.
            _ = restoreManagedLowPowerModes(allowInteractivePrompt: false, includeBattery: false)
            storage.saveLedger(ledger)
        }

        if ledger.protectionLocked {
            if ledger.sleepDisabled.ownedByApp || ledger.sleepDisabled.pendingRestore || snapshot.sleepDisabled == .yes {
                let clearRes = clearOwnedSleepDisabled(allowInteractivePrompt: false, forceIfExternal: true)
                storage.saveLedger(ledger)
                if case .success = clearRes {
                    retryPendingEmergencySleepIfNeeded()
                }
            } else if ledger.pendingEmergencySleep && snapshot.sleepDisabled == .no {
                retryPendingEmergencySleepIfNeeded()
            }
        } else if ledger.mode == .normal && (ledger.sleepDisabled.ownedByApp || ledger.sleepDisabled.pendingRestore) {
            _ = clearOwnedSleepDisabled(allowInteractivePrompt: false, forceIfExternal: true)
            storage.saveLedger(ledger)
        } else if let deadline = ledger.deadlineEpoch, backend.nowDate().timeIntervalSince1970 >= deadline {
            handleDeadlineExpired()
        }

        // Crash recovery safety: if a prior session crashed while built-in display was suppressed (CGS disabled or dimmed to zero), restore it first.
        if let staleSuppression = ledger.builtInSuppression {
            if backend.virtualDisplayDriver.restoreBuiltInDisplayIfNeeded(record: staleSuppression) {
                ledger.builtInSuppression = nil
                storage.saveLedger(ledger)
            }
        }

        if shouldApplyAutoLowPowerNow && !ledger.batteryLowPower.ownedByApp && !ledger.batteryLowPower.pendingRestore {
            refreshSnapshot(includeCustomPmset: true)
            _ = ensureLowPowerForCurrentSource(allowInteractivePrompt: false)
        }

        evaluateThermalAndBatteryHazards()
        syncVirtualDisplayIfNeeded()
        emitState()
    }

    // MARK: - Public User Actions

    @discardableResult
    func startCaffeine(
        durationSeconds: TimeInterval?,
        preserveExistingTimerIfActive: Bool = false,
        allowInteractivePrompt: Bool = true,
        preauthorizedSleepDisabledOn: Bool = false
    ) -> Result<Void, PowerEngineError> {
        if isRemovingSudoers {
            return .failure(.permissionMissing("正在移除免密规则，请稍后再开启咖啡因模式。"))
        }

        let prevClosed = lastClamshellClosed
        refreshSnapshot(includeCustomPmset: true)
        isSystemSleeping = false
        applyClamshellEdgeIfChanged(prevClosed: prevClosed, triggerClosedLidActions: false)

        if preferences.protectOnCriticalThermal && snapshot.thermalPressure == .critical {
            if preauthorizedSleepDisabledOn && snapshot.sleepDisabled == .yes {
                ledger.sleepDisabled = ManagedResourceRecord(
                    ownedByApp: true,
                    originalValue: false,
                    appliedValue: true,
                    lastVerifiedValue: true,
                    pendingRestore: true
                )
                _ = clearOwnedSleepDisabled(allowInteractivePrompt: false, forceIfExternal: true)
                storage.saveLedger(ledger)
                emitState()
            }
            return .failure(.permissionMissing("当前系统处于危急过热状态，请先冷却后再开启咖啡因模式。"))
        }
        if preferences.protectOnLowBattery,
           snapshot.powerSource == .battery,
           let pct = snapshot.batteryPercent,
           pct <= preferences.lowBatteryThreshold {
            if preauthorizedSleepDisabledOn && snapshot.sleepDisabled == .yes {
                ledger.sleepDisabled = ManagedResourceRecord(
                    ownedByApp: true,
                    originalValue: false,
                    appliedValue: true,
                    lastVerifiedValue: true,
                    pendingRestore: true
                )
                _ = clearOwnedSleepDisabled(allowInteractivePrompt: false, forceIfExternal: true)
                storage.saveLedger(ledger)
                emitState()
            }
            return .failure(.permissionMissing("当前电池电量仅 \(pct)%（低于 \(preferences.lowBatteryThreshold)% 保护阈值），请先接电或在设置中关闭低电保护。"))
        }

        // Capture full previous state BEFORE mutating protectionLocked/cooldown so failure/cancel preserves it
        let previousLedger = ledger
        let previousMonoDeadline = monotonicDeadline

        // Already in caffeine mode: update timer only (preserve existing timer when clicking checked caffeine item)
        if ledger.mode == .caffeine && snapshot.sleepDisabled == .yes {
            if ledger.protectionLocked {
                ledger.protectionLocked = false
                ledger.protectionReason = nil
                ledger.pendingCooldownLowPowerRestore = false
                ledger.cooldownStartedEpoch = nil
                ledger.pendingEmergencySleep = false
            }
            let hasUnexpiredTimer = (monotonicDeadline != nil || ledger.deadlineEpoch != nil) && !isCurrentDeadlineExpired()
            if !preserveExistingTimerIfActive || durationSeconds != nil || !hasUnexpiredTimer {
                updateDeadline(durationSeconds: durationSeconds)
            }
            if !isCurrentDeadlineExpired() {
                ledger.sleepDisabled.pendingRestore = false
                ledger.pendingEmergencySleep = false
            }
            if shouldApplyAutoLowPowerNow {
                _ = ensureLowPowerForCurrentSource(allowInteractivePrompt: allowInteractivePrompt)
            } else if !ledger.pendingCooldownLowPowerRestore && hasManagedOrPendingLowPower {
                _ = restoreManagedLowPowerModes(allowInteractivePrompt: allowInteractivePrompt)
            }
            suppressVirtualDisplayRetryUntilReset = false
            syncVirtualDisplayIfNeeded()
            lastClamshellClosed = snapshot.clamshellClosed
            storage.saveLedger(ledger)
            emitState()
            return .success(())
        }

        // Persist intent BEFORE touching system state
        ledger.sessionID = UUID()
        ledger.mode = .caffeine
        ledger.conflictNotice = nil
        ledger.protectionLocked = false
        ledger.protectionReason = nil
        ledger.pendingCooldownLowPowerRestore = false
        ledger.cooldownStartedEpoch = nil
        ledger.pendingEmergencySleep = false
        updateDeadline(durationSeconds: durationSeconds)

        let wasExternallyDisabled = (snapshot.sleepDisabled == .yes && !previousLedger.sleepDisabled.ownedByApp && !preauthorizedSleepDisabledOn)
        if !wasExternallyDisabled {
            ledger.sleepDisabled = ManagedResourceRecord(
                ownedByApp: true,
                originalValue: false,
                appliedValue: true,
                lastVerifiedValue: preauthorizedSleepDisabledOn ? true : nil,
                pendingRestore: false
            )
        } else {
            ledger.sleepDisabled.pendingRestore = false
        }
        storage.saveLedger(ledger)

        if snapshot.sleepDisabled != .yes {
            let res = backend.executePowerCommand(.disableSleepOn, allowInteractivePrompt: allowInteractivePrompt)
            switch res {
            case .success:
                ledger.sleepDisabled.lastVerifiedValue = true
                snapshot.sleepDisabled = .yes
            case .failure(let err):
                if case .verificationMismatch = err {
                    refreshSnapshot(includeCustomPmset: false)
                    if snapshot.sleepDisabled != .no {
                        // Hardware actually applied SleepDisabled=1 (or unreadable): do NOT wipe ownership/orphan it
                        ledger = previousLedger
                        monotonicDeadline = previousMonoDeadline
                        ledger.sleepDisabled = ManagedResourceRecord(
                            ownedByApp: true,
                            originalValue: previousLedger.sleepDisabled.originalValue ?? false,
                            appliedValue: true,
                            lastVerifiedValue: snapshot.sleepDisabled == .yes ? true : nil,
                            pendingRestore: true
                        )
                        ledger.conflictNotice = "开启咖啡因模式校验异常，已标记待恢复以避免禁睡残留。"
                        storage.saveLedger(ledger)
                        emitState()
                        return .failure(err)
                    }
                }
                ledger = previousLedger
                monotonicDeadline = previousMonoDeadline
                storage.saveLedger(ledger)
                emitState()
                return .failure(err)
            }
        }

        externalResetHealUptimes.removeAll()
        suppressVirtualDisplayRetryUntilReset = false

        // Key design: while lid is OPEN or on AC, keep full speed (do NOT enable low power).
        // Only if lid is ALREADY closed on battery when enabled, engage battery low power.
        syncVirtualDisplayIfNeeded()
        if snapshot.clamshellClosed == .yes {
            if shouldApplyAutoLowPowerNow {
                _ = ensureLowPowerForCurrentSource(allowInteractivePrompt: allowInteractivePrompt)
            } else if hasManagedOrPendingLowPower {
                _ = restoreManagedLowPowerModes(allowInteractivePrompt: allowInteractivePrompt)
            }
            if !backend.virtualDisplayDriver.hasAnyNonBuiltInOnlineDisplay() {
                _ = backend.requestDisplaySleep()
            }
        } else if hasManagedOrPendingLowPower {
            _ = restoreManagedLowPowerModes(allowInteractivePrompt: allowInteractivePrompt)
        }

        refreshSnapshot(includeCustomPmset: true)
        lastClamshellClosed = snapshot.clamshellClosed
        evaluateThermalAndBatteryHazards()
        syncVirtualDisplayIfNeeded()
        storage.saveLedger(ledger)
        emitState()
        return .success(())
    }

    @discardableResult
    func stopToNormal(allowInteractivePrompt: Bool = true) -> Result<Void, PowerEngineError> {
        let prevClosed = lastClamshellClosed
        refreshSnapshot(includeCustomPmset: true)
        isSystemSleeping = false
        applyClamshellEdgeIfChanged(prevClosed: prevClosed, triggerClosedLidActions: false)

        if ledger.sleepDisabled.ownedByApp || ledger.sleepDisabled.pendingRestore || snapshot.sleepDisabled == .yes {
            let wasPendingRestore = ledger.sleepDisabled.pendingRestore
            let clearRes = clearOwnedSleepDisabled(allowInteractivePrompt: allowInteractivePrompt, forceIfExternal: true)
            if case .failure(let err) = clearRes {
                // If we remain in active unexpired caffeine (e.g., user cancelled stop or sudoers missing),
                // do not poison sleepDisabled.pendingRestore or tick() will silently kill SleepDisabled mid-session.
                if ledger.mode == .caffeine && !isCurrentDeadlineExpired() {
                    ledger.sleepDisabled.pendingRestore = wasPendingRestore
                } else if ledger.mode == .normal && !ledger.sleepDisabled.ownedByApp && !wasPendingRestore && err == .cancelled {
                    ledger.sleepDisabled.pendingRestore = false
                }
                storage.saveLedger(ledger)
                emitState()
                return .failure(err)
            }
        }

        ledger.conflictNotice = nil
        pendingPostDisconnectSleepConfirm = false
        _ = restoreManagedLowPowerModes(allowInteractivePrompt: allowInteractivePrompt)

        ledger.mode = .normal
        ledger.deadlineEpoch = nil
        monotonicDeadline = nil
        ledger.protectionLocked = false
        ledger.protectionReason = nil
        ledger.pendingCooldownLowPowerRestore = false
        ledger.cooldownStartedEpoch = nil
        ledger.pendingEmergencySleep = false
        thermalWarningBanner = nil
        lowBatteryWarningBanner = nil
        lastDisplayWakeHint = nil
        externalResetHealUptimes.removeAll()
        suppressVirtualDisplayRetryUntilReset = false
        syncVirtualDisplayIfNeeded()

        let postStopPrevClosed = lastClamshellClosed
        refreshSnapshot(includeCustomPmset: true)
        applyClamshellEdgeIfChanged(prevClosed: postStopPrevClosed, triggerClosedLidActions: false)
        storage.saveLedger(ledger)
        emitState()
        return .success(())
    }

    func beginSudoersRemoval() -> Bool {
        guard !isRemovingSudoers,
              !ledger.hasAnyPendingRestore,
              ledger.mode == .normal,
              sudoers.managedEntryPresent else {
            return false
        }
        isRemovingSudoers = true
        emitState()
        return true
    }

    func endSudoersRemoval() {
        isRemovingSudoers = false
        emitState()
    }

    /// Record a privileged command executed interactively off engineQueue so ledger/snapshot stay consistent.
    func recordInteractiveCommandSuccess(_ command: PowerCommand) {
        switch command {
        case .disableSleepOff:
            ledger.sleepDisabled = ManagedResourceRecord()
            snapshot.sleepDisabled = .no
        case .disableSleepOn:
            ledger.sleepDisabled.ownedByApp = true
            ledger.sleepDisabled.appliedValue = true
            ledger.sleepDisabled.lastVerifiedValue = true
            ledger.sleepDisabled.pendingRestore = false
            snapshot.sleepDisabled = .yes
        case .batteryLowPowerOff:
            ledger.batteryLowPower = ManagedResourceRecord()
            var cfg = snapshot.customConfig ?? PmsetCustomConfig()
            cfg.batteryLowPowerMode = false
            snapshot.customConfig = cfg
        case .batteryLowPowerOn:
            ledger.batteryLowPower.ownedByApp = true
            ledger.batteryLowPower.appliedValue = true
            ledger.batteryLowPower.lastVerifiedValue = true
            ledger.batteryLowPower.pendingRestore = false
            var cfg = snapshot.customConfig ?? PmsetCustomConfig()
            cfg.batteryLowPowerMode = true
            snapshot.customConfig = cfg
        case .acLowPowerOff:
            ledger.acLowPower = ManagedResourceRecord()
            var cfg = snapshot.customConfig ?? PmsetCustomConfig()
            cfg.acLowPowerMode = false
            snapshot.customConfig = cfg
        case .acLowPowerOn:
            ledger.acLowPower.ownedByApp = true
            ledger.acLowPower.appliedValue = true
            ledger.acLowPower.lastVerifiedValue = true
            ledger.acLowPower.pendingRestore = false
            var cfg = snapshot.customConfig ?? PmsetCustomConfig()
            cfg.acLowPowerMode = true
            snapshot.customConfig = cfg
        }
        storage.saveLedger(ledger)
        emitState()
    }

    /// Reconcile against actual hardware state when an interactive osascript command returns an error
    /// (especially `.verificationMismatch`) so hardware mutations are never orphaned from the ledger.
    func reconcileInteractiveCommandFailure(_ command: PowerCommand, error: PowerEngineError) -> Result<Void, PowerEngineError> {
        guard case .verificationMismatch = error else {
            return .failure(error)
        }
        switch command {
        case .disableSleepOn:
            refreshSnapshot(includeCustomPmset: false)
            if snapshot.sleepDisabled != .no {
                ledger.sleepDisabled = ManagedResourceRecord(
                    ownedByApp: true,
                    originalValue: ledger.sleepDisabled.originalValue ?? false,
                    appliedValue: true,
                    lastVerifiedValue: snapshot.sleepDisabled == .yes ? true : nil,
                    pendingRestore: true
                )
                ledger.conflictNotice = "管理员授权开启禁睡后校验异常，已标记待恢复以避免禁睡残留。"
                storage.saveLedger(ledger)
                emitState()
            }
            return .failure(error)

        case .disableSleepOff:
            refreshSnapshot(includeCustomPmset: false)
            if snapshot.sleepDisabled == .no {
                ledger.sleepDisabled = ManagedResourceRecord()
                storage.saveLedger(ledger)
                emitState()
                return .success(())
            }
            ledger.sleepDisabled.pendingRestore = true
            storage.saveLedger(ledger)
            emitState()
            return .failure(error)

        case .batteryLowPowerOff:
            refreshSnapshot(includeCustomPmset: true)
            if snapshot.customConfig?.batteryLowPowerMode == false {
                ledger.batteryLowPower = ManagedResourceRecord()
                storage.saveLedger(ledger)
                emitState()
                return .success(())
            }
            ledger.batteryLowPower.pendingRestore = true
            storage.saveLedger(ledger)
            emitState()
            return .failure(error)

        case .acLowPowerOff:
            refreshSnapshot(includeCustomPmset: true)
            if snapshot.customConfig?.acLowPowerMode == false {
                ledger.acLowPower = ManagedResourceRecord()
                storage.saveLedger(ledger)
                emitState()
                return .success(())
            }
            ledger.acLowPower.pendingRestore = true
            storage.saveLedger(ledger)
            emitState()
            return .failure(error)

        case .batteryLowPowerOn, .acLowPowerOn:
            refreshSnapshot(includeCustomPmset: true)
            emitState()
            return .failure(error)
        }
    }

    func pendingInteractiveLowPowerRestoreCommands() -> [PowerCommand] {
        var cmds: [PowerCommand] = []
        if ledger.batteryLowPower.pendingRestore && ledger.batteryLowPower.originalValue == false {
            cmds.append(.batteryLowPowerOff)
        }
        if ledger.acLowPower.pendingRestore && ledger.acLowPower.originalValue == false {
            cmds.append(.acLowPowerOff)
        }
        return cmds
    }

    func needsInteractiveSleepDisableOn() -> Bool {
        guard !isRemovingSudoers else { return false }
        if preferences.protectOnCriticalThermal && snapshot.thermalPressure == .critical {
            return false
        }
        if preferences.protectOnLowBattery,
           snapshot.powerSource == .battery,
           let pct = snapshot.batteryPercent,
           pct <= preferences.lowBatteryThreshold {
            return false
        }
        return snapshot.sleepDisabled != .yes
    }

    func needsInteractiveSleepDisableOff() -> Bool {
        snapshot.sleepDisabled != .no
    }

    @discardableResult
    func requestDisplaySleepNow() -> Result<Void, PowerEngineError> {
        lastDisplaySleepRequestUptime = backend.monotonicUptime()
        lastDisplayWakeHint = nil
        let res = backend.requestDisplaySleep()
        emitState()
        return res
    }

    func targetLowPowerCommand(forEnabled enabled: Bool) -> PowerCommand? {
        switch snapshot.powerSource {
        case .battery:
            return enabled ? .batteryLowPowerOn : .batteryLowPowerOff
        case .ac:
            return enabled ? .acLowPowerOn : .acLowPowerOff
        case .ups, .unknown:
            return nil
        }
    }

    /// Toggle macOS system Low Power Mode for the current power source on behalf of the user.
    @discardableResult
    func toggleSystemLowPowerMode(
        allowInteractivePrompt: Bool = true
    ) -> (targetEnabled: Bool, command: PowerCommand?, result: Result<Void, PowerEngineError>) {
        refreshSnapshot(includeCustomPmset: true)
        let targetEnabled = !snapshot.activeLowPowerMode
        let cmd = targetLowPowerCommand(forEnabled: targetEnabled)
        let result = applySystemLowPowerMode(targetEnabled, command: cmd, allowInteractivePrompt: allowInteractivePrompt)
        return (targetEnabled, cmd, result)
    }

    /// Explicitly set macOS system Low Power Mode for the current power source on behalf of the user.
    /// Clears LidAwake's temporary ownership/pending-restore ledger for that power source so
    /// subsequent lid-open or Normal-mode transitions respect the user's explicit choice.
    @discardableResult
    func setSystemLowPowerMode(
        _ enabled: Bool,
        allowInteractivePrompt: Bool = true
    ) -> Result<Void, PowerEngineError> {
        refreshSnapshot(includeCustomPmset: true)
        let cmd = targetLowPowerCommand(forEnabled: enabled)
        return applySystemLowPowerMode(enabled, command: cmd, allowInteractivePrompt: allowInteractivePrompt)
    }

    private func applySystemLowPowerMode(
        _ enabled: Bool,
        command: PowerCommand?,
        allowInteractivePrompt: Bool
    ) -> Result<Void, PowerEngineError> {
        guard let cmd = command else {
            return .failure(.commandFailed(
                command: "lowpowermode",
                exitCode: -1,
                detail: "当前电源状态为「\(snapshot.powerSource.displayText)」，无法确定应切换电池还是插电低电量模式。"
            ))
        }

        let res = backend.executePowerCommand(cmd, allowInteractivePrompt: allowInteractivePrompt)
        switch res {
        case .success:
            applyManualLowPowerCommandResult(cmd)
            return .success(())
        case .failure(let err):
            if case .verificationMismatch = err {
                return reconcileManualLowPowerCommandFailure(cmd, error: err)
            }
            return .failure(err)
        }
    }

    /// Record a user-initiated interactive Low Power Mode command executed off engineQueue.
    func recordManualLowPowerCommandSuccess(_ command: PowerCommand) {
        applyManualLowPowerCommandResult(command)
    }

    /// Reconcile against actual hardware state when a user-initiated Low Power Mode command
    /// returns `.verificationMismatch`.
    func reconcileManualLowPowerCommandFailure(
        _ command: PowerCommand,
        error: PowerEngineError
    ) -> Result<Void, PowerEngineError> {
        guard case .verificationMismatch = error else {
            return .failure(error)
        }
        refreshSnapshot(includeCustomPmset: true)
        let matched: Bool
        switch command {
        case .batteryLowPowerOn:
            matched = (snapshot.customConfig?.batteryLowPowerMode == true)
        case .batteryLowPowerOff:
            matched = (snapshot.customConfig?.batteryLowPowerMode == false)
        case .acLowPowerOn:
            matched = (snapshot.customConfig?.acLowPowerMode == true)
        case .acLowPowerOff:
            matched = (snapshot.customConfig?.acLowPowerMode == false)
        case .disableSleepOn, .disableSleepOff:
            return .failure(error)
        }
        if matched {
            applyManualLowPowerCommandResult(command)
            return .success(())
        }
        emitState()
        return .failure(error)
    }

    private func applyManualLowPowerCommandResult(_ command: PowerCommand) {
        refreshSnapshot(includeCustomPmset: true)
        var cfg = snapshot.customConfig ?? PmsetCustomConfig()
        switch command {
        case .batteryLowPowerOn:
            ledger.batteryLowPower = ManagedResourceRecord()
            cfg.batteryLowPowerMode = true
            if snapshot.powerSource == .battery {
                snapshot.activeLowPowerMode = true
            }
        case .batteryLowPowerOff:
            ledger.batteryLowPower = ManagedResourceRecord()
            cfg.batteryLowPowerMode = false
            if snapshot.powerSource == .battery {
                snapshot.activeLowPowerMode = false
            }
        case .acLowPowerOn:
            ledger.acLowPower = ManagedResourceRecord()
            cfg.acLowPowerMode = true
            if snapshot.powerSource == .ac {
                snapshot.activeLowPowerMode = true
            }
        case .acLowPowerOff:
            ledger.acLowPower = ManagedResourceRecord()
            cfg.acLowPowerMode = false
            if snapshot.powerSource == .ac {
                snapshot.activeLowPowerMode = false
            }
        case .disableSleepOn, .disableSleepOff:
            return
        }
        snapshot.customConfig = cfg
        if !ledger.batteryLowPower.ownedByApp && !ledger.batteryLowPower.pendingRestore
            && !ledger.acLowPower.ownedByApp && !ledger.acLowPower.pendingRestore {
            ledger.pendingCooldownLowPowerRestore = false
            ledger.cooldownStartedEpoch = nil
        }
        storage.saveLedger(ledger)
        emitState()
    }

    /// Switch back to Normal mode (restore LPM & clear SleepDisabled), restore physical display, and sleep immediately.
    @discardableResult
    func sleepNow(allowInteractivePrompt: Bool = true) -> Result<Void, PowerEngineError> {
        let stopRes = stopToNormal(allowInteractivePrompt: allowInteractivePrompt)
        if case .failure(let err) = stopRes {
            return .failure(err)
        }
        isSystemSleeping = true
        pendingPostDisconnectSleepConfirm = false
        teardownVirtualDisplay(requestSleepAfterDisconnect: false)
        activeRemoteControlClient = nil
        lastRemoteControlSeenUptime = nil
        localInputOverrideActive = false
        virtualDisplayStatus = standbyStatusForCurrentMode()
        emitState()
        let sleepRes = backend.requestSystemSleep()
        if case .failure = sleepRes {
            isSystemSleeping = false
            syncVirtualDisplayIfNeeded()
            emitState()
        }
        return sleepRes
    }

    func handleSystemWillSleep() {
        isSystemSleeping = true
        pendingPostDisconnectSleepConfirm = false
        teardownVirtualDisplay(requestSleepAfterDisconnect: false)
        activeRemoteControlClient = nil
        lastRemoteControlSeenUptime = nil
        localInputOverrideActive = false
        virtualDisplayStatus = standbyStatusForCurrentMode()
        emitState()
    }

    func handleScreenLockStateChanged() {
        refreshSnapshot(includeCustomPmset: false)
        let wasLocked = cachedScreenLocked
        cachedScreenLocked = backend.isScreenLocked()

        guard !isSystemSleeping,
              !ledger.protectionLocked,
              preferences.clamshellVirtualDisplayMode == .autoOnRemote else {
            return
        }
        if wasLocked && !cachedScreenLocked && snapshot.clamshellClosed != .yes,
           backend.readActiveRemoteControlClient() != nil,
           backend.secondsSinceLastHIDInput() < 3.0 {
            localInputOverrideActive = true
            pendingPostDisconnectSleepConfirm = false
        }
        let prevStatus = virtualDisplayStatus
        syncVirtualDisplayIfNeeded()
        if virtualDisplayStatus != prevStatus {
            emitState()
        }
    }

    /// Invoked when genuine local physical keyboard/trackpad/mouse input is detected while open-lid remote virtual display is active.
    func handleLocalHardwareInputDetected() {
        let prevClosed = lastClamshellClosed
        refreshSnapshot(includeCustomPmset: false)
        applyClamshellEdgeIfChanged(prevClosed: prevClosed, triggerClosedLidActions: false)
        guard preferences.clamshellVirtualDisplayMode == .autoOnRemote,
              !ledger.protectionLocked,
              !isSystemSleeping,
              snapshot.clamshellClosed != .yes,
              virtualDisplayStatus.isActive else {
            return
        }
        localInputOverrideActive = true
        pendingPostDisconnectSleepConfirm = false
        let client = activeRemoteControlClient
        teardownVirtualDisplay(requestSleepAfterDisconnect: false)
        virtualDisplayStatus = .standbyLocalInputOverride(remoteClient: client)
        emitState()
    }

    func confirmPostDisconnectDisplaySleepIfNeeded() {
        guard pendingPostDisconnectSleepConfirm else { return }
        pendingPostDisconnectSleepConfirm = false
        let prevClosed = lastClamshellClosed
        refreshSnapshot(includeCustomPmset: false)
        applyClamshellEdgeIfChanged(prevClosed: prevClosed, triggerClosedLidActions: false)
        guard !isSystemSleeping,
              !ledger.protectionLocked,
              !virtualDisplayStatus.isActive,
              !localInputOverrideActive,
              !backend.virtualDisplayDriver.hasAnyNonBuiltInOnlineDisplay(),
              backend.readActiveRemoteControlClient() == nil else {
            return
        }
        if prevClosed == .yes && snapshot.clamshellClosed == .no {
            return
        }
        _ = backend.requestDisplaySleep()
    }

    func updatePreferences(_ mutate: (inout LidAwakePreferences) -> Void) {
        isSystemSleeping = false
        let oldMode = preferences.clamshellVirtualDisplayMode
        let oldSpec = preferences.virtualDisplaySpec
        let oldAutoLowPower = preferences.autoLowPower
        mutate(&preferences)
        storage.savePreferences(preferences)
        if oldMode != preferences.clamshellVirtualDisplayMode {
            localInputOverrideActive = false
        }
        if oldMode != preferences.clamshellVirtualDisplayMode || oldSpec != preferences.virtualDisplaySpec {
            suppressVirtualDisplayRetryUntilReset = false
        }
        if oldAutoLowPower != preferences.autoLowPower {
            if shouldApplyAutoLowPowerNow {
                refreshSnapshot(includeCustomPmset: true)
                _ = ensureLowPowerForCurrentSource(allowInteractivePrompt: false)
            } else if !ledger.pendingCooldownLowPowerRestore && hasManagedOrPendingLowPower {
                _ = restoreManagedLowPowerModes(allowInteractivePrompt: false)
            }
        }
        evaluateThermalAndBatteryHazards()
        syncVirtualDisplayIfNeeded()
        emitState()
    }

    func shutdownForTermination() {
        isSystemSleeping = false
        pendingPostDisconnectSleepConfirm = false
        teardownVirtualDisplay(requestSleepAfterDisconnect: false)
        activeRemoteControlClient = nil
        lastRemoteControlSeenUptime = nil
        localInputOverrideActive = false
        virtualDisplayStatus = standbyStatusForCurrentMode()
    }

    func handleDisplayReconfiguration() {
        refreshSnapshot(includeCustomPmset: false)
        syncVirtualDisplayIfNeeded()
        emitState()
    }

    func handleVirtualDisplayUnexpectedTermination() {
        refreshSnapshot(includeCustomPmset: false)
        if !backend.virtualDisplayDriver.isBuiltInDisplaySuppressed {
            if ledger.builtInSuppression != nil {
                ledger.builtInSuppression = nil
                storage.saveLedger(ledger)
            }
        }
        // Guard against stale async callbacks arriving after lid open, mode switch, disable, protection lock, external screen attach, or fresh remount.
        let modeAllowsCurrentState: Bool
        switch preferences.clamshellVirtualDisplayMode {
        case .off:
            modeAllowsCurrentState = false
        case .autoOnRemote:
            modeAllowsCurrentState = !localInputOverrideActive
        case .alwaysOnClosed:
            modeAllowsCurrentState = (ledger.mode == .caffeine && snapshot.clamshellClosed == .yes)
        }
        guard modeAllowsCurrentState,
              !ledger.protectionLocked,
              backend.virtualDisplayDriver.activeDisplayID == nil,
              !backend.virtualDisplayDriver.hasOtherNonBuiltInOnlineDisplay(excluding: nil) else {
            return
        }
        suppressVirtualDisplayRetryUntilReset = true
        virtualDisplayStatus = .failed("虚拟屏已被系统断开，请重新开合盖或重开开关")
        emitState()
    }

    func clearBanner() {
        ledger.conflictNotice = nil
        if !ledger.protectionLocked {
            ledger.protectionReason = nil
        }
        lastDisplayWakeHint = nil
        storage.saveLedger(ledger)
        emitState()
    }

    func refresh(includeCustomPmset: Bool = false) {
        sudoers = backend.inspectSudoers()
        let prevClosed = lastClamshellClosed
        refreshSnapshot(includeCustomPmset: includeCustomPmset)
        guardCaffeineAgainstExternalReset()
        applyClamshellEdgeIfChanged(prevClosed: prevClosed, triggerClosedLidActions: true)
        syncVirtualDisplayIfNeeded()
        emitState()
    }

    // MARK: - System Event Handlers

    private func standbyStatusForCurrentMode() -> VirtualDisplayRuntimeStatus {
        switch preferences.clamshellVirtualDisplayMode {
        case .off:
            return .disabled
        case .autoOnRemote:
            return .standbyWaitingForRemote
        case .alwaysOnClosed:
            return (ledger.mode == .caffeine) ? .standbyOpenLid : .standbyNormalMode
        }
    }

    /// Single source of truth for lid open/close edges so `refresh()`, `pollRemoteControlSession()`,
    /// `handleScreensDidWake()`, and `handleRootDomainChanged()` never swallow lid-open takeover or closed-lid LPM/sleep.
    private func applyClamshellEdgeIfChanged(prevClosed: TriStateBool, triggerClosedLidActions: Bool) {
        if prevClosed != .yes && snapshot.clamshellClosed == .yes {
            localInputOverrideActive = false
            suppressVirtualDisplayRetryUntilReset = false
            if triggerClosedLidActions || ledger.mode != .caffeine {
                lastClamshellClosed = .yes
            }
            if triggerClosedLidActions && ledger.mode == .caffeine && !isSystemSleeping {
                syncVirtualDisplayIfNeeded()
                if !backend.virtualDisplayDriver.hasAnyNonBuiltInOnlineDisplay() {
                    let nowUptime = backend.monotonicUptime()
                    if nowUptime - lastLidCloseDisplaySleepUptime > 3.0 {
                        lastLidCloseDisplaySleepUptime = nowUptime
                        _ = backend.requestDisplaySleep()
                    }
                }
                if shouldApplyAutoLowPowerNow {
                    refreshSnapshot(includeCustomPmset: true)
                    _ = ensureLowPowerForCurrentSource(allowInteractivePrompt: false)
                }
            }
            return
        }

        lastClamshellClosed = snapshot.clamshellClosed

        if prevClosed == .yes && snapshot.clamshellClosed == .no {
            isSystemSleeping = false
            pendingPostDisconnectSleepConfirm = false
            suppressVirtualDisplayRetryUntilReset = false
            if preferences.clamshellVirtualDisplayMode == .autoOnRemote,
               (virtualDisplayStatus.isActive || activeRemoteControlClient != nil) {
                localInputOverrideActive = true
            }
            if ledger.mode == .caffeine,
               !ledger.pendingCooldownLowPowerRestore,
               hasManagedOrPendingLowPower {
                _ = restoreManagedLowPowerModes(allowInteractivePrompt: false)
                refreshSnapshot(includeCustomPmset: true)
            }
        }
    }

    func handleRootDomainChanged() {
        let prevClosed = lastClamshellClosed
        refreshSnapshot(includeCustomPmset: false)
        cachedScreenLocked = backend.isScreenLocked()

        // Immediately defend active caffeine mode if an external daemon (e.g., UURemote) resets SleepDisabled to 0
        guardCaffeineAgainstExternalReset()

        applyClamshellEdgeIfChanged(prevClosed: prevClosed, triggerClosedLidActions: true)

        // Ensure open-lid LPM restore even if prevClosed was already .no/.unknown due to a prior race.
        if ledger.mode == .caffeine,
           snapshot.clamshellClosed == .no,
           !ledger.pendingCooldownLowPowerRestore,
           hasManagedOrPendingLowPower {
            _ = restoreManagedLowPowerModes(allowInteractivePrompt: false)
            refreshSnapshot(includeCustomPmset: true)
        }

        syncVirtualDisplayIfNeeded()
        emitState()
    }

    func handlePowerSourceChanged() {
        refreshSnapshot(includeCustomPmset: false)

        // Never disable caffeine on unplug.
        // Auto low power applies only when lid is closed on battery in caffeine mode; plugging into AC restores it immediately.
        if shouldApplyAutoLowPowerNow {
            refreshSnapshot(includeCustomPmset: true)
            _ = ensureLowPowerForCurrentSource(allowInteractivePrompt: false)
        } else if !ledger.pendingCooldownLowPowerRestore && hasManagedOrPendingLowPower {
            _ = restoreManagedLowPowerModes(allowInteractivePrompt: false)
        }

        evaluateThermalAndBatteryHazards()
        emitState()
    }

    func handleThermalChanged(_ pressure: ThermalPressure) {
        snapshot.thermalPressure = pressure
        evaluateThermalAndBatteryHazards()
        emitState()
    }

    func handleLowPowerStateChanged() {
        refreshSnapshot(includeCustomPmset: true)
        emitState()
    }

    func handleScreensDidWake() {
        // Screen woke -> system is no longer sleeping; refresh clamshell & lock-screen state via unified edge handler.
        isSystemSleeping = false
        let prevClosed = lastClamshellClosed
        refreshSnapshot(includeCustomPmset: false)
        cachedScreenLocked = backend.isScreenLocked()
        applyClamshellEdgeIfChanged(prevClosed: prevClosed, triggerClosedLidActions: false)

        // Immediate auto-mount hook in BOTH Normal and Caffeine modes: if a sleeping screen was woken by an incoming
        // remote session (e.g., UU Remote), mount the virtual display and shut off the physical built-in panel right away.
        if !ledger.protectionLocked,
           preferences.clamshellVirtualDisplayMode == .autoOnRemote {
            syncVirtualDisplayIfNeeded()
        }

        let elapsed = backend.monotonicUptime() - lastDisplaySleepRequestUptime
        if elapsed >= 0 && elapsed < 15.0 {
            let preventers = backend.readDisplaySleepPreventers()
            if !preventers.isEmpty {
                lastDisplayWakeHint = "屏幕刚被唤醒（活跃防熄屏进程：\(preventers.prefix(3).joined(separator: "、"))）"
            }
        }
        emitState()
    }

    /// Lightweight periodic poll invoked in `.autoOnRemote` while remote virtual display / local override is active,
    /// or while closed-lid caffeine is waiting for a remote session.
    func pollRemoteControlSession() {
        guard !isSystemSleeping,
              !ledger.protectionLocked,
              preferences.clamshellVirtualDisplayMode == .autoOnRemote else {
            return
        }
        let prevClosed = lastClamshellClosed
        refreshSnapshot(includeCustomPmset: false)
        applyClamshellEdgeIfChanged(prevClosed: prevClosed, triggerClosedLidActions: true)

        let prevStatus = virtualDisplayStatus
        syncVirtualDisplayIfNeeded()
        if virtualDisplayStatus != prevStatus {
            emitState()
        }
    }

    func handleSystemDidWake() {
        isSystemSleeping = false
        let prevClosed = lastClamshellClosed
        refreshSnapshot(includeCustomPmset: true)
        cachedScreenLocked = backend.isScreenLocked()
        applyClamshellEdgeIfChanged(prevClosed: prevClosed, triggerClosedLidActions: false)
        if ledger.pendingCooldownLowPowerRestore && snapshot.thermalPressure <= .fair {
            if ledger.cooldownStartedEpoch == nil {
                ledger.cooldownStartedEpoch = backend.nowDate().timeIntervalSince1970
                storage.saveLedger(ledger)
            }
        }
        syncVirtualDisplayIfNeeded()
        emitState()
    }

    func tick() {
        refreshSnapshot(includeCustomPmset: false)
        var attemptedSleepDisabledClearThisTick = false

        if ledger.mode == .caffeine {
            if isCurrentDeadlineExpired() {
                attemptedSleepDisabledClearThisTick = true
                handleDeadlineExpired()
            } else {
                guardCaffeineAgainstExternalReset()
            }
        }

        let canAutoClearSleepDisabled = (ledger.mode != .caffeine || isCurrentDeadlineExpired())
        if !attemptedSleepDisabledClearThisTick && canAutoClearSleepDisabled
            && (ledger.sleepDisabled.pendingRestore || (ledger.protectionLocked && snapshot.sleepDisabled == .yes)) {
            let clearRes = clearOwnedSleepDisabled(allowInteractivePrompt: false, forceIfExternal: true)
            if case .success = clearRes {
                retryPendingEmergencySleepIfNeeded()
            }
            storage.saveLedger(ledger)
        } else if ledger.pendingEmergencySleep && snapshot.sleepDisabled == .no {
            retryPendingEmergencySleepIfNeeded()
        }

        if ledger.pendingCooldownLowPowerRestore {
            if snapshot.thermalPressure <= .fair {
                let now = backend.nowDate().timeIntervalSince1970
                if let start = ledger.cooldownStartedEpoch {
                    if now - start >= Self.cooldownRestoreDelay {
                        ledger.pendingCooldownLowPowerRestore = false
                        ledger.cooldownStartedEpoch = nil
                        _ = restoreManagedLowPowerModes(allowInteractivePrompt: false)
                        storage.saveLedger(ledger)
                    }
                } else {
                    ledger.cooldownStartedEpoch = now
                    storage.saveLedger(ledger)
                }
            } else {
                ledger.cooldownStartedEpoch = nil
                storage.saveLedger(ledger)
            }
        }

        if !shouldHoldManagedLowPower && hasManagedOrPendingLowPower {
            _ = restoreManagedLowPowerModes(allowInteractivePrompt: false)
        } else if !ledger.pendingCooldownLowPowerRestore && hasManagedOrPendingACLowPower {
            _ = restoreManagedLowPowerModes(allowInteractivePrompt: false, includeBattery: false)
        }

        if !isSystemSleeping && shouldApplyAutoLowPowerNow && !ledger.batteryLowPower.ownedByApp && !ledger.batteryLowPower.pendingRestore {
            refreshSnapshot(includeCustomPmset: true)
            _ = ensureLowPowerForCurrentSource(allowInteractivePrompt: false)
        }

        if let pendingSuppression = ledger.builtInSuppression,
           backend.virtualDisplayDriver.activeDisplayID == nil {
            if backend.virtualDisplayDriver.restoreBuiltInDisplayIfNeeded(record: pendingSuppression) {
                ledger.builtInSuppression = nil
                storage.saveLedger(ledger)
            }
        }

        evaluateThermalAndBatteryHazards()
        syncVirtualDisplayIfNeeded()
        emitState()
    }

    // MARK: - Internal Helpers

    private func guardCaffeineAgainstExternalReset() {
        guard ledger.mode == .caffeine,
              !ledger.protectionLocked,
              snapshot.sleepDisabled == .no else {
            return
        }

        // Do not heal if timed session already expired
        if isCurrentDeadlineExpired() {
            handleDeadlineExpired()
            return
        }

        let now = backend.monotonicUptime()
        externalResetHealUptimes.removeAll { now - $0 > 60.0 }

        if externalResetHealUptimes.count >= Self.maxHealsPerMinute {
            // Circuit breaker: external daemon is aggressively fighting over SleepDisabled
            ledger.mode = .normal
            ledger.deadlineEpoch = nil
            monotonicDeadline = nil
            ledger.sleepDisabled = ManagedResourceRecord()
            ledger.conflictNotice = "检测到外部程序（如 UU 远程）持续重置休眠，已暂停咖啡因模式以防冲突。"
            syncVirtualDisplayIfNeeded()
            _ = restoreManagedLowPowerModes(allowInteractivePrompt: false)
            storage.saveLedger(ledger)
            return
        }

        externalResetHealUptimes.append(now)
        let res = backend.executePowerCommand(.disableSleepOn, allowInteractivePrompt: false)
        switch res {
        case .success:
            ledger.sleepDisabled.ownedByApp = true
            ledger.sleepDisabled.lastVerifiedValue = true
            ledger.conflictNotice = "已拦截外部程序（如 UU 远程）重置休眠，继续保持咖啡因模式。"
            snapshot.sleepDisabled = .yes
            storage.saveLedger(ledger)
        case .failure(let err):
            if case .verificationMismatch = err {
                refreshSnapshot(includeCustomPmset: false)
                if snapshot.sleepDisabled == .yes {
                    ledger.sleepDisabled.ownedByApp = true
                    ledger.sleepDisabled.lastVerifiedValue = true
                    ledger.conflictNotice = "已拦截外部程序（如 UU 远程）重置休眠，继续保持咖啡因模式。"
                    storage.saveLedger(ledger)
                    return
                }
            }
            ledger.mode = .normal
            ledger.deadlineEpoch = nil
            monotonicDeadline = nil
            if case .verificationMismatch = err, snapshot.sleepDisabled != .no {
                ledger.sleepDisabled.ownedByApp = true
                ledger.sleepDisabled.pendingRestore = true
            } else {
                ledger.sleepDisabled = ManagedResourceRecord()
            }
            ledger.conflictNotice = "外部程序重置了休眠且自动恢复失败：\(err.localizedDescription)"
            syncVirtualDisplayIfNeeded()
            _ = restoreManagedLowPowerModes(allowInteractivePrompt: false)
            storage.saveLedger(ledger)
        }
    }

    private func handleDeadlineExpired() {
        let res = clearOwnedSleepDisabled(allowInteractivePrompt: false, forceIfExternal: true)
        switch res {
        case .success:
            ledger.mode = .normal
            ledger.deadlineEpoch = nil
            monotonicDeadline = nil
            syncVirtualDisplayIfNeeded()
            _ = restoreManagedLowPowerModes(allowInteractivePrompt: false)
            storage.saveLedger(ledger)
        case .failure(let err):
            ledger.sleepDisabled.pendingRestore = true
            ledger.conflictNotice = "定时到期恢复休眠失败：\(err.localizedDescription)"
            storage.saveLedger(ledger)
        }
    }

    private var isEmergencyHazardActive: Bool {
        let thermalHazard = preferences.protectOnCriticalThermal && snapshot.thermalPressure == .critical
        let batteryHazard: Bool
        if preferences.protectOnLowBattery,
           snapshot.powerSource == .battery,
           let pct = snapshot.batteryPercent {
            batteryHazard = pct <= preferences.lowBatteryThreshold
        } else {
            batteryHazard = false
        }
        return thermalHazard || batteryHazard
    }

    private func retryPendingEmergencySleepIfNeeded() {
        guard ledger.pendingEmergencySleep,
              ledger.protectionLocked,
              snapshot.sleepDisabled == .no else {
            return
        }
        ledger.pendingEmergencySleep = false
        guard isEmergencyHazardActive else {
            storage.saveLedger(ledger)
            return
        }
        storage.saveLedger(ledger)
        if case .failure(let err) = backend.requestSystemSleep() {
            ledger.conflictNotice = "已清除禁睡，但系统睡眠请求返回：\(err.localizedDescription)"
            storage.saveLedger(ledger)
        }
    }

    private func evaluateThermalAndBatteryHazards() {
        if snapshot.thermalPressure == .serious {
            thermalWarningBanner = "系统热压力偏高（严重），继续运行中；若升至危急将自动保护休眠。"
            if shouldApplyAutoLowPowerNow {
                if let freshCustom = backend.readSnapshot(includeCustomPmset: true).customConfig {
                    snapshot.customConfig = freshCustom
                }
                _ = ensureLowPowerForCurrentSource(allowInteractivePrompt: false)
            }
        } else if snapshot.thermalPressure < .serious {
            thermalWarningBanner = nil
        }

        if preferences.protectOnCriticalThermal && snapshot.thermalPressure == .critical {
            if !ledger.protectionLocked && (ledger.mode == .caffeine || ledger.sleepDisabled.ownedByApp) {
                let reason = hasManagedOrPendingLowPower
                    ? "检测到系统危急过热，已自动切回正常模式并休眠（保留低功耗待冷却）。"
                    : "检测到系统危急过热，已自动切回正常模式并休眠。"
                triggerEmergencyProtection(
                    reason: reason,
                    preserveLowPowerForCooldown: true
                )
            }
            return
        }

        if snapshot.powerSource == .battery, let percent = snapshot.batteryPercent, preferences.protectOnLowBattery {
            if percent <= preferences.lowBatteryThreshold {
                lowBatteryWarningBanner = nil
                if !ledger.protectionLocked && (ledger.mode == .caffeine || ledger.sleepDisabled.ownedByApp) {
                    triggerEmergencyProtection(
                        reason: "电池电量已降至 \(percent)%，已自动切回正常模式并休眠。",
                        preserveLowPowerForCooldown: false
                    )
                }
            } else if percent <= preferences.lowBatteryWarningThreshold && ledger.mode == .caffeine {
                lowBatteryWarningBanner = "电池电量偏低（\(percent)%），低于 \(preferences.lowBatteryThreshold)% 将自动保护休眠。"
            } else {
                lowBatteryWarningBanner = nil
            }
        } else {
            lowBatteryWarningBanner = nil
        }
    }

    private func triggerEmergencyProtection(reason: String, preserveLowPowerForCooldown: Bool) {
        pendingPostDisconnectSleepConfirm = false
        ledger.protectionLocked = true
        ledger.protectionReason = reason
        ledger.mode = .normal
        ledger.deadlineEpoch = nil
        monotonicDeadline = nil
        syncVirtualDisplayIfNeeded()
        let hasManagedLowPower = ledger.batteryLowPower.ownedByApp || ledger.batteryLowPower.pendingRestore
            || ledger.acLowPower.ownedByApp || ledger.acLowPower.pendingRestore
        if preserveLowPowerForCooldown && hasManagedLowPower {
            ledger.pendingCooldownLowPowerRestore = true
            ledger.cooldownStartedEpoch = nil
        }
        storage.saveLedger(ledger)

        var sleepDisabledCleared = true
        if ledger.sleepDisabled.ownedByApp || ledger.sleepDisabled.pendingRestore || snapshot.sleepDisabled == .yes {
            let clearRes = clearOwnedSleepDisabled(allowInteractivePrompt: false, forceIfExternal: true)
            if case .failure(let err) = clearRes {
                sleepDisabledCleared = false
                ledger.sleepDisabled.pendingRestore = true
                ledger.pendingEmergencySleep = true
                ledger.conflictNotice = "保护休眠清禁睡失败（将在恢复后重试休眠）：\(err.localizedDescription)"
            }
        }

        if !preserveLowPowerForCooldown {
            _ = restoreManagedLowPowerModes(allowInteractivePrompt: false)
        }

        guard sleepDisabledCleared else {
            storage.saveLedger(ledger)
            return
        }

        ledger.pendingEmergencySleep = false
        storage.saveLedger(ledger)

        if case .failure(let err) = backend.requestSystemSleep() {
            ledger.conflictNotice = "已退出咖啡因模式，但系统睡眠请求返回：\(err.localizedDescription)"
            storage.saveLedger(ledger)
        }
    }

    private var shouldApplyAutoLowPowerNow: Bool {
        ledger.mode == .caffeine
            && snapshot.clamshellClosed == .yes
            && snapshot.powerSource == .battery
            && preferences.autoLowPower
    }

    private var shouldHoldManagedLowPower: Bool {
        ledger.pendingCooldownLowPowerRestore || shouldApplyAutoLowPowerNow
    }

    private var hasManagedOrPendingACLowPower: Bool {
        ledger.acLowPower.ownedByApp || ledger.acLowPower.pendingRestore
    }

    private var hasManagedOrPendingLowPower: Bool {
        ledger.batteryLowPower.ownedByApp || ledger.batteryLowPower.pendingRestore
            || hasManagedOrPendingACLowPower
    }

    private func ensureLowPowerForCurrentSource(allowInteractivePrompt: Bool) -> Result<Void, PowerEngineError> {
        // Auto low power applies only on battery power; AC power stays at full speed.
        guard snapshot.powerSource == .battery else {
            return .success(())
        }

        let custom: PmsetCustomConfig?
        if let cached = snapshot.customConfig {
            custom = cached
        } else {
            let fetched = backend.readSnapshot(includeCustomPmset: true).customConfig
            snapshot.customConfig = fetched
            custom = fetched
        }

        let orig = custom?.batteryLowPowerMode
        if orig == true && !ledger.batteryLowPower.ownedByApp {
            return .success(())
        }
        if ledger.batteryLowPower.ownedByApp && ledger.batteryLowPower.lastVerifiedValue == true && orig == true {
            if ledger.batteryLowPower.pendingRestore {
                ledger.batteryLowPower.pendingRestore = false
                storage.saveLedger(ledger)
            }
            return .success(())
        }
        if !ledger.batteryLowPower.ownedByApp {
            ledger.batteryLowPower = ManagedResourceRecord(
                ownedByApp: true,
                originalValue: orig ?? false,
                appliedValue: true,
                lastVerifiedValue: nil,
                pendingRestore: false
            )
            storage.saveLedger(ledger)
        }
        let res = backend.executePowerCommand(.batteryLowPowerOn, allowInteractivePrompt: allowInteractivePrompt)
        switch res {
        case .success:
            ledger.batteryLowPower.lastVerifiedValue = true
            ledger.batteryLowPower.pendingRestore = false
            var cfg = snapshot.customConfig ?? PmsetCustomConfig()
            cfg.batteryLowPowerMode = true
            snapshot.customConfig = cfg
            if snapshot.powerSource == .battery {
                snapshot.activeLowPowerMode = true
            }
            storage.saveLedger(ledger)
        case .failure(let err):
            if case .verificationMismatch = err {
                refreshSnapshot(includeCustomPmset: true)
                let actual = snapshot.customConfig?.batteryLowPowerMode
                if actual == true {
                    ledger.batteryLowPower.lastVerifiedValue = true
                    ledger.batteryLowPower.pendingRestore = false
                    if snapshot.powerSource == .battery {
                        snapshot.activeLowPowerMode = true
                    }
                    storage.saveLedger(ledger)
                } else if actual == nil {
                    ledger.batteryLowPower.pendingRestore = true
                    storage.saveLedger(ledger)
                } else if !ledger.batteryLowPower.pendingRestore && ledger.batteryLowPower.lastVerifiedValue == nil {
                    ledger.batteryLowPower = ManagedResourceRecord()
                    storage.saveLedger(ledger)
                }
            } else if !ledger.batteryLowPower.pendingRestore && ledger.batteryLowPower.lastVerifiedValue == nil {
                ledger.batteryLowPower = ManagedResourceRecord()
                storage.saveLedger(ledger)
            }
        }
        return res
    }

    private func restoreManagedLowPowerModes(
        allowInteractivePrompt: Bool,
        includeBattery: Bool = true
    ) -> [PowerEngineError] {
        let shouldRestoreBattery = includeBattery && (ledger.batteryLowPower.ownedByApp || ledger.batteryLowPower.pendingRestore)
        let shouldRestoreAC = ledger.acLowPower.ownedByApp || ledger.acLowPower.pendingRestore
        guard shouldRestoreBattery || shouldRestoreAC else {
            return []
        }

        var errors: [PowerEngineError] = []
        let custom = backend.readSnapshot(includeCustomPmset: true).customConfig
        if let custom {
            snapshot.customConfig = custom
        }

        if shouldRestoreBattery {
            let current = custom?.batteryLowPowerMode
            if ledger.batteryLowPower.pendingRestore, let orig = ledger.batteryLowPower.originalValue, current == orig {
                ledger.batteryLowPower = ManagedResourceRecord()
            } else if let lastVerified = ledger.batteryLowPower.lastVerifiedValue, let current, current != lastVerified {
                ledger.conflictNotice = "检测到你手动调整过电池低功耗设置，已保留你的修改。"
                ledger.batteryLowPower = ManagedResourceRecord()
            } else if let orig = ledger.batteryLowPower.originalValue, orig == false {
                let res = backend.executePowerCommand(.batteryLowPowerOff, allowInteractivePrompt: allowInteractivePrompt)
                switch res {
                case .success:
                    ledger.batteryLowPower = ManagedResourceRecord()
                    var cfg = snapshot.customConfig ?? PmsetCustomConfig()
                    cfg.batteryLowPowerMode = false
                    snapshot.customConfig = cfg
                    if snapshot.powerSource == .battery {
                        snapshot.activeLowPowerMode = false
                    }
                case .failure(let err):
                    if case .verificationMismatch = err {
                        refreshSnapshot(includeCustomPmset: true)
                        if snapshot.customConfig?.batteryLowPowerMode == false {
                            ledger.batteryLowPower = ManagedResourceRecord()
                            if snapshot.powerSource == .battery {
                                snapshot.activeLowPowerMode = false
                            }
                        } else {
                            ledger.batteryLowPower.pendingRestore = true
                            errors.append(err)
                        }
                    } else {
                        ledger.batteryLowPower.pendingRestore = true
                        errors.append(err)
                    }
                }
            } else {
                ledger.batteryLowPower = ManagedResourceRecord()
            }
        }

        if shouldRestoreAC {
            let current = custom?.acLowPowerMode
            if ledger.acLowPower.pendingRestore, let orig = ledger.acLowPower.originalValue, current == orig {
                ledger.acLowPower = ManagedResourceRecord()
            } else if let lastVerified = ledger.acLowPower.lastVerifiedValue, let current, current != lastVerified {
                ledger.conflictNotice = "检测到你手动调整过插电低功耗设置，已保留你的修改。"
                ledger.acLowPower = ManagedResourceRecord()
            } else if let orig = ledger.acLowPower.originalValue, orig == false {
                let res = backend.executePowerCommand(.acLowPowerOff, allowInteractivePrompt: allowInteractivePrompt)
                switch res {
                case .success:
                    ledger.acLowPower = ManagedResourceRecord()
                    var cfg = snapshot.customConfig ?? PmsetCustomConfig()
                    cfg.acLowPowerMode = false
                    snapshot.customConfig = cfg
                    if snapshot.powerSource == .ac {
                        snapshot.activeLowPowerMode = false
                    }
                case .failure(let err):
                    if case .verificationMismatch = err {
                        refreshSnapshot(includeCustomPmset: true)
                        if snapshot.customConfig?.acLowPowerMode == false {
                            ledger.acLowPower = ManagedResourceRecord()
                            if snapshot.powerSource == .ac {
                                snapshot.activeLowPowerMode = false
                            }
                        } else {
                            ledger.acLowPower.pendingRestore = true
                            errors.append(err)
                        }
                    } else {
                        ledger.acLowPower.pendingRestore = true
                        errors.append(err)
                    }
                }
            } else {
                ledger.acLowPower = ManagedResourceRecord()
            }
        }

        storage.saveLedger(ledger)
        return errors
    }

    private func clearOwnedSleepDisabled(
        allowInteractivePrompt: Bool,
        forceIfExternal: Bool = false
    ) -> Result<Void, PowerEngineError> {
        guard ledger.sleepDisabled.ownedByApp || ledger.sleepDisabled.pendingRestore || forceIfExternal else {
            return .success(())
        }
        if snapshot.sleepDisabled == .no && backend.readSnapshot(includeCustomPmset: false).sleepDisabled == .no {
            ledger.sleepDisabled = ManagedResourceRecord()
            snapshot.sleepDisabled = .no
            return .success(())
        }
        let res = backend.executePowerCommand(.disableSleepOff, allowInteractivePrompt: allowInteractivePrompt)
        switch res {
        case .success:
            ledger.sleepDisabled = ManagedResourceRecord()
            snapshot.sleepDisabled = .no
            return .success(())
        case .failure(let err):
            if case .verificationMismatch = err {
                let actual = backend.readSnapshot(includeCustomPmset: false).sleepDisabled
                if actual == .no {
                    ledger.sleepDisabled = ManagedResourceRecord()
                    snapshot.sleepDisabled = .no
                    return .success(())
                }
            }
            ledger.sleepDisabled.pendingRestore = true
            return .failure(err)
        }
    }

    private func isCurrentDeadlineExpired() -> Bool {
        let expiredByMono = monotonicDeadline.map { backend.monotonicUptime() >= $0 } ?? false
        let expiredByWall = ledger.deadlineEpoch.map { backend.nowDate().timeIntervalSince1970 >= $0 } ?? false
        return expiredByMono || expiredByWall
    }

    private func updateDeadline(durationSeconds: TimeInterval?) {
        if let seconds = durationSeconds, seconds > 0 {
            ledger.deadlineEpoch = backend.nowDate().timeIntervalSince1970 + seconds
            monotonicDeadline = backend.monotonicUptime() + seconds
        } else {
            ledger.deadlineEpoch = nil
            monotonicDeadline = nil
        }
    }

    private func refreshSnapshot(includeCustomPmset: Bool) {
        let fresh = backend.readSnapshot(includeCustomPmset: includeCustomPmset)
        if !includeCustomPmset, let oldCustom = snapshot.customConfig {
            var merged = fresh
            merged.customConfig = oldCustom
            snapshot = merged
        } else {
            snapshot = fresh
        }
    }

    func currentUIState() -> SessionUIState {
        let remaining: Int?
        if let mono = monotonicDeadline, ledger.mode == .caffeine {
            remaining = max(0, Int(mono - backend.monotonicUptime()))
        } else if let wall = ledger.deadlineEpoch, ledger.mode == .caffeine {
            remaining = max(0, Int(wall - backend.nowDate().timeIntervalSince1970))
        } else {
            remaining = nil
        }

        let externalSleepDisabled = (snapshot.sleepDisabled == .yes && ledger.mode != .caffeine && !ledger.sleepDisabled.ownedByApp)
        let sleepDisabledPendingClear = ledger.sleepDisabled.pendingRestore
            || (ledger.mode == .normal && snapshot.sleepDisabled == .yes && ledger.sleepDisabled.ownedByApp)
        let banner = ledger.protectionReason
            ?? thermalWarningBanner
            ?? lowBatteryWarningBanner
            ?? (sleepDisabledPendingClear ? "合盖禁睡尚未清除（待恢复正常休眠；点「正常模式」可立即重试）" : nil)
            ?? (externalSleepDisabled ? "检测到外部程序开启了合盖不休眠（未受保护；点「咖啡因模式」可接管，或点「正常模式」关闭）" : nil)
            ?? ledger.conflictNotice

        let isAlert = ledger.protectionLocked
            || sleepDisabledPendingClear
            || snapshot.thermalPressure >= .serious
            || (lowBatteryWarningBanner != nil)

        let monitorLocalInput = !isSystemSleeping
            && virtualDisplayStatus.isActive
            && preferences.clamshellVirtualDisplayMode == .autoOnRemote
            && snapshot.clamshellClosed != .yes
        let pollRemoteFast = !isSystemSleeping
            && !ledger.protectionLocked
            && preferences.clamshellVirtualDisplayMode == .autoOnRemote
            && (virtualDisplayStatus.isActive
                || localInputOverrideActive
                || (ledger.mode == .caffeine && snapshot.clamshellClosed == .yes))
        let observeReconfig = !isSystemSleeping
            && !ledger.protectionLocked
            && (virtualDisplayStatus.isActive
                || preferences.clamshellVirtualDisplayMode == .autoOnRemote
                || (ledger.mode == .caffeine && preferences.clamshellVirtualDisplayMode == .alwaysOnClosed))

        return SessionUIState(
            mode: ledger.mode,
            snapshot: snapshot,
            sudoers: sudoers,
            preferences: preferences,
            remainingSeconds: remaining,
            externalSleepDisabledDetected: externalSleepDisabled,
            sleepDisabledPendingClear: sleepDisabledPendingClear,
            protectionLocked: ledger.protectionLocked,
            bannerText: banner,
            isAlertVisual: isAlert,
            canRemoveSudoers: !ledger.hasAnyPendingRestore && ledger.mode == .normal && !isRemovingSudoers,
            lastDisplayWakeHint: lastDisplayWakeHint,
            virtualDisplayStatus: virtualDisplayStatus,
            shouldMonitorLocalInputForRemoteTakeover: monitorLocalInput,
            shouldPollRemoteControlFast: pollRemoteFast,
            shouldObserveDisplayReconfiguration: observeReconfig
        )
    }

    private func teardownVirtualDisplay(requestSleepAfterDisconnect: Bool) {
        let driver = backend.virtualDisplayDriver
        let previousVirtualID = driver.activeDisplayID
        let wasActive = (previousVirtualID != nil || driver.isBuiltInDisplaySuppressed)
        let wasFailed: Bool
        if case .failed = virtualDisplayStatus {
            wasFailed = true
        } else {
            wasFailed = false
        }

        let wasManagedActive = wasActive || virtualDisplayStatus.isActive
        let restored = driver.destroy()
        if wasManagedActive && restored && !driver.isBuiltInDisplaySuppressed {
            if ledger.builtInSuppression != nil {
                ledger.builtInSuppression = nil
                storage.saveLedger(ledger)
            }
        }

        if requestSleepAfterDisconnect,
           (wasActive || (wasFailed && snapshot.clamshellClosed == .yes)),
           !isSystemSleeping,
           !ledger.protectionLocked,
           !driver.hasOtherNonBuiltInOnlineDisplay(excluding: previousVirtualID) {
            _ = backend.requestDisplaySleep()
            pendingPostDisconnectSleepConfirm = true
            onScheduleDelayedDisplaySleepConfirm?(0.45)
        }
    }

    private func syncVirtualDisplayIfNeeded() {
        let driver = backend.virtualDisplayDriver
        let mode = preferences.clamshellVirtualDisplayMode

        if isSystemSleeping {
            activeRemoteControlClient = nil
            lastRemoteControlSeenUptime = nil
            localInputOverrideActive = false
            teardownVirtualDisplay(requestSleepAfterDisconnect: false)
            virtualDisplayStatus = standbyStatusForCurrentMode()
            return
        }

        guard mode != .off else {
            activeRemoteControlClient = nil
            lastRemoteControlSeenUptime = nil
            localInputOverrideActive = false
            suppressVirtualDisplayRetryUntilReset = false
            teardownVirtualDisplay(requestSleepAfterDisconnect: ledger.mode == .caffeine && snapshot.clamshellClosed == .yes)
            virtualDisplayStatus = .disabled
            return
        }

        if ledger.protectionLocked {
            activeRemoteControlClient = nil
            lastRemoteControlSeenUptime = nil
            localInputOverrideActive = false
            teardownVirtualDisplay(requestSleepAfterDisconnect: false)
            virtualDisplayStatus = .standbyProtectionLocked
            return
        }

        if mode == .alwaysOnClosed {
            activeRemoteControlClient = nil
            lastRemoteControlSeenUptime = nil
            localInputOverrideActive = false

            guard ledger.mode == .caffeine else {
                teardownVirtualDisplay(requestSleepAfterDisconnect: false)
                virtualDisplayStatus = .standbyNormalMode
                return
            }

            guard snapshot.clamshellClosed == .yes else {
                suppressVirtualDisplayRetryUntilReset = false
                teardownVirtualDisplay(requestSleepAfterDisconnect: false)
                virtualDisplayStatus = .standbyOpenLid
                return
            }

            if driver.hasOtherNonBuiltInOnlineDisplay(excluding: driver.activeDisplayID) {
                teardownVirtualDisplay(requestSleepAfterDisconnect: false)
                virtualDisplayStatus = .skippedExternalDisplayPresent
                return
            }
        } else {
            // `.autoOnRemote`: active across BOTH Normal and Caffeine modes, open OR closed lid.
            // If another physical/external monitor is online, stay completely out of the way.
            if driver.hasOtherNonBuiltInOnlineDisplay(excluding: driver.activeDisplayID) {
                activeRemoteControlClient = nil
                lastRemoteControlSeenUptime = nil
                localInputOverrideActive = false
                teardownVirtualDisplay(requestSleepAfterDisconnect: false)
                virtualDisplayStatus = .skippedExternalDisplayPresent
                return
            }

            let now = backend.monotonicUptime()
            if let remoteClient = backend.readActiveRemoteControlClient() {
                activeRemoteControlClient = remoteClient
                lastRemoteControlSeenUptime = now
                pendingPostDisconnectSleepConfirm = false

                if localInputOverrideActive && snapshot.clamshellClosed != .yes {
                    teardownVirtualDisplay(requestSleepAfterDisconnect: false)
                    virtualDisplayStatus = .standbyLocalInputOverride(remoteClient: remoteClient)
                    return
                }
                if snapshot.clamshellClosed == .yes {
                    localInputOverrideActive = false
                }
                // On an open-lid Lock Screen, macOS blocks user-space global input monitoring, so do NOT suppress
                // the built-in display while open & locked (otherwise a user walking up cannot take over locally).
                if snapshot.clamshellClosed != .yes && cachedScreenLocked {
                    teardownVirtualDisplay(requestSleepAfterDisconnect: false)
                    virtualDisplayStatus = .standbyScreenLocked
                    return
                }
            } else {
                if localInputOverrideActive {
                    // Remote session ended after local takeover: reset override without sleeping the user's active screen.
                    localInputOverrideActive = false
                    activeRemoteControlClient = nil
                    lastRemoteControlSeenUptime = nil
                    suppressVirtualDisplayRetryUntilReset = false
                    teardownVirtualDisplay(requestSleepAfterDisconnect: false)
                    virtualDisplayStatus = .standbyWaitingForRemote
                    return
                }
                if driver.activeDisplayID != nil,
                   let lastSeen = lastRemoteControlSeenUptime,
                   now - lastSeen < Self.remoteDisconnectGraceSeconds {
                    // Within disconnect grace period: keep virtual display steady to avoid flicker on brief reconnects.
                    return
                }
                activeRemoteControlClient = nil
                lastRemoteControlSeenUptime = nil
                suppressVirtualDisplayRetryUntilReset = false
                // Remote ended on its own (open or closed lid): restore physical panel, destroy virtual display, and re-sleep screen.
                teardownVirtualDisplay(requestSleepAfterDisconnect: true)
                virtualDisplayStatus = .standbyWaitingForRemote
                return
            }
        }

        if suppressVirtualDisplayRetryUntilReset {
            if case .failed = virtualDisplayStatus {
                return
            }
        }

        pendingPostDisconnectSleepConfirm = false
        let spec = preferences.virtualDisplaySpec
        let res = driver.createOrUpdate(
            spec: spec,
            suppressBuiltIn: true,
            onBeforeBuiltInSuppress: { [weak self] record in
                guard let self else { return }
                self.ledger.builtInSuppression = record
                self.storage.saveLedger(self.ledger)
            },
            onUnexpectedTermination: { [weak self] in
                self?.onVirtualDisplayUnexpectedlyTerminated?()
            }
        )
        switch res {
        case .success(let displayID):
            if !driver.isBuiltInDisplaySuppressed {
                if ledger.builtInSuppression != nil {
                    ledger.builtInSuppression = nil
                    storage.saveLedger(ledger)
                }
            }
            virtualDisplayStatus = .active(
                displayID: displayID,
                spec: spec,
                builtInOff: driver.isBuiltInDisplaySuppressed,
                remoteClient: activeRemoteControlClient
            )
        case .failure(let err):
            if !driver.isBuiltInDisplaySuppressed {
                if ledger.builtInSuppression != nil {
                    ledger.builtInSuppression = nil
                    storage.saveLedger(ledger)
                }
            }
            suppressVirtualDisplayRetryUntilReset = true
            virtualDisplayStatus = .failed(err.localizedDescription)
        }
    }

    private func emitState() {
        onStateChanged?(currentUIState())
    }
}
