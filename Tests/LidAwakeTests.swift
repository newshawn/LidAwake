import AppKit
import CoreFoundation
import Foundation

// MARK: - Minimal Test Harness

let testLock = NSLock()
var totalTests = 0
var failedTests: [String] = []

func check(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #file, line: Int = #line) {
    let ok = condition()
    testLock.lock()
    totalTests += 1
    if !ok {
        let entry = "FAIL [\(URL(fileURLWithPath: file).lastPathComponent):\(line)] \(message)"
        failedTests.append(entry)
        fputs(entry + "\n", stderr)
    }
    testLock.unlock()
}

func runTest(_ name: String, _ block: () -> Void) {
    let before = failedTests.count
    block()
    if failedTests.count == before {
        print("PASS: \(name)")
    } else {
        print("FAIL: \(name)")
    }
}

// MARK: - Test Doubles

final class InMemoryLedgerStorage: LedgerStorage {
    var ledger: SessionLedger?
    var prefs: LidAwakePreferences?
    var saveLedgerCount = 0

    func loadLedger() -> SessionLedger? { ledger }
    func saveLedger(_ ledger: SessionLedger) {
        self.ledger = ledger
        saveLedgerCount += 1
    }
    func loadPreferences() -> LidAwakePreferences? { prefs }
    func savePreferences(_ prefs: LidAwakePreferences) { self.prefs = prefs }
}

final class MockVirtualDisplayDriver: VirtualDisplayDriver {
    var isAvailable: Bool = true
    var activeDisplayID: CGDirectDisplayID? = nil
    var activeSpec: VirtualDisplaySpec? = nil
    var suppressedBuiltInDisplayID: CGDirectDisplayID? = nil
    var isBuiltInDisplaySuppressed: Bool { suppressedBuiltInDisplayID != nil }
    var otherNonBuiltInOnline: Bool = false
    var lingeringDestroyedDisplayID: CGDirectDisplayID? = nil
    var builtInDisplayIDToSuppress: CGDirectDisplayID = 1
    var suppressionKindToUse: BuiltInDisplaySuppressionKind = .cgsDisabled
    var simulatedPreviousBrightness: Float = 0.48
    var allowBuiltInSuppression: Bool = true
    var failNextRestore: Bool = false
    var nextDisplayID: CGDirectDisplayID = 9001
    var forcedError: VirtualDisplayError? = nil
    var createOrUpdateCalls: [VirtualDisplaySpec] = []
    var destroyCount: Int = 0
    var restoreBuiltInCalls: [BuiltInDisplaySuppressionRecord] = []
    var lifecycleEvents: [String] = []
    var lastTerminationHandler: (() -> Void)? = nil

    @discardableResult
    func createOrUpdate(
        spec: VirtualDisplaySpec,
        suppressBuiltIn: Bool,
        onBeforeBuiltInSuppress: ((BuiltInDisplaySuppressionRecord) -> Void)?,
        onUnexpectedTermination: @escaping () -> Void
    ) -> Result<CGDirectDisplayID, VirtualDisplayError> {
        createOrUpdateCalls.append(spec)
        lastTerminationHandler = onUnexpectedTermination
        if !isAvailable {
            return .failure(.apiUnavailable)
        }
        if let err = forcedError {
            return .failure(err)
        }
        let resultID: CGDirectDisplayID
        if let existing = activeDisplayID {
            activeSpec = spec
            resultID = existing
        } else {
            let id = nextDisplayID
            nextDisplayID += 1
            activeDisplayID = id
            activeSpec = spec
            lifecycleEvents.append("mount:\(id)")
            resultID = id
        }
        if suppressBuiltIn && allowBuiltInSuppression && suppressedBuiltInDisplayID == nil {
            let record = BuiltInDisplaySuppressionRecord(
                displayID: builtInDisplayIDToSuppress,
                kind: suppressionKindToUse,
                previousBrightness: suppressionKindToUse == .dimmedToZero ? simulatedPreviousBrightness : nil
            )
            onBeforeBuiltInSuppress?(record)
            suppressedBuiltInDisplayID = builtInDisplayIDToSuppress
            lifecycleEvents.append("suppressBuiltIn:\(builtInDisplayIDToSuppress)")
        } else if !suppressBuiltIn && suppressedBuiltInDisplayID != nil {
            lifecycleEvents.append("restoreBuiltIn:\(suppressedBuiltInDisplayID!)")
            suppressedBuiltInDisplayID = nil
        }
        return .success(resultID)
    }

    @discardableResult
    func destroy() -> Bool {
        var restored = true
        if let suppressed = suppressedBuiltInDisplayID {
            if failNextRestore {
                failNextRestore = false
                restored = false
                lifecycleEvents.append("restoreBuiltInFailed:\(suppressed)")
            } else {
                lifecycleEvents.append("restoreBuiltIn:\(suppressed)")
                suppressedBuiltInDisplayID = nil
            }
        }
        if let id = activeDisplayID {
            destroyCount += 1
            lifecycleEvents.append("destroy:\(id)")
        }
        activeDisplayID = nil
        activeSpec = nil
        lastTerminationHandler = nil
        return restored
    }

    @discardableResult
    func restoreBuiltInDisplayIfNeeded(record: BuiltInDisplaySuppressionRecord) -> Bool {
        restoreBuiltInCalls.append(record)
        if failNextRestore {
            failNextRestore = false
            lifecycleEvents.append("recoverBuiltInFailed:\(record.displayID)")
            return false
        }
        if let suppressed = suppressedBuiltInDisplayID {
            lifecycleEvents.append("restoreBuiltIn:\(suppressed)")
            suppressedBuiltInDisplayID = nil
        } else {
            lifecycleEvents.append("recoverBuiltIn:\(record.displayID):\(record.kind.rawValue)")
        }
        return true
    }

    func hasOtherNonBuiltInOnlineDisplay(excluding ownDisplayID: CGDirectDisplayID?) -> Bool {
        if otherNonBuiltInOnline { return true }
        if let lingering = lingeringDestroyedDisplayID, lingering != ownDisplayID {
            return true
        }
        return false
    }

    func hasAnyNonBuiltInOnlineDisplay() -> Bool {
        otherNonBuiltInOnline || activeDisplayID != nil || lingeringDestroyedDisplayID != nil
    }

    func simulateUnexpectedTermination() {
        let handler = lastTerminationHandler
        if let suppressed = suppressedBuiltInDisplayID {
            lifecycleEvents.append("restoreBuiltInOnTerm:\(suppressed)")
            suppressedBuiltInDisplayID = nil
        }
        activeDisplayID = nil
        activeSpec = nil
        lastTerminationHandler = nil
        handler?()
    }
}

final class MockPowerBackend: SessionBackend {
    var mockVirtualDisplayDriver = MockVirtualDisplayDriver()
    var virtualDisplayDriver: VirtualDisplayDriver { mockVirtualDisplayDriver }

    var snapshot = SystemPowerSnapshot(
        sleepDisabled: .no,
        clamshellClosed: .no,
        powerSource: .ac,
        batteryPercent: 85,
        isCharging: true,
        activeLowPowerMode: false,
        customConfig: PmsetCustomConfig(batteryLowPowerMode: false, acLowPowerMode: false),
        thermalPressure: .nominal
    )
    var sudoers = SudoersInspection(
        state: .configured,
        allowedNoPasswd: Set(PowerCommand.allCases),
        managedEntryPresent: true
    )

    var executedCommands: [PowerCommand] = []
    var failingCommands: [PowerCommand: PowerEngineError] = [:]
    var applyHardwareBeforeFailure: Set<PowerCommand> = []
    var customPmsetReadCount = 0
    var displaySleepCount = 0
    var systemSleepCount = 0
    var displayPreventers: [String] = []
    var activeRemoteControlClient: String? = nil
    var screenLocked: Bool = false
    var mockSecondsSinceLastHIDInput: TimeInterval = 999.0
    var currentDate = Date(timeIntervalSince1970: 1_700_000_000)
    var currentUptime: TimeInterval = 1000.0

    func readSnapshot(includeCustomPmset: Bool) -> SystemPowerSnapshot {
        if includeCustomPmset {
            customPmsetReadCount += 1
        }
        var s = snapshot
        if !includeCustomPmset { s.customConfig = nil }
        return s
    }

    func inspectSudoers() -> SudoersInspection { sudoers }

    private func applyHardwareMutation(_ command: PowerCommand) {
        switch command {
        case .disableSleepOn:
            snapshot.sleepDisabled = .yes
        case .disableSleepOff:
            snapshot.sleepDisabled = .no
        case .batteryLowPowerOn:
            var cfg = snapshot.customConfig ?? PmsetCustomConfig()
            cfg.batteryLowPowerMode = true
            snapshot.customConfig = cfg
            if snapshot.powerSource == .battery { snapshot.activeLowPowerMode = true }
        case .batteryLowPowerOff:
            var cfg = snapshot.customConfig ?? PmsetCustomConfig()
            cfg.batteryLowPowerMode = false
            snapshot.customConfig = cfg
            if snapshot.powerSource == .battery { snapshot.activeLowPowerMode = false }
        case .acLowPowerOn:
            var cfg = snapshot.customConfig ?? PmsetCustomConfig()
            cfg.acLowPowerMode = true
            snapshot.customConfig = cfg
            if snapshot.powerSource == .ac { snapshot.activeLowPowerMode = true }
        case .acLowPowerOff:
            var cfg = snapshot.customConfig ?? PmsetCustomConfig()
            cfg.acLowPowerMode = false
            snapshot.customConfig = cfg
            if snapshot.powerSource == .ac { snapshot.activeLowPowerMode = false }
        }
    }

    func executePowerCommand(_ command: PowerCommand, allowInteractivePrompt: Bool) -> Result<Void, PowerEngineError> {
        executedCommands.append(command)
        if let err = failingCommands[command] {
            if applyHardwareBeforeFailure.contains(command) {
                applyHardwareMutation(command)
            }
            return .failure(err)
        }
        applyHardwareMutation(command)
        return .success(())
    }

    func requestDisplaySleep() -> Result<Void, PowerEngineError> {
        displaySleepCount += 1
        return .success(())
    }

    func requestSystemSleep() -> Result<Void, PowerEngineError> {
        systemSleepCount += 1
        return .success(())
    }

    func readDisplaySleepPreventers() -> [String] { displayPreventers }
    func readActiveRemoteControlClient() -> String? { activeRemoteControlClient }
    func isScreenLocked() -> Bool { screenLocked }
    func secondsSinceLastHIDInput() -> TimeInterval { mockSecondsSinceLastHIDInput }
    func nowDate() -> Date { currentDate }
    func monotonicUptime() -> TimeInterval { currentUptime }
}

final class MockKeyboardBlockerBackend: KeyboardBlockerBackend {
    var onBlockedKeyPress: (() -> Void)?
    var accessibilityTrusted = true
    var secureInputEnabled = false
    var startResult: Result<Void, KeyboardCleaningError> = .success(())
    var startCallCount = 0
    var isBlocking = false

    func isAccessibilityTrusted(prompt: Bool) -> Bool {
        accessibilityTrusted
    }

    func isSecureEventInputEnabled() -> Bool {
        secureInputEnabled
    }

    func startBlocking() -> Result<Void, KeyboardCleaningError> {
        startCallCount += 1
        switch startResult {
        case .success:
            isBlocking = true
            return .success(())
        case .failure(let error):
            isBlocking = false
            return .failure(error)
        }
    }

    func stopBlocking() {
        isBlocking = false
    }

    func simulateBlockedKeyPress() {
        guard isBlocking else { return }
        onBlockedKeyPress?()
    }
}

final class InMemoryInputSourceGuardStore: InputSourceGuardStore {
    var enabled: Bool
    var lastNonASCIIID: String?

    init(enabled: Bool = true, lastNonASCIIID: String? = nil) {
        self.enabled = enabled
        self.lastNonASCIIID = lastNonASCIIID
    }

    func loadEnabled() -> Bool { enabled }
    func saveEnabled(_ enabled: Bool) { self.enabled = enabled }
    func loadLastNonASCIISourceID() -> String? { lastNonASCIIID }
    func saveLastNonASCIISourceID(_ id: String?) { lastNonASCIIID = id }
}

final class MockInputSourceGuardBackend: InputSourceGuardBackend {
    static let abc = InputSourceInfo(id: "com.apple.keylayout.ABC", localizedName: "ABC", isASCIICapable: true)
    static let wetype = InputSourceInfo(id: "com.tencent.inputmethod.wetype.pinyin", localizedName: "微信输入法", isASCIICapable: false)
    static let pinyin = InputSourceInfo(id: "com.apple.inputmethod.SCIM.ITABC", localizedName: "简体拼音", isASCIICapable: false)

    var onInputSourceChanged: (() -> Void)?
    var onWorkspaceContextChanged: (() -> Void)?
    var onSessionWillResign: (() -> Void)?
    var onSessionDidBecomeActive: (() -> Void)?

    var availableSources: [String: InputSourceInfo] = [
        abc.id: abc,
        wetype.id: wetype,
        pinyin.id: pinyin
    ]
    var current: InputSourceInfo = wetype
    var secureInputEnabled: Bool = false
    var secureOwner: (pid: Int32, name: String?)? = nil
    var nowUptime: TimeInterval = 100.0
    var observing: Bool = false
    var selectCalls: [String] = []
    var secureInputOwnerCallCount: Int = 0
    /// If > 0, selectInputSource returns true/false without actually changing `current` (simulates macOS TIS lag/drop).
    var dropNextSelectCount: Int = 0

    func currentInputSource() -> InputSourceInfo? { current }
    func inputSourceInfo(forID id: String) -> InputSourceInfo? { availableSources[id] }
    func isSecureEventInputEnabled() -> Bool { secureInputEnabled }
    func secureInputOwner() -> (pid: Int32, name: String?)? {
        secureInputOwnerCallCount += 1
        return secureOwner
    }

    @discardableResult
    func selectInputSource(id: String) -> Bool {
        selectCalls.append(id)
        guard let target = availableSources[id] else { return false }
        if dropNextSelectCount > 0 {
            dropNextSelectCount -= 1
            return false
        }
        current = target
        return true
    }

    func uptime() -> TimeInterval { nowUptime }
    func startObserving() { observing = true }
    func stopObserving() { observing = false }
}

@main
enum LidAwakeTestRunner {
    static func main() {

// MARK: - 1. SudoersInspector Tests (Zero False Positives)

runTest("SudoersInspector: admin ALL without !authenticate must be notConfigured") {
    let sample = """
    Sudoers entry: /private/etc/sudoers
        RunAsUsers: ALL
        Commands:
    \tALL
    """
    let res = SudoersInspector.parse(sudoLLOutput: sample)
    check(res.state == .notConfigured, "Expected notConfigured, got \(res.state)")
    check(res.allowedNoPasswd.isEmpty, "Expected empty allowedNoPasswd")
}

runTest("SudoersInspector: legacy 2-command rule detected as legacyNeedsUpgrade") {
    let sample = """
    Sudoers entry: /private/etc/sudoers
        RunAsUsers: ALL
        Commands:
    \tALL

    Sudoers entry: /private/etc/sudoers.d/lidawake
        RunAsUsers: root
        Options: !authenticate
        Commands:
    \t/usr/bin/pmset -a disablesleep 0
    \t/usr/bin/pmset -a disablesleep 1
    """
    let res = SudoersInspector.parse(sudoLLOutput: sample)
    check(res.state == .legacyNeedsUpgrade, "Expected legacyNeedsUpgrade, got \(res.state)")
    check(res.allowedNoPasswd.contains(.disableSleepOff), "disablesleep 0 should be allowed")
    check(!res.allowedNoPasswd.contains(.batteryLowPowerOn), "batteryLowPowerOn must NOT be allowed")
}

runTest("SudoersInspector: full 6-command managed rule detected as configured") {
    let sample = """
    Sudoers entry: /private/etc/sudoers
        RunAsUsers: ALL
        Commands:
    \tALL

    Sudoers entry: /private/etc/sudoers.d/lidawake
        RunAsUsers: root
        Options: !authenticate
        Commands:
    \t/usr/bin/pmset -a disablesleep 0
    \t/usr/bin/pmset -a disablesleep 1
    \t/usr/bin/pmset -b lowpowermode 0
    \t/usr/bin/pmset -b lowpowermode 1
    \t/usr/bin/pmset -c lowpowermode 0
    \t/usr/bin/pmset -c lowpowermode 1
    """
    let res = SudoersInspector.parse(sudoLLOutput: sample)
    check(res.state == .configured, "Expected configured, got \(res.state)")
    check(res.allowedNoPasswd.count == 6, "Expected 6 allowed commands")
}

runTest("SudoersInspector: later authenticate entry overrides earlier !authenticate") {
    let sample = """
    Sudoers entry: /private/etc/sudoers.d/lidawake
        RunAsUsers: root
        Options: !authenticate
        Commands:
    \t/usr/bin/pmset -a disablesleep 0
    \t/usr/bin/pmset -a disablesleep 1

    Sudoers entry: /private/etc/sudoers.d/zz_override
        RunAsUsers: ALL
        Options: authenticate
        Commands:
    \tALL
    """
    let res = SudoersInspector.parse(sudoLLOutput: sample)
    check(res.state == .notConfigured, "Later authenticate ALL must override earlier NOPASSWD")
}

runTest("SudoersInspector: external file allowing all 6 reports externallyManaged") {
    let sample = """
    Sudoers entry: /private/etc/sudoers.d/my_corp
        RunAsUsers: ALL
        Options: !authenticate
        Commands:
    \tALL
    """
    let res = SudoersInspector.parse(sudoLLOutput: sample)
    check(res.state == .externallyManaged, "Expected externallyManaged, got \(res.state)")
}

runTest("SudoersInspector: username validation rejects injection characters") {
    check(SudoersInspector.isValidUsername("xuexiang"), "Normal username should pass")
    check(SudoersInspector.isValidUsername("user_1.test-a"), "Alnum._- should pass")
    check(!SudoersInspector.isValidUsername("user;rm -rf /"), "Semicolon/space must fail")
    check(!SudoersInspector.isValidUsername("user'bad"), "Quote must fail")
    check(!SudoersInspector.isValidUsername(""), "Empty username must fail")
}

// MARK: - 2. PmsetCustomParser Tests

runTest("PmsetCustomParser: parses Battery and AC lowpowermode independently") {
    let sample = """
    Battery Power:
     standby              1
     lowpowermode         1
     sleep                1
    AC Power:
     standby              1
     lowpowermode         0
     sleep                0
    """
    let cfg = PmsetCustomParser.parse(sample)
    check(cfg.batteryLowPowerMode == true, "Battery lowpowermode should be true")
    check(cfg.acLowPowerMode == false, "AC lowpowermode should be false")
}

// MARK: - 3. SafeProcessRunner Robustness Tests

runTest("SafeProcessRunner: handles >128KB output without pipe deadlock") {
    let res = SafeProcessRunner.run("/usr/bin/python3", arguments: ["-c", "print('A' * 200000)"], timeout: 5.0, maxBytes: 16384)
    check(res.exitCode == 0, "Expected exitCode 0, got \(res.exitCode)")
    check(!res.timedOut, "Must not time out")
    check(res.stdout.count == 16384, "Output should be cleanly capped at maxBytes")
}

runTest("SafeProcessRunner: terminates hanging process on timeout") {
    let res = SafeProcessRunner.run("/bin/sleep", arguments: ["10"], timeout: 0.3)
    check(res.timedOut, "Expected timedOut == true")
    check(res.exitCode == -2, "Expected exitCode -2 on timeout")
}

runTest("SafeProcessRunner: nonexistent executable fails cleanly without crash") {
    let res = SafeProcessRunner.run("/nonexistent/binary/path", arguments: [], timeout: 2.0)
    check(res.exitCode == -1, "Expected exitCode -1")
    check(res.launchError != nil, "Expected non-nil launchError")
}

// MARK: - 4. SessionController 2-Mode State Machine Tests

runTest("SessionController: open lid & AC closed lid stay full speed; battery closed lid enables LPM; AC plug-in or lid open restores full speed") {
    let backend = MockPowerBackend()
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)

    let startRes = ctrl.startCaffeine(durationSeconds: nil)
    check((try? startRes.get()) != nil, "startCaffeine should succeed")
    check(backend.snapshot.sleepDisabled == .yes, "SleepDisabled should be 1")
    check(backend.snapshot.customConfig?.acLowPowerMode == false, "Open lid MUST stay full speed (AC LPM=false)")
    check(backend.snapshot.customConfig?.batteryLowPowerMode == false, "Open lid MUST stay full speed (Battery LPM=false)")

    // Close lid on AC -> display sleep, AC stays full speed (no auto LPM on AC)
    backend.snapshot.clamshellClosed = .yes
    ctrl.handleRootDomainChanged()
    check(backend.displaySleepCount == 1, "Lid close must trigger displaysleepnow once")
    check(backend.snapshot.customConfig?.acLowPowerMode == false, "Closed lid on AC MUST stay full speed (AC LPM=false)")
    check(!ctrl.ledger.acLowPower.ownedByApp, "Closed lid on AC must NOT own AC LPM")

    // Duplicate rootDomain event within 3s debounced
    backend.currentUptime += 1.0
    ctrl.handleRootDomainChanged()
    check(backend.displaySleepCount == 1, "Debounce prevents duplicate displaysleepnow")

    // Unplug while lid closed -> caffeine stays active AND battery LPM auto-enables
    backend.snapshot.powerSource = .battery
    backend.snapshot.isCharging = false
    ctrl.handlePowerSourceChanged()
    check(ctrl.ledger.mode == .caffeine, "Unplugging MUST NOT disable caffeine mode")
    check(backend.snapshot.sleepDisabled == .yes, "SleepDisabled must stay 1 on battery")
    check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "Closed lid unplug must enable Battery LPM")
    check(ctrl.ledger.batteryLowPower.ownedByApp, "Battery LPM owned by app while closed on battery")

    // Plug back into AC while lid stays closed -> immediately restores Battery LPM & keeps AC full speed
    backend.snapshot.powerSource = .ac
    backend.snapshot.isCharging = true
    ctrl.handlePowerSourceChanged()
    check(ctrl.ledger.mode == .caffeine, "Plugging into AC keeps caffeine mode active")
    check(backend.snapshot.customConfig?.batteryLowPowerMode == false, "Plugging into AC while closed restores Battery LPM")
    check(!ctrl.ledger.batteryLowPower.ownedByApp, "Battery LPM ledger cleared on AC plug-in")
    check(backend.snapshot.customConfig?.acLowPowerMode == false, "AC remains full speed after plug-in")

    // Unplug again while closed -> Battery LPM re-enables; then open lid -> restores Battery LPM while caffeine stays on
    backend.snapshot.powerSource = .battery
    backend.snapshot.isCharging = false
    ctrl.handlePowerSourceChanged()
    check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "Closed lid unplug re-enables Battery LPM")

    backend.snapshot.clamshellClosed = .no
    ctrl.handleRootDomainChanged()
    check(ctrl.ledger.mode == .caffeine, "Opening lid keeps caffeine mode active")
    check(backend.snapshot.customConfig?.acLowPowerMode == false, "AC LPM remains false")
    check(backend.snapshot.customConfig?.batteryLowPowerMode == false, "Opening lid restores Battery LPM to full speed")

    // Plug -> unplug while lid OPEN -> must NEVER enable Battery or AC LPM
    backend.snapshot.powerSource = .ac
    backend.snapshot.isCharging = true
    ctrl.handlePowerSourceChanged()
    check(backend.snapshot.customConfig?.acLowPowerMode == false, "Open lid plug-in MUST NOT enable AC LPM")
    backend.snapshot.powerSource = .battery
    backend.snapshot.isCharging = false
    ctrl.handlePowerSourceChanged()
    check(backend.snapshot.customConfig?.batteryLowPowerMode == false, "Open lid unplug onto battery MUST NOT enable Battery LPM")

    // Stop to normal
    _ = ctrl.stopToNormal()
    check(backend.snapshot.sleepDisabled == .no, "stopToNormal clears SleepDisabled")
}

runTest("SessionController: thermal .serious warns without killing job; .critical preserves LPM and sleeps") {
    let backend = MockPowerBackend()
    backend.snapshot.powerSource = .battery
    backend.snapshot.clamshellClosed = .yes
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)
    _ = ctrl.startCaffeine(durationSeconds: nil)
    check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "Already-closed lid enables battery LPM")

    ctrl.handleThermalChanged(.serious)
    check(ctrl.ledger.mode == .caffeine, ".serious must NOT kill caffeine mode")
    check(ctrl.currentUIState().isAlertVisual, ".serious should show alert visual")

    ctrl.handleThermalChanged(.critical)
    check(ctrl.ledger.mode == .normal, ".critical must exit to normal mode")
    check(ctrl.ledger.protectionLocked, ".critical must set protectionLocked")
    check(backend.snapshot.sleepDisabled == .no, ".critical must clear SleepDisabled to 0")
    check(backend.snapshot.customConfig?.batteryLowPowerMode == true, ".critical MUST preserve LPM=1 during overheat")
    check(backend.systemSleepCount == 1, ".critical must call IOPMSleepSystem once")

    // Repeated .critical (DarkWake) must NOT loop sleep
    ctrl.handleThermalChanged(.critical)
    check(backend.systemSleepCount == 1, "protectionLocked prevents repeated sleep requests")

    // Wake and cool down for 5 minutes -> LPM restored automatically
    backend.snapshot.thermalPressure = .nominal
    ctrl.handleSystemDidWake()
    backend.currentDate = backend.currentDate.addingTimeInterval(301)
    ctrl.tick()
    check(backend.snapshot.customConfig?.batteryLowPowerMode == false, "LPM restores 5 min after cooldown")
}

runTest("SessionController: low battery <=20% triggers emergency sleep on battery only") {
    let backend = MockPowerBackend()
    backend.snapshot.powerSource = .battery
    backend.snapshot.batteryPercent = 24
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)
    _ = ctrl.startCaffeine(durationSeconds: nil)

    check(ctrl.ledger.mode == .caffeine, "24% should only warn, not stop")
    check(ctrl.currentUIState().bannerText?.contains("偏低") == true, "24% should display warning banner")

    backend.snapshot.batteryPercent = 19
    ctrl.handlePowerSourceChanged()
    check(ctrl.ledger.mode == .normal, "<=20% on battery must stop caffeine")
    check(backend.snapshot.sleepDisabled == .no, "<=20% must clear SleepDisabled")
    check(backend.systemSleepCount == 1, "<=20% must call IOPMSleepSystem")
}

runTest("SessionController: external manual LPM edit is respected without clobbering") {
    let backend = MockPowerBackend()
    backend.snapshot.powerSource = .battery
    backend.snapshot.clamshellClosed = .yes
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)
    _ = ctrl.startCaffeine(durationSeconds: nil)
    check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "App turned battery LPM on while closed")

    backend.snapshot.customConfig?.batteryLowPowerMode = false
    backend.executedCommands.removeAll()
    _ = ctrl.stopToNormal()

    check(!backend.executedCommands.contains(.batteryLowPowerOff), "Must not clobber external LPM change")
    check(ctrl.ledger.conflictNotice != nil, "Should record conflict notice")
}

runTest("SessionController: cancelling stop preserves existing timer") {
    let backend = MockPowerBackend()
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)
    _ = ctrl.startCaffeine(durationSeconds: 3600)
    let savedDeadline = ctrl.ledger.deadlineEpoch

    backend.failingCommands[.disableSleepOff] = .cancelled
    let res = ctrl.stopToNormal()
    if case .failure(.cancelled) = res {
        check(ctrl.ledger.deadlineEpoch == savedDeadline, "Cancelled stop must preserve deadline")
        check(ctrl.ledger.mode == .caffeine, "Cancelled stop must keep caffeine active")
    } else {
        check(false, "Expected cancelled error")
    }
}

runTest("SessionController: crash recovery reconciles expired deadline on relaunch") {
    let backend = MockPowerBackend()
    backend.snapshot.powerSource = .battery
    backend.snapshot.clamshellClosed = .yes
    let storage = InMemoryLedgerStorage()
    let ctrl1 = SessionController(backend: backend, storage: storage)
    _ = ctrl1.startCaffeine(durationSeconds: 1800)
    check(backend.snapshot.sleepDisabled == .yes, "Initially active")
    check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "Battery LPM enabled while closed on battery")

    backend.currentDate = backend.currentDate.addingTimeInterval(3600)
    backend.currentUptime += 3600
    let ctrl2 = SessionController(backend: backend, storage: storage)
    check(ctrl2.ledger.mode == .normal, "Relaunch must reconcile expired session to normal")
    check(backend.snapshot.sleepDisabled == .no, "Relaunch must clear SleepDisabled")
    check(backend.snapshot.customConfig?.batteryLowPowerMode == false, "Relaunch must restore Battery LPM")
}

runTest("SessionController: auto-heals when external daemon resets SleepDisabled (with circuit breaker)") {
    let backend = MockPowerBackend()
    backend.snapshot.clamshellClosed = .yes
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)
    _ = ctrl.startCaffeine(durationSeconds: nil)
    check(backend.snapshot.sleepDisabled == .yes, "Caffeine active")

    // Simulate UURemote resetting SleepDisabled to 0 ten minutes later
    backend.currentUptime += 600
    backend.snapshot.sleepDisabled = .no
    ctrl.handleRootDomainChanged()
    check(ctrl.ledger.mode == .caffeine, "Must stay in caffeine mode after external reset")
    check(backend.snapshot.sleepDisabled == .yes, "Must auto-heal SleepDisabled back to 1")
    check(ctrl.ledger.conflictNotice?.contains("拦截") == true, "Should note interception")

    // Simulate aggressive fighting: 2 more resets within 60s still heal, 4th trips circuit breaker
    for _ in 0..<2 {
        backend.currentUptime += 5
        backend.snapshot.sleepDisabled = .no
        ctrl.handleRootDomainChanged()
        check(ctrl.ledger.mode == .caffeine, "Heal #2 and #3 should stay in caffeine")
    }
    backend.currentUptime += 5
    backend.snapshot.sleepDisabled = .no
    ctrl.handleRootDomainChanged()
    check(ctrl.ledger.mode == .normal, "4th reset within 60s must trip circuit breaker")
    check(ctrl.ledger.conflictNotice?.contains("冲突") == true, "Should explain conflict")
}

// MARK: - 5. Regression Tests for P0/P1/P2 Audit Fixes

runTest("P0-1: external SleepDisabled=1 adopted into caffeine MUST be cleared on emergency protection & deadline expiry") {
    // Case A: Emergency thermal protection clears external SleepDisabled=1
    let backend = MockPowerBackend()
    backend.snapshot.sleepDisabled = .yes
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)
    check(ctrl.currentUIState().externalSleepDisabledDetected, "Normal mode with external SleepDisabled=1 must flag externalSleepDisabledDetected")
    check(ctrl.currentUIState().mode == .normal, "Must stay in normal mode until user takes over")

    _ = ctrl.startCaffeine(durationSeconds: 1800)
    check(ctrl.ledger.mode == .caffeine, "Should enter caffeine mode")
    check(!ctrl.ledger.sleepDisabled.ownedByApp, "Adopted external SleepDisabled has ownedByApp=false")

    ctrl.handleThermalChanged(.critical)
    check(ctrl.ledger.mode == .normal, "Emergency protection must exit caffeine")
    check(backend.snapshot.sleepDisabled == .no, "Emergency protection MUST force-clear external SleepDisabled=1")
    check(backend.systemSleepCount == 1, "Emergency protection must invoke requestSystemSleep after clearing")

    // Case B: Timed caffeine deadline expiry clears external SleepDisabled=1
    let backend2 = MockPowerBackend()
    backend2.snapshot.sleepDisabled = .yes
    let storage2 = InMemoryLedgerStorage()
    let ctrl2 = SessionController(backend: backend2, storage: storage2)
    _ = ctrl2.startCaffeine(durationSeconds: 600)
    backend2.currentDate = backend2.currentDate.addingTimeInterval(605)
    backend2.currentUptime += 605
    ctrl2.tick()
    check(ctrl2.ledger.mode == .normal, "Deadline expiry must exit caffeine")
    check(backend2.snapshot.sleepDisabled == .no, "Deadline expiry MUST force-clear external SleepDisabled=1")

    // Case C: reconcileOnLaunch with protectionLocked=true clears external SleepDisabled=1
    let backend3 = MockPowerBackend()
    backend3.snapshot.sleepDisabled = .yes
    let storage3 = InMemoryLedgerStorage()
    var saved = SessionLedger()
    saved.protectionLocked = true
    saved.sleepDisabled.ownedByApp = false
    storage3.ledger = saved
    _ = SessionController(backend: backend3, storage: storage3)
    check(backend3.snapshot.sleepDisabled == .no, "reconcileOnLaunch with protectionLocked must force-clear external SleepDisabled=1")
}

runTest("P0-1: failed clear during emergency protection sets pendingEmergencySleep and retries sleep once cleared") {
    let backend = MockPowerBackend()
    backend.snapshot.powerSource = .battery
    backend.snapshot.batteryPercent = 50
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)
    _ = ctrl.startCaffeine(durationSeconds: nil)

    // Sudoers missing when battery drops to 18%
    backend.failingCommands[.disableSleepOff] = .permissionMissing("no sudoers")
    backend.snapshot.batteryPercent = 18
    ctrl.handlePowerSourceChanged()

    check(ctrl.ledger.protectionLocked, "Must lock protection")
    check(ctrl.ledger.sleepDisabled.pendingRestore, "Must mark sleepDisabled.pendingRestore")
    check(ctrl.ledger.pendingEmergencySleep, "Must set pendingEmergencySleep=true when clear fails")
    check(backend.snapshot.sleepDisabled == .yes, "SleepDisabled is still 1")
    check(backend.systemSleepCount == 0, "Must NOT blindly call IOPMSleepSystem while SleepDisabled == 1")

    // Sudoers fixed while hazard is STILL active (still 18% on battery) -> tick clears and retries sleep
    backend.failingCommands.removeValue(forKey: .disableSleepOff)
    ctrl.tick()
    check(backend.snapshot.sleepDisabled == .no, "tick() must clear SleepDisabled")
    check(!ctrl.ledger.pendingEmergencySleep, "pendingEmergencySleep must clear after retry")
    check(backend.systemSleepCount == 1, "tick() must invoke requestSystemSleep once SleepDisabled clears")

    // Subsequent tick must NOT sleep again
    ctrl.tick()
    check(backend.systemSleepCount == 1, "Must not sleep twice")

    // Hazard resolved before clear succeeds -> must NOT spuriously sleep
    let backend2 = MockPowerBackend()
    backend2.snapshot.powerSource = .battery
    backend2.snapshot.batteryPercent = 50
    let storage2 = InMemoryLedgerStorage()
    let ctrl2 = SessionController(backend: backend2, storage: storage2)
    _ = ctrl2.startCaffeine(durationSeconds: nil)
    backend2.failingCommands[.disableSleepOff] = .permissionMissing("no sudoers")
    backend2.snapshot.batteryPercent = 18
    ctrl2.handlePowerSourceChanged()
    check(ctrl2.ledger.pendingEmergencySleep, "pendingEmergencySleep set")
    // User plugs in AC before sudoers is fixed
    backend2.snapshot.powerSource = .ac
    backend2.failingCommands.removeValue(forKey: .disableSleepOff)
    ctrl2.tick()
    check(backend2.snapshot.sleepDisabled == .no, "SleepDisabled cleared")
    check(!ctrl2.ledger.pendingEmergencySleep, "pendingEmergencySleep cleared")
    check(backend2.systemSleepCount == 0, "Must NOT sleep if hazard already resolved (AC plugged in)")
}

runTest("P2: SudoersInspector respects negated !root in RunAsUsers and exposes managedEntryPresent when externallyManaged") {
    let deniedSample = """
    Sudoers entry: /private/etc/sudoers.d/nonroot
        RunAsUsers: ALL, !root
        Options: !authenticate
        Commands:
    \tALL
    """
    let deniedRes = SudoersInspector.parse(sudoLLOutput: deniedSample)
    check(deniedRes.state == .notConfigured, "RunAsUsers: ALL, !root must NOT grant root NOPASSWD, got \(deniedRes.state)")
    check(deniedRes.allowedNoPasswd.isEmpty, "allowedNoPasswd must be empty for ALL, !root")

    let deniedUid0 = """
    Sudoers entry: /private/etc/sudoers.d/nonroot0
        RunAsUsers: ALL, !#0
        Options: !authenticate
        Commands:
    \tALL
    """
    check(SudoersInspector.parse(sudoLLOutput: deniedUid0).state == .notConfigured, "ALL, !#0 must deny root")

    let externalPlusManaged = """
    Sudoers entry: /private/etc/sudoers.d/lidawake
        RunAsUsers: root
        Options: !authenticate
        Commands:
    \t/usr/bin/pmset -a disablesleep 0
    \t/usr/bin/pmset -a disablesleep 1

    Sudoers entry: /private/etc/sudoers.d/corp_all
        RunAsUsers: ALL
        Options: !authenticate
        Commands:
    \tALL
    """
    let extRes = SudoersInspector.parse(sudoLLOutput: externalPlusManaged)
    check(extRes.state == .externallyManaged, "Expected externallyManaged, got \(extRes.state)")
    check(extRes.managedEntryPresent, "Must still report managedEntryPresent=true so leftover file can be removed")
}

