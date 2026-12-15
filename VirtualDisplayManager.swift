import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ObjectiveC.runtime

// MARK: - Presets & Domain Types

enum VirtualDisplayResolutionPreset: String, CaseIterable, Codable, Equatable {
    case compact1280x800
    case balanced1440x900
    case hd1920x1080

    var logicalWidth: UInt32 {
        switch self {
        case .compact1280x800: return 1280
        case .balanced1440x900: return 1440
        case .hd1920x1080: return 1920
        }
    }

    var logicalHeight: UInt32 {
        switch self {
        case .compact1280x800: return 800
        case .balanced1440x900: return 900
        case .hd1920x1080: return 1080
        }
    }

    /// 2x HiDPI backing pixel width
    var physicalWidth: UInt32 { logicalWidth * 2 }

    /// 2x HiDPI backing pixel height
    var physicalHeight: UInt32 { logicalHeight * 2 }

    var shortLabel: String {
        "\(logicalWidth)×\(logicalHeight)"
    }

    var menuTitle: String {
        switch self {
        case .compact1280x800: return "1280 × 800（手机大字 · 省电）"
        case .balanced1440x900: return "1440 × 900（推荐 · 均衡）"
        case .hd1920x1080: return "1920 × 1080（16:9 · 高清）"
        }
    }

    /// Nominal physical size (mm) matching ~220 PPI Retina density so macOS treats it cleanly as HiDPI.
    var sizeInMillimeters: CGSize {
        let ppi = 220.0
        let widthMM = Double(physicalWidth) / ppi * 25.4
        let heightMM = Double(physicalHeight) / ppi * 25.4
        return CGSize(width: round(widthMM), height: round(heightMM))
    }

    static var maxPhysicalWidth: UInt32 {
        allCases.map(\.physicalWidth).max() ?? 3840
    }

    static var maxPhysicalHeight: UInt32 {
        allCases.map(\.physicalHeight).max() ?? 2160
    }
}

enum VirtualDisplayRefreshRate: Int, CaseIterable, Codable, Equatable {
    case hz60 = 60
    case hz30 = 30

    var hertz: Double { Double(rawValue) }

    var shortLabel: String { "\(rawValue)Hz" }

    var menuTitle: String {
        switch self {
        case .hz60: return "60 Hz（推荐 · 流畅）"
        case .hz30: return "30 Hz（省电 · 低帧率）"
        }
    }
}

struct VirtualDisplaySpec: Codable, Equatable {
    var resolution: VirtualDisplayResolutionPreset = .balanced1440x900
    var refreshRate: VirtualDisplayRefreshRate = .hz60

    var shortDescription: String {
        "\(resolution.shortLabel) HiDPI @ \(refreshRate.shortLabel)"
    }
}

enum VirtualDisplayError: LocalizedError, Equatable {
    case apiUnavailable
    case creationFailed
    case applySettingsFailed

    var errorDescription: String? {
        switch self {
        case .apiUnavailable:
            return "当前 macOS 版本不支持原生虚拟屏接口（CGVirtualDisplay 不可用）。"
        case .creationFailed:
            return "创建合盖虚拟屏失败，请稍后重试。"
        case .applySettingsFailed:
            return "应用虚拟屏分辨率/刷新率配置失败。"
        }
    }
}

enum ClamshellVirtualDisplayMode: String, CaseIterable, Codable, Equatable {
    case off
    case autoOnRemote
    case alwaysOnClosed

    var isEnabled: Bool {
        self != .off
    }

    var menuTitle: String {
        switch self {
        case .off:
            return "关闭"
        case .autoOnRemote:
            return "远控时自动开启（推荐 · 全模式自动关物理屏）"
        case .alwaysOnClosed:
            return "合盖始终开启（仅咖啡因模式合盖）"
        }
    }
}

enum BuiltInDisplaySuppressionKind: String, Codable, Equatable {
    case cgsDisabled
    case dimmedToZero
}

struct BuiltInDisplaySuppressionRecord: Codable, Equatable {
    var displayID: UInt32
    var kind: BuiltInDisplaySuppressionKind
    var previousBrightness: Float? = nil
}

enum BuiltInDisplaySuppressionState: Equatable {
    case none
    case disabledByCGS(displayID: CGDirectDisplayID)
    case dimmedToZero(displayID: CGDirectDisplayID, previousBrightness: Float)

    var isSuppressed: Bool {
        if case .none = self { return false }
        return true
    }

    var suppressedDisplayID: CGDirectDisplayID? {
        switch self {
        case .none:
            return nil
        case .disabledByCGS(let id), .dimmedToZero(let id, _):
            return id
        }
    }

    var persistedRecord: BuiltInDisplaySuppressionRecord? {
        switch self {
        case .none:
            return nil
        case .disabledByCGS(let id):
            return BuiltInDisplaySuppressionRecord(displayID: id, kind: .cgsDisabled, previousBrightness: nil)
        case .dimmedToZero(let id, let prev):
            return BuiltInDisplaySuppressionRecord(displayID: id, kind: .dimmedToZero, previousBrightness: prev)
        }
    }
}

