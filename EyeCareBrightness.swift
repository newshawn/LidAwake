import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ObjectiveC

// MARK: - Eye-Care Stepped Brightness Models

enum EyeCareBrightnessConfig {
    static let presetNamePrefix = "LidAwake 护眼 (P3-D65) · "

    /// 36 carefully spaced steps within macOS's verified hardware preset range (48..600 nits)
    /// fitting cleanly into macOS's 40 writable user preset slots (#11..#50) without touching existing user presets:
    /// - 48 nits: exact Apple Digital Cinema P3-D65 hardware reference floor
    /// - 50..240 nits: 10-nit steps (20 levels, fine control across indoor & bright-room range)
    /// - 260..500 nits: 20-nit steps (13 levels, perceptually matched at higher luminance)
    /// - 550, 600 nits: 2 top daylight levels (full M5 SDR ceiling)
    static let defaultNitsLadder: [Int] = {
        var levels: [Int] = [48]
        var n = 50
        while n <= 240 {
            levels.append(n)
            n += 10
        }
        n = 260
        while n <= 500 {
            levels.append(n)
            n += 20
        }
        levels.append(550)
        levels.append(600)
        return levels
    }()

    static let defaultInitialNits = 150

    static func presetName(forNits nits: Int) -> String {
        "\(presetNamePrefix)\(nits) nits"
    }

    static func parseNits(fromPresetName name: String) -> Int? {
        guard name.hasPrefix(presetNamePrefix) else { return nil }
        let suffix = name.dropFirst(presetNamePrefix.count)
            .replacingOccurrences(of: " nits", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let val = Int(suffix), val > 0, val <= 1600 else { return nil }
        return val
    }
}

struct EyeCarePresetSlot: Equatable {
    var presetIndex: UInt32
    var nits: Int
    var name: String
}

struct EyeCareBrightnessPreferences: Codable, Equatable {
    var isEnabled: Bool = false
    var lastTargetNits: Int = EyeCareBrightnessConfig.defaultInitialNits
    var previousNonEyeCarePresetIndex: Int? = nil
}

enum EyeCareBrightnessError: LocalizedError, Equatable {
    case builtInDisplayUnavailable
    case insufficientPresetSlots(needed: Int, available: Int)
    case presetCreationFailed(String)
    case accessibilityPermissionDenied
    case eventTapCreationFailed

    var errorDescription: String? {
        switch self {
        case .builtInDisplayUnavailable:
            return "未检测到支持参考预置的内置显示屏。"
        case .insufficientPresetSlots(let needed, let available):
            return "系统可写预置槽位不足（需要 \(needed) 个，当前仅剩 \(available) 个空闲槽位）。请先在「系统设置 → 显示器 → 预置」中删除部分闲置自定义预置。"
        case .presetCreationFailed(let detail):
            return "写入护眼阶梯预置失败：\(detail)"
        case .accessibilityPermissionDenied:
            return "缺少「辅助功能」权限，无法接管内置屏 F1/F2 亮度键（仍可通过菜单切档）。"
        case .eventTapCreationFailed:
            return "无法创建亮度键监听事件通道，请确认已授予「辅助功能」权限。"
        }
    }
}

struct EyeCareBrightnessUIState: Equatable {
    var isEnabled: Bool = false
    var isInstalled: Bool = false
    var installedSlots: [EyeCarePresetSlot] = []
    var activeNits: Int? = nil
    var activePresetIndex: Int32 = -1
    var isInEyeCareMode: Bool = false
    var isKeyTapActive: Bool = false
    var needsAccessibilityPermission: Bool = false
    var isInstalling: Bool = false
    var installProgress: (done: Int, total: Int)? = nil
    var lastStatusMessage: String? = nil

    static func == (lhs: EyeCareBrightnessUIState, rhs: EyeCareBrightnessUIState) -> Bool {
        lhs.isEnabled == rhs.isEnabled &&
        lhs.isInstalled == rhs.isInstalled &&
        lhs.installedSlots == rhs.installedSlots &&
        lhs.activeNits == rhs.activeNits &&
        lhs.activePresetIndex == rhs.activePresetIndex &&
        lhs.isInEyeCareMode == rhs.isInEyeCareMode &&
        lhs.isKeyTapActive == rhs.isKeyTapActive &&
        lhs.needsAccessibilityPermission == rhs.needsAccessibilityPermission &&
        lhs.isInstalling == rhs.isInstalling &&
        lhs.installProgress?.done == rhs.installProgress?.done &&
        lhs.installProgress?.total == rhs.installProgress?.total &&
        lhs.lastStatusMessage == rhs.lastStatusMessage
    }
}

// MARK: - Media Key Filter (Pure & Testable)

enum BrightnessKeyAction: Equatable {
    case stepUp
    case stepDown
}

enum BrightnessMediaKeyParser {
    // IOKit/hidsystem/ev_keymap.h constants
    static let nxKeyTypeBrightnessUp: Int = 2
    static let nxKeyTypeBrightnessDown: Int = 3
    static let nxKeyStateDown: Int = 0x0A
    static let systemDefinedSubtypeAuxControlButtons: Int16 = 8