runTest("P2: parseDisplaySleepPreventers handles nested parentheses cleanly") {
    let sample = """
    Assertion status system-wide:
       PreventUserIdleDisplaySleep    1
    Listed by owning process:
       pid 12345(Google Chrome Helper (Renderer)): [0x0001e72f0005804f] 00:27:16 PreventUserIdleDisplaySleep named: "Video Wake Lock (1080p)"
       pid 678(MyApp (Beta) (v2)): [0x0000145300058dc1] 01:02:03 NoDisplaySleepAssertion named: "Test"
       pid 999(caffeinate): [0x0000145300058dc2] 00:01:00 PreventUserIdleSystemSleep named: "not display"
    """
    let preventers = HardwarePowerReader.parseDisplaySleepPreventers(sample)
    check(preventers == ["Google Chrome Helper (Renderer)", "MyApp (Beta) (v2)"], "Unexpected preventers: \(preventers)")
}

runTest("P1: verifyCommandApplied retries transient propagation lag") {
    var attempts = 0
    let res = NativeSystemActions.verifyCommandApplied(
        .disableSleepOn,
        retryCount: 3,
        retryDelayMicros: 5_000
    ) { _ in
        attempts += 1
        if attempts < 3 {
            return .failure(.verificationMismatch(field: "SleepDisabled", expected: "yes", actual: "no"))
        }
        return .success(())
    }
    check((try? res.get()) != nil, "Should succeed on 3rd attempt")
    check(attempts == 3, "Expected 3 attempts, got \(attempts)")
}

runTest("P1: verificationMismatch reconciles against hardware without orphaning LPM or SleepDisabled") {
    // Case A: batteryLowPowerOn actually flips hardware to true, then returns verificationMismatch
    let backend = MockPowerBackend()
    backend.snapshot.powerSource = .battery
    backend.snapshot.clamshellClosed = .no
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)
    _ = ctrl.startCaffeine(durationSeconds: nil)

    backend.failingCommands[.batteryLowPowerOn] = .verificationMismatch(field: "LPM", expected: "1", actual: "0")
    backend.applyHardwareBeforeFailure.insert(.batteryLowPowerOn)
    backend.snapshot.clamshellClosed = .yes
    ctrl.handleRootDomainChanged()

    check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "Hardware LPM flipped to true")
    check(ctrl.ledger.batteryLowPower.ownedByApp, "Must NOT wipe ownedByApp on verificationMismatch when hardware actually applied")
    check(ctrl.ledger.batteryLowPower.lastVerifiedValue == true, "Should reconcile lastVerifiedValue to true")

    // Opening lid must now restore LPM to false (not orphaned!)
    backend.failingCommands.removeAll()
    backend.applyHardwareBeforeFailure.removeAll()
    backend.snapshot.clamshellClosed = .no
    ctrl.handleRootDomainChanged()
    check(backend.snapshot.customConfig?.batteryLowPowerMode == false, "Opening lid must restore non-orphaned LPM to false")

    // Case B: startCaffeine disableSleepOn flips hardware to .yes, then returns verificationMismatch
    let backend2 = MockPowerBackend()
    let storage2 = InMemoryLedgerStorage()
    let ctrl2 = SessionController(backend: backend2, storage: storage2)
    backend2.failingCommands[.disableSleepOn] = .verificationMismatch(field: "SleepDisabled", expected: "yes", actual: "no")
    backend2.applyHardwareBeforeFailure.insert(.disableSleepOn)

    let startRes = ctrl2.startCaffeine(durationSeconds: nil)
    if case .failure(.verificationMismatch) = startRes {
        check(ctrl2.ledger.sleepDisabled.ownedByApp, "Must retain sleepDisabled ownership on mismatch when hardware is .yes")
        check(ctrl2.ledger.sleepDisabled.pendingRestore, "Must mark pendingRestore so tick() cleans up")
    } else {
        check(false, "Expected verificationMismatch failure")
    }

    backend2.failingCommands.removeAll()
    ctrl2.tick()
    check(backend2.snapshot.sleepDisabled == .no, "tick() must clean up SleepDisabled=1 instead of orphaning it")
}

runTest("P1: zero pmset -g custom spawns in Normal mode on battery % updates & cache updated in closed-lid caffeine") {
    let backend = MockPowerBackend()
    backend.snapshot.powerSource = .battery
    backend.snapshot.batteryPercent = 80
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)

    let baselineReads = backend.customPmsetReadCount
    for pct in stride(from: 79, through: 70, by: -1) {
        backend.snapshot.batteryPercent = pct
        ctrl.handlePowerSourceChanged()
    }
    check(backend.customPmsetReadCount == baselineReads, "Normal mode battery % updates must spawn 0 pmset -g custom calls (got \(backend.customPmsetReadCount - baselineReads))")

    // Open-lid caffeine mode also must not spawn pmset -g custom on battery % ticks
    _ = ctrl.startCaffeine(durationSeconds: nil)
    let openCaffeineReads = backend.customPmsetReadCount
    backend.snapshot.batteryPercent = 69
    ctrl.handlePowerSourceChanged()
    check(backend.customPmsetReadCount == openCaffeineReads, "Open-lid caffeine battery % update must spawn 0 pmset -g custom calls")

    // Closed-lid caffeine with autoLowPower updates snapshot.customConfig cache
    backend.snapshot.clamshellClosed = .yes
    ctrl.handlePowerSourceChanged()
    check(backend.customPmsetReadCount > openCaffeineReads, "Closed-lid caffeine should inspect custom pmset")
    check(ctrl.snapshot.customConfig?.batteryLowPowerMode == true, "snapshot.customConfig cache must reflect newly applied battery LPM=true")
}

runTest("P1: preserve active countdown timer when clicking already-checked Caffeine item; allow explicit cancel") {
    let backend = MockPowerBackend()
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)

    _ = ctrl.startCaffeine(durationSeconds: 3600)
    let savedDeadline = ctrl.ledger.deadlineEpoch
    check(savedDeadline != nil, "Timer should be set")

    // Clicking checked Caffeine menu item passes preserveExistingTimerIfActive: true
    _ = ctrl.startCaffeine(durationSeconds: nil, preserveExistingTimerIfActive: true)
    check(ctrl.ledger.deadlineEpoch == savedDeadline, "Clicking checked Caffeine item must preserve existing countdown timer")

    // Clicking "一直保持（取消定时）" passes preserveExistingTimerIfActive: false
    _ = ctrl.startCaffeine(durationSeconds: nil, preserveExistingTimerIfActive: false)
    check(ctrl.ledger.deadlineEpoch == nil, "Explicit cancel timer must clear deadlineEpoch")
}

runTest("P1: startCaffeine preserves protectionLocked & cooldown on cancel/failure and clears heal history on fresh start") {
    let backend = MockPowerBackend()
    backend.snapshot.powerSource = .battery
    backend.snapshot.clamshellClosed = .yes
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)

    _ = ctrl.startCaffeine(durationSeconds: nil)
    ctrl.handleThermalChanged(.critical)
    check(ctrl.ledger.protectionLocked, "protectionLocked set")
    check(ctrl.ledger.pendingCooldownLowPowerRestore, "cooldown LPM restore pending")

    // Cool down enough to attempt manual restart, but user cancels admin prompt
    backend.snapshot.thermalPressure = .nominal
    backend.failingCommands[.disableSleepOn] = .cancelled
    let cancelRes = ctrl.startCaffeine(durationSeconds: nil)
    if case .failure(.cancelled) = cancelRes {
        check(ctrl.ledger.protectionLocked, "Cancelled startCaffeine MUST preserve protectionLocked")
        check(ctrl.ledger.pendingCooldownLowPowerRestore, "Cancelled startCaffeine MUST preserve pendingCooldownLowPowerRestore")
    } else {
        check(false, "Expected cancelled error")
    }

    // Fresh session clears externalResetHealUptimes
    backend.failingCommands.removeAll()
    _ = ctrl.startCaffeine(durationSeconds: nil)
    for _ in 0..<2 {
        backend.currentUptime += 2
        backend.snapshot.sleepDisabled = .no
        ctrl.handleRootDomainChanged()
    }
    _ = ctrl.stopToNormal()
    _ = ctrl.startCaffeine(durationSeconds: nil)
    // 3 heals in the NEW session must all succeed without prematurely tripping the circuit breaker
    for i in 1...3 {
        backend.currentUptime += 2
        backend.snapshot.sleepDisabled = .no
        ctrl.handleRootDomainChanged()
        check(ctrl.ledger.mode == .caffeine, "Fresh session heal #\(i) should succeed")
    }
}

runTest("P1: tick() retries batteryLowPower/acLowPower pendingRestore when not holding LPM") {
    let backend = MockPowerBackend()
    backend.snapshot.powerSource = .battery
    backend.snapshot.clamshellClosed = .yes
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)
    _ = ctrl.startCaffeine(durationSeconds: nil)
    check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "Battery LPM enabled while closed on battery")

    // Lid opens, but restoring Battery LPM fails transiently
    backend.failingCommands[.batteryLowPowerOff] = .permissionMissing("transient")
    backend.snapshot.clamshellClosed = .no
    ctrl.handleRootDomainChanged()
    check(ctrl.ledger.batteryLowPower.pendingRestore, "batteryLowPower.pendingRestore should be true")
    check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "Still true until retry succeeds")

    // If lid closes again on battery in caffeine autoLowPower, tick() must NOT restore LPM
    backend.failingCommands.removeAll()
    backend.snapshot.clamshellClosed = .yes
    ctrl.tick()
    check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "Must NOT restore LPM while closed-lid battery caffeine autoLowPower is active")

    // Plugging into AC while closed -> tick() retries and restores batteryLowPower!
    backend.snapshot.powerSource = .ac
    ctrl.tick()
    check(backend.snapshot.customConfig?.batteryLowPowerMode == false, "tick() must retry and restore batteryLowPower on AC")
    check(!ctrl.ledger.batteryLowPower.pendingRestore, "pendingRestore cleared")

    // Legacy upgrade safety: cold-start failure sets pendingRestore and tick() retries cleanup even while battery closed-lid LPM stays active
    let legacyBackend = MockPowerBackend()
    legacyBackend.snapshot.powerSource = .battery
    legacyBackend.snapshot.clamshellClosed = .yes
    legacyBackend.snapshot.sleepDisabled = .yes
    legacyBackend.snapshot.customConfig = PmsetCustomConfig(batteryLowPowerMode: true, acLowPowerMode: true)
    legacyBackend.failingCommands[.acLowPowerOff] = .permissionMissing("transient")
    let legacyStorage = JSONRoundTripLedgerStorage()
    var legacyLedger = SessionLedger()
    legacyLedger.mode = .caffeine
    legacyLedger.sleepDisabled = ManagedResourceRecord(ownedByApp: true, originalValue: false, lastVerifiedValue: true, pendingRestore: false)
    legacyLedger.batteryLowPower = ManagedResourceRecord(ownedByApp: true, originalValue: false, lastVerifiedValue: true, pendingRestore: false)
    legacyLedger.acLowPower = ManagedResourceRecord(ownedByApp: true, originalValue: false, lastVerifiedValue: true, pendingRestore: false)
    legacyStorage.saveLedger(legacyLedger)

    let upgradedCtrl = SessionController(backend: legacyBackend, storage: legacyStorage)
    check(upgradedCtrl.ledger.acLowPower.pendingRestore, "Failed upgrade AC LPM restore marks pendingRestore")
    check(legacyBackend.snapshot.customConfig?.batteryLowPowerMode == true, "Battery closed-lid LPM remains active during upgrade")
    legacyBackend.failingCommands.removeAll()
    upgradedCtrl.tick()
    check(legacyBackend.snapshot.customConfig?.acLowPowerMode == false, "tick() must retry and restore legacy app-owned AC LPM")
    check(!upgradedCtrl.ledger.acLowPower.ownedByApp && !upgradedCtrl.ledger.acLowPower.pendingRestore, "Legacy AC LPM ledger cleared after tick()")
    check(legacyBackend.snapshot.customConfig?.batteryLowPowerMode == true, "Battery closed-lid LPM stays active after legacy AC cleanup")
}

runTest("Review Fix: battery-only auto LPM edge cases (manual LPM preserved on spec change, AC zero-pmset, refresh race, AC critical banner)") {
    // 1. Changing virtual display refresh rate while battery closed-lid must NOT override manual LPM OFF
    do {
        let backend = MockPowerBackend()
        backend.snapshot.powerSource = .battery
        backend.snapshot.clamshellClosed = .yes
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "Auto battery LPM enabled")
        check(ctrl.snapshot.activeLowPowerMode == true, "activeLowPowerMode synced immediately on enable")

        _ = ctrl.toggleSystemLowPowerMode(allowInteractivePrompt: false)
        check(backend.snapshot.customConfig?.batteryLowPowerMode == false, "User manually turned battery LPM OFF")
        ctrl.updatePreferences { $0.virtualDisplayRefreshRate = .hz60 }
        check(backend.snapshot.customConfig?.batteryLowPowerMode == false, "Changing virtual display refresh rate must NOT re-enable manually disabled LPM")
    }

    // 2. AC closed-lid caffeine: start already closed, power updates, .serious thermal -> zero AC LPM & zero pmset -g custom churn; .critical omits cooldown phrasing
    do {
        let backend = MockPowerBackend()
        backend.snapshot.powerSource = .ac
        backend.snapshot.clamshellClosed = .yes
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        check(backend.snapshot.customConfig?.acLowPowerMode == false, "Starting caffeine already closed on AC keeps AC LPM off")

        let readsAfterStart = backend.customPmsetReadCount
        backend.snapshot.batteryPercent = 85
        ctrl.handlePowerSourceChanged()
        ctrl.handleThermalChanged(.serious)
        ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
        check(backend.customPmsetReadCount == readsAfterStart, "AC closed-lid power/thermal/spec updates spawn 0 pmset -g custom calls")
        check(backend.snapshot.customConfig?.acLowPowerMode == false, "AC closed-lid .serious thermal keeps AC LPM off")

        backend.snapshot.thermalPressure = .critical
        ctrl.handleThermalChanged(.critical)
        check(!ctrl.ledger.pendingCooldownLowPowerRestore, "AC .critical thermal without managed LPM does not set cooldown restore")
        check(ctrl.ledger.protectionReason?.contains("保留低功耗待冷却") == false, "AC .critical thermal banner does not falsely claim cooldown LPM")
    }

    // 3. refresh() updating lastClamshellClosed before handleRootDomainChanged() still immediately restores battery LPM on lid open
    do {
        let backend = MockPowerBackend()
        backend.snapshot.powerSource = .battery
        backend.snapshot.clamshellClosed = .yes
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "Battery LPM enabled while closed")

        backend.snapshot.clamshellClosed = .no
        ctrl.refresh(includeCustomPmset: false) // Simulates menuWillOpen racing ahead of IOPMrootDomain callback
        ctrl.handleRootDomainChanged()
        check(backend.snapshot.customConfig?.batteryLowPowerMode == false, "handleRootDomainChanged restores battery LPM immediately even after refresh() race")
        check(ctrl.snapshot.activeLowPowerMode == false, "activeLowPowerMode synced immediately on restore")
    }
}

runTest("P0-3: beginSudoersRemoval atomically prevents TOCTOU race with startCaffeine") {
    let backend = MockPowerBackend()
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)

    check(ctrl.beginSudoersRemoval(), "Allowed in normal mode with no pending restore")
    check(!ctrl.currentUIState().canRemoveSudoers, "Second concurrent removal blocked")
    let startDuringRemove = ctrl.startCaffeine(durationSeconds: nil)
    if case .failure = startDuringRemove {
        check(ctrl.ledger.mode == .normal, "Cannot start caffeine while sudoers removal is in progress")
    } else {
        check(false, "Expected startCaffeine to fail during sudoers removal")
    }
    ctrl.endSudoersRemoval()
    check((try? ctrl.startCaffeine(durationSeconds: nil).get()) != nil, "startCaffeine works again after endSudoersRemoval")
    check(!ctrl.beginSudoersRemoval(), "Cannot remove sudoers while in caffeine mode")
}

runTest("SessionLedger: backward-compatible JSON decode when pendingEmergencySleep key is absent") {
    let legacyJSON = """
    {
      "schemaVersion": 2,
      "sessionID": "11111111-2222-3333-4444-555555555555",
      "mode": "caffeine",
      "sleepDisabled": { "ownedByApp": true, "originalValue": false, "appliedValue": true, "lastVerifiedValue": true, "pendingRestore": false },
      "batteryLowPower": { "ownedByApp": false, "pendingRestore": false },
      "acLowPower": { "ownedByApp": false, "pendingRestore": false },
      "pendingCooldownLowPowerRestore": false,
      "protectionLocked": false
    }
    """
    let decoded = try? JSONDecoder().decode(SessionLedger.self, from: Data(legacyJSON.utf8))
    check(decoded != nil, "Must decode legacy v2 ledger without pendingEmergencySleep key")
    check(decoded?.mode == .caffeine, "Mode preserved")
    check(decoded?.pendingEmergencySleep == false, "pendingEmergencySleep defaults to false")
}

runTest("P2: SafeProcessRunner concurrent stdout+stderr flood, UTF-8 truncation, grandchild drain, and pgroup timeout kill") {
    // 1. Concurrent stdout + stderr flood (>128KB each)
    let floodScript = """
    import sys
    for _ in range(400):
        sys.stdout.write('O' * 512)
        sys.stderr.write('E' * 512)
    sys.stdout.flush()
    sys.stderr.flush()
    """
    let floodRes = SafeProcessRunner.run("/usr/bin/python3", arguments: ["-c", floodScript], timeout: 5.0, maxBytes: 8192)
    check(floodRes.exitCode == 0, "Flood should exit 0, got \(floodRes.exitCode)")
    check(!floodRes.timedOut, "Flood must not time out")
    check(floodRes.stdout.count == 8192, "Stdout capped at 8192, got \(floodRes.stdout.count)")
    check(floodRes.stderr.count == 8192, "Stderr capped at 8192, got \(floodRes.stderr.count)")

    // 2. UTF-8 multi-byte boundary truncation (each '中' is 3 bytes; maxBytes=5 splits 2nd char)
    let utf8Res = SafeProcessRunner.run("/usr/bin/python3", arguments: ["-c", "import sys; sys.stdout.write('中中中中')"], timeout: 5.0, maxBytes: 5)
    check(utf8Res.exitCode == 0, "UTF-8 test exit 0")
    check(!utf8Res.stdout.isEmpty, "Truncated UTF-8 must NOT collapse to empty string")
    check(utf8Res.stdout.hasPrefix("中"), "Should preserve valid prefix before replacement char")

    // 3. Grandchild holding BOTH stdout & stderr open drains concurrently (~1.0s, NOT 2.0s serial)
    let t0 = ProcessInfo.processInfo.systemUptime
    let gcRes = SafeProcessRunner.run("/bin/sh", arguments: ["-c", "echo hi; echo err >&2; (sleep 3) & exit 0"], timeout: 5.0)
    let gcElapsed = ProcessInfo.processInfo.systemUptime - t0
    check(gcRes.exitCode == 0, "Grandchild parent exited 0, got \(gcRes.exitCode)")
    check(gcRes.stdout.contains("hi"), "Should capture stdout")
    check(gcRes.stderr.contains("err"), "Should capture stderr")
    check(gcElapsed < 1.75, "Concurrent drain must be ~1.0s (not 2.0s serial), took \(String(format: "%.2f", gcElapsed))s")

    // 4. Timeout kills process group including grandchild
    let t1 = ProcessInfo.processInfo.systemUptime
    let killRes = SafeProcessRunner.run("/bin/sh", arguments: ["-c", "sleep 20 & echo $!; wait"], timeout: 0.3)
    let killElapsed = ProcessInfo.processInfo.systemUptime - t1
    check(killRes.timedOut, "Expected timedOut == true")
    check(killRes.exitCode == -2, "Expected exitCode -2")
    check(killElapsed < 1.5, "Process-group kill should finish promptly, took \(String(format: "%.2f", killElapsed))s")
    if let childPid = Int32(killRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)), childPid > 0 {
        usleep(50_000)
        let alive = (kill(childPid, 0) == 0)
        check(!alive, "Grandchild PID \(childPid) must be killed by process-group termination")
    }

    // 5. osascript compatibility under posix_spawn + FD leak check across 30 runs
    let osaRes = SafeProcessRunner.run("/usr/bin/osascript", arguments: ["-e", "return \"ok\""], timeout: 5.0)
    check(osaRes.exitCode == 0 && osaRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "ok", "osascript should run cleanly under SafeProcessRunner")

    let fdCountBefore = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
    for _ in 0..<30 {
        let r = SafeProcessRunner.run("/usr/bin/true", arguments: [], timeout: 2.0)
        check(r.exitCode == 0, "/usr/bin/true exit 0")
    }
    let fdCountAfter = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
    check(fdCountAfter <= fdCountBefore + 2, "SafeProcessRunner must not leak FDs (before=\(fdCountBefore), after=\(fdCountAfter))")
}

runTest("P0-2 & P1: SystemEventMonitor idempotent start/stop, concurrent lifecycle stress, and CF Get Rule loop") {
    let q = DispatchQueue(label: "com.local.lidawake.test.monitor")
    let monitor = SystemEventMonitor(queue: q)
    monitor.onRootDomainChanged = {}
    monitor.onPowerSourceChanged = {}

    // Idempotent double start & double stop
    monitor.start()
    check(monitor.running, "Monitor should be running after start()")
    monitor.start()
    check(monitor.running, "Double start() must be idempotent")
    monitor.stop()
    check(!monitor.running, "Monitor should be stopped after stop()")
    monitor.stop()
    check(!monitor.running, "Double stop() must be idempotent")

    // Concurrent start/stop stress from multiple threads (TSan target)
    let group = DispatchGroup()
    for i in 0..<8 {
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            for j in 0..<10 {
                if (i + j) % 2 == 0 {
                    monitor.start()
                } else {
                    monitor.stop()
                }
            }
            group.leave()
        }
    }
    group.wait()
    monitor.stop()
    check(!monitor.running, "Monitor cleanly stopped after concurrent stress")

    // FD leak check across repeated start/stop cycles
    q.sync {}
    let monFdBefore = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
    for _ in 0..<15 {
        monitor.start()
        monitor.start()
        monitor.stop()
    }
    q.sync {}
    usleep(50_000)
    q.sync {}
    let monFdAfter = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
    check(monFdAfter <= monFdBefore + 2, "SystemEventMonitor must not leak FDs (before=\(monFdBefore), after=\(monFdAfter))")

    // Parallel SafeProcessRunner + HardwarePowerReader.readPowerSourceInfo() (verifies CF Get Rule & TSan safety)
    let stressGroup = DispatchGroup()
    for _ in 0..<4 {
        stressGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            for _ in 0..<25 {
                _ = HardwarePowerReader.readPowerSourceInfo()
            }
            let r = SafeProcessRunner.run("/bin/echo", arguments: ["ok"], timeout: 5.0)
            check(r.exitCode == 0 && r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "ok", "Concurrent echo failed")
            stressGroup.leave()
        }
    }
    stressGroup.wait()
}

runTest("Review Fix 1: SafeProcessRunner kills SIGTERM-ignoring grandchildren and caps drainFd on continuous flood") {
    // 1. SIGTERM-ignoring grandchild must be killed by SIGKILL fallback on timeout
    let trapRes = SafeProcessRunner.run(
        "/bin/sh",
        arguments: ["-c", "(trap '' TERM; sleep 15) & echo $!; wait"],
        timeout: 0.3
    )
    check(trapRes.timedOut, "Expected timedOut == true")
    check(trapRes.exitCode == -2, "Expected exitCode -2")
    if let gcPid = Int32(trapRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)), gcPid > 0 {
        usleep(50_000)
        let alive = (kill(gcPid, 0) == 0)
        if alive { kill(gcPid, SIGKILL) }
        check(!alive, "SIGTERM-ignoring grandchild PID \(gcPid) MUST be killed by SIGKILL on timeout")
    } else {
        check(false, "Expected grandchild PID on stdout, got '\(trapRes.stdout)'")
    }

    // 2. Continuous high-throughput stdout flood from background queue must respect timeout promptly
    let floodDone = DispatchSemaphore(value: 0)
    var floodResult: ProcessRunResult?
    let t0 = ProcessInfo.processInfo.systemUptime
    DispatchQueue.global(qos: .userInitiated).async {
        floodResult = SafeProcessRunner.run(
            "/usr/bin/python3",
            arguments: ["-c", "import os; b=b'A'*65536\nwhile True: os.write(1, b)"],
            timeout: 0.3,
            maxBytes: 4096
        )
        floodDone.signal()
    }
    let waited = floodDone.wait(timeout: .now() + 2.5)
    let elapsed = ProcessInfo.processInfo.systemUptime - t0
    check(waited == .success, "Continuous flood must not hang")
    check(floodResult?.timedOut == true, "Continuous flood must time out")
    check(elapsed < 1.0, "Continuous flood should time out near 0.3s (not 1.3s+ drain starvation), took \(String(format: "%.2f", elapsed))s")
}

runTest("Review Fix 2: SudoersInspector handles negated commands, RunAsUsers ordering, and bare pmset") {
    let negatedCmdSample = """
    Sudoers entry: /private/etc/sudoers.d/corp
        RunAsUsers: ALL
        Options: !authenticate
        Commands:
    \tALL
    \t!/usr/bin/pmset -a disablesleep 1
    """
    let negRes = SudoersInspector.parse(sudoLLOutput: negatedCmdSample)
    check(!negRes.allowedNoPasswd.contains(.disableSleepOn), "Negated !disablesleep 1 must revoke disableSleepOn")
    check(negRes.allowedNoPasswd.contains(.disableSleepOff), "Other commands remain allowed")
    check(negRes.state == .partial, "Expected .partial when 1 of 6 is negated, got \(negRes.state)")

    let runAsOrderSample = """
    Sudoers entry: /private/etc/sudoers.d/order
        RunAsUsers: !root, root
        Options: !authenticate
        Commands:
    \t/usr/bin/pmset
    """
    let orderRes = SudoersInspector.parse(sudoLLOutput: runAsOrderSample)
    check(orderRes.state == .externallyManaged, "Last-match-wins !root, root + bare /usr/bin/pmset should allow all 6, got \(orderRes.state)")
    check(orderRes.allowedNoPasswd.count == 6, "Bare /usr/bin/pmset allows all 6 commands")
}

runTest("Review Fix 3: sleepDisabledPendingClear & reconcileInteractiveCommandFailure prevent UI lie and orphaning") {
    let backend = MockPowerBackend()
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)

    // Simulate interactive osascript setting SleepDisabled=1 on hardware then returning verificationMismatch
    backend.snapshot.sleepDisabled = .yes
    let recRes = ctrl.reconcileInteractiveCommandFailure(
        .disableSleepOn,
        error: .verificationMismatch(field: "SleepDisabled", expected: "yes", actual: "no")
    )
    if case .failure(.verificationMismatch) = recRes {
        let ui = ctrl.currentUIState()
        check(ctrl.ledger.sleepDisabled.ownedByApp, "Must adopt ownership so SleepDisabled=1 is not orphaned")
        check(ctrl.ledger.sleepDisabled.pendingRestore, "Must mark pendingRestore")
        check(ui.sleepDisabledPendingClear, "UI must flag sleepDisabledPendingClear=true")
        check(ui.isAlertVisual, "UI must show alert visual when SleepDisabled is still 1 in normal mode")
        check(!ui.canRemoveSudoers, "Must block sudoers removal while SleepDisabled clear is pending")
    } else {
        check(false, "Expected verificationMismatch")
    }

    // tick() clears it cleanly
    ctrl.tick()
    check(backend.snapshot.sleepDisabled == .no, "tick() clears pending SleepDisabled")
    check(!ctrl.currentUIState().sleepDisabledPendingClear, "sleepDisabledPendingClear clears once restored")
}

runTest("Review Fix 4: tick() dedups expired clear, open-lid thermal omits false cooldown, LPM pendingRestore clears cleanly, fresh customConfig read") {
    // 4A: Expired deadline without sudoers only attempts disableSleepOff ONCE per tick()
    let backend = MockPowerBackend()
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)
    _ = ctrl.startCaffeine(durationSeconds: 60)
    backend.failingCommands[.disableSleepOff] = .permissionMissing("no sudoers")
    backend.executedCommands.removeAll()
    backend.currentDate = backend.currentDate.addingTimeInterval(65)
    backend.currentUptime += 65
    ctrl.tick()
    let offAttempts = backend.executedCommands.filter { $0 == .disableSleepOff }.count
    check(offAttempts == 1, "Expired deadline must attempt disableSleepOff once per tick (got \(offAttempts))")
    check(ctrl.currentUIState().isAlertVisual, "Failed expiry clear must set isAlertVisual=true")

    // 4B: Open-lid critical thermal protection (no app-owned LPM) must NOT set pendingCooldownLowPowerRestore
    let backend2 = MockPowerBackend()
    backend2.snapshot.clamshellClosed = .no
    let storage2 = InMemoryLedgerStorage()
    let ctrl2 = SessionController(backend: backend2, storage: storage2)
    _ = ctrl2.startCaffeine(durationSeconds: nil)
    ctrl2.handleThermalChanged(.critical)
    check(ctrl2.ledger.protectionLocked, "Protection locked on critical thermal")
    check(!ctrl2.ledger.pendingCooldownLowPowerRestore, "Open lid with no app-owned LPM must NOT set pendingCooldownLowPowerRestore")
    check(ctrl2.currentUIState().canRemoveSudoers, "canRemoveSudoers must NOT be blocked when no LPM is pending")

    // 4C: LPM pendingRestore converging to originalValue must NOT emit false manual-edit conflict notice
    let backend3 = MockPowerBackend()
    backend3.snapshot.powerSource = .battery
    backend3.snapshot.clamshellClosed = .yes
    let storage3 = InMemoryLedgerStorage()
    let ctrl3 = SessionController(backend: backend3, storage: storage3)
    _ = ctrl3.startCaffeine(durationSeconds: nil)
    backend3.failingCommands[.batteryLowPowerOff] = .verificationMismatch(field: "LPM", expected: "0", actual: "1")
    backend3.snapshot.clamshellClosed = .no
    ctrl3.handleRootDomainChanged()
    check(ctrl3.ledger.batteryLowPower.pendingRestore, "pendingRestore marked on failed restore")
    // Hardware finishes propagating lowpowermode=0 before next tick
    backend3.failingCommands.removeAll()
    backend3.snapshot.customConfig?.batteryLowPowerMode = false
    ctrl3.tick()
    check(!ctrl3.ledger.batteryLowPower.ownedByApp && !ctrl3.ledger.batteryLowPower.pendingRestore, "LPM record cleared")
    check(ctrl3.ledger.conflictNotice == nil, "Must NOT emit false manual-edit conflict notice when pendingRestore converged (got \(ctrl3.ledger.conflictNotice ?? "nil"))")

    // 4D: updatePreferences refreshes customConfig before ensureLowPowerForCurrentSource so manual LPM=true isn't clobbered
    let backend4 = MockPowerBackend()
    backend4.snapshot.powerSource = .battery
    backend4.snapshot.clamshellClosed = .yes
    let storage4 = InMemoryLedgerStorage()
    let ctrl4 = SessionController(backend: backend4, storage: storage4)
    ctrl4.updatePreferences { $0.autoLowPower = false }
    _ = ctrl4.startCaffeine(durationSeconds: nil)
    // User manually turns Battery LPM ON externally while autoLowPower is off
    backend4.snapshot.customConfig?.batteryLowPowerMode = true
    // Now user enables autoLowPower -> must read fresh customConfig=true and NOT claim ownership
    ctrl4.updatePreferences { $0.autoLowPower = true }
    check(!ctrl4.ledger.batteryLowPower.ownedByApp, "Must NOT claim ownership when user already enabled Battery LPM manually")
    _ = ctrl4.stopToNormal()
    check(backend4.snapshot.customConfig?.batteryLowPowerMode == true, "Must NOT clobber user's manual Battery LPM on stopToNormal")
}

// MARK: - Keyboard Cleaning Mode Tests

runTest("KeyboardEventFilter: blocks keyboard and media keys while passing trackpad/mouse events through") {
    // Event mask must include keyboard + NX_SYSDEFINED and exclude trackpad/mouse events
    let mask = KeyboardEventFilter.eventMask
    check((mask & (1 << CGEventType.keyDown.rawValue)) != 0, "Mask must include keyDown")
    check((mask & (1 << CGEventType.keyUp.rawValue)) != 0, "Mask must include keyUp")
    check((mask & (1 << CGEventType.flagsChanged.rawValue)) != 0, "Mask must include flagsChanged")
    check((mask & (1 << UInt64(KeyboardEventFilter.systemDefinedRawValue))) != 0, "Mask must include NX_SYSDEFINED")
    check((mask & (1 << CGEventType.leftMouseDown.rawValue)) == 0, "Mask must NOT include leftMouseDown")
    check((mask & (1 << CGEventType.mouseMoved.rawValue)) == 0, "Mask must NOT include mouseMoved")
    check((mask & (1 << CGEventType.scrollWheel.rawValue)) == 0, "Mask must NOT include scrollWheel")

    // Regular key events
    check(KeyboardEventFilter.decide(type: .keyDown, isAutorepeat: false) == .block(countsAsKeyPress: true), "keyDown must block and count")
    check(KeyboardEventFilter.decide(type: .keyDown, isAutorepeat: true) == .block(countsAsKeyPress: false), "autorepeat keyDown must block without inflating counter")
    check(KeyboardEventFilter.decide(type: .keyUp) == .block(countsAsKeyPress: false), "keyUp must block without double counting")

    // Modifier keys
    check(KeyboardEventFilter.didAddModifier(previous: [], current: [.maskCommand]), "Adding Command counts as modifier press")
    check(!KeyboardEventFilter.didAddModifier(previous: [.maskCommand], current: []), "Releasing Command does not count as press")
    check(!KeyboardEventFilter.didAddModifier(previous: [], current: [.maskNonCoalesced]), "Non-modifier flags must be ignored")
    check(KeyboardEventFilter.decide(type: .flagsChanged, modifierAdded: true) == .block(countsAsKeyPress: true), "flagsChanged press must block and count")
    check(KeyboardEventFilter.decide(type: .flagsChanged, modifierAdded: false) == .block(countsAsKeyPress: false), "flagsChanged release must block without counting")

    // Media keys (NX_SYSDEFINED subtype 8) vs non-media system events (subtype 7 mouse aux)
    let sysDefinedType = CGEventType(rawValue: KeyboardEventFilter.systemDefinedRawValue)!
    check(
        KeyboardEventFilter.decide(type: sysDefinedType, systemDefinedSubtype: 8, mediaKeyState: 0x0A) == .block(countsAsKeyPress: true),
        "Media key down must block and count"
    )
    check(
        KeyboardEventFilter.decide(type: sysDefinedType, systemDefinedSubtype: 8, mediaKeyState: 0x0B) == .block(countsAsKeyPress: false),
        "Media key up must block without counting"
    )
    check(
        KeyboardEventFilter.decide(type: sysDefinedType, systemDefinedSubtype: 7, mediaKeyState: 0x0A) == .passThrough,
        "Mouse aux NX_SYSDEFINED subtype 7 must pass through"
    )

    // Mouse / trackpad events pass through
    check(KeyboardEventFilter.decide(type: .leftMouseDown) == .passThrough, "leftMouseDown must pass through")
    check(KeyboardEventFilter.decide(type: .mouseMoved) == .passThrough, "mouseMoved must pass through")
    check(KeyboardEventFilter.decide(type: .scrollWheel) == .passThrough, "scrollWheel must pass through")
}