enum VirtualDisplayRuntimeStatus: Equatable {
    case disabled
    case standbyOpenLid
    case standbyNormalMode
    case standbyWaitingForRemote
    case standbyScreenLocked
    case standbyLocalInputOverride(remoteClient: String?)
    case standbyProtectionLocked
    case skippedExternalDisplayPresent
    case active(displayID: CGDirectDisplayID, spec: VirtualDisplaySpec, builtInOff: Bool, remoteClient: String?)
    case failed(String)

    var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    var activeSpec: VirtualDisplaySpec? {
        if case .active(_, let spec, _, _) = self { return spec }
        return nil
    }

    var menuStatusText: String {
        menuStatusText(openLidTakeoverActive: false, keyboardTakeoverRequiresAccessibility: false)
    }

    func menuStatusText(
        openLidTakeoverActive: Bool,
        keyboardTakeoverRequiresAccessibility: Bool
    ) -> String {
        switch self {
        case .disabled:
            return "当前状态：已关闭"
        case .standbyOpenLid:
            return "当前状态：待机（合盖时生效）"
        case .standbyNormalMode:
            return "当前状态：待机（仅咖啡因模式生效）"
        case .standbyWaitingForRemote:
            return "当前状态：待机（远控连入自动挂载并关物理屏）"
        case .standbyScreenLocked:
            return "当前状态：待机（开盖锁屏中，解锁后远控自动切换）"
        case .standbyLocalInputOverride(let client):
            if let client, !client.isEmpty {
                return "当前状态：已恢复物理屏（本地接管中 · 远控：\(client)）"
            }
            return "当前状态：已恢复物理屏（本地接管中，远控断开后重置）"
        case .standbyProtectionLocked:
            return "当前状态：已暂停（保护休眠锁定中）"
        case .skippedExternalDisplayPresent:
            return "当前状态：已跳过（检测到其他外接/虚拟屏）"
        case .active(_, let spec, let builtInOff, let remoteClient):
            var parts = [spec.shortDescription]
            if builtInOff {
                parts.append("物理屏已关")
            }
            if let remoteClient, !remoteClient.isEmpty {
                parts.append("远控：\(remoteClient)")
            }
            if openLidTakeoverActive && keyboardTakeoverRequiresAccessibility {
                parts.append("点击/滚轮可本地接管，按键接管需辅助功能权限")
            }
            return "当前状态：已挂载（\(parts.joined(separator: " · "))）"
        case .failed(let message):
            return "当前状态：异常（\(message)）"
        }
    }
}

// MARK: - Driver Protocol (Testable Abstraction)

protocol VirtualDisplayDriver: AnyObject {
    var activeDisplayID: CGDirectDisplayID? { get }
    var activeSpec: VirtualDisplaySpec? { get }
    var suppressedBuiltInDisplayID: CGDirectDisplayID? { get }
    var isBuiltInDisplaySuppressed: Bool { get }
    var isAvailable: Bool { get }

    @discardableResult
    func createOrUpdate(
        spec: VirtualDisplaySpec,
        suppressBuiltIn: Bool,
        onBeforeBuiltInSuppress: ((BuiltInDisplaySuppressionRecord) -> Void)?,
        onUnexpectedTermination: @escaping () -> Void
    ) -> Result<CGDirectDisplayID, VirtualDisplayError>

    @discardableResult
    func destroy() -> Bool

    @discardableResult
    func restoreBuiltInDisplayIfNeeded(record: BuiltInDisplaySuppressionRecord) -> Bool

    func hasOtherNonBuiltInOnlineDisplay(excluding ownDisplayID: CGDirectDisplayID?) -> Bool
    func hasAnyNonBuiltInOnlineDisplay() -> Bool
}

extension VirtualDisplayDriver {
    @discardableResult
    func createOrUpdate(
        spec: VirtualDisplaySpec,
        onUnexpectedTermination: @escaping () -> Void
    ) -> Result<CGDirectDisplayID, VirtualDisplayError> {
        createOrUpdate(
            spec: spec,
            suppressBuiltIn: true,
            onBeforeBuiltInSuppress: nil,
            onUnexpectedTermination: onUnexpectedTermination
        )
    }
}

// MARK: - Live CoreGraphics Private API Driver

final class LiveCGVirtualDisplayDriver: VirtualDisplayDriver {
    private static let displayName = "LidAwake Virtual"
    private static let vendorID: UInt32 = 0x4C41   // "LA"
    private static let productID: UInt32 = 0x5644  // "VD"
    private static let serialNum: UInt32 = 0x0001

    private let lock = NSLock()
    private let callbackQueue = DispatchQueue(label: "com.local.lidawake.virtualdisplay", qos: .userInitiated)
    private var virtualDisplayObject: AnyObject?
    private var currentDisplayID: CGDirectDisplayID?
    private var currentSpec: VirtualDisplaySpec?
    private var builtInSuppression: BuiltInDisplaySuppressionState = .none
    private var generation: UInt64 = 0

