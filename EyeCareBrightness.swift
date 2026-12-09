import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// MARK: - AC Anti-PWM Hardware Floor Configuration & Optical Math

enum AntiPWMBrightnessConfig {
    /// Hardware backlight floor on AC power (65% slider ≈ 200-220 nits, ~35% linear hardware duty cycle).
    static let defaultHardwareFloor: Double = 0.65
    /// Standard macOS brightness step (1/16 = 6.25%) and fine step with Option+Shift (1/64 = 1.5625%).
    static let normalStep: Double = 1.0 / 16.0
    static let fineStep: Double = 1.0 / 64.0
    /// Minimum virtual slider floor (5%) & minimum linear optical gain (12% ≈ ~25 nits) so screen never turns unreadable.
    static let minVirtualBrightness: Double = 0.05
    static let maxVirtualBrightness: Double = 1.0
    static let minLinearGain: Double = 0.12
    /// Empirically matched perceptual-to-linear exponent for Apple Silicon Mini-LED brightness slider (47% -> 16.6% linear).
    static let sliderGammaExponent: Double = 2.38
}

enum AntiPWMLUTMath {
    /// Standard sRGB EOTF: encoded [0, 1] -> linear light [0, 1].
    static func srgbToLinear(_ encoded: Double) -> Double {
        let c = max(0.0, min(1.0, encoded))
        if c <= 0.04045 {
            return c / 12.92
        }
        return pow((c + 0.055) / 1.055, 2.4)
    }

    /// Standard sRGB OETF: linear light [0, 1] -> encoded [0, 1].
    static func linearToSrgb(_ linear: Double) -> Double {
        let c = max(0.0, min(1.0, linear))
        if c <= 0.0031308 {
            return 12.92 * c
        }
        return 1.055 * pow(c, 1.0 / 2.4) - 0.055
    }

    /// Computes exact linear-light attenuation factor `g ∈ [minLinearGain, 1.0]` when `virtualBrightness < floor`.
    /// At `virtualBrightness >= floor`, returns `1.0` strictly so crossing the 65% boundary is seamless with zero jump.
    static func linearGain(
        virtualBrightness: Double,
        floor: Double = AntiPWMBrightnessConfig.defaultHardwareFloor
    ) -> Double {
        let v = max(0.0, min(1.0, virtualBrightness))
        guard v < floor, floor > 0 else { return 1.0 }
        let ratio = max(0.0, min(1.0, v / floor))
        let raw = pow(ratio, AntiPWMBrightnessConfig.sliderGammaExponent)
        return max(AntiPWMBrightnessConfig.minLinearGain, min(1.0, raw))
    }

    /// Builds a monotonic 1D GPU LUT scaling linear light by `linearGain`: `y(x) = sRGB⁻¹(g · sRGB(x))`.
    /// Preserves exact sRGB color & relative contrast without hue shift or shadow washout.
    static func buildDimmingTable(capacity: Int, linearGain: Double) -> [CGGammaValue] {
        let count = max(2, capacity)
        let g = max(AntiPWMBrightnessConfig.minLinearGain, min(1.0, linearGain))
        var table = [CGGammaValue](repeating: 0, count: count)
        let denom = Double(count - 1)
        if g >= 0.9999 {
            for i in 0..<count {
                table[i] = CGGammaValue(Double(i) / denom)
            }
            table[0] = 0.0
            table[count - 1] = 1.0
            return table
        }
        for i in 0..<count {
            let x = Double(i) / denom
            let scaledLinear = g * srgbToLinear(x)
            table[i] = CGGammaValue(max(0.0, min(1.0, linearToSrgb(scaledLinear))))
        }
        table[0] = 0.0
        return table
    }

    static func buildIdentityTable(capacity: Int) -> [CGGammaValue] {
        buildDimmingTable(capacity: capacity, linearGain: 1.0)
    }

    /// Expected white-endpoint value (`table[last]`) for drift verification.
    static func expectedWhiteOutput(linearGain: Double) -> Float {
        let g = max(AntiPWMBrightnessConfig.minLinearGain, min(1.0, linearGain))
        if g >= 0.9999 { return 1.0 }
        return Float(linearToSrgb(g))
    }
}

// MARK: - Media Key Filter (Pure & Testable)

struct BrightnessKeyEvent: Equatable {
    enum Direction: Equatable {
        case up
        case down
    }
    var direction: Direction
    var isFineStep: Bool