runTest("KeyboardCleaningController: permission check, start/stop lifecycle, counting, failure rollback, auto-stop") {
    let backend = MockKeyboardBlockerBackend()
    backend.accessibilityTrusted = false
    let ctrl = KeyboardCleaningController(backend: backend, observeWorkspaceNotifications: false)
    var observedStates: [KeyboardCleaningUIState] = []
    ctrl.onStateChanged = { observedStates.append($0) }

    // 1. Permission denied does not start blocking or mutate active state
    if case .failure(.accessibilityPermissionDenied) = ctrl.start() {
        check(true, "Missing Accessibility returned accessibilityPermissionDenied")
    } else {
        check(false, "Missing Accessibility must return accessibilityPermissionDenied")
    }
    check(!ctrl.state.isActive, "Must remain inactive when permission denied")
    check(backend.startCallCount == 0, "Must not call startBlocking without Accessibility permission")

    // 2. Tap creation failure rolls back cleanly
    backend.accessibilityTrusted = true
    backend.startResult = .failure(.eventTapCreationFailed)
    if case .failure(.eventTapCreationFailed) = ctrl.start() {
        check(true, "Tap failure propagated")
    } else {
        check(false, "Tap failure must propagate")
    }
    check(!ctrl.state.isActive, "Must remain inactive on tap failure")

    // 3. Successful start activates blocking, tracks key presses, and is idempotent
    backend.startResult = .success(())
    backend.secureInputEnabled = true
    if case .success = ctrl.start() {
        check(true, "Start succeeded once permitted")
    } else {
        check(false, "Start should succeed once permitted")
    }
    check(ctrl.state.isActive && ctrl.state.blockedKeyCount == 0 && ctrl.state.secureInputDetected, "Initial active state must reflect secure input")
    check(backend.isBlocking, "Backend should be blocking")

    let startCallsBeforeRepeat = backend.startCallCount
    if case .success = ctrl.start() {
        check(true, "Repeated start while active succeeded")
    } else {
        check(false, "Repeated start while active should be idempotent")
    }
    check(backend.startCallCount == startCallsBeforeRepeat, "Idempotent start must not recreate tap")

    backend.simulateBlockedKeyPress()
    backend.simulateBlockedKeyPress()
    check(ctrl.state.blockedKeyCount == 2, "Blocked key presses should increment counter (got \(ctrl.state.blockedKeyCount))")

    // Secure input status clears dynamically on refresh
    backend.secureInputEnabled = false
    ctrl.refreshSecureInputStatus()
    check(!ctrl.state.secureInputDetected, "refreshSecureInputStatus should clear warning once secure input ends")

    // 4. System auto-stop (lock screen / sleep) cleanly stops and resets counter
    ctrl.handleSystemAutoStop()
    check(!ctrl.state.isActive && ctrl.state.blockedKeyCount == 0, "Auto-stop must deactivate and reset state")
    check(!backend.isBlocking, "Backend must stop blocking on auto-stop")

    // 5. Re-entering starts fresh from 0 and explicit stop works cleanly
    if case .success = ctrl.start() {
        check(true, "Re-entering cleaning mode succeeded")
    } else {
        check(false, "Re-entering cleaning mode should succeed")
    }
    check(ctrl.state.blockedKeyCount == 0, "Re-entering must start with 0 blocked keys")
    ctrl.stop()
    check(!ctrl.state.isActive && !backend.isBlocking, "Explicit stop must deactivate cleaning mode")
    check(!observedStates.isEmpty, "UI observer must receive state transitions")
}

runTest("KeyboardCleaningHUDController: layout fits with secure-input warning and exit button has no keyEquivalent") {
    _ = NSApplication.shared
    var exitRequestedCount = 0
    let hud = KeyboardCleaningHUDController(onExitRequested: { exitRequestedCount += 1 })
    check(hud.exitButton.keyEquivalent.isEmpty, "Exit button must NOT bind a keyboard shortcut")

    hud.update(state: KeyboardCleaningUIState(isActive: true, blockedKeyCount: 42, secureInputDetected: true))
    guard let content = hud.window?.contentView,
          let stack = content.subviews.first as? NSStackView else {
        check(false, "Could not inspect KeyboardCleaningHUDController view hierarchy")
        return
    }
    content.layoutSubtreeIfNeeded()
    let requiredHeight = stack.fittingSize.height + 28 + 18
    check(
        requiredHeight <= content.frame.height,
        "KeyboardCleaningHUDController content (\(requiredHeight)pt) must fit in panel (\(content.frame.height)pt) even with secure-input warning"
    )

    hud.exitButton.performClick(nil)
    check(exitRequestedCount == 1, "Clicking exit button with pointer must invoke onExitRequested")
}

runTest("System Low Power Mode toggle: battery and AC execute matching pmset commands and stay user-owned") {
    let backend = MockPowerBackend()
    backend.snapshot.powerSource = .battery
    backend.snapshot.activeLowPowerMode = false
    backend.snapshot.customConfig = PmsetCustomConfig(batteryLowPowerMode: false, acLowPowerMode: false)
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)

    // 1. Toggle ON on battery -> executes .batteryLowPowerOn and stays user-owned (ownedByApp == false)
    let onAttempt = ctrl.toggleSystemLowPowerMode(allowInteractivePrompt: false)
    check(onAttempt.targetEnabled == true && onAttempt.command == .batteryLowPowerOn, "Battery toggle ON should target .batteryLowPowerOn")
    if case .success = onAttempt.result {
        check(true, "Battery toggle ON succeeded")
    } else {
        check(false, "Battery toggle ON should succeed")
    }
    check(backend.executedCommands == [.batteryLowPowerOn], "Must execute .batteryLowPowerOn")
    check(ctrl.currentUIState().snapshot.activeLowPowerMode == true, "UI snapshot should show activeLowPowerMode == true")
    check(!ctrl.ledger.batteryLowPower.ownedByApp && !ctrl.ledger.batteryLowPower.pendingRestore, "Manual LPM ON must NOT set ownedByApp")

    // 2. Enter Caffeine, close lid, open lid, stopToNormal -> must NOT revert user's manual battery LPM
    _ = ctrl.startCaffeine(durationSeconds: nil)
    backend.snapshot.clamshellClosed = .yes
    ctrl.handleRootDomainChanged()
    backend.snapshot.clamshellClosed = .no
    ctrl.handleRootDomainChanged()
    _ = ctrl.stopToNormal()
    check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "Caffeine lid-open and stopToNormal must preserve user's manual battery LPM")
    check(!backend.executedCommands.contains(.batteryLowPowerOff), "Must NOT execute .batteryLowPowerOff for user-owned LPM")

    // 3. Toggle OFF on battery -> executes .batteryLowPowerOff
    backend.executedCommands.removeAll()
    let offAttempt = ctrl.toggleSystemLowPowerMode(allowInteractivePrompt: false)
    check(offAttempt.targetEnabled == false && offAttempt.command == .batteryLowPowerOff, "Battery toggle OFF should target .batteryLowPowerOff")
    if case .success = offAttempt.result {
        check(true, "Battery toggle OFF succeeded")
    } else {
        check(false, "Battery toggle OFF should succeed")
    }
    check(backend.executedCommands == [.batteryLowPowerOff], "Must execute .batteryLowPowerOff")
    check(ctrl.currentUIState().snapshot.activeLowPowerMode == false, "UI snapshot should show activeLowPowerMode == false")

    // 4. Switch to AC -> toggle ON/OFF targets .acLowPowerOn / .acLowPowerOff
    backend.snapshot.powerSource = .ac
    backend.snapshot.activeLowPowerMode = false
    backend.executedCommands.removeAll()
    let acOn = ctrl.toggleSystemLowPowerMode(allowInteractivePrompt: false)
    check(acOn.targetEnabled == true && acOn.command == .acLowPowerOn, "AC toggle ON should target .acLowPowerOn")
    check(backend.executedCommands == [.acLowPowerOn], "Must execute .acLowPowerOn")
    check(!ctrl.ledger.acLowPower.ownedByApp, "Manual AC LPM ON must NOT set ownedByApp")

    let acOff = ctrl.toggleSystemLowPowerMode(allowInteractivePrompt: false)
    check(acOff.targetEnabled == false && acOff.command == .acLowPowerOff, "AC toggle OFF should target .acLowPowerOff")
    check(backend.executedCommands == [.acLowPowerOn, .acLowPowerOff], "Must execute .acLowPowerOff")
}

runTest("System Low Power Mode manual OFF clears app-owned LPM & cooldown restore without conflict notice") {
    let backend = MockPowerBackend()
    backend.snapshot.powerSource = .battery
    backend.snapshot.batteryPercent = 80
    backend.snapshot.activeLowPowerMode = false
    backend.snapshot.customConfig = PmsetCustomConfig(batteryLowPowerMode: false, acLowPowerMode: false)
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)

    // Closed-lid Caffeine claims batteryLowPower ownership
    _ = ctrl.startCaffeine(durationSeconds: nil)
    backend.snapshot.clamshellClosed = .yes
    ctrl.handleRootDomainChanged()
    check(ctrl.ledger.batteryLowPower.ownedByApp == true, "Closed-lid caffeine should own batteryLowPower")

    // Critical thermal locks protection and marks cooldown restore
    backend.snapshot.thermalPressure = .critical
    ctrl.handleThermalChanged(.critical)
    check(ctrl.ledger.pendingCooldownLowPowerRestore == true, "Critical thermal should arm cooldown LPM restore")

    // User manually turns OFF Low Power Mode
    let res = ctrl.toggleSystemLowPowerMode(allowInteractivePrompt: false).result
    if case .success = res {
        check(true, "Manual LPM OFF succeeded")
    } else {
        check(false, "Manual LPM OFF should succeed")
    }
    check(!ctrl.ledger.batteryLowPower.ownedByApp && !ctrl.ledger.batteryLowPower.pendingRestore, "Manual OFF must clear batteryLowPower ownership and pendingRestore")
    check(!ctrl.ledger.pendingCooldownLowPowerRestore && ctrl.ledger.cooldownStartedEpoch == nil, "Manual OFF must clear cooldown LPM restore when no owned LPM remains")
    check(ctrl.ledger.conflictNotice == nil, "Manual OFF via LidAwake should not produce an external-modification conflict notice")
}

runTest("System Low Power Mode handles permissionMissing, unknown power source, and verificationMismatch reconciliation") {
    let backend = MockPowerBackend()
    backend.snapshot.powerSource = .battery
    backend.snapshot.activeLowPowerMode = false
    backend.failingCommands[.batteryLowPowerOn] = .permissionMissing("no sudoers")
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)

    // 1. permissionMissing leaves ledger untouched and returns expected command for interactive fallback
    let attempt = ctrl.toggleSystemLowPowerMode(allowInteractivePrompt: false)
    check(attempt.command == .batteryLowPowerOn, "Attempt should return .batteryLowPowerOn for fallback")
    if case .failure(.permissionMissing) = attempt.result {
        check(true, "Returned .permissionMissing")
    } else {
        check(false, "Expected .permissionMissing")
    }
    check(!ctrl.ledger.batteryLowPower.ownedByApp && !ctrl.ledger.batteryLowPower.pendingRestore, "permissionMissing must not corrupt ledger")

    // 2. Interactive command success records user-owned state cleanly
    backend.snapshot.customConfig?.batteryLowPowerMode = true
    backend.snapshot.activeLowPowerMode = true
    ctrl.recordManualLowPowerCommandSuccess(.batteryLowPowerOn)
    check(!ctrl.ledger.batteryLowPower.ownedByApp, "Interactive manual LPM ON must stay user-owned")
    check(ctrl.currentUIState().snapshot.activeLowPowerMode == true, "UI snapshot updated after interactive success")

    // 3. verificationMismatch when hardware already matches target reconciles to .success
    backend.failingCommands.removeAll()
    backend.failingCommands[.batteryLowPowerOff] = .verificationMismatch(field: "lowpowermode", expected: "0", actual: "1")
    backend.applyHardwareBeforeFailure.insert(.batteryLowPowerOff)
    let mismatchRes = ctrl.toggleSystemLowPowerMode(allowInteractivePrompt: false).result
    if case .success = mismatchRes {
        check(true, "verificationMismatch reconciled to .success when hardware matches target")
    } else {
        check(false, "Expected .verificationMismatch with matching hardware to reconcile to .success")
    }

    // 4. Unknown power source returns explicit failure instead of silently guessing
    backend.snapshot.powerSource = .unknown
    let unknownRes = ctrl.toggleSystemLowPowerMode(allowInteractivePrompt: false).result
    if case .failure(.commandFailed) = unknownRes {
        check(true, "Unknown power source returned explicit error")
    } else {
        check(false, "Unknown power source must fail explicitly")
    }
}

// MARK: - Input Source Guard Tests

runTest("InputSourceGuard: restores WeType after password-field Secure Input ends (both event orders)") {
    let backend = MockInputSourceGuardBackend()
    let store = InMemoryInputSourceGuardStore(enabled: true)
    let ctrl = InputSourceGuardController(backend: backend, store: store, scheduleTimers: false)
    ctrl.start()
    check(backend.observing, "Guard must observe when enabled")
    check(ctrl.state.lastNonASCIISource == MockInputSourceGuardBackend.wetype, "Initial non-ASCII source recorded")
    check(store.lastNonASCIIID == MockInputSourceGuardBackend.wetype.id, "Initial non-ASCII source persisted")

    // Order A: Secure Input activates + system switches to ABC
    backend.secureInputEnabled = true
    backend.secureOwner = (pid: 4321, name: "1Password")
    backend.current = MockInputSourceGuardBackend.abc
    backend.onInputSourceChanged?()
    check(ctrl.state.secureInputActive, "Must detect active Secure Input")
    check(ctrl.state.secureInputOwnerName == "1Password" && ctrl.state.secureInputOwnerPID == 4321, "Must expose Secure Input owner")
    check(ctrl.state.pendingRestoreSource == MockInputSourceGuardBackend.wetype, "Must arm restore to WeType")
    check(backend.selectCalls.isEmpty, "Must NOT attempt to switch while Secure Input is active")

    // Leave password field, macOS fails to restore and stays on ABC
    backend.secureInputEnabled = false
    backend.secureOwner = nil
    ctrl.handlePollTick()
    check(backend.current == MockInputSourceGuardBackend.wetype, "Must immediately restore WeType once Secure Input ends")
    check(ctrl.state.restoreCount == 1, "restoreCount should increment to 1")
    ctrl.handleRestoreRetryStep(expectedTargetID: MockInputSourceGuardBackend.wetype.id, isFinalAttempt: true)
    check(ctrl.state.restoreCount == 1, "Final verification step must not double-count restoreCount")
    check(ctrl.state.pendingRestoreSource == nil, "Pending restore cleared after final verification")

    // Order B: ABC switches first, then Secure Input flips true 0.3s later (correlation window)
    backend.selectCalls.removeAll()
    backend.nowUptime += 10.0
    backend.current = MockInputSourceGuardBackend.abc
    backend.onInputSourceChanged?()
    check(backend.selectCalls.isEmpty, "Must wait during correlation window without forcing switch")

    backend.nowUptime += 0.3
    backend.secureInputEnabled = true
    ctrl.handlePollTick()
    check(ctrl.state.pendingRestoreSource == MockInputSourceGuardBackend.wetype, "Correlation window must capture WeType")

    backend.nowUptime += 1.0
    backend.secureInputEnabled = false
    ctrl.handlePollTick()
    check(backend.current == MockInputSourceGuardBackend.wetype, "Must restore WeType after correlated Secure Input ends")
    check(ctrl.state.restoreCount == 2, "restoreCount should be 2")
}

runTest("InputSourceGuard: strictly respects deliberate manual switch to ABC (even if later entering password field)") {
    let backend = MockInputSourceGuardBackend()
    let store = InMemoryInputSourceGuardStore(enabled: true)
    let ctrl = InputSourceGuardController(backend: backend, store: store, scheduleTimers: false)
    ctrl.start()

    // User manually switches from WeType to ABC (no Secure Input)
    backend.current = MockInputSourceGuardBackend.abc
    backend.onInputSourceChanged?()
    backend.nowUptime += 2.0
    ctrl.handlePollTick()
    check(backend.current == MockInputSourceGuardBackend.abc, "Deliberate switch to ABC must NEVER be overridden")
    check(backend.selectCalls.isEmpty, "Zero select calls on deliberate switch to ABC")

    // Later, user clicks into a password field while already on ABC, then leaves it
    backend.nowUptime += 5.0
    backend.secureInputEnabled = true
    ctrl.handlePollTick()
    check(ctrl.state.pendingRestoreSource == nil, "Entering password field from user-chosen ABC must NOT arm restore")

    backend.nowUptime += 2.0
    backend.secureInputEnabled = false
    ctrl.handlePollTick()
    check(backend.current == MockInputSourceGuardBackend.abc, "Leaving password field must keep user-chosen ABC")
    check(backend.selectCalls.isEmpty, "Must still make zero select calls")
}

runTest("InputSourceGuard: handles multi-password Tab transition, TIS retry lag, system auto-restore, and user override") {
    let backend = MockInputSourceGuardBackend()
    let store = InMemoryInputSourceGuardStore(enabled: true)
    let ctrl = InputSourceGuardController(backend: backend, store: store, scheduleTimers: false)
    ctrl.start()

    // Enter Password field A
    backend.secureInputEnabled = true
    backend.current = MockInputSourceGuardBackend.abc
    backend.onInputSourceChanged?()

    // Leave field A, first TISSelectInputSource is dropped by macOS lag
    backend.dropNextSelectCount = 1
    backend.secureInputEnabled = false
    ctrl.handlePollTick()
    check(backend.current == MockInputSourceGuardBackend.abc, "First dropped attempt leaves current at ABC")
    check(ctrl.state.restoreCount == 0, "Failed first attempt must not increment restoreCount")

    // Before retry finishes, user Tabs into Confirm Password field B (Secure Input re-engages)
    backend.secureInputEnabled = true
    ctrl.handleRestoreRetryStep(expectedTargetID: MockInputSourceGuardBackend.wetype.id, isFinalAttempt: false)
    check(ctrl.state.pendingRestoreSource == MockInputSourceGuardBackend.wetype, "Re-entering Secure Input must preserve WeType target")

    // Leave field B -> first attempt dropped again, retry succeeds
    backend.dropNextSelectCount = 1
    backend.secureInputEnabled = false
    ctrl.handlePollTick()
    check(backend.current == MockInputSourceGuardBackend.abc, "Dropped initial attempt after field B")

    ctrl.handleRestoreRetryStep(expectedTargetID: MockInputSourceGuardBackend.wetype.id, isFinalAttempt: false)
    check(backend.current == MockInputSourceGuardBackend.wetype, "Retry step must recover WeType")
    check(ctrl.state.restoreCount == 1, "Successful retry increments restoreCount once")
    ctrl.handleRestoreRetryStep(expectedTargetID: MockInputSourceGuardBackend.wetype.id, isFinalAttempt: true)
    check(ctrl.state.restoreCount == 1, "Final check must not double-count")

    // If macOS already restored a non-ASCII source (or user picked Pinyin) on exit, do not intervene
    backend.selectCalls.removeAll()
    backend.secureInputEnabled = true
    backend.current = MockInputSourceGuardBackend.abc
    backend.onInputSourceChanged?()
    backend.secureInputEnabled = false
    backend.current = MockInputSourceGuardBackend.pinyin
    ctrl.handlePollTick()
    check(backend.selectCalls.isEmpty, "Must not overwrite when non-ASCII source is already active on exit")
    check(ctrl.state.restoreCount == 1, "No-op exit must not increment restoreCount")
}

runTest("InputSourceGuard: restores after lock/sleep session, respects toggle OFF, manual fallback, and removed target") {
    let backend = MockInputSourceGuardBackend()
    let store = InMemoryInputSourceGuardStore(enabled: true)
    let ctrl = InputSourceGuardController(backend: backend, store: store, scheduleTimers: false)
    ctrl.start()

    // Lock screen while on WeType -> unlock leaves macOS on ABC -> auto-restore WeType
    backend.onSessionWillResign?()
    backend.current = MockInputSourceGuardBackend.abc
    backend.onSessionDidBecomeActive?()
    check(backend.current == MockInputSourceGuardBackend.wetype, "Unlocking session must restore pre-lock WeType")
    ctrl.handleRestoreRetryStep(expectedTargetID: MockInputSourceGuardBackend.wetype.id, isFinalAttempt: true)

    // Lock screen while deliberately on ABC -> unlock keeps ABC
    backend.selectCalls.removeAll()
    backend.current = MockInputSourceGuardBackend.abc
    backend.onInputSourceChanged?()
    backend.nowUptime += 2.0
    ctrl.handlePollTick()
    backend.onSessionWillResign?()
    backend.onSessionDidBecomeActive?()
    check(backend.current == MockInputSourceGuardBackend.abc && backend.selectCalls.isEmpty, "Unlocking from user-chosen ABC must stay ABC")

    // Manual fallback works when on ABC & not in Secure Input, blocked during Secure Input
    backend.secureInputEnabled = true
    check(!ctrl.restoreLastNonASCIIManually(), "Manual restore must refuse while Secure Input is active")
    backend.secureInputEnabled = false
    check(ctrl.restoreLastNonASCIIManually(), "Manual restore should switch back to remembered WeType")
    check(backend.current == MockInputSourceGuardBackend.wetype, "Current source should now be WeType")

    // Disabled guard stops observing and ignores Secure Input transitions
    ctrl.setEnabled(false)
    check(!backend.observing && !store.enabled, "Disabling guard must stop observing and persist false")
    backend.selectCalls.removeAll()
    backend.secureInputEnabled = true
    backend.current = MockInputSourceGuardBackend.abc
    backend.onInputSourceChanged?()
    backend.secureInputEnabled = false
    ctrl.handlePollTick()
    check(backend.selectCalls.isEmpty, "Disabled guard must never switch input source")

    // Removed target input source fails gracefully without crashing
    ctrl.setEnabled(true)
    backend.current = MockInputSourceGuardBackend.wetype
    backend.onInputSourceChanged?()
    backend.secureInputEnabled = true
    backend.current = MockInputSourceGuardBackend.abc
    backend.onInputSourceChanged?()
    backend.availableSources.removeValue(forKey: MockInputSourceGuardBackend.wetype.id)
    backend.secureInputEnabled = false
    ctrl.handlePollTick()
    check(backend.current == MockInputSourceGuardBackend.abc && ctrl.state.pendingRestoreSource == nil, "Missing target source must clear cleanly")
}

// MARK: - 6. Deterministic Fixed-Seed State-Machine Fuzz Suite

struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }

    mutating func nextInt(_ upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(next() % UInt64(upperBound))
    }

    mutating func nextBool(probabilityPercent: Int = 50) -> Bool {
        nextInt(100) < probabilityPercent
    }
}

final class JSONRoundTripLedgerStorage: LedgerStorage {
    var ledgerData: Data?
    var prefsData: Data?
    var saveCount = 0

    func loadLedger() -> SessionLedger? {
        guard let ledgerData else { return nil }
        return try? JSONDecoder().decode(SessionLedger.self, from: ledgerData)
    }

    func saveLedger(_ ledger: SessionLedger) {
        saveCount += 1
        ledgerData = try? JSONEncoder().encode(ledger)
    }

    func loadPreferences() -> LidAwakePreferences? {
        guard let prefsData else { return nil }
        return try? JSONDecoder().decode(LidAwakePreferences.self, from: prefsData)
    }

    func savePreferences(_ prefs: LidAwakePreferences) {
        prefsData = try? JSONEncoder().encode(prefs)
    }
}

runTest("Fuzz: 10,000-step fixed-seed SessionController/PowerEngine state-machine invariants") {
    var rng = SplitMix64(seed: 0x51D_A11A_CAFE_2026)
    let backend = MockPowerBackend()
    let storage = JSONRoundTripLedgerStorage()
    var ctrl = SessionController(backend: backend, storage: storage)

    // Shadow model of the user's true LPM preferences (independent of app-owned closed-lid LPM)
    var expectedUserBatteryLPM = false
    var expectedUserACLPM = false
    var externalSleepDisabledSetByOtherApp = false

    func syncActiveLPMFromCustom() {
        let cfg = backend.snapshot.customConfig ?? PmsetCustomConfig(batteryLowPowerMode: false, acLowPowerMode: false)
        switch backend.snapshot.powerSource {
        case .battery:
            backend.snapshot.activeLowPowerMode = cfg.batteryLowPowerMode ?? false
        case .ac:
            backend.snapshot.activeLowPowerMode = cfg.acLowPowerMode ?? false
        case .ups, .unknown:
            break
        }
    }

    var fuzzFailures = 0
    func fuzzCheck(_ condition: Bool, _ msg: String) {
        if !condition {
            fuzzFailures += 1
            if fuzzFailures <= 15 {
                check(false, msg)
            }
        }
    }

    func verifyStepInvariants(step: Int, action: String) {
        let ui = ctrl.currentUIState()

        // 1. canRemoveSudoers must ALWAYS be false when in caffeine or any restore is pending
        if ctrl.ledger.mode == .caffeine || ctrl.ledger.hasAnyPendingRestore {
            fuzzCheck(!ui.canRemoveSudoers, "step \(step) (\(action)): canRemoveSudoers must be false while active/pending")
        }

        // 2. If user's original baseline LPM is true, LidAwake must NEVER turn it off
        if expectedUserBatteryLPM {
            fuzzCheck(
                backend.snapshot.customConfig?.batteryLowPowerMode == true,
                "step \(step) (\(action)): user's original Battery LPM=true was clobbered to false!"
            )
        }
        if expectedUserACLPM {
            fuzzCheck(
                backend.snapshot.customConfig?.acLowPowerMode == true,
                "step \(step) (\(action)): user's original AC LPM=true was clobbered to false!"
            )
        }

        // 2b. Auto low power must NEVER claim ownership of AC LPM or mutate AC LPM away from user's baseline
        fuzzCheck(
            !ctrl.ledger.acLowPower.ownedByApp && !ctrl.ledger.acLowPower.pendingRestore,
            "step \(step) (\(action)): auto low power must NEVER claim AC LPM ownership"
        )
        fuzzCheck(
            backend.snapshot.customConfig?.acLowPowerMode == expectedUserACLPM,
            "step \(step) (\(action)): AC LPM must ALWAYS remain at user baseline \(expectedUserACLPM) (actual=\(String(describing: backend.snapshot.customConfig?.acLowPowerMode)))"
        )

        // 3. Active unexpired caffeine mode must NEVER carry a stale sleepDisabled.pendingRestore=true
        if ctrl.ledger.mode == .caffeine {
            let expiredByWall = ctrl.ledger.deadlineEpoch.map { backend.nowDate().timeIntervalSince1970 >= $0 } ?? false
            if !expiredByWall {
                fuzzCheck(
                    !ctrl.ledger.sleepDisabled.pendingRestore,
                    "step \(step) (\(action)): active unexpired caffeine has stale sleepDisabled.pendingRestore=true"
                )
            }
        }

        // 4. In Normal mode with no pending restore and no external SleepDisabled, SleepDisabled MUST be .no
        if ctrl.ledger.mode == .normal
            && !ctrl.ledger.sleepDisabled.ownedByApp
            && !ctrl.ledger.sleepDisabled.pendingRestore
            && !externalSleepDisabledSetByOtherApp {
            fuzzCheck(
                backend.snapshot.sleepDisabled == .no,
                "step \(step) (\(action)): Normal mode without pendingRestore/external has orphaned SleepDisabled=\(backend.snapshot.sleepDisabled)"
            )
        }

        // 5. Whenever no app-owned/pending LPM and no cooldown hold (normal OR open/AC caffeine), hardware LPM MUST match user's baseline
        let notHoldingBatteryLPM = (ctrl.ledger.mode == .normal
            || backend.snapshot.clamshellClosed != .yes
            || backend.snapshot.powerSource != .battery)
        if notHoldingBatteryLPM
            && !ctrl.ledger.pendingCooldownLowPowerRestore
            && !ctrl.ledger.batteryLowPower.ownedByApp
            && !ctrl.ledger.batteryLowPower.pendingRestore {
            fuzzCheck(
                backend.snapshot.customConfig?.batteryLowPowerMode == expectedUserBatteryLPM,
                "step \(step) (\(action)): Battery LPM mismatch outside battery closed-lid hold (actual=\(String(describing: backend.snapshot.customConfig?.batteryLowPowerMode)), expected=\(expectedUserBatteryLPM))"
            )
        }
        if ctrl.ledger.mode == .normal
            && !ctrl.ledger.pendingCooldownLowPowerRestore
            && !ctrl.ledger.acLowPower.ownedByApp
            && !ctrl.ledger.acLowPower.pendingRestore {
            fuzzCheck(
                backend.snapshot.customConfig?.acLowPowerMode == expectedUserACLPM,
                "step \(step) (\(action)): AC LPM mismatch in clean normal mode (actual=\(String(describing: backend.snapshot.customConfig?.acLowPowerMode)), expected=\(expectedUserACLPM))"
            )
        }
    }

    func verifyFullNormalSteadyState(step: Int, reason: String) {
        // Clear any transient faults & hazards, bring to clean Normal steady state, and assert ALL invariants
        backend.failingCommands.removeAll()
        backend.applyHardwareBeforeFailure.removeAll()
        backend.snapshot.thermalPressure = .nominal
        backend.snapshot.batteryPercent = 80
        externalSleepDisabledSetByOtherApp = false

        let stopRes = ctrl.stopToNormal(allowInteractivePrompt: false)
        fuzzCheck((try? stopRes.get()) != nil, "step \(step) (\(reason)): stopToNormal failed with no faults: \(stopRes)")

        fuzzCheck(ctrl.ledger.mode == .normal, "step \(step) (\(reason)): expected normal mode")
        fuzzCheck(backend.snapshot.sleepDisabled == .no, "step \(step) (\(reason)): SleepDisabled MUST be .no in Normal steady state")
        fuzzCheck(!ctrl.ledger.sleepDisabled.ownedByApp && !ctrl.ledger.sleepDisabled.pendingRestore, "step \(step) (\(reason)): dangling sleepDisabled ledger record")
        fuzzCheck(!ctrl.ledger.batteryLowPower.ownedByApp && !ctrl.ledger.batteryLowPower.pendingRestore, "step \(step) (\(reason)): dangling batteryLowPower ledger record")
        fuzzCheck(!ctrl.ledger.acLowPower.ownedByApp && !ctrl.ledger.acLowPower.pendingRestore, "step \(step) (\(reason)): dangling acLowPower ledger record")
        fuzzCheck(!ctrl.ledger.pendingCooldownLowPowerRestore, "step \(step) (\(reason)): dangling cooldown LPM hold")
        fuzzCheck(!ctrl.ledger.pendingEmergencySleep, "step \(step) (\(reason)): dangling pendingEmergencySleep")
        fuzzCheck(
            backend.snapshot.customConfig?.batteryLowPowerMode == expectedUserBatteryLPM,
            "step \(step) (\(reason)): Battery LPM not restored to user baseline \(expectedUserBatteryLPM) (actual=\(String(describing: backend.snapshot.customConfig?.batteryLowPowerMode)))"
        )
        fuzzCheck(
            backend.snapshot.customConfig?.acLowPowerMode == expectedUserACLPM,
            "step \(step) (\(reason)): AC LPM not restored to user baseline \(expectedUserACLPM) (actual=\(String(describing: backend.snapshot.customConfig?.acLowPowerMode)))"
        )
    }

    var crashRecoveryCount = 0
    var normalSteadyChecks = 0

    for step in 1...10_000 {
        let op = rng.nextInt(100)
        var actionName = ""

        if op < 10 {
            // Lid open/close transition
            backend.snapshot.clamshellClosed = rng.nextBool() ? .yes : .no
            actionName = "lid(\(backend.snapshot.clamshellClosed))"
            ctrl.handleRootDomainChanged()
        } else if op < 20 {
            // Power source AC/battery transition + battery %
            backend.snapshot.powerSource = rng.nextBool() ? .ac : .battery
            backend.snapshot.isCharging = (backend.snapshot.powerSource == .ac)
            syncActiveLPMFromCustom()
            actionName = "powerSource(\(backend.snapshot.powerSource))"
            ctrl.handlePowerSourceChanged()
        } else if op < 30 {
            // startCaffeine (indefinite or timed)
            let timed = rng.nextBool()
            let duration: TimeInterval? = timed ? TimeInterval([30, 120, 600, 1800][rng.nextInt(4)]) : nil
            let preserve = rng.nextBool()
            actionName = "startCaffeine(dur=\(String(describing: duration)),preserve=\(preserve))"
            let res = ctrl.startCaffeine(durationSeconds: duration, preserveExistingTimerIfActive: preserve, allowInteractivePrompt: false)
            if case .success = res {
                externalSleepDisabledSetByOtherApp = false
            }
        } else if op < 38 {
            // stopToNormal (cancelCaffeine)
            actionName = "stopToNormal"
            let res = ctrl.stopToNormal(allowInteractivePrompt: false)
            if case .success = res {
                externalSleepDisabledSetByOtherApp = false
            }
        } else if op < 48 {
            // Advance clock & tick() (may expire countdown or finish cooldown)
            let dt = TimeInterval([1, 5, 10, 60, 305, 900][rng.nextInt(6)])
            backend.currentDate = backend.currentDate.addingTimeInterval(dt)
            backend.currentUptime += dt
            actionName = "tick(+\(Int(dt))s)"
            ctrl.tick()
            if backend.snapshot.sleepDisabled == .no {
                externalSleepDisabledSetByOtherApp = false
            }
        } else if op < 56 {
            // Battery level drop (<= 20%, warning, or recovery)
            let pct = [12, 18, 20, 23, 25, 50, 85][rng.nextInt(7)]
            backend.snapshot.batteryPercent = pct
            actionName = "battery(\(pct)%)"
            ctrl.handlePowerSourceChanged()
            if backend.snapshot.sleepDisabled == .no {
                externalSleepDisabledSetByOtherApp = false
            }
        } else if op < 64 {
            // Thermal pressure spike or cooldown (+ optional wake)
            let pressures: [ThermalPressure] = [.nominal, .fair, .serious, .critical]
            let p = pressures[rng.nextInt(pressures.count)]
            backend.snapshot.thermalPressure = p
            actionName = "thermal(\(p))"
            ctrl.handleThermalChanged(p)
            if p <= .fair && rng.nextBool(probabilityPercent: 40) {
                ctrl.handleSystemDidWake()
            }
            if backend.snapshot.sleepDisabled == .no {
                externalSleepDisabledSetByOtherApp = false
            }
        } else if op < 72 {
            // User manual System Low Power Mode toggle via LidAwake
            syncActiveLPMFromCustom()
            let attempt = ctrl.toggleSystemLowPowerMode(allowInteractivePrompt: false)
            let targetOn = attempt.targetEnabled
            actionName = "userToggleLPM(\(targetOn),\(backend.snapshot.powerSource))"
            if case .success = attempt.result {
                if backend.snapshot.powerSource == .battery {
                    expectedUserBatteryLPM = targetOn
                } else if backend.snapshot.powerSource == .ac {
                    expectedUserACLPM = targetOn
                }
            }
        } else if op < 77 {
            // External System Settings LPM toggle (must actually change hardware value, since a no-op 1->1 is unobservable)
            let isBat = rng.nextBool()
            var cfg = backend.snapshot.customConfig ?? PmsetCustomConfig(batteryLowPowerMode: false, acLowPowerMode: false)
            let newVal: Bool
            if isBat {
                newVal = !(cfg.batteryLowPowerMode ?? false)
                cfg.batteryLowPowerMode = newVal
                expectedUserBatteryLPM = newVal
            } else {
                newVal = !(cfg.acLowPowerMode ?? false)
                cfg.acLowPowerMode = newVal
                expectedUserACLPM = newVal
            }
            backend.snapshot.customConfig = cfg
            syncActiveLPMFromCustom()
            actionName = "externalLPM(\(isBat ? "bat" : "ac")=\(newVal))"
            ctrl.handleLowPowerStateChanged()
        } else if op < 83 {
            // Inject or clear command failures / permission missing / verificationMismatch
            if rng.nextBool(probabilityPercent: 55) {
                backend.failingCommands.removeAll()
                backend.applyHardwareBeforeFailure.removeAll()
                actionName = "clearFaults"
            } else {
                let cmd = PowerCommand.allCases[rng.nextInt(PowerCommand.allCases.count)]
                let kind = rng.nextInt(4)
                let err: PowerEngineError
                switch kind {
                case 0:
                    err = .permissionMissing("fuzz no sudoers")
                    backend.applyHardwareBeforeFailure.remove(cmd)
                case 1:
                    err = .cancelled
                    backend.applyHardwareBeforeFailure.remove(cmd)
                case 2:
                    err = .commandFailed(command: cmd.rawValue, exitCode: 1, detail: "fuzz")
                    backend.applyHardwareBeforeFailure.remove(cmd)
                default:
                    err = .verificationMismatch(field: cmd.rawValue, expected: "1", actual: "0")
                    if rng.nextBool() {
                        backend.applyHardwareBeforeFailure.insert(cmd)
                    } else {
                        backend.applyHardwareBeforeFailure.remove(cmd)
                    }
                }
                backend.failingCommands[cmd] = err
                actionName = "injectFault(\(cmd),\(kind))"
            }
        } else if op < 87 {
            // External daemon flips SleepDisabled (e.g. UURemote reset to .no, or external tool sets .yes)
            let toYes = rng.nextBool(probabilityPercent: 30)
            if toYes {
                if backend.snapshot.sleepDisabled == .no {
                    backend.snapshot.sleepDisabled = .yes
                    if ctrl.ledger.mode == .normal && !ctrl.ledger.sleepDisabled.ownedByApp {
                        externalSleepDisabledSetByOtherApp = true
                    }
                }
                actionName = "externalSleepDisabled(.yes)"
            } else {
                backend.snapshot.sleepDisabled = .no
                externalSleepDisabledSetByOtherApp = false
                actionName = "externalSleepDisabled(.no)"
            }
            ctrl.handleRootDomainChanged()
        } else if op < 90 {
            // Preference toggles
            let which = rng.nextInt(3)
            actionName = "togglePref(\(which))"
            ctrl.updatePreferences { p in
                switch which {
                case 0: p.autoLowPower.toggle()
                case 1: p.protectOnCriticalThermal.toggle()
                default: p.protectOnLowBattery.toggle()
                }
            }
        } else if op < 96 {
            // Simulated crash + cold-start recovery from persisted SessionLedger JSON
            crashRecoveryCount += 1
            actionName = "crashAndRecover"

            // Verify JSON round-trip fidelity of persisted ledger
            if let data = storage.ledgerData {
                let decoded1 = try? JSONDecoder().decode(SessionLedger.self, from: data)
                fuzzCheck(decoded1 != nil, "step \(step): persisted SessionLedger JSON failed to decode")
                if let d1 = decoded1 {
                    let reencoded = try? JSONEncoder().encode(d1)
                    let decoded2 = reencoded.flatMap { try? JSONDecoder().decode(SessionLedger.self, from: $0) }
                    fuzzCheck(decoded2 == d1, "step \(step): SessionLedger JSON round-trip not lossless")
                }
            }

            // Cold-start controller #1
            ctrl = SessionController(backend: backend, storage: storage)
            if backend.snapshot.sleepDisabled == .no {
                externalSleepDisabledSetByOtherApp = false
            }

            // Verify cold-start immediately cleans up Normal-mode leftovers & is idempotent when no faults are active
            if backend.failingCommands.isEmpty {
                if ctrl.ledger.mode == .normal {
                    if !externalSleepDisabledSetByOtherApp {
                        fuzzCheck(
                            backend.snapshot.sleepDisabled == .no && !ctrl.ledger.sleepDisabled.pendingRestore,
                            "step \(step): cold-start in Normal mode failed to clear leftover SleepDisabled immediately"
                        )
                    }
                    if !ctrl.ledger.pendingCooldownLowPowerRestore {
                        fuzzCheck(
                            !ctrl.ledger.batteryLowPower.ownedByApp && !ctrl.ledger.batteryLowPower.pendingRestore
                                && !ctrl.ledger.acLowPower.ownedByApp && !ctrl.ledger.acLowPower.pendingRestore,
                            "step \(step): cold-start in Normal mode left dangling app-owned/pending LPM (lid=\(backend.snapshot.clamshellClosed))"
                        )
                    }
                }
                let snapAfter1 = backend.snapshot
                let ledgerAfter1 = ctrl.ledger
                let cmdsBefore2 = backend.executedCommands.count
                ctrl = SessionController(backend: backend, storage: storage)
                fuzzCheck(
                    ctrl.ledger.mode == ledgerAfter1.mode
                        && ctrl.ledger.sleepDisabled == ledgerAfter1.sleepDisabled
                        && ctrl.ledger.batteryLowPower == ledgerAfter1.batteryLowPower
                        && ctrl.ledger.acLowPower == ledgerAfter1.acLowPower,
                    "step \(step): cold-start recovery not idempotent (before=\(ledgerAfter1), after=\(ctrl.ledger))"
                )
                fuzzCheck(
                    backend.snapshot.sleepDisabled == snapAfter1.sleepDisabled
                        && backend.snapshot.customConfig == snapAfter1.customConfig,
                    "step \(step): second cold-start mutated hardware state"
                )
                fuzzCheck(
                    backend.executedCommands.count == cmdsBefore2,
                    "step \(step): second cold-start issued unexpected extra commands"
                )
            }
        } else {
            // Periodic full Normal steady-state convergence check
            normalSteadyChecks += 1
            actionName = "steadyNormalCheck"
            verifyFullNormalSteadyState(step: step, reason: "periodic")
        }

        verifyStepInvariants(step: step, action: actionName)
    }

    // Final convergence to Normal steady state + cold-start recovery verification
    verifyFullNormalSteadyState(step: 10_000, reason: "final")
    ctrl = SessionController(backend: backend, storage: storage)
    fuzzCheck(ctrl.ledger.mode == .normal && backend.snapshot.sleepDisabled == .no, "final cold-start must remain clean Normal")
    fuzzCheck(backend.snapshot.customConfig?.batteryLowPowerMode == expectedUserBatteryLPM, "final cold-start preserves user Battery LPM")
    fuzzCheck(backend.snapshot.customConfig?.acLowPowerMode == expectedUserACLPM, "final cold-start preserves user AC LPM")

    check(fuzzFailures == 0, "10,000-step SessionController fuzz encountered \(fuzzFailures) invariant violation(s)")
    check(crashRecoveryCount > 200, "Fuzz exercised \(crashRecoveryCount) crash+recovery cycles")
    check(normalSteadyChecks > 100, "Fuzz verified \(normalSteadyChecks) Normal steady-state convergences")
}