    // Objective-C runtime message-send wrappers for arm64 ABI safety (zero bridging header required)
    private let msgSendPtr: UnsafeMutableRawPointer? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend")

    // CoreGraphics / SkyLight private built-in display enable/disable & DisplayServices brightness fallback
    private typealias ConfigureDisplayEnabledFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    private typealias DSGetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias DSSetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private let configureDisplayEnabledFn: ConfigureDisplayEnabledFn? = {
        let cgHandle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)
        if let sym = cgHandle.flatMap({ dlsym($0, "CGSConfigureDisplayEnabled") }) {
            return unsafeBitCast(sym, to: ConfigureDisplayEnabledFn.self)
        }
        let slHandle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        if let sym = slHandle.flatMap({ dlsym($0, "SLSConfigureDisplayEnabled") }) {
            return unsafeBitCast(sym, to: ConfigureDisplayEnabledFn.self)
        }
        return nil
    }()

    private let dsGetBrightnessFn: DSGetBrightnessFn? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
              let sym = dlsym(h, "DisplayServicesGetBrightness") else { return nil }
        return unsafeBitCast(sym, to: DSGetBrightnessFn.self)
    }()

    private let dsSetBrightnessFn: DSSetBrightnessFn? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
              let sym = dlsym(h, "DisplayServicesSetBrightness") else { return nil }
        return unsafeBitCast(sym, to: DSSetBrightnessFn.self)
    }()

    private typealias AllocFn = @convention(c) (UnsafeMutableRawPointer, Selector) -> UnsafeMutableRawPointer?
    private typealias InitFn = @convention(c) (UnsafeMutableRawPointer, Selector) -> UnsafeMutableRawPointer?
    private typealias InitWithObjFn = @convention(c) (UnsafeMutableRawPointer, Selector, UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?
    private typealias InitModeFn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> UnsafeMutableRawPointer?
    private typealias SetObjFn = @convention(c) (UnsafeMutableRawPointer, Selector, UnsafeMutableRawPointer?) -> Void
    private typealias SetUInt32Fn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32) -> Void
    private typealias SetCGSizeFn = @convention(c) (UnsafeMutableRawPointer, Selector, CGSize) -> Void
    private typealias SetCGPointFn = @convention(c) (UnsafeMutableRawPointer, Selector, CGPoint) -> Void
    private typealias GetUInt32Fn = @convention(c) (UnsafeMutableRawPointer, Selector) -> UInt32
    private typealias ApplySettingsFn = @convention(c) (UnsafeMutableRawPointer, Selector, UnsafeMutableRawPointer) -> ObjCBool

    deinit {
        destroy()
    }

    var activeDisplayID: CGDirectDisplayID? {
        lock.lock()
        defer { lock.unlock() }
        return currentDisplayID
    }

    var activeSpec: VirtualDisplaySpec? {
        lock.lock()
        defer { lock.unlock() }
        return currentSpec
    }

    var suppressedBuiltInDisplayID: CGDirectDisplayID? {
        lock.lock()
        defer { lock.unlock() }
        return builtInSuppression.suppressedDisplayID
    }

    var isBuiltInDisplaySuppressed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return builtInSuppression.isSuppressed
    }

    var isAvailable: Bool {
        msgSendPtr != nil
            && NSClassFromString("CGVirtualDisplay") != nil
            && NSClassFromString("CGVirtualDisplayDescriptor") != nil
            && NSClassFromString("CGVirtualDisplaySettings") != nil
            && NSClassFromString("CGVirtualDisplayMode") != nil
    }

    @discardableResult
    func createOrUpdate(
        spec: VirtualDisplaySpec,
        suppressBuiltIn: Bool,
        onBeforeBuiltInSuppress: ((BuiltInDisplaySuppressionRecord) -> Void)?,
        onUnexpectedTermination: @escaping () -> Void
    ) -> Result<CGDirectDisplayID, VirtualDisplayError> {
        lock.lock()
        defer { lock.unlock() }

        guard isAvailable else {
            return .failure(.apiUnavailable)
        }

        // Fast path: already active with the exact same spec
        if virtualDisplayObject != nil, let existingID = currentDisplayID, currentSpec == spec {
            if suppressBuiltIn && !builtInSuppression.isSuppressed {
                suppressBuiltInDisplayLocked(virtualDisplayID: existingID, onBeforeBuiltInSuppress: onBeforeBuiltInSuppress)
            } else if !suppressBuiltIn && builtInSuppression.isSuppressed {
                _ = restoreBuiltInDisplayLocked()
            }
            return .success(existingID)
        }

        // In-place update path: apply new settings directly when resolution/refresh changes live
        if let existing = virtualDisplayObject, let existingID = currentDisplayID {
            if let settings = makeSettings(for: spec), applySettings(settings, to: existing) {
                currentSpec = spec
                if suppressBuiltIn && !builtInSuppression.isSuppressed {
                    suppressBuiltInDisplayLocked(virtualDisplayID: existingID, onBeforeBuiltInSuppress: onBeforeBuiltInSuppress)
                } else if !suppressBuiltIn && builtInSuppression.isSuppressed {
                    _ = restoreBuiltInDisplayLocked()
                }
                return .success(existingID)
            }
            // Fallback: tear down and recreate cleanly (restoring built-in first inside teardownLocked)
            _ = teardownLocked()
        }

        generation &+= 1
        let expectedGen = generation

        guard let descriptor = makeDescriptor(spec: spec, generation: expectedGen, onUnexpectedTermination: onUnexpectedTermination),
              let displayObj = createDisplay(with: descriptor) else {
            return .failure(.creationFailed)
        }

        guard let settings = makeSettings(for: spec), applySettings(settings, to: displayObj) else {
            return .failure(.applySettingsFailed)
        }

        let displayID = readDisplayID(from: displayObj)
        guard displayID != 0 else {
            return .failure(.creationFailed)
        }

        virtualDisplayObject = displayObj
        currentDisplayID = displayID
        currentSpec = spec

        if suppressBuiltIn {
            suppressBuiltInDisplayLocked(virtualDisplayID: displayID, onBeforeBuiltInSuppress: onBeforeBuiltInSuppress)
        }
        return .success(displayID)
    }

    @discardableResult
    func destroy() -> Bool {
        lock.lock()
        let restored = teardownLocked()
        lock.unlock()
        return restored
    }

    @discardableResult
    func restoreBuiltInDisplayIfNeeded(record: BuiltInDisplaySuppressionRecord) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if builtInSuppression.isSuppressed {
            return restoreBuiltInDisplayLocked()
        }
        guard record.displayID != 0 else {
            return true
        }
        switch record.kind {
        case .cgsDisabled:
            // Idempotent re-enable with retry handles both offline and online-but-inactive crash states.
            let enabled = setDisplayEnabledWithRetry(record.displayID, enabled: true)
            if enabled {
                _ = waitForDisplayOnline(record.displayID, online: true, timeoutMs: 250)
                return true
            }
            return Self.onlineBuiltInDisplayID().map { CGDisplayIsActive($0) != 0 } ?? false
        case .dimmedToZero:
            guard let setBr = dsSetBrightnessFn else { return false }
            let target = min(1.0, max(0.05, record.previousBrightness ?? 0.5))
            return setBr(record.displayID, target) == 0
        }
    }

    func hasOtherNonBuiltInOnlineDisplay(excluding ownDisplayID: CGDirectDisplayID?) -> Bool {
        let excludedID = ownDisplayID ?? activeDisplayID
        for id in Self.onlineDisplayIDs() {
            if CGDisplayIsBuiltin(id) != 0 {
                continue
            }
            if let excludedID, id == excludedID {
                continue
            }
            return true
        }
        return false
    }

    func hasAnyNonBuiltInOnlineDisplay() -> Bool {
        if activeDisplayID != nil {
            return true
        }
        for id in Self.onlineDisplayIDs() {
            if CGDisplayIsBuiltin(id) == 0 {
                return true
            }
        }
        return false
    }

    // MARK: - Private Helpers

    @discardableResult
    private func teardownLocked() -> Bool {
        generation &+= 1
        // Always restore built-in display BEFORE releasing the virtual display so macOS never drops to 0 displays.
        let restored = restoreBuiltInDisplayLocked()
        let destroyedID = currentDisplayID
        virtualDisplayObject = nil
        currentDisplayID = nil
        currentSpec = nil
        if let destroyedID {
            // Wait briefly for WindowServer XPC teardown so subsequent displaysleepnow checks see clean online list.
            _ = waitForDisplayOnline(destroyedID, online: false, timeoutMs: 300)
        }
        return restored
    }

    private func suppressBuiltInDisplayLocked(
        virtualDisplayID: CGDirectDisplayID,
        onBeforeBuiltInSuppress: ((BuiltInDisplaySuppressionRecord) -> Void)?
    ) {
        // Never disable the built-in screen until the virtual display is confirmed BOTH online and active.
        guard waitForDisplayReady(virtualDisplayID, timeoutMs: 450) else {
            return
        }
        guard let builtInID = Self.onlineBuiltInDisplayID(),
              builtInID != virtualDisplayID else {
            return
        }

        onBeforeBuiltInSuppress?(BuiltInDisplaySuppressionRecord(displayID: builtInID, kind: .cgsDisabled, previousBrightness: nil))

        if setDisplayEnabled(builtInID, enabled: false) {
            if waitForDisplayOnline(builtInID, online: false, timeoutMs: 300) || CGDisplayIsActive(builtInID) == 0 {
                builtInSuppression = .disabledByCGS(displayID: builtInID)
                return
            }
            // Roll back CGS disable if WindowServer kept the panel active
            _ = setDisplayEnabledWithRetry(builtInID, enabled: true)
        }

        // Safe fallback: persist brightness recovery record BEFORE zeroing hardware backlight
        if let getBr = dsGetBrightnessFn, let setBr = dsSetBrightnessFn {
            var prev: Float = 0.5
            let gotPrev = (getBr(builtInID, &prev) == 0)
            let savedPrev = (gotPrev && prev > 0.01) ? prev : 0.5
            onBeforeBuiltInSuppress?(BuiltInDisplaySuppressionRecord(
                displayID: builtInID,
                kind: .dimmedToZero,
                previousBrightness: savedPrev
            ))
            if setBr(builtInID, 0.0) == 0 {
                builtInSuppression = .dimmedToZero(displayID: builtInID, previousBrightness: savedPrev)
            }
        }
    }

    @discardableResult
    private func restoreBuiltInDisplayLocked() -> Bool {
        switch builtInSuppression {
        case .none:
            return true
        case .disabledByCGS(let builtInID):
            let ok = setDisplayEnabledWithRetry(builtInID, enabled: true)
            if ok {
                _ = waitForDisplayOnline(builtInID, online: true, timeoutMs: 250)
                builtInSuppression = .none
                return true
            }
            if CGDisplayIsOnline(builtInID) != 0 && CGDisplayIsActive(builtInID) != 0 {
                builtInSuppression = .none
                return true
            }
            return false
        case .dimmedToZero(let builtInID, let previousBrightness):
            guard let setBr = dsSetBrightnessFn else { return false }
            let target = min(1.0, max(0.05, previousBrightness))
            if setBr(builtInID, target) == 0 {
                builtInSuppression = .none
                return true
            }
            return false
        }
    }

    private func setDisplayEnabledWithRetry(_ displayID: CGDirectDisplayID, enabled: Bool, attempts: Int = 3) -> Bool {
        for attempt in 0..<max(1, attempts) {
            if setDisplayEnabled(displayID, enabled: enabled) {
                return true
            }
            if attempt + 1 < attempts {
                usleep(50_000)
            }
        }
        return false
    }

    private func setDisplayEnabled(_ displayID: CGDirectDisplayID, enabled: Bool) -> Bool {
        guard let configureFn = configureDisplayEnabledFn else { return false }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else {
            return false
        }
        let err = configureFn(cfg, displayID, enabled)
        guard err == .success else {
            CGCancelDisplayConfiguration(cfg)
            return false
        }
        return CGCompleteDisplayConfiguration(cfg, .forSession) == .success
    }

    private func waitForDisplayReady(_ displayID: CGDirectDisplayID, timeoutMs: Int) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(timeoutMs) / 1000.0
        while true {
            if CGDisplayIsOnline(displayID) != 0 && CGDisplayIsActive(displayID) != 0 {
                return true
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                return false
            }
            usleep(25_000)
        }
    }

    private func waitForDisplayOnline(_ displayID: CGDirectDisplayID, online expectedOnline: Bool, timeoutMs: Int) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(timeoutMs) / 1000.0
        while true {
            let isOnline = CGDisplayIsOnline(displayID) != 0
            if isOnline == expectedOnline {
                return true
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                return false
            }
            usleep(25_000)
        }
    }

    private static func onlineBuiltInDisplayID() -> CGDirectDisplayID? {
        for id in onlineDisplayIDs() where CGDisplayIsBuiltin(id) != 0 {
            return id
        }
        return nil
    }

    private static func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else {
            return []
        }
        return Array(ids.prefix(Int(count)))
    }

    private func allocObject(className: String) -> UnsafeMutableRawPointer? {
        guard let msgSend = msgSendPtr,
              let cls: AnyClass = NSClassFromString(className) else {
            return nil
        }
        let allocFn = unsafeBitCast(msgSend, to: AllocFn.self)
        let clsPtr = Unmanaged.passUnretained(cls as AnyObject).toOpaque()
        return allocFn(clsPtr, sel_registerName("alloc"))
    }

    private func makeDescriptor(
        spec: VirtualDisplaySpec,
        generation expectedGen: UInt64,
        onUnexpectedTermination: @escaping () -> Void
    ) -> AnyObject? {
        guard let msgSend = msgSendPtr,
              let rawAlloc = allocObject(className: "CGVirtualDisplayDescriptor") else {
            return nil
        }
        let initFn = unsafeBitCast(msgSend, to: InitFn.self)
        guard let rawInit = initFn(rawAlloc, sel_registerName("init")) else {
            return nil
        }
        let descriptor: AnyObject = Unmanaged<AnyObject>.fromOpaque(rawInit).takeRetainedValue()
        let objPtr = Unmanaged.passUnretained(descriptor).toOpaque()

        let setObj = unsafeBitCast(msgSend, to: SetObjFn.self)
        let setUInt32 = unsafeBitCast(msgSend, to: SetUInt32Fn.self)
        let setSize = unsafeBitCast(msgSend, to: SetCGSizeFn.self)
        let setPoint = unsafeBitCast(msgSend, to: SetCGPointFn.self)

        let nsName = Self.displayName as NSString
        withExtendedLifetime(nsName) {
            setObj(objPtr, sel_registerName("setName:"), Unmanaged.passUnretained(nsName).toOpaque())
        }
        setUInt32(objPtr, sel_registerName("setVendorID:"), Self.vendorID)
        setUInt32(objPtr, sel_registerName("setProductID:"), Self.productID)
        setUInt32(objPtr, sel_registerName("setSerialNum:"), Self.serialNum)

        // Provision max pixels large enough for all HiDPI presets so live applySettings: always succeeds
        setUInt32(objPtr, sel_registerName("setMaxPixelsWide:"), VirtualDisplayResolutionPreset.maxPhysicalWidth)
        setUInt32(objPtr, sel_registerName("setMaxPixelsHigh:"), VirtualDisplayResolutionPreset.maxPhysicalHeight)
        setSize(objPtr, sel_registerName("setSizeInMillimeters:"), spec.resolution.sizeInMillimeters)

        // Standard sRGB chromaticity primaries
        setPoint(objPtr, sel_registerName("setRedPrimary:"), CGPoint(x: 0.6400, y: 0.3300))
        setPoint(objPtr, sel_registerName("setGreenPrimary:"), CGPoint(x: 0.3000, y: 0.6000))
        setPoint(objPtr, sel_registerName("setBluePrimary:"), CGPoint(x: 0.1500, y: 0.0600))
        setPoint(objPtr, sel_registerName("setWhitePoint:"), CGPoint(x: 0.3127, y: 0.3290))

        withExtendedLifetime(callbackQueue) {
            setObj(objPtr, sel_registerName("setQueue:"), Unmanaged.passUnretained(callbackQueue).toOpaque())
        }

        // CoreDisplay's -[VirtualDisplayClient proxyGone] invokes terminationHandler with only (block, display)
        // without populating x2; a zero-arg block avoids touching x1/x2 in Swift's ObjC block bridge thunk.
        let termBlock: @convention(block) () -> Void = { [weak self] in
            guard let self else { return }
            var shouldNotify = false
            self.lock.lock()
            if self.generation == expectedGen && self.virtualDisplayObject != nil {
                // Immediately restore built-in display if macOS unexpectedly tears down our virtual display
                self.restoreBuiltInDisplayLocked()
                self.virtualDisplayObject = nil
                self.currentDisplayID = nil
                self.currentSpec = nil
                shouldNotify = true
            }
            self.lock.unlock()
            if shouldNotify {
                onUnexpectedTermination()
            }
        }
        let blockObj: AnyObject = termBlock as AnyObject
        withExtendedLifetime(blockObj) {
            setObj(objPtr, sel_registerName("setTerminationHandler:"), Unmanaged.passUnretained(blockObj).toOpaque())
        }

        return descriptor
    }

    private func makeSettings(for spec: VirtualDisplaySpec) -> AnyObject? {
        guard let msgSend = msgSendPtr,
              let rawModeAlloc = allocObject(className: "CGVirtualDisplayMode") else {
            return nil
        }

        let initFn = unsafeBitCast(msgSend, to: InitFn.self)
        let initModeFn = unsafeBitCast(msgSend, to: InitModeFn.self)
        let setUInt32 = unsafeBitCast(msgSend, to: SetUInt32Fn.self)
        let setObj = unsafeBitCast(msgSend, to: SetObjFn.self)

        guard let rawMode = initModeFn(
            rawModeAlloc,
            sel_registerName("initWithWidth:height:refreshRate:"),
            spec.resolution.logicalWidth,
            spec.resolution.logicalHeight,
            spec.refreshRate.hertz
        ) else {
            return nil
        }
        let mode: AnyObject = Unmanaged<AnyObject>.fromOpaque(rawMode).takeRetainedValue()

        guard let rawSettingsAlloc = allocObject(className: "CGVirtualDisplaySettings"),
              let rawSettings = initFn(rawSettingsAlloc, sel_registerName("init")) else {
            return nil
        }
        let settings: AnyObject = Unmanaged<AnyObject>.fromOpaque(rawSettings).takeRetainedValue()
        let settingsPtr = Unmanaged.passUnretained(settings).toOpaque()

        let modesArray: NSArray = [mode]
        setUInt32(settingsPtr, sel_registerName("setHiDPI:"), 1)
        setUInt32(settingsPtr, sel_registerName("setRotation:"), 0)
        withExtendedLifetime(modesArray) {
            setObj(settingsPtr, sel_registerName("setModes:"), Unmanaged.passUnretained(modesArray).toOpaque())
        }

        return settings
    }

    private func createDisplay(with descriptor: AnyObject) -> AnyObject? {
        guard let msgSend = msgSendPtr,
              let rawAlloc = allocObject(className: "CGVirtualDisplay") else {
            return nil
        }
        let initWithDescriptor = unsafeBitCast(msgSend, to: InitWithObjFn.self)
        let rawDisplay = withExtendedLifetime(descriptor) {
            initWithDescriptor(
                rawAlloc,
                sel_registerName("initWithDescriptor:"),
                Unmanaged.passUnretained(descriptor).toOpaque()
            )
        }
        guard let rawDisplay else {
            return nil
        }
        return Unmanaged<AnyObject>.fromOpaque(rawDisplay).takeRetainedValue()
    }

    private func applySettings(_ settings: AnyObject, to display: AnyObject) -> Bool {
        guard let msgSend = msgSendPtr else { return false }
        let applyFn = unsafeBitCast(msgSend, to: ApplySettingsFn.self)
        return withExtendedLifetime((settings, display)) {
            applyFn(
                Unmanaged.passUnretained(display).toOpaque(),
                sel_registerName("applySettings:"),
                Unmanaged.passUnretained(settings).toOpaque()
            ).boolValue
        }
    }

    private func readDisplayID(from display: AnyObject) -> CGDirectDisplayID {
        guard let msgSend = msgSendPtr else { return 0 }
        let getID = unsafeBitCast(msgSend, to: GetUInt32Fn.self)
        return getID(Unmanaged.passUnretained(display).toOpaque(), sel_registerName("displayID"))
    }
}