    static func parse(subtype: Int16, data1: Int) -> BrightnessKeyAction? {
        guard subtype == systemDefinedSubtypeAuxControlButtons else { return nil }
        let keyCode = (data1 & 0xFFFF0000) >> 16
        let keyFlags = data1 & 0x0000FFFF
        let keyState = (keyFlags & 0xFF00) >> 8
        guard keyState == nxKeyStateDown else { return nil }

        if keyCode == nxKeyTypeBrightnessUp {
            return .stepUp
        }
        if keyCode == nxKeyTypeBrightnessDown {
            return .stepDown
        }
        return nil
    }
}

// MARK: - Display Preset & Key Tap Backend Protocols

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
    func writeEyeCarePreset(displayID: CGDirectDisplayID, index: UInt32, nits: Int, visibleInSystemMenu: Bool) -> Bool
    func invalidatePreset(displayID: CGDirectDisplayID, index: UInt32) -> Bool
    func isMouseOnDisplay(_ displayID: CGDirectDisplayID) -> Bool
    func isAccessibilityTrusted(prompt: Bool) -> Bool
    func startBrightnessKeyTap(handler: @escaping (BrightnessKeyAction) -> Bool) -> Bool
    func stopBrightnessKeyTap()
}

// MARK: - Live CoreDisplay / MonitorPanel Backend

final class LiveEyeCareDisplayBackend: EyeCareDisplayBackend {
    private typealias GetPresetCountFn = @convention(c) (CGDirectDisplayID) -> UInt32
    private typealias GetActivePresetFn = @convention(c) (CGDirectDisplayID) -> Int32
    private typealias SetActivePresetFn = @convention(c) (CGDirectDisplayID, UInt32) -> Int32
    private typealias IsPresetValidFn = @convention(c) (CGDirectDisplayID, UInt32) -> Bool
    private typealias IsPresetWritableFn = @convention(c) (CGDirectDisplayID, UInt32) -> Bool
    private typealias CopyPresetDataFn = @convention(c) (CGDirectDisplayID, UInt32) -> Unmanaged<CFDictionary>?

    private typealias MakeValidWithSettingsIMP = @convention(c) (AnyObject, Selector, NSDictionary) -> ObjCBool
    private typealias MakeInvalidIMP = @convention(c) (AnyObject, Selector) -> Void

    private let cdHandle: UnsafeMutableRawPointer?
    private let mpHandle: UnsafeMutableRawPointer?
    private let getPresetCountFn: GetPresetCountFn?
    private let getActivePresetFn: GetActivePresetFn?
    private let setActivePresetFn: SetActivePresetFn?
    private let isPresetValidFn: IsPresetValidFn?
    private let isPresetWritableFn: IsPresetWritableFn?
    private let copyPresetDataFn: CopyPresetDataFn?