runTest("Fuzz: 3,000-step fixed-seed InputSourceGuard event-sequence invariants") {
    var rng = SplitMix64(seed: 0x1A90_500C_E60A_2026)
    let backend = MockInputSourceGuardBackend()
    let store = InMemoryInputSourceGuardStore(enabled: true)
    let ctrl = InputSourceGuardController(backend: backend, store: store, scheduleTimers: false)
    ctrl.start()

    var fuzzFailures = 0
    func fuzzCheck(_ condition: Bool, _ msg: String) {
        if !condition {
            fuzzFailures += 1
            if fuzzFailures <= 15 {
                check(false, msg)
            }
        }
    }

    var lastRestoreCount = 0

    func drainRetries(targetID: String) {
        for idx in 0..<InputSourceGuardController.restoreRetryDelays.count {
            let isFinal = (idx == InputSourceGuardController.restoreRetryDelays.count - 1)
            ctrl.handleRestoreRetryStep(expectedTargetID: targetID, isFinalAttempt: isFinal)
        }
    }

    for step in 1...3_000 {
        let op = rng.nextInt(100)
        let selectCountBefore = backend.selectCalls.count
        let wasEnabled = ctrl.state.isEnabled

        if op < 18 {
            // Deliberate user switch to ABC (no Secure Input) -> must NEVER be overridden once settled
            if !backend.secureInputEnabled {
                // Ensure any previous restore flow is settled first if we want to test pure deliberate switch
                let wasPending = (ctrl.state.pendingRestoreSource != nil)
                backend.nowUptime += 2.0
                backend.current = MockInputSourceGuardBackend.abc
                backend.onInputSourceChanged?()
                backend.nowUptime += 2.0
                ctrl.handlePollTick()
                if !wasPending {
                    fuzzCheck(
                        backend.selectCalls.count == selectCountBefore && backend.current == MockInputSourceGuardBackend.abc,
                        "step \(step): deliberate switch to ABC was unexpectedly overridden!"
                    )
                }
            }
        } else if op < 34 {
            // User switches to WeType or Pinyin
            let target = rng.nextBool() ? MockInputSourceGuardBackend.wetype : MockInputSourceGuardBackend.pinyin
            backend.nowUptime += 0.5
            backend.current = target
            backend.onInputSourceChanged?()
        } else if op < 52 {
            // Password field enter/exit (random event order, including multi-password or immediate lock)
            if !backend.secureInputEnabled {
                let orderABCFirst = rng.nextBool()
                let prevSource = backend.current
                if orderABCFirst {
                    backend.current = MockInputSourceGuardBackend.abc
                    backend.onInputSourceChanged?()
                    backend.nowUptime += 0.2
                    backend.secureInputEnabled = true
                    ctrl.handlePollTick()
                } else {
                    backend.secureInputEnabled = true
                    backend.current = MockInputSourceGuardBackend.abc
                    backend.onInputSourceChanged?()
                }
                // Never select while Secure Input is active
                fuzzCheck(
                    backend.selectCalls.count == selectCountBefore,
                    "step \(step): selectInputSource called while Secure Input active"
                )
                if wasEnabled && !prevSource.isASCIICapable {
                    fuzzCheck(
                        ctrl.state.pendingRestoreSource != nil,
                        "step \(step): entering Secure Input from \(prevSource.id) failed to arm pendingRestoreSource"
                    )
                }
            } else {
                backend.nowUptime += 0.5
                backend.secureInputEnabled = false
                if rng.nextBool(probabilityPercent: 25) {
                    backend.dropNextSelectCount = 1
                }
                let expectedTarget = ctrl.state.pendingRestoreSource
                ctrl.handlePollTick()
                if let target = expectedTarget, wasEnabled {
                    drainRetries(targetID: target.id)
                    fuzzCheck(
                        !backend.current.isASCIICapable,
                        "step \(step): exiting Secure Input left user stuck on ABC instead of restoring \(target.id) (pending=\(String(describing: ctrl.state.pendingRestoreSource)))"
                    )
                    fuzzCheck(
                        ctrl.state.pendingRestoreSource == nil,
                        "step \(step): pendingRestoreSource was not cleared after restore retries"
                    )
                }
            }
        } else if op < 68 {
            // Screen lock / unlock cycle (may occur while on WeType, ABC, OR inside Secure Input!)
            let wasOnNonASCII = !backend.current.isASCIICapable
            let preLockTarget = wasOnNonASCII ? backend.current : ctrl.state.pendingRestoreSource
            backend.onSessionWillResign?()
            // During lock screen, macOS forces ABC and may release Secure Input by the time unlock finishes
            backend.current = MockInputSourceGuardBackend.abc
            let unlockStillSecure = rng.nextBool(probabilityPercent: 30)
            backend.secureInputEnabled = unlockStillSecure
            backend.nowUptime += 5.0
            backend.onSessionDidBecomeActive?()

            if unlockStillSecure {
                fuzzCheck(
                    backend.selectCalls.count == selectCountBefore,
                    "step \(step): selected input source while unlock still held Secure Input"
                )
                // Now unlock Secure Input finishes
                backend.nowUptime += 0.5
                backend.secureInputEnabled = false
                ctrl.handlePollTick()
            }

            if wasEnabled, let target = preLockTarget {
                drainRetries(targetID: target.id)
                fuzzCheck(
                    !backend.current.isASCIICapable,
                    "step \(step): unlock left user stuck on ABC instead of restoring \(target.id) (unlockStillSecure=\(unlockStillSecure), pending=\(String(describing: ctrl.state.pendingRestoreSource)))"
                )
                fuzzCheck(
                    ctrl.state.pendingRestoreSource == nil,
                    "step \(step): pendingRestoreSource orphaned after unlock"
                )
            }
        } else if op < 80 {
            // Poll tick with random elapsed time
            backend.nowUptime += rng.nextBool() ? 0.25 : 2.0
            ctrl.handlePollTick()
        } else if op < 88 {
            // Toggle enabled ON/OFF
            let nextEnabled = !ctrl.state.isEnabled
            ctrl.setEnabled(nextEnabled)
            fuzzCheck(ctrl.state.isEnabled == nextEnabled, "step \(step): setEnabled did not take effect")
            if !nextEnabled {
                fuzzCheck(!backend.observing, "step \(step): disabled guard must stop observing")
                fuzzCheck(ctrl.state.pendingRestoreSource == nil, "step \(step): disabled guard must clear pendingRestoreSource")
            }
        } else if op < 94 {
            // Workspace switch / menu refresh
            backend.onWorkspaceContextChanged?()
            ctrl.refresh()
        } else {
            // Manual fallback restore
            _ = ctrl.restoreLastNonASCIIManually()
            if backend.secureInputEnabled {
                fuzzCheck(backend.selectCalls.count == selectCountBefore, "step \(step): manual restore must refuse during Secure Input")
            }
        }

        // Universal invariants
        if !wasEnabled && !ctrl.state.isEnabled {
            // Only manual restore can select when disabled (and we didn't test manual restore in disabled branch? Wait: manual restore is allowed when disabled!)
            if op < 94 {
                fuzzCheck(
                    backend.selectCalls.count == selectCountBefore,
                    "step \(step): disabled InputSourceGuard performed automatic selectInputSource"
                )
            }
        }
        fuzzCheck(
            ctrl.state.restoreCount >= lastRestoreCount,
            "step \(step): restoreCount decreased (\(lastRestoreCount) -> \(ctrl.state.restoreCount))"
        )
        lastRestoreCount = ctrl.state.restoreCount
    }

    check(fuzzFailures == 0, "3,000-step InputSourceGuard fuzz encountered \(fuzzFailures) invariant violation(s)")
}

// MARK: - 7. Deterministic Regression Tests for Fuzz-Discovered Counterexamples

runTest("Fuzz Counterexample 1: failed/cancelled stopToNormal in active Caffeine must not poison pendingRestore or kill SleepDisabled on tick()") {
    let backend = MockPowerBackend()
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)
    _ = ctrl.startCaffeine(durationSeconds: 1800)
    check(ctrl.ledger.mode == .caffeine && backend.snapshot.sleepDisabled == .yes, "Caffeine active")

    // User clicks Normal mode but cancels admin prompt (or sudoers temporarily missing)
    backend.failingCommands[.disableSleepOff] = .cancelled
    let stopRes = ctrl.stopToNormal(allowInteractivePrompt: true)
    if case .failure(.cancelled) = stopRes {
        check(ctrl.ledger.mode == .caffeine, "Cancelled stop stays in caffeine")
        check(!ctrl.ledger.sleepDisabled.pendingRestore, "Cancelled stop in active caffeine MUST NOT set sleepDisabled.pendingRestore=true")
    } else {
        check(false, "Expected .cancelled")
    }

    // Subsequent tick() with faults cleared must keep SleepDisabled=1 (never silently kill active caffeine!)
    backend.failingCommands.removeAll()
    backend.currentDate = backend.currentDate.addingTimeInterval(10)
    backend.currentUptime += 10
    ctrl.tick()
    check(ctrl.ledger.mode == .caffeine, "tick() must keep caffeine active")
    check(backend.snapshot.sleepDisabled == .yes, "tick() must NOT clear SleepDisabled after cancelled stop")

    // Similarly, starting fresh caffeine after a failed expiry clear must clear stale sleepDisabled.pendingRestore
    backend.failingCommands[.disableSleepOff] = .permissionMissing("no sudoers")
    backend.currentDate = backend.currentDate.addingTimeInterval(2000)
    backend.currentUptime += 2000
    ctrl.tick()
    check(ctrl.ledger.sleepDisabled.pendingRestore, "Failed expiry sets pendingRestore=true")
    backend.failingCommands.removeAll()
    _ = ctrl.startCaffeine(durationSeconds: 3600, preserveExistingTimerIfActive: false)
    check(!ctrl.ledger.sleepDisabled.pendingRestore, "Restarting caffeine with new timer must clear stale pendingRestore")
    ctrl.tick()
    check(backend.snapshot.sleepDisabled == .yes && ctrl.ledger.mode == .caffeine, "New caffeine session must survive tick()")
}

runTest("Fuzz Counterexample 2: cold-start in Normal mode cleans closed-lid LPM & pending SleepDisabled; tick() heals missed lid-open LPM") {
    // Case A: Crash in Normal mode with lid CLOSED and leftover sleepDisabled + batteryLowPower pendingRestore
    let backend = MockPowerBackend()
    backend.snapshot.clamshellClosed = .yes
    backend.snapshot.powerSource = .battery
    backend.snapshot.sleepDisabled = .yes
    backend.snapshot.customConfig = PmsetCustomConfig(batteryLowPowerMode: true, acLowPowerMode: false)

    let storage = JSONRoundTripLedgerStorage()
    var stale = SessionLedger()
    stale.mode = .normal
    stale.sleepDisabled = ManagedResourceRecord(ownedByApp: true, originalValue: false, lastVerifiedValue: true, pendingRestore: true)
    stale.batteryLowPower = ManagedResourceRecord(ownedByApp: true, originalValue: false, lastVerifiedValue: true, pendingRestore: true)
    storage.saveLedger(stale)

    let ctrl = SessionController(backend: backend, storage: storage)
    check(backend.snapshot.sleepDisabled == .no, "Cold-start in Normal mode must immediately clear leftover SleepDisabled")
    check(!ctrl.ledger.sleepDisabled.ownedByApp && !ctrl.ledger.sleepDisabled.pendingRestore, "sleepDisabled ledger cleared on cold-start")
    check(backend.snapshot.customConfig?.batteryLowPowerMode == false, "Cold-start in Normal mode must restore leftover LPM even when lid is closed")
    check(!ctrl.ledger.batteryLowPower.ownedByApp && !ctrl.ledger.batteryLowPower.pendingRestore, "batteryLowPower ledger cleared on cold-start")

    // Case B: Missed lid-open event in Caffeine mode -> tick() restores app-owned Battery LPM
    let backend2 = MockPowerBackend()
    backend2.snapshot.clamshellClosed = .yes
    backend2.snapshot.powerSource = .battery
    let storage2 = InMemoryLedgerStorage()
    let ctrl2 = SessionController(backend: backend2, storage: storage2)
    _ = ctrl2.startCaffeine(durationSeconds: nil)
    check(backend2.snapshot.customConfig?.batteryLowPowerMode == true && ctrl2.ledger.batteryLowPower.ownedByApp, "Closed-lid battery caffeine owns Battery LPM")
    // Lid opens without handleRootDomainChanged() firing; tick() must heal LPM
    backend2.snapshot.clamshellClosed = .no
    ctrl2.tick()
    check(backend2.snapshot.customConfig?.batteryLowPowerMode == false, "tick() must restore app-owned LPM when lid opened silently")
    check(!ctrl2.ledger.batteryLowPower.ownedByApp && !ctrl2.ledger.batteryLowPower.pendingRestore, "batteryLowPower ledger cleared after tick() heal")
}

runTest("Fuzz Counterexample 3: InputSourceGuard restores non-ASCII source when screen locks mid-password-field and unlocks with Secure Input released") {
    let backend = MockInputSourceGuardBackend()
    let store = InMemoryInputSourceGuardStore(enabled: true)
    let ctrl = InputSourceGuardController(backend: backend, store: store, scheduleTimers: false)
    ctrl.start()

    // User is on WeType, enters a password field (Secure Input ON + forced ABC)
    backend.secureInputEnabled = true
    backend.current = MockInputSourceGuardBackend.abc
    backend.onInputSourceChanged?()
    check(ctrl.state.pendingRestoreSource == MockInputSourceGuardBackend.wetype, "Armed pendingRestoreSource=WeType")

    // Screen locks while still inside password field
    backend.onSessionWillResign?()
    // Unlock finishes with Secure Input already released and macOS stuck on ABC
    backend.secureInputEnabled = false
    backend.current = MockInputSourceGuardBackend.abc
    backend.nowUptime += 10.0
    backend.onSessionDidBecomeActive?()

    check(backend.current == MockInputSourceGuardBackend.wetype, "Unlock must restore WeType instead of orphaning pendingRestoreSource")
    ctrl.handleRestoreRetryStep(expectedTargetID: MockInputSourceGuardBackend.wetype.id, isFinalAttempt: true)
    check(ctrl.state.pendingRestoreSource == nil, "pendingRestoreSource cleared after unlock restore")
    check(ctrl.state.restoreCount == 1, "restoreCount incremented once")
}

// MARK: - PowerMonitor Unit Tests

final class MockPowerTelemetryReader: PowerTelemetryReading {
    var nextSample: RawPowerSample? = RawPowerSample(
        totalWatts: 14.1,
        displayWatts: 5.7,
        socWatts: 6.8,
        adapterWatts: nil,
        source: .smc(totalKey: "PSTR", displayKey: "PBLR", socKey: "PHPC")
    )
    var sampleCount = 0
    var closeCount = 0

    func samplePower() -> RawPowerSample? {
        sampleCount += 1
        return nextSample
    }

    func close() {
        closeCount += 1
    }
}

final class MockProcessSnapshotReader: ProcessSnapshotReading {
    var snapshots: [ProcessRawSnapshot] = []
    var captureCount = 0
    var clearCacheCount = 0

    func captureSnapshot(monotonicTime: TimeInterval) -> ProcessRawSnapshot {
        captureCount += 1
        if captureCount <= snapshots.count {
            var snap = snapshots[captureCount - 1]
            snap.monotonicTime = monotonicTime
            return snap
        }
        return ProcessRawSnapshot(monotonicTime: monotonicTime, entries: [:])
    }

    func clearCache() {
        clearCacheCount += 1
    }
}

final class InMemoryPowerMonitorStore: PowerMonitorPreferencesStore {
    var saved: PowerMonitorPreferences?
    init(initial: PowerMonitorPreferences? = nil) {
        self.saved = initial
    }
    func load() -> PowerMonitorPreferences? { saved }
    func save(_ prefs: PowerMonitorPreferences) { saved = prefs }
}

runTest("PowerMonitor: SMCPacketCodec 80-byte ABI offsets and numeric decoding") {
    let keyCode = SMCPacketCodec.fourCC("PBLR")
    let infoPkt = SMCPacketCodec.makeKeyInfoPacket(key: keyCode)
    check(infoPkt.count == 80, "SMC packet must be exactly 80 bytes")
    check(SMCPacketCodec.readUInt32LE(infoPkt, offset: 0) == keyCode, "Key written at offset 0")
    check(infoPkt[42] == SMCPacketCodec.cmdGetKeyInfo, "kSMCGetKeyInfo written at offset 42")

    let readPkt = SMCPacketCodec.makeReadKeyPacket(key: keyCode, dataSize: 4)
    check(readPkt.count == 80, "Read packet must be 80 bytes")
    check(SMCPacketCodec.readUInt32LE(readPkt, offset: 28) == 4, "dataSize written at offset 28")
    check(readPkt[42] == SMCPacketCodec.cmdReadKey, "kSMCReadKey written at offset 42")

    // flt decoding (5.75f)
    var fltBytes = [UInt8](repeating: 0, count: 4)
    let fBits = Float32(5.75).bitPattern
    SMCPacketCodec.writeUInt32LE(&fltBytes, offset: 0, value: fBits)
    let decodedFlt = SMCPacketCodec.decodePowerValue(dataType: SMCPacketCodec.fourCC("flt "), dataSize: 4, bytes: fltBytes[...])
    check(decodedFlt != nil && abs(decodedFlt! - 5.75) < 0.001, "flt decoded accurately")

    // NaN rejection
    var nanBytes = [UInt8](repeating: 0, count: 4)
    SMCPacketCodec.writeUInt32LE(&nanBytes, offset: 0, value: Float32.nan.bitPattern)
    check(SMCPacketCodec.decodePowerValue(dataType: SMCPacketCodec.fourCC("flt "), dataSize: 4, bytes: nanBytes[...]) == nil, "NaN rejected")

    // sp78 decoding (12.5 -> 3200 = 0x0C80)
    let sp78Bytes: [UInt8] = [0x0C, 0x80]
    let decodedSp78 = SMCPacketCodec.decodePowerValue(dataType: SMCPacketCodec.fourCC("sp78"), dataSize: 2, bytes: sp78Bytes[...])
    check(decodedSp78 != nil && abs(decodedSp78! - 12.5) < 0.001, "sp78 decoded accurately")

    // fpe2 decoding (10.25 -> 41 = 0x0029)
    let fpe2Bytes: [UInt8] = [0x00, 0x29]
    let decodedFpe2 = SMCPacketCodec.decodePowerValue(dataType: SMCPacketCodec.fourCC("fpe2"), dataSize: 2, bytes: fpe2Bytes[...])
    check(decodedFpe2 != nil && abs(decodedFpe2! - 10.25) < 0.001, "fpe2 decoded accurately")
}

runTest("PowerMonitor: PowerSample conservation, lag clamp, noise floor, and degradation") {
    let src = PowerSampleSource.smc(totalKey: "PSTR", displayKey: "PBLR", socKey: "PHPC")

    // Normal 3-way split
    let s1 = PowerSample.compose(
        monotonicTime: 10,
        raw: RawPowerSample(totalWatts: 14.1, displayWatts: 5.7, socWatts: 6.8, adapterWatts: 45.2, source: src)
    )
    check(abs(s1.totalWatts - 14.1) < 0.001, "Total preserved")
    check(abs((s1.displayWatts ?? -1) - 5.7) < 0.001, "Display preserved")
    check(abs((s1.otherWatts ?? -1) - 8.4) < 0.001, "Other = Total - Display")
    let s1Soc = s1.subComponents.first(where: { $0.kind == .soc })?.watts
    let s1Board = s1.subComponents.first(where: { $0.kind == .boardAndOther })?.watts
    check(abs((s1Soc ?? -1) - 6.8) < 0.001, "SoC preserved in subComponents")
    check(abs((s1Board ?? -1) - 1.6) < 0.001, "Board = Other - SoC in subComponents")
    check(abs((s1.adapterWatts ?? -1) - 45.2) < 0.001, "Adapter preserved when > 0.05W")

    // PSTR 1s sliding-window lag (display > rawTotal) must stay strictly conserved
    let sLag = PowerSample.compose(
        monotonicTime: 12,
        raw: RawPowerSample(totalWatts: 4.5, displayWatts: 5.7, socWatts: 2.0, adapterWatts: 0.01, source: src)
    )
    check(abs(sLag.totalWatts - 5.7) < 0.001, "Effective total clamped up to display on momentary PSTR lag")
    check(sLag.otherWatts == 0.0, "Other clamped to 0.0 on momentary lag")
    let sLagSoc = sLag.subComponents.first(where: { $0.kind == .soc })?.watts
    let sLagBoard = sLag.subComponents.first(where: { $0.kind == .boardAndOther })?.watts ?? 0.0
    check(sLagSoc == 0.0 && sLagBoard == 0.0, "SoC and board clamped to 0.0 when other=0")
    check(sLag.adapterWatts == nil, "Tiny adapter noise <= 0.05W ignored")

    // Display noise floor & SoC overflow clamp
    let sNoise = PowerSample.compose(
        monotonicTime: 14,
        raw: RawPowerSample(totalWatts: 8.0, displayWatts: 0.01, socWatts: 9.5, adapterWatts: nil, source: src)
    )
    check(sNoise.displayWatts == 0.0, "Backlight < 0.03W floored to 0.0W")
    check(abs((sNoise.otherWatts ?? -1) - 8.0) < 0.001, "Other equals total when screen off")
    let sNoiseSoc = sNoise.subComponents.first(where: { $0.kind == .soc })?.watts
    let sNoiseBoard = sNoise.subComponents.first(where: { $0.kind == .boardAndOther })?.watts ?? 0.0
    check(abs((sNoiseSoc ?? -1) - 8.0) < 0.001 && sNoiseBoard == 0.0, "SoC clamped to otherWatts")

    // Missing display sensor degrades cleanly without fabricating 0
    let sNoDisp = PowerSample.compose(
        monotonicTime: 16,
        raw: RawPowerSample(totalWatts: 12.0, displayWatts: nil, socWatts: 7.0, adapterWatts: nil, source: .batteryTelemetryFallback)
    )
    check(sNoDisp.displayWatts == nil && sNoDisp.otherWatts == nil && sNoDisp.subComponents.isEmpty, "No display sensor leaves split nil")
}

runTest("PowerMonitor: PowerRollingWindow 1m/5m averages, pruning, and sleep gap reset") {
    var win = PowerRollingWindow()
    let src = PowerSampleSource.smc(totalKey: "PSTR", displayKey: "PBLR", socKey: "PHPC")

    // Push 360 seconds of 2s samples: first 300s (t=0..298) high load 20W (disp 6W, soc 10W, board 4W),
    // last 60s (t=300..360) low load 10W (disp 2W, soc 6W, board 2W).
    var t: TimeInterval = 0
    while t <= 360 {
        let isLowPhase = t >= 300
        let raw = RawPowerSample(
            totalWatts: isLowPhase ? 10.0 : 20.0,
            displayWatts: isLowPhase ? 2.0 : 6.0,
            socWatts: isLowPhase ? 6.0 : 10.0,
            adapterWatts: nil,
            source: src
        )
        win.append(PowerSample.compose(monotonicTime: t, raw: raw))
        t += 2.0
    }

    // Window pruned to [60, 360] => 151 samples
    check(win.samples.count == 151, "5m window pruned to 300s span (got \(win.samples.count))")
    let avg1 = win.average(windowSeconds: 60, now: 360, assumedSampleInterval: 2)
    let avg5 = win.average(windowSeconds: 300, now: 360, assumedSampleInterval: 2)
    check(avg1 != nil && avg1!.isFullWindow, "1m average marked full")
    check(avg5 != nil && avg5!.isFullWindow, "5m average marked full")
    check(abs((avg1?.totalWatts ?? 0) - 10.0) < 0.01, "1m average reflects recent low phase (10W)")
    check(abs((avg1?.displayWatts ?? 0) - 2.0) < 0.01, "1m display average = 2W")
    check(abs((avg1?.otherWatts ?? 0) - 8.0) < 0.01, "1m other average = 8W")
    // In [60, 360]: 120 samples at 20W (60..298) + 31 samples at 10W (300..360) => ~17.95W
    check((avg5?.totalWatts ?? 0) > 17.5 && (avg5?.totalWatts ?? 0) < 18.5, "5m average blends both phases")
    if let a5 = avg5,
       let d = a5.displayWatts,
       let s = a5.subComponents.first(where: { $0.kind == .soc })?.watts,
       let b = a5.subComponents.first(where: { $0.kind == .boardAndOther })?.watts {
        check(abs((d + s + b) - a5.totalWatts) < 0.01, "5m averages strictly conserve total == disp + soc + board")
    } else {
        check(false, "5m averages must preserve split components")
    }

    // Sleep gap > 15s clears stale history cleanly
    win.append(PowerSample.compose(
        monotonicTime: 500,
        raw: RawPowerSample(totalWatts: 7.0, displayWatts: 0.0, socWatts: 5.0, adapterWatts: nil, source: src)
    ))
    check(win.samples.count == 1, "Sleep gap > 15s resets stale rolling window")
    let postWake1 = win.average(windowSeconds: 60, now: 500, assumedSampleInterval: 2)
    check(postWake1 != nil && !postWake1!.isFullWindow && abs(postWake1!.totalWatts - 7.0) < 0.01, "Post-wake average starts cleanly")
}