// MARK: - On-Demand Display Reconfiguration Observer

final class DisplayReconfigurationObserver {
    private final class CallbackBox {
        private let lock = NSLock()
        private var active = true
        private weak var owner: DisplayReconfigurationObserver?

        init(owner: DisplayReconfigurationObserver) {
            self.owner = owner
        }

        func invalidate() {
            lock.lock()
            active = false
            owner = nil
            lock.unlock()
        }

        func notify() {
            lock.lock()
            let target = active ? owner : nil
            lock.unlock()
            target?.scheduleNotify()
        }
    }

    /// Serializes start()/stop() registration calls ONLY; never acquired from cgCallback (prevents AB-BA lock inversion with SkyLight).
    private let registrationLock = NSLock()
    /// Protects callback and debounceWorkItem; acquired inside scheduleNotify() and stop(), never while calling CGDisplay* APIs.
    private let debounceLock = NSLock()

    private var callbackBox: CallbackBox?
    private var callbackBoxPtr: UnsafeMutableRawPointer?
    private var callback: (() -> Void)?
    private var debounceWorkItem: DispatchWorkItem?
    private let targetQueue: DispatchQueue

    init(targetQueue: DispatchQueue) {
        self.targetQueue = targetQueue
    }

    deinit {
        stop()
    }