    var delta: Double {
        let step = isFineStep ? AntiPWMBrightnessConfig.fineStep : AntiPWMBrightnessConfig.normalStep
        return direction == .up ? step : -step
    }
}

enum BrightnessMediaKeyParser {
    // IOKit/hidsystem/ev_keymap.h constants
    static let nxKeyTypeBrightnessUp: Int = 2
    static let nxKeyTypeBrightnessDown: Int = 3
    static let nxKeyStateDown: Int = 0x0A
    static let systemDefinedSubtypeAuxControlButtons: Int16 = 8

    static func parse(subtype: Int16, data1: Int, modifierFlags: NSEvent.ModifierFlags) -> BrightnessKeyEvent? {
        guard subtype == systemDefinedSubtypeAuxControlButtons else { return nil }
        let keyCode = (data1 & 0xFFFF0000) >> 16
        let keyFlags = data1 & 0x0000FFFF
        let keyState = (keyFlags & 0xFF00) >> 8
        guard keyState == nxKeyStateDown else { return nil }

        let isFine = modifierFlags.contains(.option) && modifierFlags.contains(.shift)
        if keyCode == nxKeyTypeBrightnessUp {
            return BrightnessKeyEvent(direction: .up, isFineStep: isFine)
        }
        if keyCode == nxKeyTypeBrightnessDown {
            return BrightnessKeyEvent(direction: .down, isFineStep: isFine)
        }
        return nil
    }
}

// MARK: - Preferences & UI State

struct EyeCareBrightnessPreferences: Codable, Equatable {
    var isEnabled: Bool = false
    var hardwareFloor: Double = AntiPWMBrightnessConfig.defaultHardwareFloor
}

enum EyeCareBrightnessError: LocalizedError, Equatable {
    case builtInDisplayUnavailable
    case accessibilityPermissionDenied
    case brightnessControlFailed

    var errorDescription: String? {
        switch self {
        case .builtInDisplayUnavailable:
            return "未检测到内置显示屏。"
        case .accessibilityPermissionDenied:
            return "缺少「辅助功能」权限，无法在插电时接管内置屏 F1/F2 实现 65% 托底调光。"
        case .brightnessControlFailed:
            return "无法调节内置屏亮度或显卡查色表。"
        }
    }
}

struct EyeCareBrightnessUIState: Equatable {
    var isEnabled: Bool = false
    var hardwareFloor: Double = AntiPWMBrightnessConfig.defaultHardwareFloor
    var powerSource: PowerSourceKind = .unknown
    var virtualBrightness: Double = 0.5
    var hardwareBrightness: Double = 0.5
    var linearGain: Double = 1.0
    var isSoftwareDimmingActive: Bool = false
    var isKeyTapActive: Bool = false
    var needsAccessibilityPermission: Bool = false

    var isOnAC: Bool { powerSource == .ac }
}

struct AntiPWMHUDPayload: Equatable {
    var virtualBrightness: Double
    var hardwareBrightness: Double
    var hardwareFloor: Double
    var isSoftwareDimmingActive: Bool
}

// MARK: - Display Backend Protocol

protocol EyeCareDisplayBackend: AnyObject {
    func builtInDisplayID() -> CGDirectDisplayID?
    func readHardwareBrightness(displayID: CGDirectDisplayID) -> Double?
    func setHardwareBrightness(displayID: CGDirectDisplayID, value: Double) -> Bool
    func gammaTableCapacity(displayID: CGDirectDisplayID) -> Int
    func applyGammaTable(displayID: CGDirectDisplayID, table: [CGGammaValue]) -> Bool
    func readGammaWhiteEndpoint(displayID: CGDirectDisplayID) -> Float?
    func isMouseOnDisplay(_ displayID: CGDirectDisplayID) -> Bool
    func isAccessibilityTrusted(prompt: Bool) -> Bool
    func startBrightnessKeyTap(handler: @escaping (BrightnessKeyEvent) -> Bool) -> Bool
    func stopBrightnessKeyTap()
    func startObservingDisplayReconfiguration(_ handler: @escaping () -> Void)
    func stopObservingDisplayReconfiguration()
}

// MARK: - Live DisplayServices / CoreGraphics Backend

final class LiveEyeCareDisplayBackend: EyeCareDisplayBackend {
    private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private let dsHandle: UnsafeMutableRawPointer?
    private let getBrightnessFn: GetBrightnessFn?
    private let setBrightnessFn: SetBrightnessFn?