runTest("PowerMonitor: ProcessActivityAggregator app bundle merging, PID reuse guard, and Top 3 ranking") {
    check(
        ProcessActivityAggregator.resolvedAppName(
            executablePath: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/130/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)",
            processName: "Google Chrome Helper (Renderer)"
        ) == "Google Chrome",
        "Outermost .app bundle extracted for nested Chrome helpers"
    )
    check(
        ProcessActivityAggregator.resolvedAppName(
            executablePath: "/usr/local/bin/wpscloudsvr",
            processName: "wpscloudsvr"
        ) == "wpscloudsvr",
        "Non-bundle daemon preserves process name"
    )

    let prev = ProcessRawSnapshot(monotonicTime: 100.0, entries: [
        10: ProcessRawSnapshotEntry(pid: 10, name: "Google Chrome", path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", cpuNanos: 1_000_000_000, idleWakeups: 100),
        11: ProcessRawSnapshotEntry(pid: 11, name: "Google Chrome Helper", path: "/Applications/Google Chrome.app/Contents/Frameworks/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper", cpuNanos: 2_000_000_000, idleWakeups: 200),
        20: ProcessRawSnapshotEntry(pid: 20, name: "wpscloudsvr", path: "/opt/wps/wpscloudsvr", cpuNanos: 100_000_000, idleWakeups: 50),
        30: ProcessRawSnapshotEntry(pid: 30, name: "ReusedOld", path: "/usr/bin/old", cpuNanos: 0, idleWakeups: 0),
        40: ProcessRawSnapshotEntry(pid: 40, name: "IdleHelper", path: "/usr/bin/idle", cpuNanos: 500_000_000, idleWakeups: 10),
        50: ProcessRawSnapshotEntry(pid: 50, name: "BuildTool", path: "/usr/bin/swiftc", cpuNanos: 100_000_000, idleWakeups: 5)
    ])

    // 1.0s later:
    // Chrome combined: 10% + 25% = 35% CPU, 10 + 30 = 40 wakeups/s -> score 41.0
    // wpscloudsvr: 2% CPU, 80 wakeups/s -> score 14.0
    // BuildTool: 12% CPU, 0 wakeups/s -> score 12.0
    // PID 30 reused by another path -> ignored
    // IdleHelper: 0.1% CPU, 2 wakeups/s -> filtered out
    let curr = ProcessRawSnapshot(monotonicTime: 101.0, entries: [
        10: ProcessRawSnapshotEntry(pid: 10, name: "Google Chrome", path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", cpuNanos: 1_100_000_000, idleWakeups: 110),
        11: ProcessRawSnapshotEntry(pid: 11, name: "Google Chrome Helper", path: "/Applications/Google Chrome.app/Contents/Frameworks/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper", cpuNanos: 2_250_000_000, idleWakeups: 230),
        20: ProcessRawSnapshotEntry(pid: 20, name: "wpscloudsvr", path: "/opt/wps/wpscloudsvr", cpuNanos: 120_000_000, idleWakeups: 130),
        30: ProcessRawSnapshotEntry(pid: 30, name: "ReusedNew", path: "/usr/bin/new", cpuNanos: 9_000_000_000, idleWakeups: 999),
        40: ProcessRawSnapshotEntry(pid: 40, name: "IdleHelper", path: "/usr/bin/idle", cpuNanos: 501_000_000, idleWakeups: 12),
        50: ProcessRawSnapshotEntry(pid: 50, name: "BuildTool", path: "/usr/bin/swiftc", cpuNanos: 220_000_000, idleWakeups: 5)
    ])

    let top = ProcessActivityAggregator.computeTopApps(previous: prev, current: curr, limit: 3)
    check(top.count == 3, "Returns Top 3 active apps (got \(top.count))")
    check(top[0].name == "Google Chrome" && abs(top[0].cpuPercent - 35.0) < 0.2 && abs(top[0].idleWakeupsPerSec - 40.0) < 0.2 && top[0].processCount == 2, "Chrome processes merged accurately")
    check(top[1].name == "wpscloudsvr" && abs(top[1].idleWakeupsPerSec - 80.0) < 0.2, "High-wakeup daemon ranked #2")
    check(top[2].name == "BuildTool" && abs(top[2].cpuPercent - 12.0) < 0.2, "BuildTool ranked #3 and reused/idle processes excluded")
}

runTest("PowerMonitor: Controller zero-wakeup lifecycle, closed-lid sampling, and on-demand process scan") {
    var fakeTime: TimeInterval = 1000.0
    let reader = MockPowerTelemetryReader()
    let procReader = MockProcessSnapshotReader()
    procReader.snapshots = [
        ProcessRawSnapshot(monotonicTime: 0, entries: [
            1: ProcessRawSnapshotEntry(pid: 1, name: "AppA", path: "/Applications/AppA.app/Contents/MacOS/AppA", cpuNanos: 100_000_000, idleWakeups: 10)
        ]),
        ProcessRawSnapshot(monotonicTime: 0, entries: [
            1: ProcessRawSnapshotEntry(pid: 1, name: "AppA", path: "/Applications/AppA.app/Contents/MacOS/AppA", cpuNanos: 250_000_000, idleWakeups: 30)
        ])
    ]
    let store = InMemoryPowerMonitorStore()
    let ctrl = PowerMonitorController(
        reader: reader,
        processReader: procReader,
        store: store,
        monotonicNow: { fakeTime },
        scheduleTimers: false,
        deliverOnCommonMainRunLoop: false
    )

    // Default OFF: zero hardware samples, zero process scans, timer inactive
    check(!ctrl.state.isEnabled && !ctrl.state.isTimerActive, "Disabled by default with no timer")
    check(reader.sampleCount == 0 && procReader.captureCount == 0, "Zero sampling when disabled")
    check(ctrl.state.barVisualCacheKey == "disabled", "Disabled cache key")

    // Enable with menu closed: samples SMC, does NOT scan processes
    ctrl.performSynchronouslyForTesting { $0.setEnabledSyncForTesting(true) }
    check(ctrl.state.isEnabled && ctrl.state.isTimerActive, "Timer active when enabled")
    check(reader.sampleCount == 1 && procReader.captureCount == 0, "Menu closed skips process scan")
    check(ctrl.state.latest != nil && abs(ctrl.state.latest!.totalWatts - 14.1) < 0.01, "Initial SMC reading captured")

    // Lid closed / display asleep: keeps sampling background power while marking isDisplayAsleep=true
    fakeTime += 2.0
    reader.nextSample = RawPowerSample(
        totalWatts: 4.2,
        displayWatts: 0.0,
        socWatts: 3.1,
        adapterWatts: nil,
        source: .smc(totalKey: "PSTR", displayKey: "PBLR", socKey: "PHPC")
    )
    ctrl.performSynchronouslyForTesting {
        $0.setDisplayAsleepSyncForTesting(true)
        $0.tickForTesting()
    }
    check(ctrl.state.isDisplayAsleep && ctrl.state.isTimerActive, "Display asleep keeps background stats active")
    var closedWindowCount = 0
    ctrl.performSynchronouslyForTesting { closedWindowCount = $0.windowSampleCountSyncForTesting() }
    check(ctrl.state.history.isEmpty && closedWindowCount == 2 && procReader.captureCount == 0, "Closed-lid sample recorded in rolling window without history copy or process scan")

    // Menu opens: starts on-demand process scanning; next tick produces Top Apps
    fakeTime += 1.0
    ctrl.performSynchronouslyForTesting { $0.setMenuOpenSyncForTesting(true) }
    check(procReader.captureCount == 1 && ctrl.state.topAppsStatus == .sampling, "First frame on menu open sets sampling state")
    fakeTime += 1.0
    ctrl.performSynchronouslyForTesting { $0.tickForTesting() }
    check(procReader.captureCount == 2, "Second frame computes Top Apps delta")
    if case .ready(let apps) = ctrl.state.topAppsStatus {
        check(apps.count == 1 && apps[0].name == "AppA" && abs(apps[0].cpuPercent - 15.0) < 0.2, "On-demand Top App computed accurately")
    } else {
        check(false, "Expected topAppsStatus == .ready after second menu tick")
    }

    // Menu closes: stops process scanning & drops snapshot
    ctrl.performSynchronouslyForTesting { $0.setMenuOpenSyncForTesting(false) }
    fakeTime += 2.0
    ctrl.performSynchronouslyForTesting { $0.tickForTesting() }
    check(procReader.captureCount == 2 && ctrl.state.topAppsStatus == .idle, "Menu close stops process scanning")

    // System sleep pauses timer; wake resumes
    ctrl.performSynchronouslyForTesting { $0.setSystemAsleepSyncForTesting(true) }
    check(!ctrl.state.isTimerActive, "System sleep pauses timer")
    fakeTime += 120.0
    ctrl.performSynchronouslyForTesting { $0.setSystemAsleepSyncForTesting(false) }
    var postWakeWindowCount = 0
    ctrl.performSynchronouslyForTesting { postWakeWindowCount = $0.windowSampleCountSyncForTesting() }
    check(ctrl.state.isTimerActive && ctrl.state.history.isEmpty && postWakeWindowCount == 1, "Wake resumes timer and resets across sleep gap")

    // Disable master switch: closes SMC handle, clears window, timer off
    ctrl.performSynchronouslyForTesting { $0.setEnabledSyncForTesting(false) }
    check(!ctrl.state.isEnabled && !ctrl.state.isTimerActive, "Disabling stops timer")
    check(reader.closeCount >= 1 && ctrl.state.history.isEmpty && ctrl.state.latest == nil, "Disabling closes SMC and clears history")
}

runTest("PowerMonitor: Two-line bar formatting and PowerMenuCardView smoke test") {
    var st = PowerMonitorUIState()
    st.isEnabled = true
    st.latest = PowerSample.compose(
        monotonicTime: 100,
        raw: RawPowerSample(
            totalWatts: 14.1,
            displayWatts: 5.7,
            socWatts: 6.8,
            adapterWatts: 45.0,
            source: .smc(totalKey: "PSTR", displayKey: "PBLR", socKey: "PHPC")
        )
    )
    st.history = [st.latest!]
    st.latestMonotonicTime = 100
    let lines = PowerStatusBarRenderer.twoLineTexts(for: st)
    check(lines.top == "屏 5.7W" && lines.bottom == "余 8.4W", "Two-line text formatted cleanly: \(lines)")

    // Hidden bar metric keeps monitoring active while suppressing menu bar readout redraws
    var hiddenSt = st
    hiddenSt.preferences.barMetric = .hidden
    check(hiddenSt.isEnabled && !hiddenSt.showsInMenuBar && hiddenSt.activeBarValues == nil && hiddenSt.barVisualCacheKey == "hidden",
          "Hidden bar metric suppresses menu bar readout while keeping monitoring enabled")

    let card = PowerMenuCardView(frame: .zero)
    card.update(state: st)
    let heightWithSplit = card.frame.height
    check(card.frame.width == PowerMenuCardView.cardWidth && heightWithSplit > 250, "Card height expands when SoC split is available")

    // Degraded mode without display/SoC split
    st.latest = PowerSample.compose(
        monotonicTime: 102,
        raw: RawPowerSample(totalWatts: 11.2, displayWatts: nil, socWatts: nil, adapterWatts: nil, source: .batteryTelemetryFallback)
    )
    let fallbackLines = PowerStatusBarRenderer.twoLineTexts(for: st)
    check(fallbackLines.top == "整机" && fallbackLines.bottom == "11.2W", "Fallback two-line text without display sensor")
    card.update(state: st)
    check(card.frame.height < heightWithSplit, "Card compacts height cleanly when SoC split unavailable")
}

// MARK: - WPS Auto Cleaner Unit Tests

final class MockWPSProcessBackend: WPSProcessBackend {
    var currentUID: uid_t = 501
    var selfPID: Int32 = 9999
    var bundlePath: String? = "/Applications/wpsoffice.app"
    var appInstalledOverride: Bool? = nil
    var mainRunning = false
    var mainActive = false
    var mainDeclinesTerminate = false
    var processes: [ManagedProcessInfo] = []
    var gracefulTerminateRequests = 0
    var isMainAppRunningCallCount = 0
    var listProcessesCallCount = 0
    var signalsSent: [(sig: Int32, pid: Int32)] = []

    func resolvedBundlePath() -> String? { bundlePath }
    func isAppInstalled() -> Bool { appInstalledOverride ?? (bundlePath != nil) }
    func isMainAppRunning() -> Bool {
        isMainAppRunningCallCount += 1
        return mainRunning
    }
    func isMainAppActive() -> Bool { mainActive }

    func requestMainAppGracefulTerminate() -> Bool {
        gracefulTerminateRequests += 1
        if !mainDeclinesTerminate {
            mainRunning = false
            mainActive = false
        }
        return true
    }

    func listOwnedProcessesMatching(prefixes: [String]) -> [ManagedProcessInfo] {
        listProcessesCallCount += 1
        return processes.filter {
            WPSProcessMatcher.matches(
                executablePath: $0.executablePath,
                processUID: $0.uid,
                currentUID: currentUID,
                pid: $0.pid,
                selfPID: selfPID,
                allowedPrefixes: prefixes
            )
        }
    }

    func sendSignal(_ signal: Int32, to pid: Int32) -> Bool {
        signalsSent.append((signal, pid))
        if signal == SIGKILL {
            processes.removeAll { $0.pid == pid }
        }
        return true
    }
}

final class InMemoryWPSCleanerStore: WPSCleanerPreferencesStore {
    var saved: WPSCleanerPreferences?
    init(initial: WPSCleanerPreferences? = nil) { saved = initial }
    func load() -> WPSCleanerPreferences? { saved }
    func save(_ prefs: WPSCleanerPreferences) { saved = prefs }
}

runTest("WPSAutoCleaner: Path matcher strict prefix, UID, and self-PID protection") {
    let prefixes = WPSProcessMatcher.normalizedPrefixes(bundlePath: "/Applications/wpsoffice.app")
    check(
        WPSProcessMatcher.matches(
            executablePath: "/Applications/wpsoffice.app/Contents/SharedSupport/wpscloudsvr.app/Contents/MacOS/wpscloudsvr",
            processUID: 501, currentUID: 501, pid: 100, selfPID: 999, allowedPrefixes: prefixes
        ),
        "Matches embedded wpscloudsvr under bundle prefix"
    )
    check(
        !WPSProcessMatcher.matches(
            executablePath: "/Applications/wpsoffice2.app/Contents/MacOS/wpsoffice2",
            processUID: 501, currentUID: 501, pid: 101, selfPID: 999, allowedPrefixes: prefixes
        ),
        "Rejects sibling app name sharing prefix without trailing slash"
    )
    check(
        !WPSProcessMatcher.matches(
            executablePath: "/Applications/wpsoffice.app/Contents/MacOS/wpsoffice",
            processUID: 0, currentUID: 501, pid: 102, selfPID: 999, allowedPrefixes: prefixes
        ),
        "Rejects non-matching UID"
    )
    check(
        !WPSProcessMatcher.matches(
            executablePath: "/Applications/wpsoffice.app/Contents/MacOS/wpsoffice",
            processUID: 501, currentUID: 501, pid: 999, selfPID: 999, allowedPrefixes: prefixes
        ),
        "Never matches self PID"
    )
}

runTest("WPSAutoCleaner: Foreground/background 15m countdown, reset on return, and clean graceful sweep") {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    let backend = MockWPSProcessBackend()
    let store = InMemoryWPSCleanerStore()
    let ctrl = WPSAutoCleanerController(
        backend: backend,
        store: store,
        nowDate: { now },
        scheduleTimers: false,
        deliverOnMainQueue: false
    )

    // Startup with WPS not running -> zero timer
    ctrl.performSyncForTesting { $0.reconcileInitialStateSyncForTesting() }
    check(ctrl.state.phase == .notRunning && !ctrl.state.isTimerScheduled, "Zero timer when WPS not running")

    // User launches WPS in foreground
    backend.mainRunning = true
    backend.mainActive = true
    backend.processes = [
        ManagedProcessInfo(pid: 201, executablePath: "/Applications/wpsoffice.app/Contents/SharedSupport/wpscloudsvr.app/Contents/MacOS/wpscloudsvr", uid: 501),
        ManagedProcessInfo(pid: 202, executablePath: "/Applications/wpsoffice.app/Contents/SharedSupport/wpsbackend.app/Contents/MacOS/wpsbackend", uid: 501)
    ]
    ctrl.performSyncForTesting { $0.handleLaunchedSyncForTesting(WPSProcessMatcher.bundleIdentifier) }
    check(ctrl.state.phase == .activeInForeground && !ctrl.state.isTimerScheduled, "Active foreground WPS has no countdown timer")

    // User switches to Chrome -> starts 15m countdown
    backend.mainActive = false
    ctrl.performSyncForTesting { $0.handleActivatedSyncForTesting("com.google.Chrome") }
    if case .backgroundCountdown(let deadline) = ctrl.state.phase {
        check(abs(deadline.timeIntervalSince(now) - 900.0) < 1.0 && ctrl.state.isTimerScheduled, "15m countdown armed")
    } else {
        check(false, "Expected backgroundCountdown phase")
    }

    // 10 minutes later user returns to WPS -> countdown canceled
    now = now.addingTimeInterval(600)
    backend.mainActive = true
    ctrl.performSyncForTesting { $0.handleActivatedSyncForTesting(WPSProcessMatcher.bundleIdentifier) }
    check(ctrl.state.phase == .activeInForeground && !ctrl.state.isTimerScheduled, "Returning to WPS cancels countdown")

    // Leaves WPS again, switches across multiple other apps -> deadline NOT extended
    backend.mainActive = false
    let leftAt = now
    ctrl.performSyncForTesting { $0.handleActivatedSyncForTesting("com.apple.Safari") }
    now = now.addingTimeInterval(300)
    ctrl.performSyncForTesting { $0.handleActivatedSyncForTesting("com.google.Chrome") }
    if case .backgroundCountdown(let deadline) = ctrl.state.phase {
        check(abs(deadline.timeIntervalSince(leftAt) - 900.0) < 1.0, "Switching among other apps preserves original deadline")
    } else {
        check(false, "Countdown must stay intact across unrelated app switches")
    }

    // Advance to full 15m -> graceful terminate -> residual cloud daemons swept with SIGTERM then SIGKILL
    now = leftAt.addingTimeInterval(900)
    ctrl.performSyncForTesting {
        $0.fireIdleDeadlineIfDueForTesting()
        $0.runPendingStepForTesting()
    }
    check(backend.gracefulTerminateRequests == 1, "Graceful terminate requested once")
    check(backend.signalsSent.contains { $0.sig == SIGTERM && $0.pid == 201 }, "SIGTERM sent to wpscloudsvr")
    check(backend.signalsSent.contains { $0.sig == SIGTERM && $0.pid == 202 }, "SIGTERM sent to wpsbackend")
    check(ctrl.state.phase == .notRunning && ctrl.state.cleanedCount == 1, "Transitioned cleanly to notRunning")

    // Follow-up SIGKILL only targets stubborn matching PIDs; verify PID reuse safety (202 replaced by another app)
    backend.processes = [
        ManagedProcessInfo(pid: 201, executablePath: "/Applications/wpsoffice.app/Contents/SharedSupport/wpscloudsvr.app/Contents/MacOS/wpscloudsvr", uid: 501),
        ManagedProcessInfo(pid: 202, executablePath: "/Applications/Safari.app/Contents/MacOS/Safari", uid: 501)
    ]
    ctrl.performSyncForTesting { $0.runPendingForceKillForTesting() }
    check(backend.signalsSent.contains { $0.sig == SIGKILL && $0.pid == 201 }, "SIGKILL sent to stubborn wpscloudsvr")
    check(!backend.signalsSent.contains { $0.sig == SIGKILL && $0.pid == 202 }, "Recycled PID belonging to Safari NOT SIGKILLed")
}

runTest("WPSAutoCleaner: Unsaved document protection preserves main app; opt-out force mode kills all") {
    var now = Date(timeIntervalSince1970: 1_800_100_000)
    let backend = MockWPSProcessBackend()
    backend.mainRunning = true
    backend.mainActive = false
    backend.mainDeclinesTerminate = true
    backend.processes = [
        ManagedProcessInfo(pid: 300, executablePath: "/Applications/wpsoffice.app/Contents/MacOS/wpsoffice", uid: 501),
        ManagedProcessInfo(pid: 301, executablePath: "/Applications/wpsoffice.app/Contents/SharedSupport/wpscloudsvr.app/Contents/MacOS/wpscloudsvr", uid: 501)
    ]
    let ctrl = WPSAutoCleanerController(
        backend: backend,
        store: InMemoryWPSCleanerStore(),
        nowDate: { now },
        scheduleTimers: false,
        deliverOnMainQueue: false
    )

    ctrl.performSyncForTesting { $0.reconcileInitialStateSyncForTesting() }
    now = now.addingTimeInterval(900)
    ctrl.performSyncForTesting {
        $0.fireIdleDeadlineIfDueForTesting()
        $0.runPendingStepForTesting()
    }
    check(ctrl.state.phase == .skippedUnsaved, "Unsaved document blocks auto-kill with skippedUnsaved state")
    check(backend.signalsSent.isEmpty, "Zero SIGTERM/SIGKILL sent when unsaved doc protection triggers")

    // Opt out of unsaved protection -> cleanNow force-terminates all matching WPS processes
    ctrl.performSyncForTesting {
        $0.setProtectUnsavedSyncForTesting(false)
        $0.cleanNowSyncForTesting()
        $0.runPendingStepForTesting()
    }
    check(backend.signalsSent.contains { $0.sig == SIGTERM && $0.pid == 300 }, "Force mode signals main WPS process")
    check(backend.signalsSent.contains { $0.sig == SIGTERM && $0.pid == 301 }, "Force mode signals wpscloudsvr")
    check(ctrl.state.phase == .notRunning, "State returns to notRunning after force cleanup")
}

runTest("WPSAutoCleaner: Manual Cmd+Q quit sweeps residual cloud daemons and aborts if relaunched") {
    let now = Date(timeIntervalSince1970: 1_800_200_000)
    let backend = MockWPSProcessBackend()
    backend.mainRunning = true
    backend.mainActive = true
    backend.processes = [
        ManagedProcessInfo(pid: 401, executablePath: "/Applications/wpsoffice.app/Contents/SharedSupport/wpscloudsvr.app/Contents/MacOS/wpscloudsvr", uid: 501)
    ]
    let ctrl = WPSAutoCleanerController(
        backend: backend,
        store: InMemoryWPSCleanerStore(),
        nowDate: { now },
        scheduleTimers: false,
        deliverOnMainQueue: false
    )
    ctrl.performSyncForTesting { $0.reconcileInitialStateSyncForTesting() }

    // User presses Cmd+Q -> main exits, orphan cloudsvr remains
    backend.mainRunning = false
    backend.mainActive = false
    ctrl.performSyncForTesting { $0.handleTerminatedSyncForTesting(WPSProcessMatcher.bundleIdentifier) }
    check(ctrl.state.phase == .waitingManualQuitCleanup && ctrl.state.isTimerScheduled, "Manual quit arms 2s cleanup")
    ctrl.performSyncForTesting { $0.runPendingStepForTesting() }
    check(backend.signalsSent.contains { $0.sig == SIGTERM && $0.pid == 401 }, "Residual wpscloudsvr swept after manual Cmd+Q")
    check(ctrl.state.phase == .notRunning && ctrl.state.cleanedCount == 1, "Cleanup counted")

    // Relaunch during 2s grace window aborts cleanup safely
    backend.signalsSent.removeAll()
    ctrl.performSyncForTesting { $0.handleTerminatedSyncForTesting(WPSProcessMatcher.bundleIdentifier) }
    backend.mainRunning = true
    backend.mainActive = true
    ctrl.performSyncForTesting {
        $0.handleLaunchedSyncForTesting(WPSProcessMatcher.bundleIdentifier)
        $0.runPendingStepForTesting()
    }
    check(backend.signalsSent.isEmpty && ctrl.state.phase == .activeInForeground, "Relaunch during grace window aborts cleanup")
}

runTest("WPSAutoCleaner: System wake expires overdue countdown immediately and disabling clears timer") {
    var now = Date(timeIntervalSince1970: 1_800_300_000)
    let backend = MockWPSProcessBackend()
    backend.mainRunning = true
    backend.mainActive = false
    backend.processes = [
        ManagedProcessInfo(pid: 501, executablePath: "/Applications/wpsoffice.app/Contents/SharedSupport/wpsbackend.app/Contents/MacOS/wpsbackend", uid: 501)
    ]
    let ctrl = WPSAutoCleanerController(
        backend: backend,
        store: InMemoryWPSCleanerStore(),
        nowDate: { now },
        scheduleTimers: false,
        deliverOnMainQueue: false
    )
    ctrl.performSyncForTesting { $0.reconcileInitialStateSyncForTesting() }
    check(ctrl.state.isTimerScheduled, "Countdown timer scheduled")

    // System sleeps for 25 minutes and wakes
    now = now.addingTimeInterval(25 * 60)
    ctrl.performSyncForTesting {
        $0.handleWakeSyncForTesting()
        $0.runPendingStepForTesting()
    }
    check(backend.gracefulTerminateRequests == 1 && backend.signalsSent.contains { $0.sig == SIGTERM && $0.pid == 501 }, "Wake immediately triggers overdue cleanup")

    // Disabling keeps timer off
    ctrl.performSyncForTesting { $0.setEnabledSyncForTesting(false) }
    check(ctrl.state.phase == .disabled && !ctrl.state.isTimerScheduled, "Disabled state has zero timer")
}

runTest("PowerMonitor: Multi-rail conservation, AC charging-loss split, Top 3 ranking, and backward-compatible prefs") {
    let src = PowerSampleSource.smc(totalKey: "PSTR", displayKey: "PBLR", socKey: "PHPC", extraRailCount: 6)

    // AC fast-charging sample matching live M5 audit: PSTR=13.9, PBLR=2.1, PMVR=9.3 -> other=11.8, chargingLoss=2.5
    let acSample = PowerSample.compose(
        monotonicTime: 200,
        raw: RawPowerSample(
            totalWatts: 13.9,
            displayWatts: 2.1,
            socWatts: 5.2,
            adapterWatts: 47.0,
            source: src,
            mainRailWatts: 9.3,
            memoryWatts: 0.8,
            wirelessSysWatts: 0.5,
            board5VWatts: 0.3,
            usb5VWatts: 0.03,
            ssdWatts: 0.04
        )
    )
    let sumAll = acSample.subComponents.reduce(0.0) { $0 + $1.watts }
    check(abs(sumAll - (acSample.otherWatts ?? 0)) < 0.02, "All sub-rails strictly conserve otherWatts (sum=\(sumAll), other=\(acSample.otherWatts ?? -1))")
    check(acSample.subComponents.contains { $0.kind == .chargingLoss && abs($0.watts - 2.5) < 0.05 }, "AC fast-charging isolates ~2.5W chargingLoss")

    let top3 = acSample.displayedSubComponents(mode: .top3)
    check(top3.count == 4, "Top 3 mode produces Top 3 + 1 remainder row (got \(top3.count))")
    check(top3[0].kind == .soc && top3[1].kind == .chargingLoss && top3[2].kind == .boardAndOther && top3[3].kind == .otherRemainder,
          "Top 3 ordered by watts descending with remainder last: \(top3.map(\.kind))")
    let topSum = top3.reduce(0.0) { $0 + $1.watts }
    check(abs(topSum - (acSample.otherWatts ?? 0)) < 0.02, "Top 3 + remainder still strictly conserves otherWatts")

    let allRails = acSample.displayedSubComponents(mode: .allRails)
    check(allRails.count == 8, "All-rails mode exposes all 8 hardware components (got \(allRails.count))")

    // Battery mode with high-draw USB external SSD (4.5W) -> USB jumps into Top 3 and chargingLoss absent
    let usbSample = PowerSample.compose(
        monotonicTime: 202,
        raw: RawPowerSample(
            totalWatts: 12.0,
            displayWatts: 2.0,
            socWatts: 3.0,
            adapterWatts: nil,
            source: src,
            mainRailWatts: 9.9,
            memoryWatts: 0.8,
            wirelessSysWatts: 0.4,
            board5VWatts: 0.2,
            usb5VWatts: 4.5,
            ssdWatts: 0.1
        )
    )
    check(!usbSample.subComponents.contains { $0.kind == .chargingLoss }, "Battery mode must never report chargingLoss")
    let usbTop3 = usbSample.displayedSubComponents(mode: .top3)
    check(usbTop3.first?.kind == .usbPeripherals && abs(usbTop3.first!.watts - 4.5) < 0.01, "High-draw USB peripheral rises to #1 in Top 3")

    // Legacy preferences JSON without breakdownMode decodes cleanly to .top3
    let legacyJSON = #"{"isEnabled":true,"barMetric":"realtime","refreshIntervalSeconds":2}"#.data(using: .utf8)!
    let decoded = try? JSONDecoder().decode(PowerMonitorPreferences.self, from: legacyJSON)
    check(decoded != nil && decoded!.breakdownMode == .top3 && decoded!.isEnabled, "Legacy prefs JSON defaults breakdownMode to .top3")

    // Card height dynamically grows from .top3 to .allRails without crashing
    let card = PowerMenuCardView(frame: .zero)
    var st = PowerMonitorUIState()
    st.isEnabled = true
    st.latest = acSample
    st.history = [acSample]
    st.latestMonotonicTime = 200
    st.preferences.breakdownMode = .top3
    card.update(state: st)
    let top3H = card.frame.height
    st.preferences.breakdownMode = .allRails
    card.update(state: st)
    let allH = card.frame.height
    check(allH > top3H && card.frame.width == PowerMenuCardView.cardWidth, "Card expands cleanly for allRails mode (\(top3H) -> \(allH))")

    // Charging loss physical cap prevents 1s PSTR post-burst lag from showing absurd 16.7W charging loss
    let lagBurstSample = PowerSample.compose(
        monotonicTime: 210,
        raw: RawPowerSample(
            totalWatts: 23.1,
            displayWatts: 2.1,
            socWatts: 1.8,
            adapterWatts: 25.0,
            source: src,
            mainRailWatts: 4.3, // instantaneous PMVR dropped while PSTR lagged at 23.1W
            memoryWatts: 0.8,
            wirelessSysWatts: 0.4,
            board5VWatts: 0.2,
            usb5VWatts: 0.03,
            ssdWatts: 0.04
        )
    )
    if let lossItem = lagBurstSample.subComponents.first(where: { $0.kind == .chargingLoss }) {
        check(lossItem.watts <= 25.0 * 0.12 + 0.01, "Charging loss capped physically at <= 12% of adapter input (got \(lossItem.watts))")
    } else {
        check(false, "Expected bounded chargingLoss item")
    }

    // 1m & 5m rolling window sub-component averages conserve avgOtherWatts and switch cleanly
    var win = PowerRollingWindow()
    for sec in stride(from: 0.0, through: 300.0, by: 10.0) {
        let isRecent = sec >= 240.0
        let sample = PowerSample.compose(
            monotonicTime: sec,
            raw: RawPowerSample(
                totalWatts: isRecent ? 10.0 : 18.0,
                displayWatts: 2.0,
                socWatts: isRecent ? 4.0 : 10.0,
                adapterWatts: nil,
                source: src,
                mainRailWatts: isRecent ? 8.0 : 16.0,
                memoryWatts: 1.0,
                wirelessSysWatts: 0.5,
                board5VWatts: 0.3,
                usb5VWatts: isRecent ? 0.1 : 2.0,
                ssdWatts: 0.1
            )
        )
        win.append(sample)
    }
    let avg1 = win.average(windowSeconds: 60, now: 300, assumedSampleInterval: 10)
    let avg5 = win.average(windowSeconds: 300, now: 300, assumedSampleInterval: 10)
    check(avg1 != nil && !avg1!.subComponents.isEmpty, "1m average computes subComponents")
    check(avg5 != nil && !avg5!.subComponents.isEmpty, "5m average computes subComponents")
    let sum1 = avg1!.subComponents.reduce(0.0) { $0 + $1.watts }
    let sum5 = avg5!.subComponents.reduce(0.0) { $0 + $1.watts }
    check(abs(sum1 - (avg1!.otherWatts ?? 0)) < 0.05, "1m subComponents strictly conserve avgOtherWatts")
    check(abs(sum5 - (avg5!.otherWatts ?? 0)) < 0.05, "5m subComponents strictly conserve avgOtherWatts")
    let soc1 = avg1!.subComponents.first(where: { $0.kind == .soc })?.watts ?? 0
    let soc5 = avg5!.subComponents.first(where: { $0.kind == .soc })?.watts ?? 0
    check(soc5 > soc1 + 3.0, "5m SoC average (\(soc5)) reflects earlier high-load phase vs 1m (\(soc1))")
}

// MARK: - Battery Runtime & Charge Estimation Tests

runTest("BatteryRuntimeEstimator Wh math, signed mA, window priority, AC chargingLoss subtraction, and card smoke") {
    // 1. Two's complement signed mA decoding (real M5 AppleSmartBattery value)
    let negNum = NSNumber(value: UInt64(18446744073709551202))
    check(BatteryRuntimeEstimator.decodeSignedMilliAmps(negNum) == -414, "Decodes unsigned 64-bit two's complement -414mA")
    check(BatteryRuntimeEstimator.decodeSignedMilliAmps(NSNumber(value: 3800)) == 3800, "Decodes positive +3800mA")

    // 2. Real M5 battery snapshot (53%, 2915/5770 mAh, 11.605V) + avg5m 7.5W -> ~33.23Wh / 7.5W ≈ 266 min (4h26m)
    let m5Discharging = BatteryEnergySnapshot(
        percent: 53,
        rawCurrentCapacityMah: 2915,
        rawMaxCapacityMah: 5770,
        voltageMv: 11605,
        instantAmperageMa: -414,
        externalConnected: false,
        isCharging: false,
        fullyCharged: false,
        bmsTimeToEmptyMinutes: 241,
        bmsTimeToFullMinutes: nil
    )
    let src = PowerSampleSource.smc(totalKey: "PSTR", displayKey: "PBLR", socKey: "PMVR", extraRailCount: 5)
    let latest10W = PowerSample.compose(
        monotonicTime: 300,
        raw: RawPowerSample(totalWatts: 10.0, displayWatts: 2.0, socWatts: 4.0, adapterWatts: nil, source: src)
    )
    let avg1m10 = PowerWindowAverage(
        totalWatts: 10.0,
        displayWatts: 2.0,
        otherWatts: 8.0,
        subComponents: [],
        coveredSeconds: 60,
        sampleCount: 30,
        isFullWindow: true
    )
    let avg5m75 = PowerWindowAverage(
        totalWatts: 7.5,
        displayWatts: 2.0,
        otherWatts: 5.5,
        subComponents: [],
        coveredSeconds: 300,
        sampleCount: 150,
        isFullWindow: true
    )
    let estDis = BatteryRuntimeEstimator.estimate(snapshot: m5Discharging, avg1m: avg1m10, avg5m: avg5m75)
    check(estDis.mode == .discharging && estDis.basisShortLabel == "5分", "Prefers avg5m when covered >= 45s")
    check(abs(estDis.remainingWh - 33.231) < 0.05 && abs(estDis.fullWh - 65.778) < 0.05, "Computes accurate Wh with conservative 11.4V 3-cell cap (got \(estDis.remainingWh)/\(estDis.fullWh))")
    check(estDis.primaryRuntimeMinutes != nil && abs(estDis.primaryRuntimeMinutes! - 266) <= 2, "5m estimate ≈ 266m (got \(estDis.primaryRuntimeMinutes ?? -1))")
    check(estDis.avg1mReferenceMinutes != nil && abs(estDis.avg1mReferenceMinutes! - 199) <= 2, "1m reference ≈ 199m (got \(estDis.avg1mReferenceMinutes ?? -1))")

    // 3. High SOC (95%, 12.7V) caps effective discharge voltage at 11.40V so Wh does not inflate
    let highSoc = BatteryEnergySnapshot(
        percent: 95,
        rawCurrentCapacityMah: 5480,
        rawMaxCapacityMah: 5770,
        voltageMv: 12700,
        instantAmperageMa: -500,
        externalConnected: false,
        isCharging: false,
        fullyCharged: false,
        bmsTimeToEmptyMinutes: nil,
        bmsTimeToFullMinutes: nil
    )
    let estHigh = BatteryRuntimeEstimator.estimate(snapshot: highSoc, avg1m: avg1m10, avg5m: nil)
    check(estHigh.basisShortLabel == "1分" && estHigh.avg1mReferenceMinutes == nil, "Uses 1m as primary before 5m window matures")
    check(estHigh.remainingWh <= estHigh.fullWh + 0.01 && abs(estHigh.remainingWh - 5.48 * 11.4) < 0.1, "High-SOC voltage conservatively capped at 11.4V")

    // 4. Cap extremes: near-0W caps >30h; near-0Wh caps <5m
    let ultraLow1m = PowerWindowAverage(
        totalWatts: 0.4, displayWatts: 0.0, otherWatts: 0.4,
        subComponents: [], coveredSeconds: 30, sampleCount: 15, isFullWindow: false
    )
    let estCapHigh = BatteryRuntimeEstimator.estimate(snapshot: highSoc, avg1m: ultraLow1m, avg5m: nil)
    check(estCapHigh.isCappedHigh && PowerFormatters.runtimeLong(estCapHigh.primaryRuntimeMinutes ?? 0, cappedHigh: estCapHigh.isCappedHigh) == "> 30小时", "Caps extreme low-load runtime at > 30h")

    let emptySnap = BatteryEnergySnapshot(
        percent: 1, rawCurrentCapacityMah: 5, rawMaxCapacityMah: 5770, voltageMv: 10500,
        instantAmperageMa: -800, externalConnected: false, isCharging: false, fullyCharged: false,
        bmsTimeToEmptyMinutes: nil, bmsTimeToFullMinutes: nil
    )
    let estCapLow = BatteryRuntimeEstimator.estimate(snapshot: emptySnap, avg1m: avg1m10, avg5m: nil)
    check(estCapLow.isCappedLow && PowerFormatters.runtimeLong(estCapLow.primaryRuntimeMinutes ?? 0, cappedLow: estCapLow.isCappedLow) == "< 5分钟", "Caps near-empty runtime at < 5m")

    // 5. AC Charging: subtracts chargingLoss when estimating unplugged runtime & falls back to Wh/netW when BMS=nil
    let chargingNoBMS = BatteryEnergySnapshot(
        percent: 53,
        rawCurrentCapacityMah: 2915,
        rawMaxCapacityMah: 5770,
        voltageMv: 12000,
        instantAmperageMa: 3500, // +42W into battery
        externalConnected: true,
        isCharging: true,
        fullyCharged: false,
        bmsTimeToEmptyMinutes: nil,
        bmsTimeToFullMinutes: nil
    )
    let acAvg5m = PowerWindowAverage(
        totalWatts: 10.0, // includes 2.0W chargingLoss -> true unplugged draw is 8.0W
        displayWatts: 2.0,
        otherWatts: 8.0,
        subComponents: [
            PowerSubComponent(kind: .soc, label: "芯片", watts: 3.0, ratio: 0.375),
            PowerSubComponent(kind: .chargingLoss, label: "充电损耗", watts: 2.0, ratio: 0.25)
        ],
        coveredSeconds: 300,
        sampleCount: 150,
        isFullWindow: true
    )
    let estChg = BatteryRuntimeEstimator.estimate(snapshot: chargingNoBMS, avg1m: nil, avg5m: acAvg5m)
    check(estChg.mode == .charging && estChg.chargeToFullMinutes != nil && abs(estChg.chargeToFullMinutes! - 46) <= 3,
          "Fallback linear charge estimate ≈ 46m (got \(estChg.chargeToFullMinutes ?? -1))")
    check(estChg.unpluggedRuntimeMinutes != nil && abs(estChg.unpluggedRuntimeMinutes! - 249) <= 3,
          "Unplugged runtime subtracts 2.0W chargingLoss (33.23Wh / 8.0W ≈ 249m, got \(estChg.unpluggedRuntimeMinutes ?? -1))")

    // When BMS AvgTimeToFull is valid (e.g. >80% CV taper), prefers BMS directly
    var chargingWithBMS = chargingNoBMS
    chargingWithBMS.percent = 85
    chargingWithBMS.bmsTimeToFullMinutes = 35
    let estChgBMS = BatteryRuntimeEstimator.estimate(snapshot: chargingWithBMS, avg1m: nil, avg5m: acAvg5m)
    check(estChgBMS.chargeToFullMinutes == 35, "Prefers valid Apple BMS AvgTimeToFull (35m) during CV taper")

    // 6. Menu bar .runtimeAndTotal rendering & PowerMenuCardView smoke across all modes
    var ui = PowerMonitorUIState()
    ui.isEnabled = true
    ui.preferences.barMetric = .runtimeAndTotal
    ui.latest = latest10W
    ui.avg5m = avg5m75
    ui.batteryEstimate = estDis
    let barDis = PowerStatusBarRenderer.twoLineTexts(for: ui)
    check(barDis.top.hasPrefix("剩 ") && barDis.bottom == "总 7.5W", "Menu bar renders runtime + total watts: \(barDis)")

    let card = PowerMenuCardView(frame: .zero)
    card.update(state: ui)
    let hDis = card.frame.height
    ui.batteryEstimate = estChgBMS
    card.update(state: ui)
    let hChg = card.frame.height
    ui.batteryEstimate = BatteryRuntimeEstimator.estimate(
        snapshot: BatteryEnergySnapshot(percent: 100, rawCurrentCapacityMah: 5770, rawMaxCapacityMah: 5770, voltageMv: 12600, instantAmperageMa: 0, externalConnected: true, isCharging: false, fullyCharged: true, bmsTimeToEmptyMinutes: nil, bmsTimeToFullMinutes: nil),
        avg1m: nil, avg5m: avg5m75
    )
    card.update(state: ui)
    let hFull = card.frame.height
    ui.batteryEstimate = nil
    card.update(state: ui)
    let hNil = card.frame.height
    check(hDis == hChg && hChg == hFull && hFull == hNil, "Fixed 24pt runtime strip keeps card height invariant across all battery states (\(hDis))")
}

// MARK: - AppUninstaller Tests

final class MockUninstallerSystemActions: UninstallerSystemActions {
    var mockRunningPIDs: [pid_t] = []
    var terminateSucceeds: Bool = true
    var terminatedApps: [String] = []
    var bootedOutAgents: [String] = []
    var trashedURLs: [URL] = []
    var adminRemovedPaths: [String] = []
    var adminLaunchdPlists: [String] = []
    var failTrashForPaths: Set<String> = []
    var adminError: Error?

    func runningPIDs(for app: InstalledAppInfo) -> [pid_t] {
        mockRunningPIDs
    }

    func terminateRunningApp(_ app: InstalledAppInfo, timeout: TimeInterval) -> Bool {
        terminatedApps.append(app.displayName)
        if terminateSucceeds {
            mockRunningPIDs = []
            return true
        }
        return false
    }

    func bootoutUserLaunchAgent(plistPath: String) -> Bool {
        bootedOutAgents.append(plistPath)
        return true
    }

    func trashItem(at url: URL) throws {
        if failTrashForPaths.contains(url.path) {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError, userInfo: [NSLocalizedDescriptionKey: "Permission denied"])
        }
        trashedURLs.append(url)
    }

    func removeAdminItems(paths: [String], launchdPlists: [String]) throws -> AdminRemovalResult {
        if let err = adminError { throw err }
        adminRemovedPaths.append(contentsOf: paths)
        adminLaunchdPlists.append(contentsOf: launchdPlists)
        return AdminRemovalResult(removedPaths: paths, failedItems: [])
    }
}