    private static let cgCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        // Ignore begin-configuration phase; react once final configuration settles
        if flags.contains(.beginConfigurationFlag) {
            return
        }
        guard let userInfo else { return }
        let box = Unmanaged<CallbackBox>.fromOpaque(userInfo).takeUnretainedValue()
        box.notify()
    }

    func start(onReconfigured: @escaping () -> Void) {
        registrationLock.lock()
        defer { registrationLock.unlock() }

        debounceLock.lock()
        callback = onReconfigured
        debounceLock.unlock()

        if callbackBoxPtr != nil {
            return
        }

        let box = CallbackBox(owner: self)
        let boxPtr = Unmanaged.passRetained(box).toOpaque()
        let status = CGDisplayRegisterReconfigurationCallback(Self.cgCallback, boxPtr)
        if status == .success {
            callbackBox = box
            callbackBoxPtr = boxPtr
        } else {
            box.invalidate()
            Unmanaged<CallbackBox>.fromOpaque(boxPtr).release()
        }
    }

    func stop() {
        registrationLock.lock()
        let box = callbackBox
        let boxPtr = callbackBoxPtr
        callbackBox = nil
        callbackBoxPtr = nil

        box?.invalidate()

        debounceLock.lock()
        callback = nil
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        debounceLock.unlock()

        if let boxPtr {
            CGDisplayRemoveReconfigurationCallback(Self.cgCallback, boxPtr)
        }
        registrationLock.unlock()

        // Release CallbackBox after any in-flight main-thread CGDisplayReconfiguration callback finishes
        if let boxPtr {
            let releaseBox = {
                Unmanaged<CallbackBox>.fromOpaque(boxPtr).release()
            }
            if Thread.isMainThread {
                releaseBox()
            } else {
                DispatchQueue.main.async(execute: releaseBox)
            }
        }
    }

    private func scheduleNotify() {
        debounceLock.lock()
        guard let cb = callback else {
            debounceLock.unlock()
            return
        }
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem {
            cb()
        }
        debounceWorkItem = item
        debounceLock.unlock()
        targetQueue.asyncAfter(deadline: .now() + 0.35, execute: item)
    }
}