    private let tapLock = NSLock()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var keyHandler: ((BrightnessKeyEvent) -> Bool)?

    private let observerLock = NSLock()
    private var reconfigHandler: (() -> Void)?
    private var isReconfigRegistered = false

    private static let reconfigCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard !flags.contains(.beginConfigurationFlag), let userInfo else { return }
        let backend = Unmanaged<LiveEyeCareDisplayBackend>.fromOpaque(userInfo).takeUnretainedValue()
        backend.observerLock.lock()
        let handler = backend.reconfigHandler
        backend.observerLock.unlock()
        handler?()
    }

    init() {
        dsHandle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
        func sym<T>(_ handle: UnsafeMutableRawPointer?, _ name: String) -> T? {
            guard let h = handle, let p = dlsym(h, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }
        getBrightnessFn = sym(dsHandle, "DisplayServicesGetBrightness")
        setBrightnessFn = sym(dsHandle, "DisplayServicesSetBrightness")
    }

    deinit {
        stopBrightnessKeyTap()
        stopObservingDisplayReconfiguration()
    }

    func builtInDisplayID() -> CGDirectDisplayID? {
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &displayIDs, &count) == .success else { return nil }
        for i in 0..<Int(count) {
            if CGDisplayIsBuiltin(displayIDs[i]) != 0 {
                return displayIDs[i]
            }
        }
        return nil
    }

    func readHardwareBrightness(displayID: CGDirectDisplayID) -> Double? {
        guard let fn = getBrightnessFn else { return nil }
        var val: Float = 0
        guard fn(displayID, &val) == 0 else { return nil }
        return max(0.0, min(1.0, Double(val)))
    }

    func setHardwareBrightness(displayID: CGDirectDisplayID, value: Double) -> Bool {
        guard let fn = setBrightnessFn else { return false }
        let clamped = Float(max(0.0, min(1.0, value)))
        return fn(displayID, clamped) == 0
    }

    func gammaTableCapacity(displayID: CGDirectDisplayID) -> Int {
        let cap = Int(CGDisplayGammaTableCapacity(displayID))
        return cap >= 2 ? cap : 256
    }

    func applyGammaTable(displayID: CGDirectDisplayID, table: [CGGammaValue]) -> Bool {
        guard table.count >= 2 else { return false }
        return CGSetDisplayTransferByTable(displayID, UInt32(table.count), table, table, table) == .success
    }

    func readGammaWhiteEndpoint(displayID: CGDirectDisplayID) -> Float? {
        let cap = gammaTableCapacity(displayID: displayID)
        var r = [CGGammaValue](repeating: 0, count: cap)
        var g = [CGGammaValue](repeating: 0, count: cap)
        var b = [CGGammaValue](repeating: 0, count: cap)
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(displayID, UInt32(cap), &r, &g, &b, &count) == .success,
              count >= 2 else {
            return nil
        }
        return r[Int(count) - 1]
    }

    func isMouseOnDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        guard let event = CGEvent(source: nil) else { return true }
        return CGDisplayBounds(displayID).contains(event.location)
    }

    func isAccessibilityTrusted(prompt: Bool) -> Bool {
        if prompt {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(opts)
        }
        return AXIsProcessTrusted()
    }

    func startBrightnessKeyTap(handler: @escaping (BrightnessKeyEvent) -> Bool) -> Bool {
        stopBrightnessKeyTap()
        guard isAccessibilityTrusted(prompt: false) else { return false }

        let mask: CGEventMask = (1 << 14) // NX_SYSDEFINED
        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let instance = Unmanaged<LiveEyeCareDisplayBackend>.fromOpaque(refcon).takeUnretainedValue()

            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                instance.tapLock.lock()
                let tap = instance.eventTap
                instance.tapLock.unlock()
                if let tap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }

            if type.rawValue == 14, let nsEvent = NSEvent(cgEvent: event) {
                if let parsed = BrightnessMediaKeyParser.parse(
                    subtype: nsEvent.subtype.rawValue,
                    data1: nsEvent.data1,
                    modifierFlags: nsEvent.modifierFlags
                ) {
                    instance.tapLock.lock()
                    let cb = instance.keyHandler
                    instance.tapLock.unlock()
                    if cb?(parsed) == true {
                        return nil
                    }
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        tapLock.lock()
        keyHandler = handler
        eventTap = tap
        runLoopSource = source
        tapLock.unlock()

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stopBrightnessKeyTap() {
        tapLock.lock()
        let source = runLoopSource
        let tap = eventTap
        runLoopSource = nil
        eventTap = nil
        keyHandler = nil
        tapLock.unlock()

        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
    }

    func startObservingDisplayReconfiguration(_ handler: @escaping () -> Void) {
        observerLock.lock()
        reconfigHandler = handler
        let needsRegister = !isReconfigRegistered
        if needsRegister { isReconfigRegistered = true }
        observerLock.unlock()

        if needsRegister {
            CGDisplayRegisterReconfigurationCallback(
                Self.reconfigCallback,
                Unmanaged.passUnretained(self).toOpaque()
            )
        }
    }

    func stopObservingDisplayReconfiguration() {
        observerLock.lock()
        let wasRegistered = isReconfigRegistered
        isReconfigRegistered = false
        reconfigHandler = nil
        observerLock.unlock()

        if wasRegistered {
            CGDisplayRemoveReconfigurationCallback(
                Self.reconfigCallback,
                Unmanaged.passUnretained(self).toOpaque()
            )
        }
    }
}

// MARK: - Preferences Store

protocol EyeCarePreferencesStore {
    func load() -> EyeCareBrightnessPreferences?
    func save(_ prefs: EyeCareBrightnessPreferences)
}

final class UserDefaultsEyeCareStore: EyeCarePreferencesStore {
    private let defaults: UserDefaults
    private let key = "lidawake.antiPWMFloor.preferences.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> EyeCareBrightnessPreferences? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(EyeCareBrightnessPreferences.self, from: data)
    }

    func save(_ prefs: EyeCareBrightnessPreferences) {
        if let data = try? JSONEncoder().encode(prefs) {
            defaults.set(data, forKey: key)
        }
    }
}