runTest("AppUninstaller: matcher precision, short-name guard, sibling apps, Group Containers & admin path safety") {
    let fakeApp = InstalledAppInfo(
        url: URL(fileURLWithPath: "/Applications/Arc.app"),
        displayName: "Arc",
        bundleName: "Arc",
        executableName: "Arc",
        bundleIdentifier: "company.thebrowser.Browser",
        version: "1.42.0",
        appGroupIdentifiers: ["group.company.thebrowser.shared"],
        isSystemProtected: false
    )
    let profile = AppRemnantMatcher.buildProfile(for: fakeApp)

    // Short name "Arc" (< 4 chars) must NOT match arbitrary "Arc" or "Archive" folders
    check(profile.exactNamesLower.isEmpty, "Short 3-char app name 'Arc' must be excluded from exactNamesLower")
    check(AppRemnantMatcher.match(entryName: "Arc", profile: profile)?.reason == nil, "Short name 'Arc' must not match by name")
    check(AppRemnantMatcher.match(entryName: "Archive", profile: profile)?.reason == nil, "Unrelated 'Archive' must not match")

    // Bundle ID & App Group & TeamID Group Container must match
    check(AppRemnantMatcher.match(entryName: "company.thebrowser.Browser.plist", profile: profile)?.reason == "Bundle ID 匹配", "Bundle ID plist matches")
    check(AppRemnantMatcher.match(entryName: "company.thebrowser.Browser.A1B2C3D4.plist", profile: profile)?.reason == "Bundle ID 匹配", "ByHost Bundle ID plist matches")
    check(AppRemnantMatcher.match(entryName: "group.company.thebrowser.shared", profile: profile, isGroupContainer: true)?.reason == "App Group 匹配", "Explicit App Group matches")
    check(AppRemnantMatcher.match(entryName: "5U8LBRXG2A.company.thebrowser.Browser", profile: profile, isGroupContainer: true)?.reason == "Group Container 匹配", "TeamID-prefixed Group Container matches")
    check(AppRemnantMatcher.match(entryName: "company.thebrowser", profile: profile)?.reason == nil, "Parent vendor prefix alone must NOT match")

    // Sibling app protection: com.google.Chrome must NOT match com.google.Chrome.canary when Canary is installed
    let chrome = InstalledAppInfo(
        url: URL(fileURLWithPath: "/Applications/Google Chrome.app"),
        displayName: "Google Chrome",
        bundleName: "Google Chrome",
        executableName: "Google Chrome",
        bundleIdentifier: "com.google.Chrome",
        version: "130.0",
        appGroupIdentifiers: ["group.com.google.shared"],
        isSystemProtected: false
    )
    let chromeCanary = InstalledAppInfo(
        url: URL(fileURLWithPath: "/Applications/Google Chrome Canary.app"),
        displayName: "Google Chrome Canary",
        bundleName: "Google Chrome Canary",
        executableName: "Google Chrome Canary",
        bundleIdentifier: "com.google.Chrome.canary",
        version: "132.0",
        appGroupIdentifiers: ["group.com.google.shared"],
        isSystemProtected: false
    )
    let chromeProfile = AppRemnantMatcher.buildProfile(for: chrome, otherInstalledApps: [chrome, chromeCanary])
    check(AppRemnantMatcher.match(entryName: "com.google.Chrome.canary.plist", profile: chromeProfile) == nil, "Sibling app com.google.Chrome.canary must NOT match Chrome")
    check(AppRemnantMatcher.match(entryName: "com.google.Chrome.helper.plist", profile: chromeProfile) != nil, "Chrome's own helper still matches")
    let sharedGroupOutcome = AppRemnantMatcher.match(entryName: "group.com.google.shared", profile: chromeProfile, isGroupContainer: true)
    check(sharedGroupOutcome != nil && sharedGroupOutcome!.isPotentiallyShared, "Shared App Group between two installed apps is flagged isPotentiallyShared=true")

    // Two-segment bundle ID (e.g. com.google) must NEVER prefix-match other vendor apps
    let twoSegApp = InstalledAppInfo(
        url: URL(fileURLWithPath: "/Applications/GoogleHub.app"),
        displayName: "GoogleHub",
        bundleName: "GoogleHub",
        executableName: "GoogleHub",
        bundleIdentifier: "com.google",
        version: "1.0",
        appGroupIdentifiers: [],
        isSystemProtected: false
    )
    let twoSegProfile = AppRemnantMatcher.buildProfile(for: twoSegApp)
    check(!twoSegProfile.bundleIDAllowsPrefixMatch, "2-segment bundleID must disable prefix match")
    check(AppRemnantMatcher.match(entryName: "com.google.Chrome.plist", profile: twoSegProfile)?.reason == nil, "2-segment com.google must NOT match com.google.Chrome")
    check(AppRemnantMatcher.match(entryName: "com.google.plist", profile: twoSegProfile)?.reason == "Bundle ID 匹配", "2-segment exact plist still matches")

    // Generic & macOS system subfolder name guard (e.g., "Code", "ByHost")
    let byHostApp = InstalledAppInfo(
        url: URL(fileURLWithPath: "/Applications/ByHost.app"),
        displayName: "ByHost",
        bundleName: "ByHost",
        executableName: "ByHost",
        bundleIdentifier: "com.example.byhost",
        version: "1.0",
        appGroupIdentifiers: [],
        isSystemProtected: false
    )
    let byHostProfile = AppRemnantMatcher.buildProfile(for: byHostApp)
    check(AppRemnantMatcher.match(entryName: "ByHost", profile: byHostProfile)?.reason == nil, "System subfolder name 'ByHost' must not match by name alone")
    check(AppRemnantMatcher.isProtectedPath(URL(fileURLWithPath: "/Users/test/Library/Preferences/ByHost"), env: UninstallerEnvironment(homeDirectory: URL(fileURLWithPath: "/Users/test"), systemLibraryDirectory: URL(fileURLWithPath: "/Library"), applicationDirectories: [], selfBundleIdentifier: "com.local.lidawake", selfBundlePath: "/Applications/LidAwake.app")), "Preferences/ByHost is strictly protected")
    check(AppRemnantMatcher.isProtectedPath(URL(fileURLWithPath: "/system/Applications/Safari.app"), env: .live()), "Case-insensitive /system path is strictly protected")

    // Admin path & launchdPlist safety validation
    check(AppRemnantMatcher.isSafeAdminRemovalPath("/Library/LaunchDaemons/com.foo.bar.plist"), "Valid LaunchDaemon path accepted")
    check(AppRemnantMatcher.isSafeAdminRemovalPath("/Applications/TestApp.app"), "Valid /Applications path accepted")
    check(!AppRemnantMatcher.isSafeAdminRemovalPath("/Library/LaunchDaemons"), "Top-level LaunchDaemons dir rejected")
    check(!AppRemnantMatcher.isSafeAdminRemovalPath("/Library/LaunchDaemons/"), "Top-level LaunchDaemons dir with slash rejected")
    check(!AppRemnantMatcher.isSafeAdminRemovalPath("/System/Library/LaunchDaemons/com.apple.foo.plist"), "/System path rejected")
    check(!AppRemnantMatcher.isSafeAdminRemovalPath("/Library/Caches/../Keychains/login.keychain"), "Traversal path rejected")
    check(!AppRemnantMatcher.isSafeAdminRemovalPath("/Users/test/Documents"), "User Documents rejected for admin removal")
    check(AppRemnantMatcher.isSafeAdminLaunchdPlistPath("/Library/LaunchAgents/com.foo.bar.plist"), "Valid LaunchAgent plist accepted")
    check(!AppRemnantMatcher.isSafeAdminLaunchdPlistPath("/Library/Caches/com.foo.bar.plist"), "Non-LaunchAgent plist rejected by launchdPlist validator")
    check(!AppRemnantMatcher.isSafeAdminLaunchdPlistPath("/Library/LaunchDaemons/evil;rm -rf /"), "Non-.plist path rejected by launchdPlist validator")
}

runTest("AppUninstaller: review fixes - no silent escalation, admin-first cancel atomicity, com.apple block & symlink rejection") {
    let fm = FileManager.default
    let tmpRoot = fm.temporaryDirectory.appendingPathComponent("LidAwakeUninstallerReviewFix-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: tmpRoot) }

    let fakeHome = tmpRoot.appendingPathComponent("Home", isDirectory: true)
    let fakeApps = tmpRoot.appendingPathComponent("Applications", isDirectory: true)
    let fakeSysLib = tmpRoot.appendingPathComponent("SysLibrary", isDirectory: true)
    try! fm.createDirectory(at: fakeHome, withIntermediateDirectories: true)
    try! fm.createDirectory(at: fakeApps, withIntermediateDirectories: true)
    try! fm.createDirectory(at: fakeSysLib, withIntermediateDirectories: true)

    // 1. Forged com.apple.Safari app on Desktop must be marked isSystemProtected=true
    let forgedSafari = tmpRoot.appendingPathComponent("ForgedSafari.app", isDirectory: true)
    try! fm.createDirectory(at: forgedSafari.appendingPathComponent("Contents"), withIntermediateDirectories: true)
    let forgedPlist = try! PropertyListSerialization.data(
        fromPropertyList: ["CFBundleIdentifier": "com.apple.Safari", "CFBundleName": "Safari"],
        format: .xml, options: 0
    )
    try! forgedPlist.write(to: forgedSafari.appendingPathComponent("Contents/Info.plist"))
    let env = UninstallerEnvironment(
        homeDirectory: fakeHome,
        systemLibraryDirectory: fakeSysLib,
        applicationDirectories: [fakeApps],
        selfBundleIdentifier: "com.local.lidawake",
        selfBundlePath: "/Applications/LidAwake.app"
    )
    let scanner = AppUninstallerScanner(env: env)
    let inspectedForged = scanner.inspectApp(at: forgedSafari)
    check(inspectedForged != nil && inspectedForged!.isSystemProtected, "Forged com.apple.* app outside /System must still be system-protected")

    // 2. Symlink .app in /Applications must be skipped by listInstalledApps and rejected by execute
    let realApp = fakeApps.appendingPathComponent("RealTool.app", isDirectory: true)
    try! fm.createDirectory(at: realApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
    let realPlist = try! PropertyListSerialization.data(
        fromPropertyList: ["CFBundleIdentifier": "com.acme.realtool", "CFBundleName": "RealTool"],
        format: .xml, options: 0
    )
    try! realPlist.write(to: realApp.appendingPathComponent("Contents/Info.plist"))
    let symlinkApp = fakeApps.appendingPathComponent("AliasTool.app", isDirectory: false)
    try! fm.createSymbolicLink(at: symlinkApp, withDestinationURL: realApp)
    let listed = scanner.listInstalledApps()
    check(listed.count == 1 && listed[0].url.lastPathComponent == "RealTool.app", "listInstalledApps skips symlink .app bundles")
    check(scanner.isSymlinkBundle(at: symlinkApp), "isSymlinkBundle detects symlinked .app")

    // 3. Failed trashItem MUST NOT silently escalate to admin rm -rf
    let mockActions = MockUninstallerSystemActions()
    let appItem = UninstallerItem(
        id: "/Applications/RealTool.app",
        url: URL(fileURLWithPath: "/Applications/RealTool.app"),
        category: .appBundle,
        sizeBytes: 1024,
        requiresAdmin: false,
        matchReason: "应用本体",
        defaultSelected: true,
        isSymlink: false
    )
    mockActions.failTrashForPaths = ["/Applications/RealTool.app"]
    let executor = AppUninstallerExecutor(env: env, systemActions: mockActions)
    let realInfo = scanner.inspectApp(at: realApp)!
    let failReport = try! executor.execute(app: realInfo, selectedItems: [appItem])
    check(mockActions.adminRemovedPaths.isEmpty, "Failed trashItem must NEVER silently escalate to admin rm -rf")
    check(failReport.failedItems.count == 1 && failReport.failedItems[0].path == "/Applications/RealTool.app", "Failed trashItem is reported in failedItems")

    // 4. Quit-before-admin & cancel atomicity:
    //    (a) When app is NOT running and admin prompt is cancelled -> zero side effects on files or apps.
    let mockCancel = MockUninstallerSystemActions()
    mockCancel.mockRunningPIDs = []
    mockCancel.adminError = UninstallerError.adminCancelled
    let adminItem = UninstallerItem(
        id: "/Library/LaunchDaemons/com.acme.realtool.plist",
        url: URL(fileURLWithPath: "/Library/LaunchDaemons/com.acme.realtool.plist"),
        category: .launchItems,
        sizeBytes: 512,
        requiresAdmin: true,
        matchReason: "Bundle ID 匹配",
        defaultSelected: false,
        isSymlink: false
    )
    let cancelExecutor = AppUninstallerExecutor(env: env, systemActions: mockCancel)
    var caughtCancel = false
    do {
        _ = try cancelExecutor.execute(app: realInfo, selectedItems: [appItem, adminItem])
    } catch UninstallerError.adminCancelled {
        caughtCancel = true
    } catch {}
    check(caughtCancel, "Throws adminCancelled when user cancels admin prompt")
    check(mockCancel.trashedURLs.isEmpty && mockCancel.terminatedApps.isEmpty && mockCancel.bootedOutAgents.isEmpty, "Cancelling admin prompt when app is not running leaves zero side effects")

    //    (b) When app IS running and refuses to quit -> throws .appStillRunning BEFORE calling removeAdminItems
    let mockRunningRefuse = MockUninstallerSystemActions()
    mockRunningRefuse.mockRunningPIDs = [9999]
    mockRunningRefuse.terminateSucceeds = false
    let refuseExecutor = AppUninstallerExecutor(env: env, systemActions: mockRunningRefuse)
    var caughtStillRunning = false
    do {
        _ = try refuseExecutor.execute(app: realInfo, selectedItems: [appItem, adminItem])
    } catch UninstallerError.appStillRunning {
        caughtStillRunning = true
    } catch {}
    check(caughtStillRunning, "Running app that refuses to quit throws .appStillRunning")
    check(mockRunningRefuse.adminRemovedPaths.isEmpty && mockRunningRefuse.trashedURLs.isEmpty, "Refusing to quit aborts BEFORE removeAdminItems or trashing user items")
}

runTest("AppUninstaller: end-to-end sandbox scan, vendor subdir, LaunchAgent plist & safe execution") {
    let fm = FileManager.default
    let tmpRoot = fm.temporaryDirectory.appendingPathComponent("LidAwakeUninstallerTest-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: tmpRoot) }

    let fakeHome = tmpRoot.appendingPathComponent("Home", isDirectory: true)
    let fakeApps = tmpRoot.appendingPathComponent("Applications", isDirectory: true)
    let fakeSysLib = tmpRoot.appendingPathComponent("SysLibrary", isDirectory: true)

    let appBundle = fakeApps.appendingPathComponent("SampleTool.app", isDirectory: true)
    let appContents = appBundle.appendingPathComponent("Contents", isDirectory: true)
    try! fm.createDirectory(at: appContents, withIntermediateDirectories: true)

    let infoPlist: [String: Any] = [
        "CFBundleIdentifier": "com.acme.sampletool",
        "CFBundleName": "SampleTool",
        "CFBundleDisplayName": "SampleTool",
        "CFBundleShortVersionString": "2.3.1",
        "CFBundleExecutable": "SampleTool"
    ]
    let infoData = try! PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0)
    try! infoData.write(to: appContents.appendingPathComponent("Info.plist"))
    try! Data(repeating: 0x41, count: 4096).write(to: appContents.appendingPathComponent("payload.bin"))

    // Create user remnants + unrelated sibling that must NOT be matched
    let userLib = fakeHome.appendingPathComponent("Library", isDirectory: true)
    let appSupportAcme = userLib.appendingPathComponent("Application Support/Acme", isDirectory: true)
    try! fm.createDirectory(at: appSupportAcme.appendingPathComponent("SampleTool"), withIntermediateDirectories: true)
    try! fm.createDirectory(at: appSupportAcme.appendingPathComponent("OtherAcmeApp"), withIntermediateDirectories: true)
    try! Data(repeating: 0x42, count: 2048).write(to: appSupportAcme.appendingPathComponent("SampleTool/data.db"))

    let cachesDir = userLib.appendingPathComponent("Caches", isDirectory: true)
    try! fm.createDirectory(at: cachesDir.appendingPathComponent("com.acme.sampletool"), withIntermediateDirectories: true)
    try! fm.createDirectory(at: cachesDir.appendingPathComponent("com.acme.other"), withIntermediateDirectories: true)

    let prefsDir = userLib.appendingPathComponent("Preferences", isDirectory: true)
    try! fm.createDirectory(at: prefsDir, withIntermediateDirectories: true)
    try! Data("plist".utf8).write(to: prefsDir.appendingPathComponent("com.acme.sampletool.plist"))

    let groupDir = userLib.appendingPathComponent("Group Containers", isDirectory: true)
    try! fm.createDirectory(at: groupDir.appendingPathComponent("ABC1234567.com.acme.sampletool"), withIntermediateDirectories: true)

    // LaunchAgent whose filename doesn't match bundle ID, but ProgramArguments points inside SampleTool.app
    let launchAgentsDir = userLib.appendingPathComponent("LaunchAgents", isDirectory: true)
    try! fm.createDirectory(at: launchAgentsDir, withIntermediateDirectories: true)
    let agentPlist: [String: Any] = [
        "Label": "custom.helper.daemon",
        "ProgramArguments": [appBundle.path + "/Contents/MacOS/SampleToolHelper"]
    ]
    let agentData = try! PropertyListSerialization.data(fromPropertyList: agentPlist, format: .xml, options: 0)
    let agentURL = launchAgentsDir.appendingPathComponent("custom.helper.daemon.plist")
    try! agentData.write(to: agentURL)

    // System-level LaunchDaemon (requiresAdmin = true, defaultSelected = false)
    let sysDaemons = fakeSysLib.appendingPathComponent("LaunchDaemons", isDirectory: true)
    try! fm.createDirectory(at: sysDaemons, withIntermediateDirectories: true)
    try! Data("daemon".utf8).write(to: sysDaemons.appendingPathComponent("com.acme.sampletool.helper.plist"))

    let env = UninstallerEnvironment(
        homeDirectory: fakeHome,
        systemLibraryDirectory: fakeSysLib,
        applicationDirectories: [fakeApps],
        selfBundleIdentifier: "com.local.lidawake",
        selfBundlePath: "/Applications/LidAwake.app"
    )
    let scanner = AppUninstallerScanner(env: env)
    let apps = scanner.listInstalledApps()
    check(apps.count == 1 && apps[0].bundleIdentifier == "com.acme.sampletool", "Lists SampleTool.app from sandbox")

    let mockActions = MockUninstallerSystemActions()
    mockActions.mockRunningPIDs = [4242]
    let result = scanner.scan(app: apps[0], systemActions: mockActions)
    let paths = Set(result.items.map { $0.url.path })

    check(result.isCurrentlyRunning && result.runningPIDs == [4242], "Detects running PID")
    check(paths.contains(appBundle.path), "Includes app bundle")
    check(paths.contains(appSupportAcme.appendingPathComponent("SampleTool").path), "Includes vendor subdir SampleTool")
    check(!paths.contains(appSupportAcme.path), "Must NOT include parent vendor folder Acme")
    check(!paths.contains(appSupportAcme.appendingPathComponent("OtherAcmeApp").path), "Must NOT include sibling OtherAcmeApp")
    check(paths.contains(cachesDir.appendingPathComponent("com.acme.sampletool").path), "Includes cache dir")
    check(!paths.contains(cachesDir.appendingPathComponent("com.acme.other").path), "Must NOT include unrelated com.acme.other")
    check(paths.contains(prefsDir.appendingPathComponent("com.acme.sampletool.plist").path), "Includes preferences plist")
    check(paths.contains(groupDir.appendingPathComponent("ABC1234567.com.acme.sampletool").path), "Includes TeamID Group Container")
    check(paths.contains(agentURL.path), "Includes LaunchAgent referencing app binary")

    let sysItem = result.items.first(where: { $0.url.lastPathComponent == "com.acme.sampletool.helper.plist" })
    check(sysItem != nil && sysItem!.requiresAdmin && !sysItem!.defaultSelected, "System daemon requiresAdmin=true and defaultSelected=false")

    // Execute with defaultSelected items (user-only, no admin)
    let executor = AppUninstallerExecutor(env: env, systemActions: mockActions)
    let defaultItems = result.items.filter { $0.defaultSelected }
    let report = try! executor.execute(app: apps[0], selectedItems: defaultItems)
    check(mockActions.terminatedApps == ["SampleTool"], "Terminates running app before trashing")
    check(report.unloadedLaunchAgents == [agentURL.path], "Unloads user LaunchAgent before trashing")
    check(report.trashedPaths.count == defaultItems.count, "Trashes all default user items")
    check(report.adminRemovedPaths.isEmpty, "Does not trigger admin removal when no admin items selected")

    // Self-uninstall must be forbidden
    let selfApp = InstalledAppInfo(
        url: URL(fileURLWithPath: "/Applications/LidAwake.app"),
        displayName: "LidAwake",
        bundleName: "LidAwake",
        executableName: "LidAwake",
        bundleIdentifier: "com.local.lidawake",
        version: "1.0",
        appGroupIdentifiers: [],
        isSystemProtected: false
    )
    var blockedSelf = false
    do {
        _ = try executor.execute(app: selfApp, selectedItems: [])
    } catch UninstallerError.selfUninstallForbidden {
        blockedSelf = true
    } catch {}
    check(blockedSelf, "Forbids uninstalling LidAwake itself")
}

// MARK: - Clamshell Virtual Display & Display-Sleep Guard Tests

runTest("LidAwakePreferences legacy JSON decodes virtual display defaults safely") {
    let legacyJSON = """
    {"autoLowPower":true,"protectOnCriticalThermal":true,"protectOnLowBattery":false,"lowBatteryThreshold":15,"lowBatteryWarningThreshold":22}
    """.data(using: .utf8)!
    let decoded = try! JSONDecoder().decode(LidAwakePreferences.self, from: legacyJSON)
    check(decoded.autoLowPower == true, "Preserves autoLowPower")
    check(decoded.protectOnLowBattery == false, "Preserves protectOnLowBattery")
    check(decoded.lowBatteryThreshold == 15, "Preserves lowBatteryThreshold")
    check(decoded.clamshellVirtualDisplayMode == .autoOnRemote, "Defaults clamshellVirtualDisplayMode to .autoOnRemote")
    check(decoded.clamshellVirtualDisplayMode.isEnabled == true, "isEnabled reflects .autoOnRemote")
    check(decoded.virtualDisplayResolution == .balanced1440x900, "Defaults resolution to 1440x900 HiDPI")
    check(decoded.virtualDisplayRefreshRate == .hz60, "Defaults refresh rate to 60Hz")

    let legacyOffJSON = """
    {"clamshellVirtualDisplayEnabled":false}
    """.data(using: .utf8)!
    let decodedOff = try! JSONDecoder().decode(LidAwakePreferences.self, from: legacyOffJSON)
    check(decodedOff.clamshellVirtualDisplayMode == .off, "Maps legacy clamshellVirtualDisplayEnabled=false to .off")

    let legacyOnJSON = """
    {"clamshellVirtualDisplayEnabled":true}
    """.data(using: .utf8)!
    let decodedOn = try! JSONDecoder().decode(LidAwakePreferences.self, from: legacyOnJSON)
    check(decodedOn.clamshellVirtualDisplayMode == .alwaysOnClosed, "Maps legacy clamshellVirtualDisplayEnabled=true to .alwaysOnClosed")
}

runTest("Clamshell virtual display mounts on lid close, skips display sleep, and destroys on lid open") {
    let backend = MockPowerBackend()
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)

    ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
    check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Never mounts while in Normal mode")
    check(ctrl.currentUIState().virtualDisplayStatus == .standbyNormalMode, "Reports standbyNormalMode")

    _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
    check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Never mounts while lid is open")
    check(ctrl.currentUIState().virtualDisplayStatus == .standbyOpenLid, "Reports standbyOpenLid")

    // Close lid -> mounts 1440x900 @ 60Hz and skips pmset displaysleepnow
    backend.snapshot.clamshellClosed = .yes
    ctrl.handleRootDomainChanged()
    check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Mounts virtual display on lid close")
    check(backend.mockVirtualDisplayDriver.activeSpec == VirtualDisplaySpec(resolution: .balanced1440x900, refreshRate: .hz60), "Uses default 1440x900@60Hz spec")
    check(backend.displaySleepCount == 0, "Skips pmset displaysleepnow when virtual display is active")
    check(ctrl.currentUIState().virtualDisplayStatus.isActive, "UI state reports active virtual display")

    // Hot-switch resolution & refresh rate while lid remains closed
    ctrl.updatePreferences {
        $0.virtualDisplayResolution = .compact1280x800
        $0.virtualDisplayRefreshRate = .hz90
    }
    check(backend.mockVirtualDisplayDriver.activeSpec == VirtualDisplaySpec(resolution: .compact1280x800, refreshRate: .hz90), "Updates spec in place to 90Hz while active")
    check(backend.mockVirtualDisplayDriver.destroyCount == 0, "Hot switch to 90Hz does not unnecessarily destroy")

    ctrl.updatePreferences {
        $0.virtualDisplayRefreshRate = .hz120
    }
    check(backend.mockVirtualDisplayDriver.activeSpec == VirtualDisplaySpec(resolution: .compact1280x800, refreshRate: .hz120), "Updates spec in place to 120Hz while active")
    check(backend.mockVirtualDisplayDriver.destroyCount == 0, "Hot switch to 120Hz does not unnecessarily destroy")

    ctrl.updatePreferences {
        $0.virtualDisplayRefreshRate = .hz30
    }
    check(backend.mockVirtualDisplayDriver.activeSpec == VirtualDisplaySpec(resolution: .compact1280x800, refreshRate: .hz30), "Updates spec in place while active")
    check(backend.mockVirtualDisplayDriver.destroyCount == 0, "Hot switch does not unnecessarily destroy")

    // Verify 90Hz / 120Hz Codable round-trip & metadata
    for (rate, expectedHz, expectedLabel) in [
        (VirtualDisplayRefreshRate.hz120, 120.0, "120Hz"),
        (VirtualDisplayRefreshRate.hz90, 90.0, "90Hz"),
        (VirtualDisplayRefreshRate.hz60, 60.0, "60Hz"),
        (VirtualDisplayRefreshRate.hz30, 30.0, "30Hz"),
    ] {
        check(rate.hertz == expectedHz, "Refresh rate \(rate) reports \(expectedHz)Hz")
        check(rate.shortLabel == expectedLabel, "Refresh rate \(rate) shortLabel is \(expectedLabel)")
        let prefs = LidAwakePreferences(virtualDisplayRefreshRate: rate)
        let encoded = try! JSONEncoder().encode(prefs)
        let roundTripped = try! JSONDecoder().decode(LidAwakePreferences.self, from: encoded)
        check(roundTripped.virtualDisplayRefreshRate == rate, "Preferences Codable preserves \(expectedLabel)")
    }

    // Open lid -> immediately destroys virtual display
    backend.snapshot.clamshellClosed = .no
    ctrl.handleRootDomainChanged()
    check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Destroys virtual display on lid open")
    check(backend.mockVirtualDisplayDriver.destroyCount == 1, "Destroy called exactly once")
    check(ctrl.currentUIState().virtualDisplayStatus == .standbyOpenLid, "Returns to standbyOpenLid")
}

runTest("Lid close skips display sleep when physical external monitor is present, and falls back to virtual display on unplug") {
    let backend = MockPowerBackend()
    let storage = InMemoryLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)

    _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)

    // With virtual display disabled + physical external monitor connected -> skip display sleep
    backend.mockVirtualDisplayDriver.otherNonBuiltInOnline = true
    backend.snapshot.clamshellClosed = .yes
    ctrl.handleRootDomainChanged()
    check(backend.displaySleepCount == 0, "Skips display sleep when physical external display is online")
    check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Does not create virtual display when disabled")

    // Enable virtual display while physical monitor still connected -> skipped, no duplicate screen
    ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
    check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Does not stack virtual display on top of external monitor")
    check(ctrl.currentUIState().virtualDisplayStatus == .skippedExternalDisplayPresent, "Reports skippedExternalDisplayPresent")

    // Physical monitor unplugged while still closed -> reconfiguration event auto-mounts fallback virtual display
    backend.mockVirtualDisplayDriver.otherNonBuiltInOnline = false
    ctrl.handleDisplayReconfiguration()
    check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Auto-mounts fallback virtual display when external monitor disconnects")
    check(ctrl.currentUIState().virtualDisplayStatus.isActive, "UI state switches to active")

    // Physical monitor plugged back in -> tears down LidAwake virtual display cleanly
    backend.mockVirtualDisplayDriver.otherNonBuiltInOnline = true
    ctrl.handleDisplayReconfiguration()
    check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Tears down virtual display when external monitor reconnects")
    check(ctrl.currentUIState().virtualDisplayStatus == .skippedExternalDisplayPresent, "Reports skippedExternalDisplayPresent again")
}

runTest("Virtual display destroys on stopToNormal, deadline expiry, emergency thermal/battery protection, and app termination") {
    // 1. stopToNormal
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
        backend.snapshot.clamshellClosed = .yes
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Mounts when starting caffeine while already closed")
        check(backend.displaySleepCount == 0, "Skips display sleep when starting caffeine closed with virtual display")

        _ = ctrl.stopToNormal(allowInteractivePrompt: false)
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Destroys on stopToNormal")
    }

    // 2. Timed deadline expiration
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
        backend.snapshot.clamshellClosed = .yes
        _ = ctrl.startCaffeine(durationSeconds: 60, allowInteractivePrompt: false)
        check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Active during timed caffeine")

        backend.currentUptime += 65
        backend.currentDate = backend.currentDate.addingTimeInterval(65)
        ctrl.tick()
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Destroys on timed caffeine expiration")
    }

    // 3. Emergency thermal protection
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
        backend.snapshot.clamshellClosed = .yes
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Active before critical thermal")

        backend.snapshot.thermalPressure = .critical
        ctrl.handleThermalChanged(.critical)
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Destroys before emergency thermal sleep")
        check(backend.systemSleepCount == 1, "Still triggers emergency system sleep")
    }

    // 4. Emergency low battery protection
    do {
        let backend = MockPowerBackend()
        backend.snapshot.powerSource = .battery
        backend.snapshot.batteryPercent = 40
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
        backend.snapshot.clamshellClosed = .yes
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Active before low battery")

        backend.snapshot.batteryPercent = 18
        ctrl.handlePowerSourceChanged()
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Destroys before low battery sleep")
        check(backend.systemSleepCount == 1, "Triggers low battery system sleep")
    }

    // 5. App termination
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
        backend.snapshot.clamshellClosed = .yes
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        ctrl.shutdownForTermination()
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Destroys on application termination")
    }
}

runTest("Virtual display failure and unexpected termination do not cause retry storm on tick") {
    let backend = MockPowerBackend()
    backend.mockVirtualDisplayDriver.forcedError = .creationFailed
    let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
    ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
    backend.snapshot.clamshellClosed = .yes
    _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)

    let callsAfterStart = backend.mockVirtualDisplayDriver.createOrUpdateCalls.count
    check(callsAfterStart == 1, "Attempts creation once when failing")
    if case .failed = ctrl.currentUIState().virtualDisplayStatus {
        check(true, "Records failed status")
    } else {
        check(false, "Expected failed status")
    }

    // Subsequent 10s ticks must NOT storm createOrUpdate
    ctrl.tick()
    ctrl.tick()
    check(backend.mockVirtualDisplayDriver.createOrUpdateCalls.count == callsAfterStart, "No retry storm on tick while failed")

    // Re-enabling / changing spec clears failure latch and succeeds once error resolves
    backend.mockVirtualDisplayDriver.forcedError = nil
    ctrl.updatePreferences { $0.virtualDisplayRefreshRate = .hz30 }
    check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Retries and succeeds after user changes spec")

    // Unexpected system termination sets failed status without immediate retry loop
    backend.mockVirtualDisplayDriver.simulateUnexpectedTermination()
    ctrl.handleVirtualDisplayUnexpectedTermination()
    let callsBeforeTick = backend.mockVirtualDisplayDriver.createOrUpdateCalls.count
    ctrl.tick()
    check(backend.mockVirtualDisplayDriver.createOrUpdateCalls.count == callsBeforeTick, "No retry storm after unexpected termination")
}

runTest("Review Fix: stale unexpected termination does not clobber open-lid, disabled, or normal-mode status") {
    let backend = MockPowerBackend()
    let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
    ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
    backend.snapshot.clamshellClosed = .yes
    _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
    check(ctrl.currentUIState().virtualDisplayStatus.isActive, "Initially active")

    // Lid opens BEFORE stale async unexpected-termination callback arrives on engineQueue
    backend.snapshot.clamshellClosed = .no
    ctrl.handleRootDomainChanged()
    check(ctrl.currentUIState().virtualDisplayStatus == .standbyOpenLid, "Open lid clears virtual display")

    ctrl.handleVirtualDisplayUnexpectedTermination()
    check(ctrl.currentUIState().virtualDisplayStatus == .standbyOpenLid, "Stale callback must not overwrite standbyOpenLid with .failed")

    // Re-close -> must mount cleanly without requiring manual reset
    backend.snapshot.clamshellClosed = .yes
    ctrl.handleRootDomainChanged()
    check(ctrl.currentUIState().virtualDisplayStatus.isActive, "Re-closing lid still mounts cleanly")

    // Disable toggle BEFORE stale async callback arrives
    ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .off }
    ctrl.handleVirtualDisplayUnexpectedTermination()
    check(ctrl.currentUIState().virtualDisplayStatus == .disabled, "Stale callback must not overwrite .disabled")
}

runTest("Review Fix: refresh() external-reset circuit breaker destroys virtual display immediately") {
    let backend = MockPowerBackend()
    let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
    ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
    backend.snapshot.clamshellClosed = .yes
    _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
    check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Virtual display mounted")

    // Trigger 3 heals within 60s, then 4th external reset hits circuit breaker during refresh()
    for _ in 0..<SessionController.maxHealsPerMinute {
        backend.snapshot.sleepDisabled = .no
        ctrl.refresh(includeCustomPmset: false)
    }
    check(ctrl.currentUIState().mode == .caffeine, "Still caffeine during first maxHealsPerMinute heals")

    backend.snapshot.sleepDisabled = .no
    ctrl.refresh(includeCustomPmset: false)
    check(ctrl.currentUIState().mode == .normal, "Circuit breaker transitions to normal on refresh()")
    check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Virtual display destroyed immediately on refresh() circuit breaker")
    check(ctrl.currentUIState().virtualDisplayStatus == .standbyNormalMode, "UI status synced to standbyNormalMode")
}

runTest("Review Fix: reconcileOnLaunch mounts closed-lid caffeine virtual display and wires termination callback before reconcile") {
    let storage = InMemoryLedgerStorage()
    storage.prefs = LidAwakePreferences(clamshellVirtualDisplayMode: .alwaysOnClosed)
    var ledger = SessionLedger()
    ledger.mode = .caffeine
    ledger.sleepDisabled = ManagedResourceRecord(ownedByApp: true, originalValue: false, lastVerifiedValue: true, pendingRestore: false)
    storage.ledger = ledger

    let backend = MockPowerBackend()
    backend.snapshot.sleepDisabled = .yes
    backend.snapshot.clamshellClosed = .yes

    var terminationCallbackFired = false
    let ctrl = SessionController(
        backend: backend,
        storage: storage,
        onVirtualDisplayUnexpectedlyTerminated: {
            terminationCallbackFired = true
        }
    )
    check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Mounts virtual display on crash-recovery cold start")
    check(ctrl.currentUIState().virtualDisplayStatus.isActive, "UI status active after reconcileOnLaunch")

    backend.mockVirtualDisplayDriver.simulateUnexpectedTermination()
    check(terminationCallbackFired, "Termination callback was wired prior to reconcileOnLaunch()")
}