// MARK: - On-Demand Local Hardware Input Detector (Open-Lid Remote Takeover)

struct LocalInputEventSample: Equatable {
    enum Kind: Equatable {
        case pointerMove(deltaX: Double, deltaY: Double)
        case pointerButton
        case scroll
        case keyPress
    }

    var kind: Kind
    /// Value of `CGEventField.eventSourceUnixProcessID`. `0` = physical kernel HID hardware; `!= 0` = synthetic/remote event.
    var sourceUnixProcessID: Int64
    var timestamp: TimeInterval
}

struct LocalHardwareInputFilter {
    static let defaultArmingDelay: TimeInterval = 0.8
    static let defaultMoveDistanceThreshold: Double = 12.0
    static let defaultMoveWindowSeconds: TimeInterval = 1.5

    let armingDelay: TimeInterval
    let moveDistanceThreshold: Double
    let moveWindowSeconds: TimeInterval

    private var armedAfterTimestamp: TimeInterval = 0
    private var accumulatedMoveDistance: Double = 0
    private var lastMoveTimestamp: TimeInterval = -100

    init(
        armingDelay: TimeInterval = defaultArmingDelay,
        moveDistanceThreshold: Double = defaultMoveDistanceThreshold,
        moveWindowSeconds: TimeInterval = defaultMoveWindowSeconds
    ) {
        self.armingDelay = armingDelay
        self.moveDistanceThreshold = moveDistanceThreshold
        self.moveWindowSeconds = moveWindowSeconds
    }