// MARK: - AC 65% Anti-PWM Floor Controller

final class EyeCareBrightnessController {
    private let queue = DispatchQueue(label: "com.local.lidawake.antipwm", qos: .userInitiated)
    private let backend: EyeCareDisplayBackend
    private let store: EyeCarePreferencesStore
    private let deliverOnMainQueue: Bool

    // Protected by `queue`:
    private var preferences: EyeCareBrightnessPreferences
    private var powerSource: PowerSourceKind = .unknown
    private var virtualBrightness: Double = 0.5
    private var hardwareBrightness: Double = 0.5
    private var linearGain: Double = 1.0
    private var isSoftwareDimmingActive = false
    private var isKeyTapActive = false
    private var needsAccessibility = false
    private var isStopped = false

    // Fast lock-protected snapshot for synchronous Main-RunLoop CGEventTap callback
    private let tapLock = NSLock()
    private var tapActiveForAC = false
    private var tapDisplayID: CGDirectDisplayID?
    private var tapFloor: Double = AntiPWMBrightnessConfig.defaultHardwareFloor
    private var tapVirtualBrightness: Double = 0.5
    private var tapWasSoftwareDimming = false
    private var tapInFlightCount = 0

    private let stateLock = NSLock()
    private var cachedState = EyeCareBrightnessUIState()

    var onStateChanged: ((EyeCareBrightnessUIState) -> Void)?
    var onHUDFeedback: ((AntiPWMHUDPayload) -> Void)?

    init(
        backend: EyeCareDisplayBackend = LiveEyeCareDisplayBackend(),
        store: EyeCarePreferencesStore = UserDefaultsEyeCareStore(),
        initialPowerSource: PowerSourceKind = HardwarePowerReader.readPowerSourceInfo().source,
        deliverOnMainQueue: Bool = true
    ) {
        self.backend = backend
        self.store = store
        self.powerSource = initialPowerSource
        self.deliverOnMainQueue = deliverOnMainQueue
        var loaded = store.load() ?? EyeCareBrightnessPreferences()
        loaded.hardwareFloor = max(0.30, min(0.90, loaded.hardwareFloor))
        self.preferences = loaded
    }

    deinit {
        stop()
    }