runTest("Review Fix: VirtualDisplayResolutionPreset geometry and DisplayReconfigurationObserver concurrent lifecycle (TSan)") {
    check(VirtualDisplayResolutionPreset.compact1280x800.physicalWidth == 2560, "1280x800 HiDPI width = 2560")
    check(VirtualDisplayResolutionPreset.balanced1440x900.physicalHeight == 1800, "1440x900 HiDPI height = 1800")
    check(VirtualDisplayResolutionPreset.hd1920x1080.physicalWidth == 3840, "1920x1080 HiDPI width = 3840")
    check(VirtualDisplayResolutionPreset.maxPhysicalWidth == 3840 && VirtualDisplayResolutionPreset.maxPhysicalHeight == 2160, "Max physical envelope covers 1920x1080 HiDPI")
    check(LiveCGVirtualDisplayDriver().isAvailable, "LiveCGVirtualDisplayDriver reports API available on macOS")

    let queue = DispatchQueue(label: "test.display.reconfig", qos: .userInitiated)
    let observer = DisplayReconfigurationObserver(targetQueue: queue)
    let group = DispatchGroup()
    for i in 0..<24 {
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            if i % 2 == 0 {
                observer.start {}
            } else {
                observer.stop()
            }
            group.leave()
        }
    }
    group.wait()
    observer.stop()
    observer.stop() // idempotent double-stop
    check(true, "DisplayReconfigurationObserver survived concurrent start/stop stress")
}

runTest("RemoteControlSessionDetector: identifies active UURemoteServer display session and ignores idle daemons/other apps") {
    let idleOnly: [NSNumber: [[String: Any]]] = [
        74894: [[
            "AssertType": "PreventUserIdleSystemSleep",
            "AssertName": "UURemote Disable Idle System Sleep",
            "Process Name": "UURemote"
        ]],
        74939: [[
            "AssertType": "UserIsActive",
            "AssertName": "Wake Up Display",
            "Process Name": "UURemoteServer"
        ]],
        44904: [[
            "AssertType": "NoDisplaySleepAssertion",
            "AssertName": "Electron",
            "Process Name": "Antigravity"
        ]]
    ]
    check(HardwarePowerReader.detectActiveRemoteControlClient(cfAssertionsByProcess: idleOnly as CFDictionary) == nil, "Idle UURemote, stale UserIsActive, and Antigravity must NOT trigger remote detection")

    var activeUU = idleOnly
    activeUU[74939]?.append([
        "AssertType": "PreventUserIdleDisplaySleep",
        "AssertName": "UURemote Disable Display Sleep",
        "Process Name": "UURemoteServer",
        "AssertLevel": 0
    ])
    check(HardwarePowerReader.detectActiveRemoteControlClient(cfAssertionsByProcess: activeUU as CFDictionary) == nil, "AssertLevel == 0 must be ignored as inactive")

    activeUU[74939]?.append([
        "AssertType": "PreventUserIdleDisplaySleep",
        "AssertName": "UURemote Disable Display Sleep",
        "Process Name": "UURemoteServer",
        "AssertLevel": 255
    ])
    check(HardwarePowerReader.detectActiveRemoteControlClient(cfAssertionsByProcess: activeUU as CFDictionary) == "UU 远程", "Active UURemoteServer PreventUserIdleDisplaySleep detected as UU 远程")

    let screenSharing: [NSNumber: [[String: Any]]] = [
        888: [[
            "AssertType": "PreventUserIdleDisplaySleep",
            "AssertName": "Remote Control",
            "Process Name": "screensharingd"
        ]]
    ]
    check(HardwarePowerReader.detectActiveRemoteControlClient(cfAssertionsByProcess: screenSharing as CFDictionary) == "屏幕共享", "Detects macOS Screen Sharing")
}

runTest("LocalHardwareInputFilter: filters synthetic/remote PIDs and arming-window events while firing on genuine local input") {
    var filter = LocalHardwareInputFilter(armingDelay: 0.8)
    filter.reset(startTimestamp: 100.0)

    // 1. Remote/synthetic events (sourcePID != 0) MUST NEVER trigger takeover
    check(!filter.evaluate(LocalInputEventSample(kind: .pointerButton, sourceUnixProcessID: 74939, timestamp: 102.0)), "Ignores UURemoteServer click")
    check(!filter.evaluate(LocalInputEventSample(kind: .keyPress, sourceUnixProcessID: 74939, timestamp: 102.1)), "Ignores UURemoteServer key press")
    check(!filter.evaluate(LocalInputEventSample(kind: .scroll, sourceUnixProcessID: 74939, timestamp: 102.2)), "Ignores UURemoteServer scroll")

    // 2. Post-mount arming window (< 0.8s) ignores events even if sourcePID == 0
    check(!filter.evaluate(LocalInputEventSample(kind: .scroll, sourceUnixProcessID: 0, timestamp: 100.4)), "Ignores scroll inside 0.8s arming window")
    check(!filter.evaluate(LocalInputEventSample(kind: .pointerButton, sourceUnixProcessID: 0, timestamp: 100.7)), "Ignores click before arming completes")

    // 3. Direct physical button, scroll, or keyPress triggers immediately after arming
    check(filter.evaluate(LocalInputEventSample(kind: .pointerButton, sourceUnixProcessID: 0, timestamp: 104.0)), "Local click triggers immediately")
    check(filter.evaluate(LocalInputEventSample(kind: .scroll, sourceUnixProcessID: 0, timestamp: 104.1)), "Local scroll triggers immediately")
    check(filter.evaluate(LocalInputEventSample(kind: .keyPress, sourceUnixProcessID: 0, timestamp: 104.2)), "Local key press triggers immediately")
}

runTest("Auto-on-remote virtual display: works in Normal & Caffeine (open & closed), local input takeover, 20s disconnect sleep, and crash recovery") {
    let backend = MockPowerBackend()
    let storage = JSONRoundTripLedgerStorage()
    let ctrl = SessionController(backend: backend, storage: storage)

    check(ctrl.preferences.clamshellVirtualDisplayMode == .autoOnRemote, "Defaults to .autoOnRemote")
    check(ctrl.ledger.mode == .normal, "Starts in Normal mode")
    check(!ctrl.currentUIState().shouldPollRemoteControlFast, "Zero fast polling in idle Normal mode")
    check(!ctrl.currentUIState().shouldMonitorLocalInputForRemoteTakeover, "Zero local input monitor when idle")

    // 1. Open lid in NORMAL mode + remote connects -> mounts 30Hz virtual display, suppresses built-in, enables local input monitor
    backend.activeRemoteControlClient = "UU 远程"
    ctrl.handleScreensDidWake()
    check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Open-lid Normal mode mounts virtual display on remote connect")
    check(backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Open-lid Normal mode suppresses physical screen for power & privacy")
    check(ctrl.currentUIState().shouldMonitorLocalInputForRemoteTakeover, "Arms local input takeover monitor while open-lid remote is active")
    check(ctrl.currentUIState().shouldPollRemoteControlFast, "Arms 2s fast poll while remote virtual display is active")

    // 2. Local physical keyboard/trackpad touched -> IMMEDIATELY restores physical screen & holds override until remote disconnects
    let sleepsBeforeTakeover = backend.displaySleepCount
    ctrl.handleLocalHardwareInputDetected()
    check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Local input immediately tears down virtual display")
    check(!backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Local input immediately restores physical display")
    check(backend.displaySleepCount == sleepsBeforeTakeover, "Local input takeover MUST NOT sleep physical screen")
    check(!ctrl.currentUIState().shouldMonitorLocalInputForRemoteTakeover, "Stops local input monitor after takeover")
    if case .standbyLocalInputOverride(let client) = ctrl.currentUIState().virtualDisplayStatus {
        check(client == "UU 远程", "Status reports local input override for UU 远程")
    } else {
        check(false, "Expected standbyLocalInputOverride status")
    }
    // Subsequent poll while remote is STILL connected must NOT re-black the user's physical screen!
    backend.currentUptime += 5.0
    ctrl.pollRemoteControlSession()
    check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Local override prevents re-mounting while same remote session stays connected")

    // 3. Remote disconnects after local takeover -> clears override WITHOUT sleeping user's screen
    backend.activeRemoteControlClient = nil
    backend.currentUptime += 2.0
    ctrl.pollRemoteControlSession()
    check(ctrl.currentUIState().virtualDisplayStatus == .standbyWaitingForRemote, "Override resets once remote disconnects")
    check(backend.displaySleepCount == sleepsBeforeTakeover, "Disconnect after local takeover does NOT sleep user's active screen")
    check(!ctrl.currentUIState().shouldPollRemoteControlFast, "Returns to zero fast polling in idle Normal mode")

    // 4. Switch to Caffeine mode, close lid with NO remote -> stays off, triggers displaysleepnow
    _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
    backend.snapshot.clamshellClosed = .yes
    ctrl.handleRootDomainChanged()
    check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Closed lid without remote keeps virtual display off")
    check(backend.displaySleepCount == sleepsBeforeTakeover + 1, "Closed lid without remote sends displaysleepnow")
    check(ctrl.currentUIState().virtualDisplayStatus == .standbyWaitingForRemote, "Status reports waiting for remote")

    // 5. Phone connects while closed -> mounts 60Hz virtual display & suppresses built-in (no local input monitor needed while closed)
    backend.activeRemoteControlClient = "UU 远程"
    ctrl.handleScreensDidWake()
    check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Mounts virtual display immediately on closed-lid remote connect")
    check(backend.mockVirtualDisplayDriver.activeSpec == VirtualDisplaySpec(resolution: .balanced1440x900, refreshRate: .hz60), "Uses 60Hz default")
    check(backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Suppresses physical built-in display while closed-lid virtual display is active")
    check(!ctrl.currentUIState().shouldMonitorLocalInputForRemoteTakeover, "Does not arm local input monitor while lid is closed")
    check(ctrl.ledger.builtInSuppression?.displayID == 1, "Persists builtInSuppression in ledger for crash safety")

    // 6. Remote drops briefly (10s < 20s grace) -> stays mounted without flicker; reconnect at 15s resets grace
    let destroysBeforeGrace = backend.mockVirtualDisplayDriver.destroyCount
    backend.activeRemoteControlClient = nil
    backend.currentUptime += 10.0
    ctrl.pollRemoteControlSession()
    check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Stays mounted inside 20s disconnect grace window")
    backend.activeRemoteControlClient = "UU 远程"
    backend.currentUptime += 5.0
    ctrl.pollRemoteControlSession()
    check(backend.mockVirtualDisplayDriver.destroyCount == destroysBeforeGrace, "Reconnect inside grace avoids destroy/recreate flicker")

    // 7. Remote disconnects for >= 20s -> restores built-in BEFORE destroy, clears ledger, and re-sleeps display
    let sleepsBeforeDisconnect = backend.displaySleepCount
    backend.activeRemoteControlClient = nil
    backend.currentUptime += 21.0
    ctrl.pollRemoteControlSession()
    check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Unmounts virtual display after disconnect grace")
    check(!backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Restores built-in display on disconnect")
    check(ctrl.ledger.builtInSuppression?.displayID == nil, "Clears builtInSuppression ledger after restore")
    check(backend.displaySleepCount == sleepsBeforeDisconnect + 1, "Re-issues displaysleepnow after unattended remote teardown")
    check(ctrl.currentUIState().virtualDisplayStatus == .standbyWaitingForRemote, "Returns to standbyWaitingForRemote")

    let events = backend.mockVirtualDisplayDriver.lifecycleEvents
    if let restoreIdx = events.firstIndex(where: { $0.hasPrefix("restoreBuiltIn:") }),
       let destroyIdx = events.firstIndex(where: { $0.hasPrefix("destroy:") }) {
        check(restoreIdx < destroyIdx, "Built-in display MUST be restored BEFORE virtual display is destroyed (events=\(events))")
    } else {
        check(false, "Expected restoreBuiltIn and destroy events (got \(events))")
    }

    // 8. Reconnect while closed, then OPEN LID -> treats lid-open as local takeover, restores physical screen, does NOT re-black while remote remains active
    backend.activeRemoteControlClient = "UU 远程"
    ctrl.pollRemoteControlSession()
    check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Remounts on closed-lid remote session")
    let sleepsBeforeOpen = backend.displaySleepCount
    backend.snapshot.clamshellClosed = .no
    ctrl.handleRootDomainChanged()
    check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Destroys virtual display on lid open")
    check(!backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Restores built-in display on lid open")
    check(backend.displaySleepCount == sleepsBeforeOpen, "Opening lid MUST NOT send displaysleepnow")
    if case .standbyLocalInputOverride = ctrl.currentUIState().virtualDisplayStatus {
        check(true, "Lid open enters local override so still-connected remote doesn't immediately re-black screen")
    } else {
        check(false, "Expected standbyLocalInputOverride after lid open during active remote (got \(ctrl.currentUIState().virtualDisplayStatus))")
    }

    // Closing the lid again clears local override and re-mounts virtual display immediately
    backend.snapshot.clamshellClosed = .yes
    ctrl.handleRootDomainChanged()
    check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Re-closing lid clears local override and remounts virtual display")

    // 9. handleSystemWillSleep() always restores physical display before sleeping
    ctrl.handleSystemWillSleep()
    check(backend.mockVirtualDisplayDriver.activeDisplayID == nil && !backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "handleSystemWillSleep restores physical display before sleep")

    // 10. Crash recovery: stale dimmedToZero record in persisted ledger is restored on cold launch (with tick retry)
    var crashLedger = SessionLedger()
    crashLedger.mode = .normal
    crashLedger.builtInSuppression = BuiltInDisplaySuppressionRecord(displayID: 1, kind: .dimmedToZero, previousBrightness: 0.42)
    let crashStorage = JSONRoundTripLedgerStorage()
    crashStorage.saveLedger(crashLedger)
    let crashBackend = MockPowerBackend()
    crashBackend.mockVirtualDisplayDriver.failNextRestore = true
    let recoveredCtrl = SessionController(backend: crashBackend, storage: crashStorage)
    check(crashBackend.mockVirtualDisplayDriver.restoreBuiltInCalls == [BuiltInDisplaySuppressionRecord(displayID: 1, kind: .dimmedToZero, previousBrightness: 0.42)], "Cold launch attempts dimmedToZero restore with saved brightness")
    check(recoveredCtrl.ledger.builtInSuppression != nil, "Keeps builtInSuppression in ledger when initial restore fails")
    recoveredCtrl.tick()
    check(recoveredCtrl.ledger.builtInSuppression == nil, "tick() retries and clears builtInSuppression once restore succeeds")
}

runTest("Review Fix: async teardown sleep, lid-open wake race, and post-failed disconnect sleep") {
    // 1. P0-1: lingering destroyed virtual display ID in WindowServer must NOT suppress post-disconnect displaysleepnow
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        backend.snapshot.clamshellClosed = .yes
        backend.activeRemoteControlClient = "UU 远程"
        ctrl.handleRootDomainChanged()
        guard let mountedID = backend.mockVirtualDisplayDriver.activeDisplayID else {
            check(false, "Expected mounted virtual display")
            return
        }
        // Simulate WindowServer keeping destroyedID online for a brief window after destroy()
        backend.mockVirtualDisplayDriver.lingeringDestroyedDisplayID = mountedID
        backend.activeRemoteControlClient = nil
        backend.currentUptime += 25.0
        ctrl.pollRemoteControlSession()
        check(backend.displaySleepCount == 1, "Must still send displaysleepnow even if destroyed virtual display lingers in online list")
    }

    // 2. P1-5: handleScreensDidWake() refreshes clamshellClosed and treats lid-open while remote virtual display was active as immediate local takeover
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        backend.snapshot.clamshellClosed = .yes
        backend.activeRemoteControlClient = "UU 远程"
        ctrl.handleRootDomainChanged()
        check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Mounted while closed on remote")
        // Lid physically opens before IOPMrootDomain callback arrives while remote assertion is still active
        backend.snapshot.clamshellClosed = .no
        ctrl.handleScreensDidWake()
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Lid-open screensDidWake immediately tears down virtual display and restores physical screen")
        check(!backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Built-in display restored immediately on lid-open wake")
    }

    // 3. P1-7: Remote disconnect after unexpected virtual display termination (.failed) still sleeps physical display
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        backend.snapshot.clamshellClosed = .yes
        backend.activeRemoteControlClient = "UU 远程"
        ctrl.handleRootDomainChanged()
        backend.mockVirtualDisplayDriver.simulateUnexpectedTermination()
        ctrl.handleVirtualDisplayUnexpectedTermination()
        if case .failed = ctrl.currentUIState().virtualDisplayStatus {
            check(true, "Entered failed state after unexpected termination")
        } else {
            check(false, "Expected failed status")
        }
        backend.activeRemoteControlClient = nil
        ctrl.pollRemoteControlSession()
        check(backend.displaySleepCount == 1, "Post-failed remote disconnect must re-sleep physical display")
        check(ctrl.currentUIState().virtualDisplayStatus == .standbyWaitingForRemote, "Returns to standbyWaitingForRemote")
    }
}

runTest("Review Fix: sleep reconfig bounce guard (P0-1), open-lid lock-screen guard (P0-2), refresh/poll clamshell races (P1-1), and failed lid-open override (P1-2)") {
    // 1. P0-1: willSleep must block 0.35s DisplayReconfiguration bounce, poll, and tick while sleeping
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        backend.activeRemoteControlClient = "UU 远程"
        ctrl.handleScreensDidWake()
        check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Mounted before sleep")

        ctrl.handleSystemWillSleep()
        let sleepingUI = ctrl.currentUIState()
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil && !backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Restored built-in on willSleep")
        check(!sleepingUI.shouldObserveDisplayReconfiguration && !sleepingUI.shouldPollRemoteControlFast && !sleepingUI.shouldMonitorLocalInputForRemoteTakeover, "Disables reconfig observer, fast poll, and input monitor during sleep")

        // Simulate 0.35s post-teardown CGDisplayReconfiguration callback + tick + poll arriving BEFORE kernel suspends
        ctrl.handleDisplayReconfiguration()
        ctrl.pollRemoteControlSession()
        ctrl.tick()
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil && !backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Must NEVER remount virtual display or re-disable built-in while sleeping")

        // Wake after remote disconnected during sleep (uptime unchanged!) -> stays cleanly restored with no 20s stale grace
        backend.activeRemoteControlClient = nil
        ctrl.handleSystemDidWake()
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil && !backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Wake with remote gone stays restored without stale grace")
    }

    // 2. P0-2: Open-lid Lock Screen must NOT suppress built-in display; unlock immediately engages; closed-lid Lock Screen still mounts safely
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        backend.screenLocked = true
        backend.activeRemoteControlClient = "UU 远程"
        ctrl.handleScreensDidWake()
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil && !backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Open-lid Lock Screen must NOT suppress built-in display")
        check(ctrl.currentUIState().virtualDisplayStatus == .standbyScreenLocked, "Reports standbyScreenLocked when open & locked")

        // Unlock -> immediately mounts 30Hz virtual display & suppresses built-in
        backend.screenLocked = false
        ctrl.handleScreenLockStateChanged()
        check(backend.mockVirtualDisplayDriver.activeDisplayID != nil && backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Mounts immediately once open-lid screen unlocks")

        // Closed-lid Lock Screen -> safe to mount because physical lid-open always restores via IOKit
        backend.screenLocked = true
        backend.snapshot.clamshellClosed = .yes
        ctrl.handleRootDomainChanged()
        check(backend.mockVirtualDisplayDriver.activeDisplayID != nil && backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Closed-lid Lock Screen mounts & suppresses built-in safely")
    }

    // 3. P1-1: refresh() racing ahead of handleRootDomainChanged() on lid open still triggers local takeover;
    //          pollRemoteControlSession() racing ahead of handleRootDomainChanged() on lid close still enables battery LPM
    do {
        let backend = MockPowerBackend()
        backend.snapshot.powerSource = .battery
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        backend.snapshot.clamshellClosed = .yes
        backend.activeRemoteControlClient = "UU 远程"
        ctrl.handleRootDomainChanged()
        check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Active while closed")

        // Lid opens and refresh() runs BEFORE handleRootDomainChanged()
        backend.snapshot.clamshellClosed = .no
        ctrl.refresh(includeCustomPmset: false)
        ctrl.handleRootDomainChanged()
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil && !backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "refresh() race on lid open preserves local takeover")
        if case .standbyLocalInputOverride = ctrl.currentUIState().virtualDisplayStatus {
            check(true, "Entered standbyLocalInputOverride even when refresh() raced first")
        } else {
            check(false, "Expected standbyLocalInputOverride after refresh() lid-open race")
        }

        // Now close lid on battery and let pollRemoteControlSession() run BEFORE handleRootDomainChanged()
        backend.snapshot.clamshellClosed = .yes
        ctrl.pollRemoteControlSession()
        ctrl.handleRootDomainChanged()
        check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "pollRemoteControlSession() lid-close race MUST still enable battery LPM")
        check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "pollRemoteControlSession() lid-close clears override and remounts")
    }

    // 4. P1-2 & P2-2: .failed lid-open enters local override instead of re-blacking
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        backend.snapshot.clamshellClosed = .yes
        backend.activeRemoteControlClient = "UU 远程"
        ctrl.handleRootDomainChanged()
        backend.mockVirtualDisplayDriver.simulateUnexpectedTermination()
        ctrl.handleVirtualDisplayUnexpectedTermination()

        // Open lid while remote is STILL connected after .failed -> must enter local override, NOT remount
        backend.snapshot.clamshellClosed = .no
        ctrl.handleRootDomainChanged()
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Lid open after .failed with active remote must NOT remount and black screen")
        if case .standbyLocalInputOverride = ctrl.currentUIState().virtualDisplayStatus {
            check(true, "Lid open after .failed enters local override")
        } else {
            check(false, "Expected standbyLocalInputOverride after .failed lid open")
        }

        // Switching to alwaysOnClosed and stopping to Normal reports standbyNormalMode
        ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
        _ = ctrl.stopToNormal(allowInteractivePrompt: false)
        check(ctrl.currentUIState().virtualDisplayStatus == .standbyNormalMode, "alwaysOnClosed stopToNormal sets standbyNormalMode")
    }
}

// MARK: - Perf Optimization & Bugfix Regression Tests

final class CountingBatteryTelemetryReader: BatteryTelemetryReading {
    var readCount = 0
    var snapshot: BatteryEnergySnapshot? = BatteryEnergySnapshot(
        percent: 80,
        rawCurrentCapacityMah: 4800,
        rawMaxCapacityMah: 6000,
        voltageMv: 12000,
        instantAmperageMa: -800,
        externalConnected: false,
        isCharging: false,
        fullyCharged: false,
        bmsTimeToEmptyMinutes: 300,
        bmsTimeToFullMinutes: nil
    )
    func readBatterySnapshot() -> BatteryEnergySnapshot? {
        readCount += 1
        return snapshot
    }
}

runTest("Perf/P0-1: LiveProcessSnapshotReader proc_listallpids full PID scan & name cache consistency") {
    let reader = LiveProcessSnapshotReader()
    let myPID = getpid()
    let snap1 = reader.captureSnapshot(monotonicTime: 100.0)
    check(snap1.entries[myPID] != nil, "LiveProcessSnapshotReader must include current test process (pid=\(myPID))")
    check(!snap1.entries[myPID]!.name.isEmpty, "Current process has non-empty proc_name")
    check(!snap1.entries[myPID]!.path.isEmpty, "Current process has non-empty proc_pidpath")

    // Verify proc_listallpids is no longer truncated at count/4 (~200-265)
    let rawCount = proc_listallpids(nil, 0)
    check(rawCount > 0, "proc_listallpids(nil, 0) returns live PID count")

    // Second snapshot exercises (pid, startTime) metadata cache hit path and preserves metadata cleanly
    let snap2 = reader.captureSnapshot(monotonicTime: 101.0)
    check(snap2.entries[myPID]?.name == snap1.entries[myPID]?.name, "Cached proc_name matches initial capture")
    check(snap2.entries[myPID]?.path == snap1.entries[myPID]?.path, "Cached proc_pidpath matches initial capture")

    // LiveWPSProcessBackend also uses full PID count without crashing or truncating
    let wpsBackend = LiveWPSProcessBackend()
    let nonMatching = wpsBackend.listOwnedProcessesMatching(prefixes: ["/NonExistentPrefixForUnitTest/"])
    check(nonMatching.isEmpty, "LiveWPSProcessBackend returns empty for non-matching prefix")
}

runTest("Perf/DisplayFloor: PowerMonitor silent hidden-bar sampling (zero main wakeups) & builtInDisplayOff 0.15W floor") {
    // 1. builtInDisplayOff noise floor vs preserved backlight reading
    let offQuiescent = PowerSample.compose(
        monotonicTime: 10.0,
        raw: RawPowerSample(
            totalWatts: 10.0,
            displayWatts: 0.08,
            socWatts: 6.0,
            adapterWatts: nil,
            source: .smc(totalKey: "PSTR", displayKey: "PBLR", socKey: "PHPC"),
            builtInDisplayOff: true
        )
    )
    check(offQuiescent.displayWatts == 0.0, "builtInDisplayOff && PBLR 0.08W (< 0.15W) clamps cleanly to 0.0W")
    check(abs((offQuiescent.otherWatts ?? 0) - 10.0) < 0.001, "Total power conservation holds when off-state display clamped to 0.0W")

    let offStuckBacklight = PowerSample.compose(
        monotonicTime: 11.0,
        raw: RawPowerSample(
            totalWatts: 10.0,
            displayWatts: 0.15,
            socWatts: 6.0,
            adapterWatts: nil,
            source: .smc(totalKey: "PSTR", displayKey: "PBLR", socKey: "PHPC"),
            builtInDisplayOff: true
        )
    )
    check(abs((offStuckBacklight.displayWatts ?? 0) - 0.15) < 0.0001, "builtInDisplayOff && PBLR >= 0.15W is preserved (detects stuck backlight)")

    let onLowDim = PowerSample.compose(
        monotonicTime: 12.0,
        raw: RawPowerSample(
            totalWatts: 10.0,
            displayWatts: 0.08,
            socWatts: 6.0,
            adapterWatts: nil,
            source: .smc(totalKey: "PSTR", displayKey: "PBLR", socKey: "PHPC"),
            builtInDisplayOff: false
        )
    )
    check(abs((onLowDim.displayWatts ?? 0) - 0.08) < 0.0001, "Online built-in display keeps existing 0.03W floor (0.08W preserved)")

    // 2. Silent hidden-bar sampling: menu closed + barMetric == .hidden -> 0 main-thread emissions & 0 battery reads
    var now: TimeInterval = 500.0
    let telemetry = MockPowerTelemetryReader()
    let battery = CountingBatteryTelemetryReader()
    let procReader = MockProcessSnapshotReader()
    let hiddenPrefs = PowerMonitorPreferences(isEnabled: true, barMetric: .hidden, refreshIntervalSeconds: 2)
    let store = InMemoryPowerMonitorStore(initial: hiddenPrefs)

    let ctrl = PowerMonitorController(
        reader: telemetry,
        batteryReader: battery,
        processReader: procReader,
        store: store,
        monotonicNow: { now },
        scheduleTimers: false,
        deliverOnCommonMainRunLoop: false
    )
    var emitCount = 0
    ctrl.onStateChanged = { _ in emitCount += 1 }

    for _ in 0..<5 {
        now += 2.0
        ctrl.performSynchronouslyForTesting { $0.tickForTesting() }
    }
    check(emitCount == 0, "Hidden bar + menu closed must NOT trigger onStateChanged/main-thread wakeups (got \(emitCount))")
    check(battery.readCount == 0, "Hidden bar + menu closed must skip AppleSmartBattery reads (got \(battery.readCount))")
    var silentWindowCount = 0
    ctrl.performSynchronouslyForTesting { silentWindowCount = $0.windowSampleCountSyncForTesting() }
    check(ctrl.state.latest != nil && ctrl.state.history.isEmpty && silentWindowCount == 5, "Silent collection keeps rolling window updated while skipping closed-menu history copy")

    // Opening menu immediately reads battery, computes averages, and emits full UI state with materialized history
    now += 2.0
    ctrl.performSynchronouslyForTesting { $0.setMenuOpenSyncForTesting(true) }
    check(emitCount == 1, "Opening menu immediately emits fresh UI state")
    check(battery.readCount == 1, "Opening menu refreshes battery snapshot immediately")
    check(ctrl.state.avg1m != nil && ctrl.state.batteryEstimate != nil && ctrl.state.history.count == 6, "Menu open computes avg1m, batteryEstimate, and full history")

    // Closing menu with barMetric == .realtime and display asleep is ALSO silent
    ctrl.performSynchronouslyForTesting { $0.setMenuOpenSyncForTesting(false) }
    ctrl.setBarMetric(.realtime)
    ctrl.performSynchronouslyForTesting { $0.setDisplayAsleepSyncForTesting(true) }
    let emitsBeforeSleepTicks = emitCount
    let battBeforeSleepTicks = battery.readCount
    now += 10.0
    ctrl.performSynchronouslyForTesting { $0.tickForTesting() }
    now += 10.0
    ctrl.performSynchronouslyForTesting { $0.tickForTesting() }
    check(emitCount == emitsBeforeSleepTicks, "Asleep display + menu closed suppresses main-thread wakeups even when barMetric != .hidden")
    check(battery.readCount == battBeforeSleepTicks, "Asleep display + menu closed skips battery reads")
}

runTest("Perf/P0-2/P0-3: LocalHardwareInputFilter click/scroll/key triggers, LiveLocalHardwareInputMonitor rearm & Accessibility hint") {
    var filter = LocalHardwareInputFilter(armingDelay: 0.8)
    filter.reset(startTimestamp: 200.0)

    // Inside arming window -> all ignored
    check(!filter.evaluate(LocalInputEventSample(kind: .pointerButton, sourceUnixProcessID: 0, timestamp: 200.5)), "Click inside arming window ignored")
    check(!filter.evaluate(LocalInputEventSample(kind: .scroll, sourceUnixProcessID: 0, timestamp: 200.6)), "Scroll inside arming window ignored")
    check(!filter.evaluate(LocalInputEventSample(kind: .keyPress, sourceUnixProcessID: 0, timestamp: 200.7)), "Key/modifier inside arming window ignored")

    // After arming window -> remote PID ignored, local hardware triggers immediately
    check(!filter.evaluate(LocalInputEventSample(kind: .scroll, sourceUnixProcessID: 4321, timestamp: 201.0)), "Remote scroll ignored")
    check(filter.evaluate(LocalInputEventSample(kind: .pointerButton, sourceUnixProcessID: 0, timestamp: 201.0)), "Local click triggers takeover")
    check(filter.evaluate(LocalInputEventSample(kind: .scroll, sourceUnixProcessID: 0, timestamp: 201.1)), "Local scroll triggers takeover")
    check(filter.evaluate(LocalInputEventSample(kind: .keyPress, sourceUnixProcessID: 0, timestamp: 201.2)), "Local key/modifier triggers takeover")

    // Non-self-stop LiveLocalHardwareInputMonitor lifecycle (start -> rearm -> stop) on main thread
    let monitor = LiveLocalHardwareInputMonitor()
    monitor.start {}
    monitor.rearmArmingWindow()
    monitor.stop()
    monitor.rearmArmingWindow() // safe no-op when stopped
    check(true, "LiveLocalHardwareInputMonitor start/rearm/stop lifecycle completes cleanly")

    // Accessibility transparency hint in VirtualDisplayRuntimeStatus.menuStatusText
    let activeStatus = VirtualDisplayRuntimeStatus.active(displayID: 9001, spec: VirtualDisplaySpec(), builtInOff: true, remoteClient: "UU 远程")
    let withHint = activeStatus.menuStatusText(openLidTakeoverActive: true, keyboardTakeoverRequiresAccessibility: true)
    let withoutHint = activeStatus.menuStatusText(openLidTakeoverActive: true, keyboardTakeoverRequiresAccessibility: false)
    let closedHint = activeStatus.menuStatusText(openLidTakeoverActive: false, keyboardTakeoverRequiresAccessibility: true)
    check(withHint.contains("点击/滚轮可本地接管，按键接管需辅助功能权限"), "Shows Accessibility hint when open-lid takeover active and AX not trusted")
    check(!withoutHint.contains("辅助功能权限"), "Omits Accessibility hint when AX is trusted")
    check(!closedHint.contains("辅助功能权限"), "Omits Accessibility hint when lid is closed (openLidTakeoverActive == false)")

    // Zero-bridge CFDictionary remote control detector parity check
    let cfActive: CFDictionary = [
        NSNumber(value: 74939): [
            [
                "AssertType": "PreventUserIdleDisplaySleep",
                "AssertName": "UURemote Disable Display Sleep",
                "Process Name": "UURemoteServer",
                "AssertLevel": 255
            ]
        ]
    ] as NSDictionary
    check(HardwarePowerReader.detectActiveRemoteControlClient(cfAssertionsByProcess: cfActive) == "UU 远程", "Zero-bridge CFDictionary detector identifies active UURemoteServer")

    let cfInactive: CFDictionary = [
        NSNumber(value: 74939): [
            [
                "AssertType": "PreventUserIdleDisplaySleep",
                "AssertName": "UURemote Disable Display Sleep",
                "Process Name": "UURemoteServer",
                "AssertLevel": 0
            ]
        ],
        NSNumber(value: 74894): [
            [
                "AssertType": "PreventUserIdleSystemSleep",
                "AssertName": "UURemote Disable Idle System Sleep",
                "Process Name": "UURemote"
            ]
        ]
    ] as NSDictionary
    check(HardwarePowerReader.detectActiveRemoteControlClient(cfAssertionsByProcess: cfInactive) == nil, "Zero-bridge CFDictionary detector ignores AssertLevel == 0 and idle UURemote")
}

runTest("P1-1: conflictNotice cleared on stopToNormal & cold launch and ranked below safety alerts") {
    // 1. Cold launch clears stale interception conflictNotice
    do {
        var ledger = SessionLedger()
        ledger.mode = .caffeine
        ledger.sleepDisabled = ManagedResourceRecord(ownedByApp: true, originalValue: false, lastVerifiedValue: true, pendingRestore: false)
        ledger.conflictNotice = "已拦截外部程序（如 UU 远程）重置休眠，继续保持咖啡因模式。"
        let storage = InMemoryLedgerStorage()
        storage.ledger = ledger
        let backend = MockPowerBackend()
        backend.snapshot.sleepDisabled = .yes
        let ctrl = SessionController(backend: backend, storage: storage)
        check(ctrl.ledger.conflictNotice == nil, "Cold launch clears stale interception conflictNotice")
    }

    // 2. stopToNormal clears conflictNotice
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        backend.snapshot.sleepDisabled = .no
        ctrl.refresh(includeCustomPmset: false) // triggers heal -> sets conflictNotice
        check(ctrl.ledger.conflictNotice != nil, "Heal records conflictNotice")

        _ = ctrl.stopToNormal(allowInteractivePrompt: false)
        check(ctrl.ledger.conflictNotice == nil, "stopToNormal clears conflictNotice")
    }

    // 3. Banner priority: sleepDisabledPendingClear & externalSleepDisabled outrank conflictNotice
    do {
        var ledger = SessionLedger()
        ledger.mode = .normal
        ledger.sleepDisabled = ManagedResourceRecord(ownedByApp: true, originalValue: false, lastVerifiedValue: true, pendingRestore: true)
        ledger.conflictNotice = "自定义低优先级冲突提示"
        let storage = InMemoryLedgerStorage()
        storage.ledger = ledger
        let backend = MockPowerBackend()
        backend.snapshot.sleepDisabled = .yes
        backend.failingCommands[.disableSleepOff] = .commandFailed(command: "pmset", exitCode: 1, detail: "busy")
        let ctrl = SessionController(backend: backend, storage: storage)
        let ui = ctrl.currentUIState()
        check(ui.sleepDisabledPendingClear, "sleepDisabledPendingClear is true")
        check(ui.bannerText?.contains("合盖禁睡尚未清除") == true, "sleepDisabledPendingClear MUST outrank conflictNotice (got \(ui.bannerText ?? "nil"))")
    }

    do {
        var ledger = SessionLedger()
        ledger.mode = .normal
        ledger.conflictNotice = "自定义低优先级冲突提示"
        let storage = InMemoryLedgerStorage()
        storage.ledger = ledger
        let backend = MockPowerBackend()
        backend.snapshot.sleepDisabled = .yes // externalSleepDisabled in Normal mode
        let ctrl = SessionController(backend: backend, storage: storage)
        let ui = ctrl.currentUIState()
        check(ui.externalSleepDisabledDetected, "externalSleepDisabledDetected is true")
        check(ui.bannerText?.contains("检测到外部程序开启了合盖不休眠") == true, "externalSleepDisabled MUST outrank conflictNotice (got \(ui.bannerText ?? "nil"))")
    }
}