    mutating func reset(startTimestamp: TimeInterval) {
        armedAfterTimestamp = startTimestamp + armingDelay
        accumulatedMoveDistance = 0
        lastMoveTimestamp = -100
    }

    /// Returns `true` when the sample represents deliberate local physical hardware input.
    mutating func evaluate(_ sample: LocalInputEventSample) -> Bool {
        // Ignore synthetic/remote events injected by userspace processes (e.g., UURemoteServer).
        guard sample.sourceUnixProcessID == 0 else {
            return false
        }
        // Ignore cursor-warp noise right after switching displays.
        guard sample.timestamp >= armedAfterTimestamp else {
            return false
        }
        switch sample.kind {
        case .pointerButton, .scroll, .keyPress:
            accumulatedMoveDistance = 0
            return true
        case .pointerMove(let dx, let dy):
            if sample.timestamp - lastMoveTimestamp > moveWindowSeconds {
                accumulatedMoveDistance = 0
            }
            lastMoveTimestamp = sample.timestamp
            accumulatedMoveDistance += hypot(dx, dy)
            if accumulatedMoveDistance >= moveDistanceThreshold {
                accumulatedMoveDistance = 0
                return true
            }
            return false
        }
    }
}

/// Event-driven monitor active ONLY while an open-lid remote session has suppressed the physical built-in screen.
/// Zero overhead when stopped.
final class LiveLocalHardwareInputMonitor {
    static var keyboardTakeoverRequiresAccessibility: Bool {
        !AXIsProcessTrusted()
    }

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var filter = LocalHardwareInputFilter()
    private var onLocalInput: (() -> Void)?
    private var isRunning = false
    private var didFireForCurrentSession = false