    var state: EyeCareBrightnessUIState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedState
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.backend.startObservingDisplayReconfiguration { [weak self] in
                self?.handleDisplayReconfigured()
            }
            if let did = self.backend.builtInDisplayID(),
               let hw = self.backend.readHardwareBrightness(displayID: did) {
                self.virtualBrightness = hw
                self.hardwareBrightness = hw
            }
            self.reconcileModeOnQueue(triggerTapCheck: true)
        }
    }

    func stop() {
        queue.sync {
            guard !isStopped else { return }
            isStopped = true
            backend.stopObservingDisplayReconfiguration()
            stopKeyTapOnQueue()
            restorePureHardwareOnQueue()
        }
    }

    func refresh() {
        queue.async { [weak self] in
            self?.reconcileModeOnQueue(triggerTapCheck: true)
        }
    }

    func handleSystemOrScreenWake() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.reconcileModeOnQueue(triggerTapCheck: true)
        }
    }

    func handlePowerSourceChanged(_ newSource: PowerSourceKind) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.applyPowerSourceChangeOnQueue(newSource)
        }
    }

    func setEnabled(_ enabled: Bool, completion: ((Result<Void, EyeCareBrightnessError>) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            let result = self.setEnabledOnQueue(enabled)
            self.emitStateOnQueue()
            if let completion {
                if self.deliverOnMainQueue {
                    DispatchQueue.main.async { completion(result) }
                } else {
                    completion(result)
                }
            }
        }
    }

    // MARK: - Synchronous Testing Helpers

    func performSyncForTesting(_ block: (EyeCareBrightnessController) -> Void) {
        queue.sync { block(self) }
    }

    func setEnabledSyncForTesting(_ enabled: Bool) -> Result<Void, EyeCareBrightnessError> {
        let res = setEnabledOnQueue(enabled)
        emitStateOnQueue()
        return res
    }

    func handlePowerSourceChangedSyncForTesting(_ newSource: PowerSourceKind) {
        applyPowerSourceChangeOnQueue(newSource)
    }

    func handleKeyEventSyncForTesting(_ event: BrightnessKeyEvent) -> Bool {
        handleBrightnessKeyFromTap(event)
    }

    func refreshSyncForTesting() {
        reconcileModeOnQueue(triggerTapCheck: true)
    }

    // MARK: - Internal Queue Logic

    private func handleDisplayReconfigured() {
        queue.async { [weak self] in
            self?.reconcileModeOnQueue(triggerTapCheck: true)
        }
    }

    private func setEnabledOnQueue(_ enabled: Bool) -> Result<Void, EyeCareBrightnessError> {
        guard let did = backend.builtInDisplayID() else {
            return .failure(.builtInDisplayUnavailable)
        }

        if !enabled {
            preferences.isEnabled = false
            store.save(preferences)
            stopKeyTapOnQueue()
            restorePureHardwareOnQueue()
            return .success(())
        }

        // Sync starting brightness from live hardware before engaging floor
        if let hw = backend.readHardwareBrightness(displayID: did) {
            virtualBrightness = hw
            hardwareBrightness = hw
        }
        preferences.isEnabled = true
        store.save(preferences)

        reconcileModeOnQueue(triggerTapCheck: true)

        if powerSource == .ac && needsAccessibility {
            return .failure(.accessibilityPermissionDenied)
        }
        return .success(())
    }

    private func applyPowerSourceChangeOnQueue(_ newSource: PowerSourceKind) {
        let previous = powerSource
        powerSource = newSource
        guard previous != newSource else { return }

        if newSource == .ac {
            // Battery -> AC: read current pure-hardware brightness as starting virtual target before raising to floor
            if preferences.isEnabled,
               !isSoftwareDimmingActive,
               let did = backend.builtInDisplayID(),
               let hw = backend.readHardwareBrightness(displayID: did) {
                virtualBrightness = hw
                hardwareBrightness = hw
            }
            reconcileModeOnQueue(triggerTapCheck: true)
        } else {
            // AC -> Battery (or non-AC): seamlessly drop back to pure hardware at `virtualBrightness` and stop tap
            stopKeyTapOnQueue()
            restorePureHardwareOnQueue()
            emitStateOnQueue()
        }
    }

    private func reconcileModeOnQueue(triggerTapCheck: Bool) {
        guard !isStopped else { return }
        guard let did = backend.builtInDisplayID() else {
            stopKeyTapOnQueue()
            isSoftwareDimmingActive = false
            linearGain = 1.0
            emitStateOnQueue()
            return
        }

        guard preferences.isEnabled && powerSource == .ac else {
            stopKeyTapOnQueue()
            if isSoftwareDimmingActive {
                restorePureHardwareOnQueue()
            } else if let hw = backend.readHardwareBrightness(displayID: did) {
                virtualBrightness = hw
                hardwareBrightness = hw
            }
            syncTapSnapshotOnQueue(displayID: did)
            emitStateOnQueue()
            return
        }

        // Active on AC: reconcile any manual slider drag in Control Center / System Settings
        if let liveHW = backend.readHardwareBrightness(displayID: did) {
            if !isSoftwareDimmingActive {
                virtualBrightness = liveHW
            } else if abs(liveHW - preferences.hardwareFloor) > 0.02 {
                // User manually dragged brightness slider in Control Center while pinned -> adopt their new target
                virtualBrightness = liveHW
            }
        }

        applyVirtualBrightnessOnQueue(displayID: did, target: virtualBrightness)

        if triggerTapCheck {
            reconcileKeyTapOnQueue(displayID: did)
        }
        syncTapSnapshotOnQueue(displayID: did)
        emitStateOnQueue()
    }

    private func applyVirtualBrightnessOnQueue(displayID: CGDirectDisplayID, target: Double) {
        let clamped = max(AntiPWMBrightnessConfig.minVirtualBrightness, min(AntiPWMBrightnessConfig.maxVirtualBrightness, target))
        virtualBrightness = clamped
        let floor = preferences.hardwareFloor
        let cap = backend.gammaTableCapacity(displayID: displayID)

        if clamped >= floor - 0.0005 {
            // Pure hardware zone (>= 65%): zero software dimming, 100% full bit depth & contrast
            _ = backend.setHardwareBrightness(displayID: displayID, value: clamped)
            let needIdentityReset = isSoftwareDimmingActive || (backend.readGammaWhiteEndpoint(displayID: displayID).map { abs($0 - 1.0) > 0.008 } ?? false)
            if needIdentityReset {
                let identity = AntiPWMLUTMath.buildIdentityTable(capacity: cap)
                _ = backend.applyGammaTable(displayID: displayID, table: identity)
            }
            hardwareBrightness = clamped
            linearGain = 1.0
            isSoftwareDimmingActive = false
        } else {
            // Anti-PWM floor zone (< 65%): hold hardware at 65%, scale linear light smoothly via 1D LUT
            let gain = AntiPWMLUTMath.linearGain(virtualBrightness: clamped, floor: floor)
            let table = AntiPWMLUTMath.buildDimmingTable(capacity: cap, linearGain: gain)
            let expectedWhite = AntiPWMLUTMath.expectedWhiteOutput(linearGain: gain)

            if !isSoftwareDimmingActive {
                // Entering software-dimming zone: apply LUT and raise hardware floor back-to-back to minimize visual step
                _ = backend.applyGammaTable(displayID: displayID, table: table)
                _ = backend.setHardwareBrightness(displayID: displayID, value: floor)
            } else {
                // Already pinned at floor: ensure hardware stayed at floor and update LUT cleanly
                if let liveHW = backend.readHardwareBrightness(displayID: displayID), abs(liveHW - floor) > 0.01 {
                    _ = backend.setHardwareBrightness(displayID: displayID, value: floor)
                }
                let liveWhite = backend.readGammaWhiteEndpoint(displayID: displayID)
                if liveWhite == nil || abs(liveWhite! - expectedWhite) > 0.004 || abs(gain - linearGain) > 0.001 {
                    _ = backend.applyGammaTable(displayID: displayID, table: table)
                }
            }
            hardwareBrightness = floor
            linearGain = gain
            isSoftwareDimmingActive = true
        }
    }

    /// Smoothly hands back control to pure hardware at `virtualBrightness` and resets GPU LUT to identity.
    private func restorePureHardwareOnQueue() {
        guard let did = backend.builtInDisplayID() else {
            isSoftwareDimmingActive = false
            linearGain = 1.0
            return
        }
        let wasDimming = isSoftwareDimmingActive
        let targetHW = virtualBrightness
        let cap = backend.gammaTableCapacity(displayID: did)

        if wasDimming {
            // Drop hardware backlight to `targetHW` and clear LUT back-to-back so screen doesn't flash bright
            _ = backend.setHardwareBrightness(displayID: did, value: targetHW)
            _ = backend.applyGammaTable(displayID: did, table: AntiPWMLUTMath.buildIdentityTable(capacity: cap))
            hardwareBrightness = targetHW
        } else if let white = backend.readGammaWhiteEndpoint(displayID: did), abs(white - 1.0) > 0.008 {
            _ = backend.applyGammaTable(displayID: did, table: AntiPWMLUTMath.buildIdentityTable(capacity: cap))
        }
        isSoftwareDimmingActive = false
        linearGain = 1.0
        syncTapSnapshotOnQueue(displayID: did)
    }

    /// Runs synchronously on Main RunLoop inside CGEventTap callback; O(1), non-blocking!
    private func handleBrightnessKeyFromTap(_ event: BrightnessKeyEvent) -> Bool {
        tapLock.lock()
        let active = tapActiveForAC
        let did = tapDisplayID
        let floor = tapFloor
        var curVirtual = tapVirtualBrightness
        let wasSoftware = tapWasSoftwareDimming
        let hasInFlight = tapInFlightCount > 0
        tapLock.unlock()

        guard active, let did else { return false }
        // Multi-display courtesy: if mouse is on an external monitor (e.g. Q27P10), let BetterDisplay handle DDC!
        guard backend.isMouseOnDisplay(did) else { return false }

        // Only detect external Control Center slider drags when no rapid keypresses are in flight
        if !hasInFlight, let liveHW = backend.readHardwareBrightness(displayID: did) {
            if !wasSoftware && abs(liveHW - curVirtual) > 0.02 {
                curVirtual = liveHW
            } else if wasSoftware && abs(liveHW - floor) > 0.02 {
                curVirtual = liveHW
            }
        }

        let nextVirtual = max(
            AntiPWMBrightnessConfig.minVirtualBrightness,
            min(AntiPWMBrightnessConfig.maxVirtualBrightness, curVirtual + event.delta)
        )
        let nextIsSoftware = nextVirtual < floor - 0.0005

        tapLock.lock()
        tapVirtualBrightness = nextVirtual
        tapWasSoftwareDimming = nextIsSoftware
        tapInFlightCount += 1
        tapLock.unlock()

        let hudPayload = AntiPWMHUDPayload(
            virtualBrightness: nextVirtual,
            hardwareBrightness: nextIsSoftware ? floor : nextVirtual,
            hardwareFloor: floor,
            isSoftwareDimmingActive: nextIsSoftware
        )
        notifyHUD(hudPayload)

        queue.async { [weak self] in
            guard let self else { return }
            defer {
                self.tapLock.lock()
                self.tapInFlightCount = max(0, self.tapInFlightCount - 1)
                self.tapLock.unlock()
            }
            guard !self.isStopped, self.preferences.isEnabled, self.powerSource == .ac else { return }
            self.applyVirtualBrightnessOnQueue(displayID: did, target: nextVirtual)
            self.syncTapSnapshotOnQueue(displayID: did)
            self.emitStateOnQueue()
        }
        return true
    }

    private func reconcileKeyTapOnQueue(displayID: CGDirectDisplayID) {
        guard preferences.isEnabled && powerSource == .ac else {
            stopKeyTapOnQueue()
            return
        }
        if isKeyTapActive {
            needsAccessibility = false
            return
        }
        guard backend.isAccessibilityTrusted(prompt: false) else {
            needsAccessibility = true
            isKeyTapActive = false
            return
        }
        needsAccessibility = false
        isKeyTapActive = backend.startBrightnessKeyTap { [weak self] event in
            self?.handleBrightnessKeyFromTap(event) ?? false
        }
    }

    private func stopKeyTapOnQueue() {
        backend.stopBrightnessKeyTap()
        isKeyTapActive = false
        needsAccessibility = false
        tapLock.lock()
        tapActiveForAC = false
        tapLock.unlock()
    }

    private func syncTapSnapshotOnQueue(displayID: CGDirectDisplayID) {
        tapLock.lock()
        tapActiveForAC = preferences.isEnabled && powerSource == .ac
        tapDisplayID = displayID
        tapFloor = preferences.hardwareFloor
        tapVirtualBrightness = virtualBrightness
        tapWasSoftwareDimming = isSoftwareDimmingActive
        tapLock.unlock()
    }

    private func notifyHUD(_ payload: AntiPWMHUDPayload) {
        guard let cb = onHUDFeedback else { return }
        if deliverOnMainQueue {
            DispatchQueue.main.async { cb(payload) }
        } else {
            cb(payload)
        }
    }

    private func emitStateOnQueue() {
        let next = EyeCareBrightnessUIState(
            isEnabled: preferences.isEnabled,
            hardwareFloor: preferences.hardwareFloor,
            powerSource: powerSource,
            virtualBrightness: virtualBrightness,
            hardwareBrightness: hardwareBrightness,
            linearGain: linearGain,
            isSoftwareDimmingActive: isSoftwareDimmingActive,
            isKeyTapActive: isKeyTapActive,
            needsAccessibilityPermission: needsAccessibility
        )
        stateLock.lock()
        cachedState = next
        stateLock.unlock()

        guard let cb = onStateChanged else { return }
        if deliverOnMainQueue {
            DispatchQueue.main.async { cb(next) }
        } else {
            cb(next)
        }
    }
}