runTest("P1-2: Closed-lid battery LPM converges across handleScreensDidWake race, tick(), and reconcileOnLaunch()") {
    // 1. handleScreensDidWake() racing ahead of handleRootDomainChanged() on lid close MUST NOT swallow closed-lid battery LPM
    do {
        let backend = MockPowerBackend()
        backend.snapshot.powerSource = .battery
        backend.snapshot.clamshellClosed = .no
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        check(backend.snapshot.customConfig?.batteryLowPowerMode == false, "Open lid on battery starts without LPM")

        backend.snapshot.clamshellClosed = .yes
        ctrl.handleScreensDidWake() // triggerClosedLidActions: false
        ctrl.handleRootDomainChanged() // must still observe .no -> .yes edge!
        check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "Battery LPM enabled even when handleScreensDidWake raced ahead of handleRootDomainChanged")
        check(ctrl.ledger.batteryLowPower.ownedByApp, "Battery LPM tracked as app-owned")
    }

    // 2. tick() converges closed-lid battery LPM even if handleRootDomainChanged() was completely missed
    do {
        let backend = MockPowerBackend()
        backend.snapshot.powerSource = .battery
        backend.snapshot.clamshellClosed = .no
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)

        backend.snapshot.clamshellClosed = .yes
        ctrl.tick()
        check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "tick() converges closed-lid battery LPM when root-domain event missed")
        check(ctrl.ledger.batteryLowPower.ownedByApp, "tick() marks battery LPM app-owned")
    }

    // 3. reconcileOnLaunch() converges closed-lid battery LPM on cold launch
    do {
        var ledger = SessionLedger()
        ledger.mode = .caffeine
        ledger.sleepDisabled = ManagedResourceRecord(ownedByApp: true, originalValue: false, lastVerifiedValue: true, pendingRestore: false)
        let storage = InMemoryLedgerStorage()
        storage.ledger = ledger
        let backend = MockPowerBackend()
        backend.snapshot.sleepDisabled = .yes
        backend.snapshot.powerSource = .battery
        backend.snapshot.clamshellClosed = .yes
        let ctrl = SessionController(backend: backend, storage: storage)
        check(backend.snapshot.customConfig?.batteryLowPowerMode == true, "reconcileOnLaunch() converges closed-lid battery LPM")
        check(ctrl.ledger.batteryLowPower.ownedByApp, "reconcileOnLaunch() marks battery LPM app-owned")
    }
}

runTest("P2-7: Open-lid Lock Screen local unlock enters localInputOverrideActive instead of blacking out; remote unlock still mounts") {
    // 1. Local Touch ID / password unlock (secondsSinceLastHIDInput < 3.0) -> stays bright in localInputOverrideActive
    do {
        let backend = MockPowerBackend()
        backend.snapshot.clamshellClosed = .no
        backend.screenLocked = true
        backend.activeRemoteControlClient = "UU 远程"
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())

        ctrl.handleScreensDidWake()
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Open-lid locked screen does not suppress built-in")
        check(ctrl.currentUIState().virtualDisplayStatus == .standbyScreenLocked, "Reports standbyScreenLocked while locked")

        backend.screenLocked = false
        backend.mockSecondsSinceLastHIDInput = 0.4
        ctrl.handleScreenLockStateChanged()
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil, "Local Touch ID/keyboard unlock must NOT mount virtual display or black out screen")
        check(!backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Built-in screen remains un-suppressed after local unlock")
        if case .standbyLocalInputOverride(let client) = ctrl.currentUIState().virtualDisplayStatus {
            check(client == "UU 远程", "Enters standbyLocalInputOverride for active remote client on local unlock")
        } else {
            check(false, "Expected standbyLocalInputOverride after local unlock (got \(ctrl.currentUIState().virtualDisplayStatus))")
        }
    }

    // 2. Remote unlock (no recent local HID input, >= 3.0s) -> mounts virtual display & suppresses physical screen
    do {
        let backend = MockPowerBackend()
        backend.snapshot.clamshellClosed = .no
        backend.screenLocked = true
        backend.activeRemoteControlClient = "UU 远程"
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())

        ctrl.handleScreensDidWake()
        check(ctrl.currentUIState().virtualDisplayStatus == .standbyScreenLocked, "Starts in standbyScreenLocked")

        backend.screenLocked = false
        backend.mockSecondsSinceLastHIDInput = 12.0
        ctrl.handleScreenLockStateChanged()
        check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Remote unlock with idle local HID mounts virtual display")
        check(backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Remote unlock suppresses physical screen")
    }
}

runTest("Post-disconnect delayed display sleep confirmation fires when idle, cancels on reconnect or lid open, and early destroy clears ledger safely") {
    // 1. Fires once when still idle after 0.45s
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        var scheduledDelays: [TimeInterval] = []
        ctrl.onScheduleDelayedDisplaySleepConfirm = { scheduledDelays.append($0) }

        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        backend.snapshot.clamshellClosed = .yes
        backend.activeRemoteControlClient = "UU 远程"
        ctrl.handleRootDomainChanged()
        check(backend.mockVirtualDisplayDriver.activeDisplayID != nil, "Mounted on closed-lid remote")

        let sleepsBefore = backend.displaySleepCount
        backend.activeRemoteControlClient = nil
        backend.currentUptime += 21.0
        ctrl.pollRemoteControlSession()
        check(backend.displaySleepCount == sleepsBefore + 1, "Immediate displaysleepnow fired on disconnect")
        check(scheduledDelays == [0.45], "Schedules 0.45s delayed sleep confirmation")

        ctrl.confirmPostDisconnectDisplaySleepIfNeeded()
        check(backend.displaySleepCount == sleepsBefore + 2, "Delayed confirmation sends follow-up displaysleepnow while idle")
        ctrl.confirmPostDisconnectDisplaySleepIfNeeded()
        check(backend.displaySleepCount == sleepsBefore + 2, "Delayed confirmation is strictly one-shot")
    }

    // 2. Cancels if remote reconnects before 0.45s fires
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        backend.snapshot.clamshellClosed = .yes
        backend.activeRemoteControlClient = "UU 远程"
        ctrl.handleRootDomainChanged()

        backend.activeRemoteControlClient = nil
        backend.currentUptime += 21.0
        ctrl.pollRemoteControlSession()
        let sleepsAfterTeardown = backend.displaySleepCount

        backend.activeRemoteControlClient = "UU 远程"
        ctrl.pollRemoteControlSession()
        ctrl.confirmPostDisconnectDisplaySleepIfNeeded()
        check(backend.displaySleepCount == sleepsAfterTeardown, "Delayed sleep confirmation cancelled when remote reconnects")
    }

    // 3. Cancels if lid opens before 0.45s fires (even before handleRootDomainChanged runs)
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        backend.snapshot.clamshellClosed = .yes
        backend.activeRemoteControlClient = "UU 远程"
        ctrl.handleRootDomainChanged()

        backend.activeRemoteControlClient = nil
        backend.currentUptime += 21.0
        ctrl.pollRemoteControlSession()
        let sleepsAfterTeardown = backend.displaySleepCount

        backend.snapshot.clamshellClosed = .no
        ctrl.confirmPostDisconnectDisplaySleepIfNeeded()
        check(backend.displaySleepCount == sleepsAfterTeardown, "Delayed sleep confirmation cancelled when lid opens")
    }

    // 4. Early non-blocking driver.destroy() before handleSystemWillSleep() clears ledger.builtInSuppression cleanly
    do {
        let backend = MockPowerBackend()
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        backend.activeRemoteControlClient = "UU 远程"
        ctrl.handleScreensDidWake()
        check(ctrl.ledger.builtInSuppression != nil && ctrl.currentUIState().virtualDisplayStatus.isActive, "Active with persisted builtInSuppression")

        // Simulate AppDelegate willSleepNotification calling driver.destroy() directly before engineQueue runs handleSystemWillSleep()
        _ = backend.virtualDisplayDriver.destroy()
        check(backend.mockVirtualDisplayDriver.activeDisplayID == nil && !backend.mockVirtualDisplayDriver.isBuiltInDisplaySuppressed, "Early destroy restored physical display")
        ctrl.handleSystemWillSleep()
        check(ctrl.ledger.builtInSuppression == nil, "handleSystemWillSleep clears ledger.builtInSuppression after early non-blocking destroy")
    }
}

runTest("P1-3: AppUninstallerExecutor quits running root-owned admin-only .app BEFORE calling removeAdminItems") {
    let env = UninstallerEnvironment(
        homeDirectory: URL(fileURLWithPath: "/Users/testuser"),
        systemLibraryDirectory: URL(fileURLWithPath: "/Library"),
        applicationDirectories: [URL(fileURLWithPath: "/Applications")],
        selfBundleIdentifier: "com.local.lidawake",
        selfBundlePath: "/Applications/LidAwake.app"
    )
    let rootApp = InstalledAppInfo(
        url: URL(fileURLWithPath: "/Applications/RootOnlyTool.app"),
        displayName: "RootOnlyTool",
        bundleName: "RootOnlyTool",
        executableName: "RootOnlyTool",
        bundleIdentifier: "com.acme.rootonly",
        version: "1.0",
        appGroupIdentifiers: [],
        isSystemProtected: false
    )
    let rootAppItem = UninstallerItem(
        id: "/Applications/RootOnlyTool.app",
        url: rootApp.url,
        category: .appBundle,
        sizeBytes: 2048,
        requiresAdmin: true,
        matchReason: "应用程序本体",
        defaultSelected: true,
        isSymlink: false
    )

    // 1. Running root-owned .app refuses to quit -> throws .appStillRunning BEFORE removeAdminItems
    let mockRefuse = MockUninstallerSystemActions()
    mockRefuse.mockRunningPIDs = [5151]
    mockRefuse.terminateSucceeds = false
    let execRefuse = AppUninstallerExecutor(env: env, systemActions: mockRefuse)
    var caught = false
    do {
        _ = try execRefuse.execute(app: rootApp, selectedItems: [rootAppItem])
    } catch UninstallerError.appStillRunning {
        caught = true
    } catch {}
    check(caught, "Throws .appStillRunning when admin-only running .app refuses to quit")
    check(mockRefuse.terminatedApps == ["RootOnlyTool"], "Attempted graceful quit for admin-only .app")
    check(mockRefuse.adminRemovedPaths.isEmpty, "MUST NOT call removeAdminItems when running app refuses to quit")

    // 2. Running root-owned .app quits cleanly -> terminates app first, then removes admin item
    let mockOk = MockUninstallerSystemActions()
    mockOk.mockRunningPIDs = [5152]
    mockOk.terminateSucceeds = true
    let execOk = AppUninstallerExecutor(env: env, systemActions: mockOk)
    let report = try! execOk.execute(app: rootApp, selectedItems: [rootAppItem])
    check(mockOk.terminatedApps == ["RootOnlyTool"], "Quits running admin-only .app before removal")
    check(mockOk.adminRemovedPaths == ["/Applications/RootOnlyTool.app"], "Removes root-owned .app after clean quit")
    check(report.failedItems.isEmpty, "Zero failed items on clean admin-only uninstall")
}

runTest("P2-10: IdleAppReaper 0-victim cleanup does not increment cleanedCount or set lastCleanedAt") {
    let now = Date(timeIntervalSince1970: 1_800_500_000)
    let backend = MockWPSProcessBackend()
    backend.mainRunning = false
    backend.mainActive = false
    backend.processes = [] // zero matching WPS processes

    let ctrl = WPSAutoCleanerController(
        backend: backend,
        store: InMemoryWPSCleanerStore(),
        nowDate: { now },
        scheduleTimers: false,
        deliverOnMainQueue: false
    )
    ctrl.performSyncForTesting { $0.reconcileInitialStateSyncForTesting() }

    // Manual Cmd+Q cleanup with 0 residual victims -> cleanedCount MUST remain 0
    ctrl.performSyncForTesting {
        $0.handleTerminatedSyncForTesting(WPSProcessMatcher.bundleIdentifier)
        $0.runPendingStepForTesting()
    }
    check(ctrl.state.cleanedCount == 0, "0-victim cleanup must NOT increment cleanedCount (got \(ctrl.state.cleanedCount))")
    check(ctrl.state.lastCleanedAt == nil, "0-victim cleanup must NOT set lastCleanedAt")
}

// MARK: - Deep Optimization Regression Tests

runTest("DeepOpt-1: InputSourceGuard lock pause, zero-XPC poll ticks, no-pending silence, 5s backoff, and unlock restore") {
    // 1. Live timer test: lock/session-resign stops polling immediately; unlock restores IME cleanly
    do {
        let backend = MockInputSourceGuardBackend()
        backend.current = MockInputSourceGuardBackend.wetype
        backend.secureInputEnabled = false
        backend.secureOwner = (pid: 4242, name: "loginwindow")
        let store = InMemoryInputSourceGuardStore(enabled: true)
        let ctrl = InputSourceGuardController(backend: backend, store: store, scheduleTimers: true)
        ctrl.start()
        defer { ctrl.stop() }

        check(!ctrl.isPollingActiveForTesting && ctrl.currentPollIntervalForTesting == nil, "Idle on WeType does not poll")
        check(backend.secureInputOwnerCallCount == 0, "Idle startup performs 0 secureInputOwner lookups")

        // Enter password box -> Secure Input edge fetches owner ONCE and starts 0.25s poll
        backend.secureInputEnabled = true
        backend.current = MockInputSourceGuardBackend.abc
        ctrl.handleInputSourceChanged()
        check(ctrl.isPollingActiveForTesting && ctrl.currentPollIntervalForTesting == InputSourceGuardController.pollInterval, "Password box starts 0.25s poll")
        let ownersAfterEdge = backend.secureInputOwnerCallCount
        check(ownersAfterEdge == 1, "Secure Input false->true edge queries secureInputOwner() exactly once (got \(ownersAfterEdge))")

        // Repeated background poll ticks perform 0 secureInputOwner() lookups
        backend.nowUptime += 1.0
        ctrl.handlePollTick()
        backend.nowUptime += 1.0
        ctrl.handlePollTick()
        check(backend.secureInputOwnerCallCount == ownersAfterEdge, "Background poll ticks must make 0 secureInputOwner() calls (got \(backend.secureInputOwnerCallCount - ownersAfterEdge))")
        check(ctrl.currentPollIntervalForTesting == InputSourceGuardController.pollInterval, "Stays at 0.25s before 5s backoff delay")

        // > 5s sustained Secure Input backs off to 1.5s
        backend.nowUptime += InputSourceGuardController.sustainedSecureInputBackoffDelay
        ctrl.handlePollTick()
        check(ctrl.isPollingActiveForTesting && ctrl.currentPollIntervalForTesting == InputSourceGuardController.sustainedPollInterval, "Sustained >5s Secure Input backs off to 1.5s (got \(String(describing: ctrl.currentPollIntervalForTesting)))")
        check(backend.secureInputOwnerCallCount == ownersAfterEdge, "Backoff poll tick still makes 0 secureInputOwner() calls")

        // Explicit menu refresh() DOES query secureInputOwner()
        ctrl.refresh()
        check(backend.secureInputOwnerCallCount == ownersAfterEdge + 1, "Explicit refresh() updates secureInputOwner() on demand")

        // Lock screen / session resign stops polling IMMEDIATELY even while Secure Input is active
        ctrl.handleSessionWillResign()
        check(!ctrl.isPollingActiveForTesting && ctrl.currentPollIntervalForTesting == nil, "Lock/session-resign stops polling immediately")

        // Poll tick or input change while locked must NOT restart polling
        backend.nowUptime += 10.0
        ctrl.handlePollTick()
        ctrl.handleInputSourceChanged()
        check(!ctrl.isPollingActiveForTesting && ctrl.currentPollIntervalForTesting == nil, "Polling remains stopped while session is inactive/locked")

        // Unlock with Secure Input released -> restores WeType cleanly without restarting poll
        backend.secureInputEnabled = false
        backend.current = MockInputSourceGuardBackend.abc
        ctrl.handleSessionDidBecomeActive()
        check(backend.current == MockInputSourceGuardBackend.wetype, "Unlock restores WeType cleanly")
        check(!ctrl.isPollingActiveForTesting && ctrl.currentPollIntervalForTesting == nil, "No polling after clean unlock restore")
    }

    // 2. Unlocked with no pendingRestoreSource & no probeDeadline must NOT poll even when Secure Input is active
    do {
        let backend = MockInputSourceGuardBackend()
        backend.current = MockInputSourceGuardBackend.abc
        backend.secureInputEnabled = false
        let store = InMemoryInputSourceGuardStore(enabled: true)
        let ctrl = InputSourceGuardController(backend: backend, store: store, scheduleTimers: true)
        ctrl.start()
        defer { ctrl.stop() }

        backend.secureInputEnabled = true
        ctrl.handleWorkspaceContextChanged()
        check(ctrl.state.secureInputActive, "Detects Secure Input active")
        check(ctrl.state.pendingRestoreSource == nil, "No pending restore when user started on ABC")
        check(!ctrl.isPollingActiveForTesting && ctrl.currentPollIntervalForTesting == nil, "Does NOT poll when unlocked with no pendingRestoreSource and no probeDeadline")
    }

    // 3. Unlock while lock-screen Secure Input briefly lingers -> polls until released, then restores WeType
    do {
        let backend = MockInputSourceGuardBackend()
        backend.current = MockInputSourceGuardBackend.wetype
        let store = InMemoryInputSourceGuardStore(enabled: true)
        let ctrl = InputSourceGuardController(backend: backend, store: store, scheduleTimers: false)
        ctrl.start()

        ctrl.handleSessionWillResign()
        check(ctrl.currentPollIntervalForTesting == nil, "Stopped polling on lock")

        backend.secureInputEnabled = true
        backend.current = MockInputSourceGuardBackend.abc
        ctrl.handleSessionDidBecomeActive()
        check(ctrl.currentPollIntervalForTesting == InputSourceGuardController.pollInterval, "Resumes 0.25s polling when Secure Input lingers past unlock")

        backend.nowUptime += 0.25
        backend.secureInputEnabled = false
        ctrl.handlePollTick()
        check(backend.current == MockInputSourceGuardBackend.wetype, "Restores WeType once post-unlock Secure Input releases")
        check(ctrl.currentPollIntervalForTesting == nil, "Stops polling after restore completes")
    }
}

runTest("DeepOpt-2: PowerMonitor ring-buffer wraparound, silent 5s backoff, battery-read gating, history laziness, and clearCache") {
    // 1. PowerRollingWindow circular ring buffer wraparound, pruning, growth, and average math
    do {
        var win = PowerRollingWindow()
        let src = PowerSampleSource.smc(totalKey: "PSTR", displayKey: "PBLR", socKey: "PHPC")

        // Phase A: push 50 samples (t = 0..245, step 5s) -> fits in initial cap=64 without growing
        for i in 0..<50 {
            let t = TimeInterval(i * 5)
            win.append(PowerSample.compose(
                monotonicTime: t,
                raw: RawPowerSample(totalWatts: 10.0, displayWatts: 2.0, socWatts: 5.0, adapterWatts: nil, source: src)
            ))
        }
        check(win.count == 50, "Phase A count == 50 (got \(win.count))")

        // Phase B: push 40 more samples (t = 250..445, step 5s) -> triggers head advance & ring wraparound across cap=64!
        // At t=445, cutoff = 145 -> samples in [145, 445] = 61 samples (still <= 64, wraps around index 0)
        for i in 50..<90 {
            let t = TimeInterval(i * 5)
            win.append(PowerSample.compose(
                monotonicTime: t,
                raw: RawPowerSample(totalWatts: 20.0, displayWatts: 4.0, socWatts: 10.0, adapterWatts: nil, source: src)
            ))
        }
        check(win.count == 61, "Wrapped ring buffer retains exact 300s span (61 samples, got \(win.count))")
        let wrappedSamples = win.samples
        check(wrappedSamples.count == 61 && wrappedSamples.first?.monotonicTime == 145 && wrappedSamples.last?.monotonicTime == 445, "Wrapped samples materialize in strict chronological order")
        for idx in 1..<wrappedSamples.count {
            if wrappedSamples[idx].monotonicTime <= wrappedSamples[idx - 1].monotonicTime {
                check(false, "Wrapped ring buffer out-of-order at index \(idx)")
                break
            }
        }
        let avg1mWrapped = win.average(windowSeconds: 60, now: 445, assumedSampleInterval: 5)
        check(avg1mWrapped != nil && abs(avg1mWrapped!.totalWatts - 20.0) < 0.01 && abs((avg1mWrapped!.displayWatts ?? 0) - 4.0) < 0.01, "1m average accurate after ring wraparound")

        // Phase C: switch to 1s sampling from t=446..545 (100 samples) -> exceeds cap=64 while head > 0, forcing ring growth 64->128->256!
        for j in 1...100 {
            let t = 445.0 + TimeInterval(j)
            win.append(PowerSample.compose(
                monotonicTime: t,
                raw: RawPowerSample(totalWatts: 12.0, displayWatts: 3.0, socWatts: 6.0, adapterWatts: nil, source: src)
            ))
        }
        let grownSamples = win.samples
        check(grownSamples.count == win.count && grownSamples.count > 100, "Ring grew cleanly past 64 while wrapped (count=\(win.count))")
        check(grownSamples.first!.monotonicTime >= 245.0 && grownSamples.last!.monotonicTime == 545.0, "Grown ring preserves exact chronological bounds")
        let avg1mGrown = win.average(windowSeconds: 60, now: 545.0, assumedSampleInterval: 1.0)
        check(avg1mGrown != nil && abs(avg1mGrown!.totalWatts - 12.0) < 0.01 && abs((avg1mGrown!.displayWatts ?? 0) - 3.0) < 0.01, "1m average accurate after wrapped ring growth")
    }

    // 2. Silent mode (hidden / display asleep / screen locked): 5s interval, 0 battery reads, empty history closed / full open, clearCache hooks
    do {
        var now: TimeInterval = 2000.0
        let telemetry = MockPowerTelemetryReader()
        let battery = CountingBatteryTelemetryReader()
        let procReader = MockProcessSnapshotReader()
        let prefs = PowerMonitorPreferences(isEnabled: true, barMetric: .realtime, refreshIntervalSeconds: 2)
        let ctrl = PowerMonitorController(
            reader: telemetry,
            batteryReader: battery,
            processReader: procReader,
            store: InMemoryPowerMonitorStore(initial: prefs),
            monotonicNow: { now },
            scheduleTimers: false,
            deliverOnCommonMainRunLoop: false
        )

        var timerInterval: TimeInterval? = nil
        var windowCount = 0

        // Active .realtime with menu closed: 2s timer, 0 AppleSmartBattery reads, empty UI history
        ctrl.start()
        ctrl.performSynchronouslyForTesting {
            timerInterval = $0.activeTimerIntervalSyncForTesting()
            windowCount = $0.windowSampleCountSyncForTesting()
        }
        check(timerInterval == 2.0, "Active awake .realtime uses configured 2s interval (got \(String(describing: timerInterval)))")
        check(battery.readCount == 0, ".realtime with menu closed performs 0 AppleSmartBattery reads (got \(battery.readCount))")
        check(ctrl.state.history.isEmpty && windowCount == 1, "Closed menu keeps UI history empty while rolling window collects")

        // Screen locked -> silent mode backs off to 5s, 0 battery reads, 0 UI wakeups
        var emitCount = 0
        ctrl.onStateChanged = { _ in emitCount += 1 }
        ctrl.performSynchronouslyForTesting {
            $0.setScreenLockedSyncForTesting(true)
            timerInterval = $0.activeTimerIntervalSyncForTesting()
        }
        check(timerInterval == 5.0, "Screen locked silent mode backs off to 5.0s (got \(String(describing: timerInterval)))")
        now += 5.0
        ctrl.performSynchronouslyForTesting { $0.tickForTesting() }
        check(emitCount == 0 && battery.readCount == 0 && ctrl.state.history.isEmpty, "Locked screen silent tick: 0 emissions, 0 battery reads, empty UI history")

        // Unlock -> restores 2s interval
        ctrl.performSynchronouslyForTesting {
            $0.setScreenLockedSyncForTesting(false)
            timerInterval = $0.activeTimerIntervalSyncForTesting()
        }
        check(timerInterval == 2.0, "Unlock restores 2.0s interval (got \(String(describing: timerInterval)))")

        // Display asleep -> silent mode backs off to 5s
        ctrl.performSynchronouslyForTesting {
            $0.setDisplayAsleepSyncForTesting(true)
            timerInterval = $0.activeTimerIntervalSyncForTesting()
        }
        check(timerInterval == 5.0, "Display asleep silent mode backs off to 5.0s")
        ctrl.performSynchronouslyForTesting { $0.setDisplayAsleepSyncForTesting(false) }

        // Hidden bar -> silent mode backs off to 5s
        ctrl.setBarMetric(.hidden)
        ctrl.performSynchronouslyForTesting { timerInterval = $0.activeTimerIntervalSyncForTesting() }
        check(timerInterval == 5.0, "Hidden bar silent mode backs off to 5.0s")

        // Opening menu -> 1s interval, full materialized history, battery read; closing menu -> clearCache() + empty history
        now += 1.0
        ctrl.performSynchronouslyForTesting {
            $0.setMenuOpenSyncForTesting(true)
            timerInterval = $0.activeTimerIntervalSyncForTesting()
        }
        check(timerInterval == 1.0, "Menu open uses 1.0s interval")
        check(ctrl.state.history.count >= 2 && battery.readCount == 1, "Menu open materializes full history and reads battery")

        let clearBeforeClose = procReader.clearCacheCount
        ctrl.performSynchronouslyForTesting { $0.setMenuOpenSyncForTesting(false) }
        check(procReader.clearCacheCount == clearBeforeClose + 1, "Menu close calls processReader.clearCache()")
        check(ctrl.state.history.isEmpty, "Menu close clears UI history copy")

        // Disabling calls clearCache()
        let clearBeforeDisable = procReader.clearCacheCount
        ctrl.performSynchronouslyForTesting { $0.setEnabledSyncForTesting(false) }
        check(procReader.clearCacheCount == clearBeforeDisable + 1, "Disable calls processReader.clearCache()")

        // Stopping calls clearCache()
        let clearBeforeStop = procReader.clearCacheCount
        ctrl.stop()
        check(procReader.clearCacheCount == clearBeforeStop + 1, "stop() calls processReader.clearCache()")
    }
}

runTest("DeepOpt-3: IdleAppReaper short-circuits unrelated activation in .notRunning and skips PID scan when WPS not installed") {
    // 1. WPS not installed -> reconcileInitialStateOnQueue skips full PID scan
    do {
        let backend = MockWPSProcessBackend()
        backend.bundlePath = nil
        backend.appInstalledOverride = false
        backend.mainRunning = false
        let ctrl = WPSAutoCleanerController(
            backend: backend,
            store: InMemoryWPSCleanerStore(),
            scheduleTimers: false,
            deliverOnMainQueue: false
        )
        ctrl.performSyncForTesting { $0.reconcileInitialStateSyncForTesting() }
        check(ctrl.state.phase == .notRunning, "Uninstalled WPS reconciles to .notRunning")
        check(backend.listProcessesCallCount == 0, "!isAppInstalled() skips cold-launch full-PID scan (got \(backend.listProcessesCallCount))")

        // Unrelated app activations while phase == .notRunning must NOT call isMainAppRunning()
        let runningQueriesBefore = backend.isMainAppRunningCallCount
        ctrl.performSyncForTesting {
            $0.handleActivatedSyncForTesting("com.apple.Safari")
            $0.handleActivatedSyncForTesting("com.apple.Terminal")
            $0.handleActivatedSyncForTesting(nil)
        }
        check(backend.isMainAppRunningCallCount == runningQueriesBefore, "phase == .notRunning short-circuits unrelated app activations with 0 isMainAppRunning() queries")
    }

    // 2. WPS installed -> cold launch still scans once for orphan background daemons, and .disabled short-circuits activations
    do {
        let backend = MockWPSProcessBackend()
        backend.bundlePath = "/Applications/wpsoffice.app"
        backend.appInstalledOverride = true
        backend.mainRunning = false
        let ctrl = WPSAutoCleanerController(
            backend: backend,
            store: InMemoryWPSCleanerStore(),
            scheduleTimers: false,
            deliverOnMainQueue: false
        )
        ctrl.performSyncForTesting { $0.reconcileInitialStateSyncForTesting() }
        check(backend.listProcessesCallCount == 1, "Installed WPS still scans once for orphan daemons on cold launch")

        ctrl.performSyncForTesting { $0.setEnabledSyncForTesting(false) }
        let queriesBefore = backend.isMainAppRunningCallCount
        ctrl.performSyncForTesting { $0.handleActivatedSyncForTesting("com.apple.finder") }
        check(backend.isMainAppRunningCallCount == queriesBefore, "phase == .disabled short-circuits unrelated app activations")
    }
}

runTest("DeepOpt-4: KeyboardCleaner registers 0 workspace observers while idle, 2 while active, and 0 after stop") {
    let backend = MockKeyboardBlockerBackend()
    let ctrl = KeyboardCleaningController(backend: backend, observeWorkspaceNotifications: true)
    check(ctrl.activeWorkspaceObserverCountForTesting == 0, "0 workspace observers while idle after init")

    let startRes = ctrl.start()
    if case .success = startRes {
        check(ctrl.activeWorkspaceObserverCountForTesting == 2, "2 workspace observers registered while active (got \(ctrl.activeWorkspaceObserverCountForTesting))")
    } else {
        check(false, "KeyboardCleaningController.start() should succeed")
    }

    ctrl.stop()
    check(ctrl.activeWorkspaceObserverCountForTesting == 0, "0 workspace observers after stop()")
}

runTest("DeepOpt-5: PowerEngine zero-subprocess display preventers, SafeProcessRunner helpers, SystemProcessLister, and SudoersInspector fingerprint") {
    // 1. HardwarePowerReader.extractDisplaySleepPreventers(cfAssertionsByProcess:)
    let assertions: [NSNumber: [[String: Any]]] = [
        101: [
            ["AssertType": "PreventUserIdleDisplaySleep", "AssertName": "Video Playback", "Process Name": "IINA", "AssertLevel": 255],
            ["AssertType": "NoDisplaySleepAssertion", "AssertName": "Duplicate IINA", "Process Name": "IINA", "AssertLevel": 255]
        ],
        102: [
            ["AssertType": "PreventUserIdleDisplaySleep", "AssertName": "Inactive", "Process Name": "InactiveApp", "AssertLevel": 0],
            ["AssertType": "PreventUserIdleSystemSleep", "AssertName": "System Only", "Process Name": "SystemOnlyDaemon", "AssertLevel": 255],
            ["AssertType": "NoDisplaySleepAssertion", "AssertName": "Empty Proc", "Process Name": "", "AssertLevel": 255]
        ],
        103: [
            ["AssertType": "NoDisplaySleepAssertion", "AssertName": "Screen Share", "Process Name": "screensharingd", "AssertLevel": 255]
        ]
    ]
    let preventers = HardwarePowerReader.extractDisplaySleepPreventers(cfAssertionsByProcess: assertions as CFDictionary)
    check(Set(preventers) == Set(["IINA", "screensharingd"]), "Extracts active display-sleep preventers accurately (got \(preventers))")
    check(preventers.count == 2, "Deduplicates repeated display-sleep preventer process names (got \(preventers.count))")

    // 2. SafeProcessRunner.appleScriptEscape & isUserCancelled
    let rawCmd = "echo \"hello\\world\""
    let escaped = SafeProcessRunner.appleScriptEscape(rawCmd)
    check(escaped == "echo \\\"hello\\\\world\\\"", "appleScriptEscape escapes backslashes before quotes (got \(escaped))")
    check(SafeProcessRunner.isUserCancelled(ProcessRunResult(exitCode: 1, stdout: "", stderr: "execution error: User canceled. (-128)", timedOut: false, launchError: nil)), "Detects -128 cancel")
    check(SafeProcessRunner.isUserCancelled(ProcessRunResult(exitCode: 1, stdout: "", stderr: "user CANCELED by dialog", timedOut: false, launchError: nil)), "Detects case-insensitive User canceled")
    check(!SafeProcessRunner.isUserCancelled(ProcessRunResult(exitCode: 1, stdout: "", stderr: "permission denied", timedOut: false, launchError: nil)), "Does not misclassify unrelated error as cancel")

    // 3. SystemProcessLister.listAllPIDs()
    let pids = SystemProcessLister.listAllPIDs()
    let myPID = getpid()
    check(!pids.isEmpty && pids.contains(myPID), "SystemProcessLister.listAllPIDs() returns live PIDs including self (\(myPID))")

    // 4. SudoersInspector.statFingerprint(atPath:)
    let missingFP = SudoersInspector.statFingerprint(atPath: "/nonexistent/lidawake/sudoers/\(UUID().uuidString)")
    check(missingFP != nil && missingFP?.exists == false, "statFingerprint reports exists=false for ENOENT")
    let existingFP = SudoersInspector.statFingerprint(atPath: "/bin/sh")
    check(existingFP != nil && existingFP?.exists == true && (existingFP?.size ?? 0) > 0, "statFingerprint reports valid metadata for existing file")
}

runTest("DeepOpt-6: SessionController cooldown tick avoids ledger rewrite spam and closed-lid transitions do not double-sync virtual display") {
    // 1. pendingCooldownLowPowerRestore with cooldownStartedEpoch == nil and thermal > .fair must NOT rewrite ledger on tick()
    do {
        let storage = InMemoryLedgerStorage()
        var ledger = SessionLedger()
        ledger.mode = .normal
        ledger.protectionLocked = true
        ledger.pendingCooldownLowPowerRestore = true
        ledger.cooldownStartedEpoch = nil
        ledger.batteryLowPower = ManagedResourceRecord(ownedByApp: true, originalValue: false, lastVerifiedValue: true, pendingRestore: false)
        storage.ledger = ledger

        let backend = MockPowerBackend()
        backend.snapshot.thermalPressure = .serious
        backend.snapshot.customConfig = PmsetCustomConfig(batteryLowPowerMode: true, acLowPowerMode: false)

        let ctrl = SessionController(backend: backend, storage: storage)
        let savesBefore = storage.saveLedgerCount
        ctrl.tick()
        ctrl.tick()
        ctrl.tick()
        check(storage.saveLedgerCount == savesBefore, "tick() with pendingCooldownLowPowerRestore & cooldownStartedEpoch==nil & thermal>.fair must NOT rewrite ledger (delta=\(storage.saveLedgerCount - savesBefore))")

        // Once thermal cools to .fair -> records cooldownStartedEpoch once; heating back to .serious clears it once, then stays silent
        backend.snapshot.thermalPressure = .fair
        ctrl.tick()
        check(ctrl.ledger.cooldownStartedEpoch != nil, "Cooling to .fair starts cooldown timer")
        let savesAfterCool = storage.saveLedgerCount
        backend.snapshot.thermalPressure = .serious
        ctrl.tick()
        check(ctrl.ledger.cooldownStartedEpoch == nil && storage.saveLedgerCount == savesAfterCool + 1, "Heating back clears cooldownStartedEpoch once")
        ctrl.tick()
        check(storage.saveLedgerCount == savesAfterCool + 1, "Subsequent hot tick does not rewrite ledger again")
    }

    // 2. Single closed-lid startCaffeine & handleRootDomainChanged must NOT double-sync virtual display
    do {
        let backend = MockPowerBackend()
        backend.snapshot.clamshellClosed = .yes
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
        backend.mockVirtualDisplayDriver.createOrUpdateCalls.removeAll()

        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        check(backend.mockVirtualDisplayDriver.createOrUpdateCalls.count == 1, "Closed-lid startCaffeine calls createOrUpdate once (got \(backend.mockVirtualDisplayDriver.createOrUpdateCalls.count))")
    }

    do {
        let backend = MockPowerBackend()
        backend.snapshot.clamshellClosed = .no
        let ctrl = SessionController(backend: backend, storage: InMemoryLedgerStorage())
        ctrl.updatePreferences { $0.clamshellVirtualDisplayMode = .alwaysOnClosed }
        _ = ctrl.startCaffeine(durationSeconds: nil, allowInteractivePrompt: false)
        backend.mockVirtualDisplayDriver.createOrUpdateCalls.removeAll()

        backend.snapshot.clamshellClosed = .yes
        ctrl.handleRootDomainChanged()
        check(backend.mockVirtualDisplayDriver.createOrUpdateCalls.count == 1, "Closed-lid handleRootDomainChanged calls createOrUpdate once (got \(backend.mockVirtualDisplayDriver.createOrUpdateCalls.count))")
    }
}

// MARK: - Summary

print("\nExecuted \(totalTests) checks, \(failedTests.count) failures.")
if !failedTests.isEmpty {
    exit(1)
}
    }
}