    deinit {
        let gm = globalMonitor
        let lm = localMonitor
        if gm != nil || lm != nil {
            if Thread.isMainThread {
                if let gm { NSEvent.removeMonitor(gm) }
                if let lm { NSEvent.removeMonitor(lm) }
            } else {
                DispatchQueue.main.async {
                    if let gm { NSEvent.removeMonitor(gm) }
                    if let lm { NSEvent.removeMonitor(lm) }
                }
            }
        }
    }

    func start(onLocalInput: @escaping () -> Void) {
        let work = { [weak self] in
            guard let self else { return }
            self.onLocalInput = onLocalInput
            if self.isRunning {
                self.didFireForCurrentSession = false
                self.filter.reset(startTimestamp: ProcessInfo.processInfo.systemUptime)
                return
            }
            self.isRunning = true
            self.didFireForCurrentSession = false
            self.filter.reset(startTimestamp: ProcessInfo.processInfo.systemUptime)

            let mask: NSEvent.EventTypeMask = [
                .leftMouseDown,
                .rightMouseDown,
                .otherMouseDown,
                .scrollWheel,
                .keyDown,
                .flagsChanged
            ]
            self.globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
                self?.processEvent(event)
            }
            self.localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                self?.processEvent(event)
                return event
            }
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    func rearmArmingWindow() {
        let work = { [weak self] in
            guard let self, self.isRunning else { return }
            self.didFireForCurrentSession = false
            self.filter.reset(startTimestamp: ProcessInfo.processInfo.systemUptime)
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    func stop() {
        let work = { [weak self] in
            guard let self else { return }
            if let gm = self.globalMonitor {
                NSEvent.removeMonitor(gm)
                self.globalMonitor = nil
            }
            if let lm = self.localMonitor {
                NSEvent.removeMonitor(lm)
                self.localMonitor = nil
            }
            self.onLocalInput = nil
            self.isRunning = false
            self.didFireForCurrentSession = false
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func processEvent(_ event: NSEvent) {
        guard isRunning, !didFireForCurrentSession else { return }
        guard let cgEvent = event.cgEvent else { return }
        let sourcePID = cgEvent.getIntegerValueField(.eventSourceUnixProcessID)
        let kind: LocalInputEventSample.Kind
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            kind = .pointerButton
        case .scrollWheel:
            kind = .scroll
        case .keyDown:
            kind = .keyPress
        case .flagsChanged:
            let relevant = event.modifierFlags.intersection([.shift, .control, .option, .command])
            guard !relevant.isEmpty else { return }
            kind = .keyPress
        default:
            return
        }
        let sample = LocalInputEventSample(
            kind: kind,
            sourceUnixProcessID: sourcePID,
            timestamp: ProcessInfo.processInfo.systemUptime
        )
        if filter.evaluate(sample) {
            didFireForCurrentSession = true
            onLocalInput?()
        }
    }
}