// MARK: - Minimal Translucent OSD HUD (Zero Idle Overhead)

final class EyeCareBrightnessHUDController {
    private var panel: NSPanel?
    private var titleLabel: NSTextField?
    private var barView: NSView?
    private var floorTickView: NSView?
    private var fillView: NSView?
    private var hideWorkItem: DispatchWorkItem?

    func show(_ payload: AntiPWMHUDPayload, displayWatts: Double?) {
        hideWorkItem?.cancel()
        let p = ensurePanel()

        let pct = Int(round(payload.virtualBrightness * 100.0))
        let floorPct = Int(round(payload.hardwareFloor * 100.0))
        let modeText = payload.isSoftwareDimmingActive ? "硬件 \(floorPct)% 托底" : "纯硬件"
        let wattsSuffix = displayWatts.map { " · 屏 \(PowerFormatters.watts($0))" } ?? ""
        titleLabel?.stringValue = "防频闪 \(pct)%（\(modeText)）\(wattsSuffix)"

        if let barView, let fillView, let floorTickView {
            let barW = barView.bounds.width
            let ratio = CGFloat(max(0.0, min(1.0, payload.virtualBrightness)))
            fillView.frame = NSRect(x: 0, y: 0, width: max(4.0, barW * ratio), height: barView.bounds.height)
            fillView.layer?.backgroundColor = (payload.isSoftwareDimmingActive
                ? NSColor.systemTeal.withAlphaComponent(0.92)
                : NSColor.systemOrange.withAlphaComponent(0.92)).cgColor

            let tickX = floor(barW * CGFloat(payload.hardwareFloor))
            floorTickView.frame = NSRect(x: tickX, y: 0, width: 1.5, height: barView.bounds.height)
        }

        positionOnBuiltInScreen(p)
        p.alphaValue = 1.0
        p.orderFrontRegardless()

        let work = DispatchWorkItem { [weak self] in
            self?.dismiss()
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.15, execute: work)
    }

