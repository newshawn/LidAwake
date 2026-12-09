import AppKit
import CoreGraphics
import Foundation
import ObjectiveC

// MARK: - Eye-Care Zero-Flicker Gamma & SDR-600 Models

enum EyeCareGammaPreset: String, CaseIterable, Codable, Equatable {
    case purePower22 = "pure_power_2_2"
    case soft24 = "gamma_2_4"
    case cinema26 = "gamma_2_6"

    var targetGamma: Double {
        switch self {
        case .purePower22: return 2.2
        case .soft24: return 2.4
        case .cinema26: return 2.6
        }
    }

    var shortLabel: String {
        switch self {
        case .purePower22: return "纯幂次暗部去灰"
        case .soft24: return "Gamma 2.4"
        case .cinema26: return "Gamma 2.6"
        }
    }

    var menuTitle: String {
        switch self {
        case .purePower22: return "纯幂次暗部去灰（不压暗中灰，消除暗部发灰）"
        case .soft24: return "柔和护眼（Gamma 2.4 · 轻度压暗中灰）"
        case .cinema26: return "影院护眼（Gamma 2.6 · 深度压暗中灰）"
        }
    }
}

enum EyeCareGammaMath {
    static let appleDisplayBaseGamma: Double = 2.2
    static let driftCheckFraction: Double = 0.10

    /// Standard sRGB OETF (linear light [0, 1] -> sRGB encoded [0, 1]).
    static func srgbInverse(_ linear: Double) -> Double {
        let clamped = max(0.0, min(1.0, linear))
        if clamped <= 0.0031308 {
            return 12.92 * clamped
        }
        return 1.055 * pow(clamped, 1.0 / 2.4) - 0.055
    }

    /// Relative exponent applied on top of Apple Display (P3-600 nits)'s 2.2 native curve.
    static func relativeExponent(targetGamma: Double, baseGamma: Double = appleDisplayBaseGamma) -> Float {
        guard baseGamma > 0, targetGamma > 0 else { return 1.0 }
        return Float(targetGamma / baseGamma)
    }

    /// Generates a monotonic 1D GPU LUT table of length `capacity` in [0, 1] for a given preset.
    /// - `.purePower22`: `sRGB⁻¹(x^2.2)` — removes sRGB's milky near-black linear toe while keeping 50%~100% brightness unchanged!
    /// - `.soft24` / `.cinema26`: pure relative power curve `x^(targetGamma / 2.2)`.
    static func buildTable(capacity: Int, preset: EyeCareGammaPreset) -> [CGGammaValue] {
        switch preset {
        case .purePower22:
            return buildPurePowerToeTable(capacity: capacity, targetGamma: 2.2)
        case .soft24, .cinema26:
            return buildGammaTable(capacity: capacity, exponent: relativeExponent(targetGamma: preset.targetGamma))
        }
    }

    /// Exact sRGB -> Pure Power `targetGamma` LUT: `y(x) = sRGB⁻¹(x^targetGamma)`.
    static func buildPurePowerToeTable(capacity: Int, targetGamma: Double = 2.2) -> [CGGammaValue] {
        let count = max(2, capacity)
        let gamma = max(1.0, min(3.5, targetGamma))
        var table = [CGGammaValue](repeating: 0, count: count)
        let denom = Double(count - 1)
        for i in 0..<count {
            let x = Double(i) / denom
            let linear = pow(x, gamma)
            table[i] = CGGammaValue(max(0.0, min(1.0, srgbInverse(linear))))
        }
        table[0] = 0.0
        table[count - 1] = 1.0
        return table
    }

    /// Generates a monotonic 1D GPU LUT table of length `capacity` in [0, 1].
    static func buildGammaTable(capacity: Int, exponent: Float) -> [CGGammaValue] {
        let count = max(2, capacity)
        let expVal = max(0.2, min(4.0, exponent))
        var table = [CGGammaValue](repeating: 0, count: count)
        let denom = Float(count - 1)
        for i in 0..<count {
            let x = Float(i) / denom
            table[i] = (expVal == 1.0) ? x : powf(x, expVal)
        }
        table[0] = 0.0
        table[count - 1] = 1.0
        return table
    }

    static func buildIdentityTable(capacity: Int) -> [CGGammaValue] {
        buildGammaTable(capacity: capacity, exponent: 1.0)
    }