    private let tapLock = NSLock()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var keyHandler: ((BrightnessKeyAction) -> Bool)?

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
        stopBrightnessKeyTap()
    }

    func builtInDisplayID() -> CGDirectDisplayID? {
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &displayIDs, &count) == .success else { return nil }
        for i in 0..<Int(count) {
            let did = displayIDs[i]
            if CGDisplayIsBuiltin(did) != 0 {
                if let cnt = getPresetCountFn?(did), cnt > 0 {
                    return did
                }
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

    /// Finds the built-in Digital Cinema (P3-D65) template (typically index 7) as the base preset.
    private func baseDigitalCinemaTemplate(displayID: CGDirectDisplayID) -> [String: Any]? {
        guard let copyData = copyPresetDataFn else { return nil }
        let presets = listPresets(displayID: displayID)
        if let dc = presets.first(where: { $0.isValid && !$0.isWritable && $0.name == "Digital Cinema (P3-D65)" }),
           let dict = copyData(displayID, dc.index)?.takeRetainedValue() as? [String: Any] {
            return dict
        }
        // Fallback to any valid preset with P3-D65
        if let any = presets.first(where: { $0.isValid && $0.name.contains("Digital Cinema (P3-D65)") }),
           let dict = copyData(displayID, any.index)?.takeRetainedValue() as? [String: Any] {
            return dict
        }
        return nil
    }

    func writeEyeCarePreset(displayID: CGDirectDisplayID, index: UInt32, nits: Int, visibleInSystemMenu: Bool) -> Bool {
        guard let slotObj = mpPresetObject(displayID: displayID, index: index),
              var dict = baseDigitalCinemaTemplate(displayID: displayID) else {
            return false
        }

        dict["PresetUniqueID"] = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        dict["PresetName"] = EyeCareBrightnessConfig.presetName(forNits: nits)
        dict["PresetDescription"] = "LidAwake 护眼阶梯预置：Pure Power Gamma 2.6 + 关闭动态对比与 HDR，硬件固定 \(nits) 尼特。"
        dict["PresetTimeStamp"] = floor(Date().timeIntervalSince1970)
        dict["PresetValid"] = 1
        dict["PresetOrigin"] = 1
        dict["PresetHostVisibleByDefault"] = visibleInSystemMenu ? 1 : 0

        // Eye-care core: Pure Power Gamma 2.6 + no dynamic contrast / HDR flash
        dict["PresetGTFgamma"] = 2.6
        dict["PresetGammaAd"] = 2.6
        dict["PresetPurePowerGamma"] = 2.6
        dict["PresetContrastEnhancementMin"] = 1
        dict["PresetContrastEnhancementMax"] = 1
        dict["PresetHostAllowAppleLook"] = 0
        dict["PresetHostDisableAutoBlackLevel"] = 1
        dict["PresetHostDisableAutoBrightness"] = 1
        dict["PresetHostDisableHDRToneMapping"] = 1
        dict["PresetHostGammaContrastPrevention"] = 0
        dict["PresetHostAlwaysRequestMaxHeadroom"] = 1

        // Exact hardware target luminance
        dict["PresetMaxSDRLuminance"] = nits
        dict["PresetMaxHDRLuminance"] = nits
        dict["PresetHostDefaultSliderBrightness"] = nits
        dict["PresetHostMinSliderBrightness"] = nits
        dict["PresetHostMaxSliderBrightness"] = nits

        let sel = NSSelectorFromString("makeValidWithSettings:")
        guard let method = class_getInstanceMethod(object_getClass(slotObj), sel) else { return false }
        let imp = unsafeBitCast(method_getImplementation(method), to: MakeValidWithSettingsIMP.self)
        let ok = imp(slotObj, sel, dict as NSDictionary).boolValue
        return ok && (isPresetValidFn?(displayID, index) ?? false)
    }

    func invalidatePreset(displayID: CGDirectDisplayID, index: UInt32) -> Bool {
        guard let slotObj = mpPresetObject(displayID: displayID, index: index) else { return false }
        let sel = NSSelectorFromString("makeInvalid")
        guard let method = class_getInstanceMethod(object_getClass(slotObj), sel) else { return false }
        let imp = unsafeBitCast(method_getImplementation(method), to: MakeInvalidIMP.self)
        imp(slotObj, sel)
        return !(isPresetValidFn?(displayID, index) ?? true)
    }

    func isMouseOnDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        guard let event = CGEvent(source: nil) else { return true }
        let loc = event.location
        let bounds = CGDisplayBounds(displayID)
        return bounds.contains(loc)
    }

    func isAccessibilityTrusted(prompt: Bool) -> Bool {
        if prompt {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(opts)
        }
        return AXIsProcessTrusted()
    }

    func startBrightnessKeyTap(handler: @escaping (BrightnessKeyAction) -> Bool) -> Bool {
        stopBrightnessKeyTap()
        guard isAccessibilityTrusted(prompt: false) else { return false }

        let mask: CGEventMask = (1 << 14) // NX_SYSDEFINED media / brightness keys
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
                if let action = BrightnessMediaKeyParser.parse(subtype: nsEvent.subtype.rawValue, data1: nsEvent.data1) {
                    instance.tapLock.lock()
                    let cb = instance.keyHandler
                    instance.tapLock.unlock()
                    if cb?(action) == true {
                        // Consume brightness key before macOS / BetterDisplay sees it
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
        self.keyHandler = handler
        self.eventTap = tap
        self.runLoopSource = source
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
}

// MARK: - Preferences Store

protocol EyeCarePreferencesStore {
    func load() -> EyeCareBrightnessPreferences?
    func save(_ prefs: EyeCareBrightnessPreferences)
}

final class UserDefaultsEyeCareStore: EyeCarePreferencesStore {
    private let defaults: UserDefaults
    private let key = "lidawake.eyeCareBrightness.preferences.v1"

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

// MARK: - Eye-Care Stepped Brightness Controller

final class EyeCareBrightnessController {
    private let queue = DispatchQueue(label: "com.local.lidawake.eyecare", qos: .userInitiated)
    private let backend: EyeCareDisplayBackend
    private let store: EyeCarePreferencesStore
    private let ladder: [Int]
    private let debounceSeconds: TimeInterval
    private let deliverOnMainQueue: Bool

    // Protected by `queue`:
    private var preferences: EyeCareBrightnessPreferences
    private var installedSlots: [EyeCarePresetSlot] = []
    private var currentTargetNits: Int?
    private var activePresetIndex: Int32 = -1
    private var isKeyTapActive = false
    private var needsAccessibility = false
    private var isInstalling = false
    private var installProgress: (done: Int, total: Int)?
    private var lastStatusMessage: String?
    private var pendingSwitchWork: DispatchWorkItem?
    private var isStopped = false

    // Fast lock-protected view for synchronous CGEventTap callback on Main RunLoop
    private let tapLock = NSLock()
    private var tapEnabled = false
    private var tapDisplayID: CGDirectDisplayID?
    private var tapSlots: [EyeCarePresetSlot] = []
    private var tapCurrentIndex: Int = 0

    private let stateLock = NSLock()
    private var cachedState = EyeCareBrightnessUIState()

    var onStateChanged: ((EyeCareBrightnessUIState) -> Void)?
    var onHUDFeedback: ((Int, Int, Int) -> Void)? // (nits, stepIdx, totalSteps)
    var onInstallProgressHUD: ((Int, Int, Int) -> Void)? // (done, total, currentNits)

    init(
        backend: EyeCareDisplayBackend = LiveEyeCareDisplayBackend(),
        store: EyeCarePreferencesStore = UserDefaultsEyeCareStore(),
        ladder: [Int] = EyeCareBrightnessConfig.defaultNitsLadder,
        debounceSeconds: TimeInterval = 0.08,
        deliverOnMainQueue: Bool = true
    ) {
        self.backend = backend
        self.store = store
        self.ladder = ladder.sorted()
        self.debounceSeconds = debounceSeconds
        self.deliverOnMainQueue = deliverOnMainQueue
        self.preferences = store.load() ?? EyeCareBrightnessPreferences()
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
            self?.refreshOnQueue(reconcileKeyTap: true)
        }
    }

    func stop() {
        queue.sync {
            guard !isStopped else { return }
            isStopped = true
            pendingSwitchWork?.cancel()
            pendingSwitchWork = nil
            stopKeyTapOnQueue()
        }
    }

    func refresh() {
        queue.async { [weak self] in
            self?.refreshOnQueue(reconcileKeyTap: true)
        }
    }

    /// Installs the full 36-step hidden preset ladder into free writable slots without touching existing user presets.
    func installLadderAndEnable(completion: ((Result<Int, EyeCareBrightnessError>) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            let result = self.installLadderOnQueue()
            if case .success = result {
                self.enableEyeCareModeOnQueue()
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

    /// Enables/disables Eye-Care Stepped Mode. If disabling, restores the previous non-Eye-Care preset (e.g. Apple Display P3-600).
    func setEnabled(_ enabled: Bool, completion: ((Result<Void, EyeCareBrightnessError>) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, !self.isStopped, !self.isInstalling else { return }
            let res: Result<Void, EyeCareBrightnessError>
            if enabled {
                if self.installedSlots.count < self.ladder.count {
                    let installRes = self.installLadderOnQueue()
                    switch installRes {
                    case .success:
                        res = self.enableEyeCareModeOnQueue()
                    case .failure(let err):
                        res = .failure(err)
                    }
                } else {
                    res = self.enableEyeCareModeOnQueue()
                }
            } else {
                self.disableEyeCareModeOnQueue()
                res = .success(())
            }
            self.emitStateOnQueue()
            if let completion {
                if self.deliverOnMainQueue {
                    DispatchQueue.main.async { completion(res) }
                } else {
                    completion(res)
                }
            }
        }
    }

    func selectNits(_ targetNits: Int) {
        queue.async { [weak self] in
            self?.selectNitsOnQueue(targetNits, immediate: true)
        }
    }

    func stepBrightness(_ action: BrightnessKeyAction) {
        queue.async { [weak self] in
            self?.stepBrightnessOnQueue(action, immediate: true)
        }
    }

    /// Removes all LidAwake-created Eye-Care presets cleanly and restores the previous system preset.
    func uninstallLadder(completion: ((Int) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            let removed = self.uninstallLadderOnQueue()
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

    func refreshSyncForTesting() { refreshOnQueue(reconcileKeyTap: true) }
    func installLadderSyncForTesting() -> Result<Int, EyeCareBrightnessError> {
        let r = installLadderOnQueue()
        emitStateOnQueue()
        return r
    }
    func enableSyncForTesting() -> Result<Void, EyeCareBrightnessError> {
        let r = enableEyeCareModeOnQueue()
        emitStateOnQueue()
        return r
    }
    func disableSyncForTesting() {
        disableEyeCareModeOnQueue()
        emitStateOnQueue()
    }
    func uninstallSyncForTesting() -> Int {
        let r = uninstallLadderOnQueue()
        emitStateOnQueue()
        return r
    }
    func handleKeyActionSyncForTesting(_ action: BrightnessKeyAction) -> Bool {
        handleBrightnessKeyFromTap(action)
    }

    // MARK: - Internal Queue Logic

    private func scanInstalledSlotsOnQueue(displayID: CGDirectDisplayID) -> [EyeCarePresetSlot] {
        let all = backend.listPresets(displayID: displayID)
        var slots: [EyeCarePresetSlot] = []
        for p in all where p.isValid && p.isWritable {
            if let nits = EyeCareBrightnessConfig.parseNits(fromPresetName: p.name) {
                slots.append(EyeCarePresetSlot(presetIndex: p.index, nits: nits, name: p.name))
            }
        }
        return slots.sorted { $0.nits < $1.nits }
    }

    private func refreshOnQueue(reconcileKeyTap: Bool) {
        guard !isStopped else { return }
        guard let did = backend.builtInDisplayID() else {
            installedSlots = []
            activePresetIndex = -1
            currentTargetNits = nil
            stopKeyTapOnQueue()
            emitStateOnQueue()
            return
        }

        installedSlots = scanInstalledSlotsOnQueue(displayID: did)
        activePresetIndex = backend.activePresetIndex(displayID: did)

        if let matched = installedSlots.first(where: { Int32($0.presetIndex) == activePresetIndex }) {
            currentTargetNits = matched.nits
            preferences.lastTargetNits = matched.nits
            if !preferences.isEnabled {
                preferences.isEnabled = true
                store.save(preferences)
            }
        } else {
            pendingSwitchWork?.cancel()
            pendingSwitchWork = nil
            currentTargetNits = nil
            if preferences.isEnabled {
                // User manually switched to another preset (e.g. Apple Display P3-600) -> reflect truth & stop intercepting keys
                preferences.isEnabled = false
                store.save(preferences)
            }
        }

        if reconcileKeyTap {
            reconcileKeyTapOnQueue(displayID: did)
        }
        syncTapSnapshotOnQueue(displayID: did)
        emitStateOnQueue()
    }

    private func installLadderOnQueue() -> Result<Int, EyeCareBrightnessError> {
        guard let did = backend.builtInDisplayID() else {
            return .failure(.builtInDisplayUnavailable)
        }

        let allPresets = backend.listPresets(displayID: did)
        var existingByNits: [Int: EyeCarePresetSlot] = [:]
        var freeWritableIndices: [UInt32] = []

        for p in allPresets where p.isWritable {
            if p.isValid {
                if let nits = EyeCareBrightnessConfig.parseNits(fromPresetName: p.name) {
                    existingByNits[nits] = EyeCarePresetSlot(presetIndex: p.index, nits: nits, name: p.name)
                }
            } else {
                freeWritableIndices.append(p.index)
            }
        }

        let missingNits = ladder.filter { existingByNits[$0] == nil }
        if missingNits.count > freeWritableIndices.count {
            return .failure(.insufficientPresetSlots(needed: missingNits.count, available: freeWritableIndices.count))
        }

        if !missingNits.isEmpty {
            isInstalling = true
            installProgress = (0, missingNits.count)
            emitStateOnQueue()
        }
        defer {
            isInstalling = false
            installProgress = nil
        }

        var createdCount = 0
        for (idx, nits) in missingNits.enumerated() {
            let slotIdx = freeWritableIndices[idx]
            let ok = backend.writeEyeCarePreset(
                displayID: did,
                index: slotIdx,
                nits: nits,
                visibleInSystemMenu: false
            )
            guard ok else {
                installedSlots = scanInstalledSlotsOnQueue(displayID: did)
                syncTapSnapshotOnQueue(displayID: did)
                return .failure(.presetCreationFailed("写入 \(nits) 尼特到槽位 #\(slotIdx) 失败"))
            }
            createdCount += 1
            installProgress = (createdCount, missingNits.count)
            emitStateOnQueue()
            notifyInstallProgressHUD(done: createdCount, total: missingNits.count, nits: nits)
        }

        installedSlots = scanInstalledSlotsOnQueue(displayID: did)
        lastStatusMessage = "已就绪 \(installedSlots.count) 档护眼预置（\(installedSlots.first?.nits ?? 48)~\(installedSlots.last?.nits ?? 600) 尼特）"
        syncTapSnapshotOnQueue(displayID: did)
        return .success(createdCount)
    }

    @discardableResult
    private func enableEyeCareModeOnQueue() -> Result<Void, EyeCareBrightnessError> {
        guard let did = backend.builtInDisplayID() else {
            return .failure(.builtInDisplayUnavailable)
        }
        if installedSlots.isEmpty {
            installedSlots = scanInstalledSlotsOnQueue(displayID: did)
        }
        guard !installedSlots.isEmpty else {
            return .failure(.presetCreationFailed("尚未安装护眼阶梯预置"))
        }

        // Remember current non-Eye-Care preset so disabling restores it cleanly
        let curr = backend.activePresetIndex(displayID: did)
        if !installedSlots.contains(where: { Int32($0.presetIndex) == curr }) && curr >= 0 {
            preferences.previousNonEyeCarePresetIndex = Int(curr)
        }

        let targetSlot = nearestSlot(to: preferences.lastTargetNits) ?? installedSlots[0]
        guard backend.activatePreset(displayID: did, index: targetSlot.presetIndex) else {
            return .failure(.presetCreationFailed("激活 \(targetSlot.nits) 尼特护眼预置失败"))
        }
        activePresetIndex = Int32(targetSlot.presetIndex)
        currentTargetNits = targetSlot.nits
        preferences.lastTargetNits = targetSlot.nits
        preferences.isEnabled = true
        store.save(preferences)

        syncTapSnapshotOnQueue(displayID: did)
        reconcileKeyTapOnQueue(displayID: did)

        if needsAccessibility {
            lastStatusMessage = "已切至 \(targetSlot.nits) 尼特（授权辅助功能后即可用 F1/F2 调档）"
            return .failure(.accessibilityPermissionDenied)
        }
        lastStatusMessage = "护眼阶梯已开启：\(targetSlot.nits) 尼特（F1/F2 实时硬件调档）"
        return .success(())
    }

    private func disableEyeCareModeOnQueue() {
        pendingSwitchWork?.cancel()
        pendingSwitchWork = nil
        preferences.isEnabled = false
        store.save(preferences)
        stopKeyTapOnQueue()

        if let did = backend.builtInDisplayID() {
            let curr = backend.activePresetIndex(displayID: did)
            if installedSlots.contains(where: { Int32($0.presetIndex) == curr }) {
                // Restore previously active preset (default fallback: index 1 = Apple Display P3-600 nits)
                let restoreIdx = UInt32(max(0, preferences.previousNonEyeCarePresetIndex ?? 1))
                _ = backend.activatePreset(displayID: did, index: restoreIdx)
                activePresetIndex = Int32(restoreIdx)
            }
            syncTapSnapshotOnQueue(displayID: did)
        }
        currentTargetNits = nil
        lastStatusMessage = "已退出护眼阶梯，恢复原显示预置"
    }

    private func uninstallLadderOnQueue() -> Int {
        disableEyeCareModeOnQueue()
        guard let did = backend.builtInDisplayID() else { return 0 }
        let owned = scanInstalledSlotsOnQueue(displayID: did)
        var removed = 0
        for slot in owned {
            if backend.invalidatePreset(displayID: did, index: slot.presetIndex) {
                removed += 1
            }
        }
        installedSlots = scanInstalledSlotsOnQueue(displayID: did)
        syncTapSnapshotOnQueue(displayID: did)
        lastStatusMessage = removed > 0 ? "已清理 \(removed) 个护眼阶梯预置" : "当前无已安装的护眼阶梯预置"
        return removed
    }

    private func selectNitsOnQueue(_ targetNits: Int, immediate: Bool) {
        guard let did = backend.builtInDisplayID(), !installedSlots.isEmpty else { return }
        guard let slot = nearestSlot(to: targetNits) else { return }

        if !preferences.isEnabled {
            let curr = backend.activePresetIndex(displayID: did)
            if !installedSlots.contains(where: { Int32($0.presetIndex) == curr }) && curr >= 0 {
                preferences.previousNonEyeCarePresetIndex = Int(curr)
            }
            preferences.isEnabled = true
        }
        currentTargetNits = slot.nits
        preferences.lastTargetNits = slot.nits
        store.save(preferences)
        syncTapSnapshotOnQueue(displayID: did)
        reconcileKeyTapOnQueue(displayID: did)

        let slotIdx = installedSlots.firstIndex(of: slot) ?? 0
        notifyHUD(nits: slot.nits, stepIdx: slotIdx, total: installedSlots.count)

        if immediate || debounceSeconds <= 0 {
            pendingSwitchWork?.cancel()
            pendingSwitchWork = nil
            _ = backend.activatePreset(displayID: did, index: slot.presetIndex)
            activePresetIndex = Int32(slot.presetIndex)
            emitStateOnQueue()
        } else {
            scheduleCoalescedSwitchOnQueue(displayID: did, slot: slot)
            emitStateOnQueue()
        }
    }

    private func stepBrightnessOnQueue(_ action: BrightnessKeyAction, immediate: Bool) {
        guard !installedSlots.isEmpty else { return }
        let baseNits = currentTargetNits ?? preferences.lastTargetNits
        let currIdx = installedSlots.firstIndex(where: { $0.nits == baseNits })
            ?? (nearestSlot(to: baseNits).flatMap { installedSlots.firstIndex(of: $0) } ?? 0)
        let nextIdx: Int
        switch action {
        case .stepUp:
            nextIdx = min(installedSlots.count - 1, currIdx + 1)
        case .stepDown:
            nextIdx = max(0, currIdx - 1)
        }
        let targetSlot = installedSlots[nextIdx]
        selectNitsOnQueue(targetSlot.nits, immediate: immediate)
    }

    private func scheduleCoalescedSwitchOnQueue(displayID: CGDirectDisplayID, slot: EyeCarePresetSlot) {
        pendingSwitchWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopped, self.preferences.isEnabled else { return }
            _ = self.backend.activatePreset(displayID: displayID, index: slot.presetIndex)
            self.activePresetIndex = Int32(slot.presetIndex)
            self.emitStateOnQueue()
        }
        pendingSwitchWork = work
        queue.asyncAfter(deadline: .now() + debounceSeconds, execute: work)
    }

    /// Runs synchronously on Main RunLoop inside CGEventTap callback; must be O(1) and non-blocking!
    private func handleBrightnessKeyFromTap(_ action: BrightnessKeyAction) -> Bool {
        tapLock.lock()
        let enabled = tapEnabled
        let did = tapDisplayID
        let slots = tapSlots
        var idx = tapCurrentIndex
        tapLock.unlock()

        guard enabled, let did, !slots.isEmpty else { return false }
        // Multi-display courtesy: if mouse is on an external monitor, let BetterDisplay handle DDC brightness!
        guard backend.isMouseOnDisplay(did) else { return false }

        // If user manually switched away from Eye-Care preset in System Settings, step aside immediately
        let liveActive = backend.activePresetIndex(displayID: did)
        if liveActive >= 0 && !slots.contains(where: { Int32($0.presetIndex) == liveActive }) {
            tapLock.lock()
            tapEnabled = false
            tapLock.unlock()
            queue.async { [weak self] in
                self?.refreshOnQueue(reconcileKeyTap: true)
            }
            return false
        }

        switch action {
        case .stepUp:
            idx = min(slots.count - 1, idx + 1)
        case .stepDown:
            idx = max(0, idx - 1)
        }

        tapLock.lock()
        tapCurrentIndex = idx
        tapLock.unlock()

        let targetSlot = slots[idx]
        notifyHUD(nits: targetSlot.nits, stepIdx: idx, total: slots.count)

        queue.async { [weak self] in
            guard let self, !self.isStopped, self.preferences.isEnabled else { return }
            self.currentTargetNits = targetSlot.nits
            self.preferences.lastTargetNits = targetSlot.nits
            self.store.save(self.preferences)
            if self.debounceSeconds <= 0 {
                self.pendingSwitchWork?.cancel()
                self.pendingSwitchWork = nil
                _ = self.backend.activatePreset(displayID: did, index: targetSlot.presetIndex)
                self.activePresetIndex = Int32(targetSlot.presetIndex)
            } else {
                self.scheduleCoalescedSwitchOnQueue(displayID: did, slot: targetSlot)
            }
            self.emitStateOnQueue()
        }
        return true
    }

    private func reconcileKeyTapOnQueue(displayID: CGDirectDisplayID) {
        guard preferences.isEnabled, !installedSlots.isEmpty else {
            stopKeyTapOnQueue()
            return
        }
        if isKeyTapActive {
            needsAccessibility = false
            return
        }
        let trusted = backend.isAccessibilityTrusted(prompt: false)
        guard trusted else {
            needsAccessibility = true
            isKeyTapActive = false
            return
        }
        needsAccessibility = false
        let started = backend.startBrightnessKeyTap { [weak self] action in
            self?.handleBrightnessKeyFromTap(action) ?? false
        }
        isKeyTapActive = started
    }

    private func stopKeyTapOnQueue() {
        backend.stopBrightnessKeyTap()
        isKeyTapActive = false
        needsAccessibility = false
        tapLock.lock()
        tapEnabled = false
        tapLock.unlock()
    }

    private func syncTapSnapshotOnQueue(displayID: CGDirectDisplayID) {
        let activeNits = currentTargetNits ?? preferences.lastTargetNits
        let idx = installedSlots.firstIndex(where: { $0.nits == activeNits })
            ?? (nearestSlot(to: activeNits).flatMap { installedSlots.firstIndex(of: $0) } ?? 0)
        tapLock.lock()
        tapEnabled = preferences.isEnabled && !installedSlots.isEmpty
        tapDisplayID = displayID
        tapSlots = installedSlots
        tapCurrentIndex = idx
        tapLock.unlock()
    }

    private func nearestSlot(to nits: Int) -> EyeCarePresetSlot? {
        installedSlots.min { abs($0.nits - nits) < abs($1.nits - nits) }
    }

    private func notifyHUD(nits: Int, stepIdx: Int, total: Int) {
        guard let cb = onHUDFeedback else { return }
        if deliverOnMainQueue {
            DispatchQueue.main.async { cb(nits, stepIdx, total) }
        } else {
            cb(nits, stepIdx, total)
        }
    }

    private func notifyInstallProgressHUD(done: Int, total: Int, nits: Int) {
        guard let cb = onInstallProgressHUD else { return }
        if deliverOnMainQueue {
            DispatchQueue.main.async { cb(done, total, nits) }
        } else {
            cb(done, total, nits)
        }
    }

    private func emitStateOnQueue() {
        let inMode = installedSlots.contains { Int32($0.presetIndex) == activePresetIndex }
            || (preferences.isEnabled && currentTargetNits != nil)
        let next = EyeCareBrightnessUIState(
            isEnabled: preferences.isEnabled,
            isInstalled: !installedSlots.isEmpty,
            installedSlots: installedSlots,
            activeNits: currentTargetNits,
            activePresetIndex: activePresetIndex,
            isInEyeCareMode: inMode,
            isKeyTapActive: isKeyTapActive,
            needsAccessibilityPermission: needsAccessibility,
            isInstalling: isInstalling,
            installProgress: installProgress,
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

// MARK: - Minimal Translucent Brightness OSD HUD (Zero Idle Overhead)

final class EyeCareBrightnessHUDController {
    private var panel: NSPanel?
    private var titleLabel: NSTextField?
    private var barView: NSView?
    private var fillView: NSView?
    private var hideWorkItem: DispatchWorkItem?

    func show(nits: Int, stepIndex: Int, totalSteps: Int, displayWatts: Double?) {
        hideWorkItem?.cancel()
        let p = ensurePanel()

        let powerSuffix: String
        if let w = displayWatts {
            powerSuffix = " · 屏 \(PowerFormatters.watts(w))"
        } else {
            powerSuffix = ""
        }
        titleLabel?.stringValue = "护眼硬件亮度  \(nits) 尼特\(powerSuffix)"

        let ratio = totalSteps > 1 ? CGFloat(stepIndex) / CGFloat(totalSteps - 1) : 1.0
        if let barView, let fillView {
            let barW = barView.bounds.width
            fillView.frame = NSRect(x: 0, y: 0, width: max(4.0, barW * max(0.0, min(1.0, ratio))), height: barView.bounds.height)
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

    func showInstallProgress(done: Int, total: Int, nits: Int) {
        hideWorkItem?.cancel()
        let p = ensurePanel()
        titleLabel?.stringValue = "写入护眼预置 \(done)/\(total)（\(nits) 尼特）"
        let ratio = total > 0 ? CGFloat(done) / CGFloat(total) : 1.0
        if let barView, let fillView {
            let barW = barView.bounds.width
            fillView.frame = NSRect(x: 0, y: 0, width: max(4.0, barW * max(0.0, min(1.0, ratio))), height: barView.bounds.height)
        }
        positionOnBuiltInScreen(p)
        p.alphaValue = 1.0
        p.orderFrontRegardless()

        let work = DispatchWorkItem { [weak self] in
            self?.dismiss()
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    func dismiss() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        panel?.orderOut(nil)
        panel = nil // Destroy panel completely when hidden for strict zero idle overhead
        titleLabel = nil
        barView = nil
        fillView = nil
    }

    private func ensurePanel() -> NSPanel {
        if let existing = panel { return existing }
        let width: CGFloat = 236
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
        label.frame = NSRect(x: 14, y: 31, width: width - 28, height: 18)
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
        fill.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.92).cgColor
        bar.addSubview(fill)
        effect.addSubview(bar)

        p.contentView = effect
        panel = p
        titleLabel = label
        barView = bar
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