    func dismiss() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        panel?.orderOut(nil)
        panel = nil
        titleLabel = nil
        barView = nil
        floorTickView = nil
        fillView = nil
    }

    private func ensurePanel() -> NSPanel {
        if let existing = panel { return existing }
        let width: CGFloat = 264
        let height: CGFloat = 58
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle, .stationary]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.ignoresMouseEvents = true

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        effect.material = .hudWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true

        let label = NSTextField(labelWithString: "")
        label.frame = NSRect(x: 12, y: 31, width: width - 24, height: 18)
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        label.textColor = .labelColor
        label.alignment = .center
        effect.addSubview(label)

        let bar = NSView(frame: NSRect(x: 16, y: 15, width: width - 32, height: 6))
        bar.wantsLayer = true
        bar.layer?.cornerRadius = 3
        bar.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.35).cgColor
        bar.layer?.masksToBounds = true

        let fill = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 6))
        fill.wantsLayer = true
        fill.layer?.cornerRadius = 3
        bar.addSubview(fill)

        let tick = NSView(frame: NSRect(x: 0, y: 0, width: 1.5, height: 6))
        tick.wantsLayer = true
        tick.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.45).cgColor
        bar.addSubview(tick)

        effect.addSubview(bar)
        p.contentView = effect

        panel = p
        titleLabel = label
        barView = bar
        floorTickView = tick
        fillView = fill
        return p
    }

    private func positionOnBuiltInScreen(_ panel: NSPanel) {
        let targetScreen = NSScreen.screens.first { screen in
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                return CGDisplayIsBuiltin(num.uint32Value) != 0
            }
            return false
        } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = targetScreen else { return }
        let vf = screen.visibleFrame
        let x = vf.midX - panel.frame.width / 2.0
        let y = vf.minY + 96.0
        panel.setFrameOrigin(NSPoint(x: floor(x), y: floor(y)))
    }
}