    static func expectedCheckValue(preset: EyeCareGammaPreset, fraction: Double = driftCheckFraction) -> Float {
        let x = max(0.0, min(1.0, fraction))
        switch preset {
        case .purePower22:
            return Float(srgbInverse(pow(x, 2.2)))
        case .soft24, .cinema26:
            return powf(Float(x), relativeExponent(targetGamma: preset.targetGamma))
        }
    }
}

enum EyeCareLegacyConfig {
    static let legacyPresetNamePrefix = "LidAwake 护眼 (P3-D65) · "
    static let appleDisplay600Name = "Apple Display (P3-600 nits)"
    static let appleDisplay600FallbackIndex: UInt32 = 1

    static func isLegacyLidAwakePresetName(_ name: String) -> Bool {
        name.hasPrefix(legacyPresetNamePrefix)
    }
}

struct EyeCareBrightnessPreferences: Codable, Equatable {
    var isEnabled: Bool = false
    var gammaPreset: EyeCareGammaPreset = .purePower22
    var autoSwitchToAppleDisplay600: Bool = true
}

enum EyeCareBrightnessError: LocalizedError, Equatable {
    case builtInDisplayUnavailable
    case gammaTableApplyFailed
    case presetSwitchFailed(String)

    var errorDescription: String? {
        switch self {
        case .builtInDisplayUnavailable:
            return "未检测到内置显示屏。"
        case .gammaTableApplyFailed:
            return "写入内置屏显卡 Gamma 1D LUT 失败。"
        case .presetSwitchFailed(let detail):
            return "切换内置屏预置失败：\(detail)"
        }
    }
}

struct EyeCareBrightnessUIState: Equatable {
    var isEnabled: Bool = false
    var gammaPreset: EyeCareGammaPreset = .purePower22
    var autoSwitchToAppleDisplay600: Bool = true
    var activePresetIndex: Int32 = -1
    var activePresetName: String? = nil
    var isOnAppleDisplay600: Bool = false
    var isGammaLUTApplied: Bool = false
    var legacyPresetCount: Int = 0
    var lastStatusMessage: String? = nil
}

// MARK: - Display Backend Protocol

struct RawDisplayPresetInfo: Equatable {
    var index: UInt32
    var name: String
    var isValid: Bool
    var isWritable: Bool
}

protocol EyeCareDisplayBackend: AnyObject {
    func builtInDisplayID() -> CGDirectDisplayID?
    func listPresets(displayID: CGDirectDisplayID) -> [RawDisplayPresetInfo]
    func activePresetIndex(displayID: CGDirectDisplayID) -> Int32
    func activatePreset(displayID: CGDirectDisplayID, index: UInt32) -> Bool
    func invalidatePreset(displayID: CGDirectDisplayID, index: UInt32) -> Bool
    func gammaTableCapacity(displayID: CGDirectDisplayID) -> Int
    func applyGammaTable(displayID: CGDirectDisplayID, table: [CGGammaValue]) -> Bool
    func readGammaSample(displayID: CGDirectDisplayID, fraction: Double) -> Float?
    func startObservingDisplayReconfiguration(_ handler: @escaping () -> Void)
    func stopObservingDisplayReconfiguration()
}

// MARK: - Live CoreGraphics / CoreDisplay / MonitorPanel Backend

final class LiveEyeCareDisplayBackend: EyeCareDisplayBackend {
    private typealias GetPresetCountFn = @convention(c) (CGDirectDisplayID) -> UInt32
    private typealias GetActivePresetFn = @convention(c) (CGDirectDisplayID) -> Int32
    private typealias SetActivePresetFn = @convention(c) (CGDirectDisplayID, UInt32) -> Int32
    private typealias IsPresetValidFn = @convention(c) (CGDirectDisplayID, UInt32) -> Bool
    private typealias IsPresetWritableFn = @convention(c) (CGDirectDisplayID, UInt32) -> Bool
    private typealias CopyPresetDataFn = @convention(c) (CGDirectDisplayID, UInt32) -> Unmanaged<CFDictionary>?
    private typealias MakeInvalidIMP = @convention(c) (AnyObject, Selector) -> Void

    private let cdHandle: UnsafeMutableRawPointer?
    private let mpHandle: UnsafeMutableRawPointer?
    private let getPresetCountFn: GetPresetCountFn?
    private let getActivePresetFn: GetActivePresetFn?
    private let setActivePresetFn: SetActivePresetFn?
    private let isPresetValidFn: IsPresetValidFn?
    private let isPresetWritableFn: IsPresetWritableFn?
    private let copyPresetDataFn: CopyPresetDataFn?

