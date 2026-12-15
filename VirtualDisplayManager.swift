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
        case .hz30: return "30 Hz（极省电 · 匹配免费版上限）"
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

enum VirtualDisplayRuntimeStatus: Equatable {
    case disabled
    case standbyOpenLid
    case standbyNormalMode
    case standbyProtectionLocked
    case skippedExternalDisplayPresent
    case active(displayID: CGDirectDisplayID, spec: VirtualDisplaySpec)
    case failed(String)

    var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    var activeSpec: VirtualDisplaySpec? {
        if case .active(_, let spec) = self { return spec }
        return nil
    }

    var menuStatusText: String {
        switch self {
        case .disabled:
            return "当前状态：已关闭"
        case .standbyOpenLid:
            return "当前状态：待机（合盖时自动挂载）"
        case .standbyNormalMode:
            return "当前状态：待机（仅咖啡因模式生效）"
        case .standbyProtectionLocked:
            return "当前状态：已暂停（保护休眠锁定中）"
        case .skippedExternalDisplayPresent:
            return "当前状态：已跳过（检测到其他外接/虚拟屏）"
        case .active(_, let spec):
            return "当前状态：已挂载（\(spec.shortDescription)）"
        case .failed(let message):
            return "当前状态：异常（\(message)）"
        }
    }
}

// MARK: - Driver Protocol (Testable Abstraction)

protocol VirtualDisplayDriver: AnyObject {
    var activeDisplayID: CGDirectDisplayID? { get }
    var activeSpec: VirtualDisplaySpec? { get }
    var isAvailable: Bool { get }

    @discardableResult
    func createOrUpdate(
        spec: VirtualDisplaySpec,
        onUnexpectedTermination: @escaping () -> Void
    ) -> Result<CGDirectDisplayID, VirtualDisplayError>

    func destroy()
    func hasOtherNonBuiltInOnlineDisplay(excluding ownDisplayID: CGDirectDisplayID?) -> Bool
    func hasAnyNonBuiltInOnlineDisplay() -> Bool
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
    private var generation: UInt64 = 0

    // Objective-C runtime message-send wrappers for arm64 ABI safety (zero bridging header required)
    private let msgSendPtr: UnsafeMutableRawPointer? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend")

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
        onUnexpectedTermination: @escaping () -> Void
    ) -> Result<CGDirectDisplayID, VirtualDisplayError> {
        lock.lock()
        defer { lock.unlock() }

        guard isAvailable else {
            return .failure(.apiUnavailable)
        }

        // Fast path: already active with the exact same spec
        if virtualDisplayObject != nil, let existingID = currentDisplayID, currentSpec == spec {
            return .success(existingID)
        }

        // In-place update path: apply new settings directly when resolution/refresh changes live
        if let existing = virtualDisplayObject, let existingID = currentDisplayID {
            if let settings = makeSettings(for: spec), applySettings(settings, to: existing) {
                currentSpec = spec
                return .success(existingID)
            }
            // Fallback: tear down and recreate cleanly
            teardownLocked()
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
        return .success(displayID)
    }

    func destroy() {
        lock.lock()
        teardownLocked()
        lock.unlock()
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

    private func teardownLocked() {
        generation &+= 1
        virtualDisplayObject = nil
        currentDisplayID = nil
        currentSpec = nil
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