    private let observerLock = NSLock()
    private var reconfigHandler: (() -> Void)?
    private var isReconfigRegistered = false

    private static let reconfigCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        // Trigger only after reconfiguration completes (not on beginConfigurationFlag)
        guard !flags.contains(.beginConfigurationFlag), let userInfo else { return }
        let backend = Unmanaged<LiveEyeCareDisplayBackend>.fromOpaque(userInfo).takeUnretainedValue()
        backend.observerLock.lock()
        let handler = backend.reconfigHandler
        backend.observerLock.unlock()
        handler?()
    }

    init() {
        cdHandle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_NOW)
        mpHandle = dlopen("/System/Library/PrivateFrameworks/MonitorPanel.framework/MonitorPanel", RTLD_NOW)

        func sym<T>(_ handle: UnsafeMutableRawPointer?, _ name: String) -> T? {
            guard let h = handle, let p = dlsym(h, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }
        getPresetCountFn = sym(cdHandle, "CoreDisplay_Display_GetPresetCount")
        getActivePresetFn = sym(cdHandle, "CoreDisplay_Display_GetActivePresetIndex")
        setActivePresetFn = sym(cdHandle, "CoreDisplay_Display_SetActivePresetIndex")
        isPresetValidFn = sym(cdHandle, "CoreDisplay_Display_IsPresetValid")
        isPresetWritableFn = sym(cdHandle, "CoreDisplay_Display_IsPresetWritable")
        copyPresetDataFn = sym(cdHandle, "CoreDisplay_Display_CopyPresetData")
    }

    deinit {
        stopObservingDisplayReconfiguration()
    }

    func builtInDisplayID() -> CGDirectDisplayID? {
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &displayIDs, &count) == .success else { return nil }
        for i in 0..<Int(count) {
            let did = displayIDs[i]
            if CGDisplayIsBuiltin(did) != 0 {
                return did
            }
        }
        return nil
    }

    func listPresets(displayID: CGDirectDisplayID) -> [RawDisplayPresetInfo] {
        guard let getCount = getPresetCountFn,
              let isValid = isPresetValidFn,
              let isWritable = isPresetWritableFn else {
            return []
        }
        let total = getCount(displayID)
        var result: [RawDisplayPresetInfo] = []
        result.reserveCapacity(Int(total))
        for idx in 0..<total {
            let valid = isValid(displayID, idx)
            let writable = isWritable(displayID, idx)
            var name = "Preset #\(idx)"
            if valid, let dict = copyPresetDataFn?(displayID, idx)?.takeRetainedValue() as? [String: Any],
               let n = dict["PresetName"] as? String, !n.isEmpty {
                name = n
            }
            result.append(RawDisplayPresetInfo(index: idx, name: name, isValid: valid, isWritable: writable))
        }
        return result
    }

    func activePresetIndex(displayID: CGDirectDisplayID) -> Int32 {
        getActivePresetFn?(displayID) ?? -1
    }

    func activatePreset(displayID: CGDirectDisplayID, index: UInt32) -> Bool {
        guard let setActive = setActivePresetFn else { return false }
        let ret = setActive(displayID, index)
        if ret != 0 {
            DistributedNotificationCenter.default().postNotificationName(
                NSNotification.Name("com.apple.ControlCenter.DisplayChanged"),
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            return true
        }
        return false
    }

    private func mpPresetObject(displayID: CGDirectDisplayID, index: UInt32) -> AnyObject? {
        guard let mgrCls = NSClassFromString("MPDisplayMgr") as? NSObject.Type else { return nil }
        let mgr = mgrCls.init()
        guard let displays = mgr.value(forKey: "displays") as? [NSObject] else { return nil }
        for d in displays {
            guard let didNum = d.value(forKey: "displayID") as? NSNumber,
                  didNum.uint32Value == displayID else { continue }
            if let presets = d.value(forKey: "presets") as? [AnyObject],
               Int(index) < presets.count {
                return presets[Int(index)]
            }
        }
        return nil
    }

    func invalidatePreset(displayID: CGDirectDisplayID, index: UInt32) -> Bool {
        guard let slotObj = mpPresetObject(displayID: displayID, index: index) else { return false }
        let sel = NSSelectorFromString("makeInvalid")
        guard let method = class_getInstanceMethod(object_getClass(slotObj), sel) else { return false }
        let imp = unsafeBitCast(method_getImplementation(method), to: MakeInvalidIMP.self)
        imp(slotObj, sel)
        return !(isPresetValidFn?(displayID, index) ?? true)
    }

    func gammaTableCapacity(displayID: CGDirectDisplayID) -> Int {
        let cap = Int(CGDisplayGammaTableCapacity(displayID))
        return cap >= 2 ? cap : 256
    }

    func applyGammaTable(displayID: CGDirectDisplayID, table: [CGGammaValue]) -> Bool {
        guard table.count >= 2 else { return false }
        let err = CGSetDisplayTransferByTable(displayID, UInt32(table.count), table, table, table)
        return err == .success
    }

    func readGammaSample(displayID: CGDirectDisplayID, fraction: Double) -> Float? {
        let cap = gammaTableCapacity(displayID: displayID)
        var r = [CGGammaValue](repeating: 0, count: cap)
        var g = [CGGammaValue](repeating: 0, count: cap)
        var b = [CGGammaValue](repeating: 0, count: cap)
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(displayID, UInt32(cap), &r, &g, &b, &count) == .success,
              count >= 2 else {
            return nil
        }
        let clamped = max(0.0, min(1.0, fraction))
        let idx = min(Int(count) - 1, Int(round(clamped * Double(count - 1))))
        return r[idx]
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
    private let key = "lidawake.eyeCareGamma.preferences.v2"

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

// MARK: - Zero-Flicker Eye-Care Controller

final class EyeCareBrightnessController {
    private let queue = DispatchQueue(label: "com.local.lidawake.eyecare", qos: .userInitiated)
    private let backend: EyeCareDisplayBackend
    private let store: EyeCarePreferencesStore
    private let settleDelays: [TimeInterval]
    private let deliverOnMainQueue: Bool

    // Protected by `queue`:
    private var preferences: EyeCareBrightnessPreferences
    private var activePresetIndex: Int32 = -1
    private var activePresetName: String?
    private var isOnAppleDisplay600 = false
    private var isGammaLUTApplied = false
    private var legacyPresetCount = 0
    private var lastStatusMessage: String?
    private var settleWorkItems: [DispatchWorkItem] = []
    private var isStopped = false

    private let stateLock = NSLock()
    private var cachedState = EyeCareBrightnessUIState()

    var onStateChanged: ((EyeCareBrightnessUIState) -> Void)?

    init(
        backend: EyeCareDisplayBackend = LiveEyeCareDisplayBackend(),
        store: EyeCarePreferencesStore = UserDefaultsEyeCareStore(),
        settleDelays: [TimeInterval] = [0.85, 1.8],
        deliverOnMainQueue: Bool = true
    ) {
        self.backend = backend
        self.store = store
        self.settleDelays = settleDelays
        self.deliverOnMainQueue = deliverOnMainQueue
        var loaded = store.load() ?? EyeCareBrightnessPreferences()
        if loaded.gammaPreset != .purePower22 {
            loaded.gammaPreset = .purePower22
            store.save(loaded)
        }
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
            self.reconcileOnQueue(allowPresetSwitch: false)
        }
    }

    func stop() {
        queue.sync {
            guard !isStopped else { return }
            isStopped = true
            cancelSettleWorkOnQueue()
            backend.stopObservingDisplayReconfiguration()
            if isGammaLUTApplied, let did = backend.builtInDisplayID() {
                let identity = EyeCareGammaMath.buildIdentityTable(capacity: backend.gammaTableCapacity(displayID: did))
                _ = backend.applyGammaTable(displayID: did, table: identity)
                isGammaLUTApplied = false
            }
        }
    }

    func refresh() {
        queue.async { [weak self] in
            self?.reconcileOnQueue(allowPresetSwitch: false)
        }
    }

    func handleSystemOrScreenWake() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.reconcileOnQueue(allowPresetSwitch: false)
            if self.preferences.isEnabled {
                self.scheduleSettleReapplyOnQueue()
            }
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

    func setGammaPreset(_ preset: EyeCareGammaPreset, completion: ((Result<Void, EyeCareBrightnessError>) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.preferences.gammaPreset = preset
            self.store.save(self.preferences)
            let result: Result<Void, EyeCareBrightnessError>
            if self.preferences.isEnabled {
                result = self.applyCurrentGammaOnQueue()
            } else {
                // Selecting a Gamma preset while OFF turns Eye-Care mode ON directly
                result = self.setEnabledOnQueue(true)
            }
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

    func setAutoSwitchToAppleDisplay600(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.preferences.autoSwitchToAppleDisplay600 = enabled
            self.store.save(self.preferences)
            self.emitStateOnQueue()
        }
    }

    /// Cleanly removes all legacy 36-step `LidAwake 护眼 (P3-D65) · ...` preset slots without touching user's manual presets.
    func cleanLegacyPresets(completion: ((Int) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            let removed = self.cleanLegacyPresetsOnQueue()
            self.emitStateOnQueue()
            if let completion {
                if self.deliverOnMainQueue {
                    DispatchQueue.main.async { completion(removed) }
                } else {
                    completion(removed)
                }
            }
        }
    }

    // MARK: - Synchronous Testing Helpers

    func performSyncForTesting(_ block: (EyeCareBrightnessController) -> Void) {
        queue.sync { block(self) }
    }

    func setEnabledSyncForTesting(_ enabled: Bool) -> Result<Void, EyeCareBrightnessError> {
        let r = setEnabledOnQueue(enabled)
        emitStateOnQueue()
        return r
    }

    func setGammaPresetSyncForTesting(_ preset: EyeCareGammaPreset) -> Result<Void, EyeCareBrightnessError> {
        preferences.gammaPreset = preset
        store.save(preferences)
        let r = preferences.isEnabled ? applyCurrentGammaOnQueue() : setEnabledOnQueue(true)
        emitStateOnQueue()
        return r
    }

    func cleanLegacyPresetsSyncForTesting() -> Int {
        let r = cleanLegacyPresetsOnQueue()
        emitStateOnQueue()
        return r
    }

    func refreshSyncForTesting() {
        reconcileOnQueue(allowPresetSwitch: false)
    }

    // MARK: - Queue Implementation

    private func handleDisplayReconfigured() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.reconcileOnQueue(allowPresetSwitch: false)
            if self.preferences.isEnabled {
                self.scheduleSettleReapplyOnQueue()
            }
        }
    }

    private func inspectPresetsOnQueue(displayID: CGDirectDisplayID) -> (apple600Idx: UInt32?, legacySlots: [RawDisplayPresetInfo], activeName: String?) {
        let all = backend.listPresets(displayID: displayID)
        let activeIdx = backend.activePresetIndex(displayID: displayID)
        activePresetIndex = activeIdx

        let apple600 = all.first(where: { $0.isValid && !$0.isWritable && $0.name == EyeCareLegacyConfig.appleDisplay600Name })
            ?? all.first(where: { $0.isValid && !$0.isWritable && $0.index == EyeCareLegacyConfig.appleDisplay600FallbackIndex })

        let legacy = all.filter { $0.isValid && $0.isWritable && EyeCareLegacyConfig.isLegacyLidAwakePresetName($0.name) }
        legacyPresetCount = legacy.count

        let activeInfo = all.first(where: { Int32($0.index) == activeIdx && $0.isValid })
        activePresetName = activeInfo?.name
        isOnAppleDisplay600 = (apple600 != nil && Int32(apple600!.index) == activeIdx)
        return (apple600?.index, legacy, activeInfo?.name)
    }

    private func setEnabledOnQueue(_ enabled: Bool) -> Result<Void, EyeCareBrightnessError> {
        guard let did = backend.builtInDisplayID() else {
            return .failure(.builtInDisplayUnavailable)
        }

        if !enabled {
            cancelSettleWorkOnQueue()
            preferences.isEnabled = false
            store.save(preferences)
            let identity = EyeCareGammaMath.buildIdentityTable(capacity: backend.gammaTableCapacity(displayID: did))
            _ = backend.applyGammaTable(displayID: did, table: identity)
            isGammaLUTApplied = false
            _ = inspectPresetsOnQueue(displayID: did)
            lastStatusMessage = "已关闭护眼 Gamma 补偿，恢复原生 2.2 曲线"
            return .success(())
        }

        let info = inspectPresetsOnQueue(displayID: did)
        var switchedPreset = false
        if preferences.autoSwitchToAppleDisplay600,
           let targetIdx = info.apple600Idx,
           Int32(targetIdx) != activePresetIndex {
            guard backend.activatePreset(displayID: did, index: targetIdx) else {
                return .failure(.presetSwitchFailed("无法切至 Apple Display (P3-600 nits)"))
            }
            switchedPreset = true
            _ = inspectPresetsOnQueue(displayID: did)
        }

        preferences.isEnabled = true
        store.save(preferences)

        let applyRes = applyCurrentGammaOnQueue()
        if switchedPreset {
            // CoreDisplay reloads ColorSync VCGT asynchronously ~0.5-1.2s after preset switch; re-apply once settled
            scheduleSettleReapplyOnQueue()
        }
        return applyRes
    }

    private func applyCurrentGammaOnQueue() -> Result<Void, EyeCareBrightnessError> {
        guard let did = backend.builtInDisplayID() else {
            return .failure(.builtInDisplayUnavailable)
        }
        let cap = backend.gammaTableCapacity(displayID: did)
        let table = EyeCareGammaMath.buildTable(capacity: cap, preset: preferences.gammaPreset)
        guard backend.applyGammaTable(displayID: did, table: table) else {
            isGammaLUTApplied = false
            return .failure(.gammaTableApplyFailed)
        }
        isGammaLUTApplied = true
        lastStatusMessage = "已启用零闪屏护眼（\(preferences.gammaPreset.shortLabel) · 原生 F1/F2 硬件调光）"
        return .success(())
    }

    private func reconcileOnQueue(allowPresetSwitch: Bool) {
        guard !isStopped else { return }
        guard let did = backend.builtInDisplayID() else {
            activePresetIndex = -1
            activePresetName = nil
            isOnAppleDisplay600 = false
            isGammaLUTApplied = false
            legacyPresetCount = 0
            emitStateOnQueue()
            return
        }

        let info = inspectPresetsOnQueue(displayID: did)
        if preferences.isEnabled {
            if allowPresetSwitch && preferences.autoSwitchToAppleDisplay600,
               let targetIdx = info.apple600Idx,
               Int32(targetIdx) != activePresetIndex {
                _ = backend.activatePreset(displayID: did, index: targetIdx)
                _ = inspectPresetsOnQueue(displayID: did)
            }
            // Check 10% shadow sample (distinguishes purePower22 ~0.073 from identity ~0.100 without touching 50% mid-grey)
            let expectedSample = EyeCareGammaMath.expectedCheckValue(preset: preferences.gammaPreset)
            let currentSample = backend.readGammaSample(displayID: did, fraction: EyeCareGammaMath.driftCheckFraction)
            if currentSample == nil || abs(currentSample! - expectedSample) > 0.008 {
                _ = applyCurrentGammaOnQueue()
            } else {
                isGammaLUTApplied = true
            }
        } else {
            isGammaLUTApplied = false
        }
        emitStateOnQueue()
    }

    private func cleanLegacyPresetsOnQueue() -> Int {
        guard let did = backend.builtInDisplayID() else { return 0 }
        let info = inspectPresetsOnQueue(displayID: did)
        guard !info.legacySlots.isEmpty else { return 0 }

        var switchedAway = false
        if info.legacySlots.contains(where: { Int32($0.index) == activePresetIndex }) {
            let restoreIdx = info.apple600Idx ?? EyeCareLegacyConfig.appleDisplay600FallbackIndex
            if backend.activatePreset(displayID: did, index: restoreIdx) {
                switchedAway = true
            }
        }

        var removed = 0
        for slot in info.legacySlots {
            if backend.invalidatePreset(displayID: did, index: slot.index) {
                removed += 1
            }
        }

        _ = inspectPresetsOnQueue(displayID: did)
        if switchedAway && preferences.isEnabled {
            _ = applyCurrentGammaOnQueue()
            scheduleSettleReapplyOnQueue()
        }
        lastStatusMessage = removed > 0 ? "已清理 \(removed) 个旧版阶梯预置槽位" : "无旧版阶梯预置需要清理"
        return removed
    }

    private func scheduleSettleReapplyOnQueue() {
        cancelSettleWorkOnQueue()
        for delay in settleDelays where delay > 0 {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isStopped, self.preferences.isEnabled else { return }
                self.reconcileOnQueue(allowPresetSwitch: false)
            }
            settleWorkItems.append(work)
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func cancelSettleWorkOnQueue() {
        for item in settleWorkItems {
            item.cancel()
        }
        settleWorkItems.removeAll()
    }

    private func emitStateOnQueue() {
        let next = EyeCareBrightnessUIState(
            isEnabled: preferences.isEnabled,
            gammaPreset: preferences.gammaPreset,
            autoSwitchToAppleDisplay600: preferences.autoSwitchToAppleDisplay600,
            activePresetIndex: activePresetIndex,
            activePresetName: activePresetName,
            isOnAppleDisplay600: isOnAppleDisplay600,
            isGammaLUTApplied: isGammaLUTApplied,
            legacyPresetCount: legacyPresetCount,
            lastStatusMessage: lastStatusMessage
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
