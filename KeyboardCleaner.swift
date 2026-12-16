import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreFoundation
import CoreGraphics
import Foundation

// MARK: - Keyboard Cleaning Errors & Event Filter

enum KeyboardCleaningError: LocalizedError, Equatable {
    case accessibilityPermissionDenied
    case eventTapCreationFailed

    var errorDescription: String? {
        switch self {
        case .accessibilityPermissionDenied:
            return "尚未获得「辅助功能」权限，无法拦截全局键盘事件。"
        case .eventTapCreationFailed:
            return "无法启动键盘拦截器。请确认已在「系统设置 → 隐私与安全性 → 辅助功能」中允许 LidAwake；若是刚刚重新编译安装，请先关闭再重新勾选 LidAwake 后重试。"
        }
    }
}

enum KeyboardEventDecision: Equatable {
    case passThrough
    case block(countsAsKeyPress: Bool)
}

enum KeyboardEventFilter {
    static let systemDefinedRawValue: UInt32 = 14
    static let auxControlButtonsSubtype: Int16 = 8
    static let mediaKeyDownState: Int = 0x0A

    static let relevantModifierFlags: CGEventFlags = [
        .maskAlphaShift,
        .maskShift,
        .maskControl,
        .maskAlternate,
        .maskCommand,
        .maskSecondaryFn
    ]

    static var eventMask: CGEventMask {
        (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << UInt64(systemDefinedRawValue))
    }

    static func didAddModifier(previous: CGEventFlags, current: CGEventFlags) -> Bool {
        let prevRelevant = previous.intersection(relevantModifierFlags)
        let currRelevant = current.intersection(relevantModifierFlags)
        return !currRelevant.subtracting(prevRelevant).isEmpty
    }

    static func decide(
        type: CGEventType,
        isAutorepeat: Bool = false,
        systemDefinedSubtype: Int16? = nil,
        mediaKeyState: Int? = nil,
        modifierAdded: Bool = false
    ) -> KeyboardEventDecision {
        switch type {
        case .keyDown:
            return .block(countsAsKeyPress: !isAutorepeat)
        case .keyUp:
            return .block(countsAsKeyPress: false)
        case .flagsChanged:
            return .block(countsAsKeyPress: modifierAdded)
        default:
            if type.rawValue == systemDefinedRawValue {
                guard systemDefinedSubtype == auxControlButtonsSubtype else {
                    return .passThrough
                }
                return .block(countsAsKeyPress: mediaKeyState == mediaKeyDownState)
            }
            return .passThrough
        }
    }
}

// MARK: - UI State & Backend Protocol

struct KeyboardCleaningUIState: Equatable {
    var isActive: Bool = false
    var blockedKeyCount: Int = 0
    var secureInputDetected: Bool = false
}

protocol KeyboardBlockerBackend: AnyObject {
    var onBlockedKeyPress: (() -> Void)? { get set }
    func isAccessibilityTrusted(prompt: Bool) -> Bool
    func isSecureEventInputEnabled() -> Bool
    func startBlocking() -> Result<Void, KeyboardCleaningError>
    func stopBlocking()
}

// MARK: - Live CGEventTap Backend (Main RunLoop)

final class LiveKeyboardBlockerBackend: KeyboardBlockerBackend {
    var onBlockedKeyPress: (() -> Void)?

    private final class TapContext {
        weak var backend: LiveKeyboardBlockerBackend?
        init(_ backend: LiveKeyboardBlockerBackend) {
            self.backend = backend
        }
    }

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapContext: Unmanaged<TapContext>?
    private var lastModifierFlags: CGEventFlags = []

    deinit {
        stopBlocking()
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func isAccessibilityTrusted(prompt: Bool) -> Bool {
        if !prompt {
            return AXIsProcessTrusted()
        }
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    func isSecureEventInputEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }

    func startBlocking() -> Result<Void, KeyboardCleaningError> {
        if eventTap != nil {
            return .success(())
        }
        guard isAccessibilityTrusted(prompt: false) else {
            return .failure(.accessibilityPermissionDenied)
        }

        let context = Unmanaged.passRetained(TapContext(self))
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            let ctx = Unmanaged<TapContext>.fromOpaque(userInfo).takeUnretainedValue()
            guard let backend = ctx.backend else {
                return Unmanaged.passUnretained(event)
            }
            return backend.handleEvent(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: KeyboardEventFilter.eventMask,
            callback: callback,
            userInfo: context.toOpaque()
        ) else {
            context.release()
            return .failure(.eventTapCreationFailed)
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            context.release()
            return .failure(.eventTapCreationFailed)
        }

        lastModifierFlags = []
        tapContext = context
        eventTap = tap
        runLoopSource = source

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return .success(())
    }

    func stopBlocking() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            CFMachPortInvalidate(tap)
        }
        runLoopSource = nil
        eventTap = nil
        lastModifierFlags = []
        tapContext?.release()
        tapContext = nil
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let decision: KeyboardEventDecision
        switch type {
        case .keyDown:
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            decision = KeyboardEventFilter.decide(type: type, isAutorepeat: isRepeat)
        case .keyUp:
            decision = KeyboardEventFilter.decide(type: type)
        case .flagsChanged:
            let currentFlags = event.flags
            let added = KeyboardEventFilter.didAddModifier(previous: lastModifierFlags, current: currentFlags)
            lastModifierFlags = currentFlags
            decision = KeyboardEventFilter.decide(type: type, modifierAdded: added)
        default:
            if type.rawValue == KeyboardEventFilter.systemDefinedRawValue,
               let nsEvent = NSEvent(cgEvent: event) {
                let subtype = nsEvent.subtype.rawValue
                let keyState = (nsEvent.data1 & 0xFF00) >> 8
                decision = KeyboardEventFilter.decide(
                    type: type,
                    systemDefinedSubtype: subtype,
                    mediaKeyState: keyState
                )
            } else {
                decision = .passThrough
            }
        }

        switch decision {
        case .passThrough:
            return Unmanaged.passUnretained(event)
        case .block(let countsAsKeyPress):
            if countsAsKeyPress {
                onBlockedKeyPress?()
            }
            return nil
        }
    }
}

// MARK: - Keyboard Cleaning Controller

final class KeyboardCleaningController {
    private let backend: KeyboardBlockerBackend
    private let observeWorkspaceNotifications: Bool
    private var workspaceObservers: [NSObjectProtocol] = []
    private var secureInputTimer: Timer?

    private(set) var state = KeyboardCleaningUIState()
    var onStateChanged: ((KeyboardCleaningUIState) -> Void)?

    var activeWorkspaceObserverCountForTesting: Int { workspaceObservers.count }

    init(
        backend: KeyboardBlockerBackend = LiveKeyboardBlockerBackend(),
        observeWorkspaceNotifications: Bool = true
    ) {
        self.backend = backend
        self.observeWorkspaceNotifications = observeWorkspaceNotifications
        self.backend.onBlockedKeyPress = { [weak self] in
            self?.recordBlockedKeyPress()
        }
    }

    deinit {
        stop()
    }

    func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        backend.isAccessibilityTrusted(prompt: prompt)
    }

    func start() -> Result<Void, KeyboardCleaningError> {
        if state.isActive {
            refreshSecureInputStatus()
            return .success(())
        }
        guard backend.isAccessibilityTrusted(prompt: false) else {
            return .failure(.accessibilityPermissionDenied)
        }

        switch backend.startBlocking() {
        case .success:
            state = KeyboardCleaningUIState(
                isActive: true,
                blockedKeyCount: 0,
                secureInputDetected: backend.isSecureEventInputEnabled()
            )
            startObservingWorkspaceNotifications()
            startSecureInputPolling()
            onStateChanged?(state)
            return .success(())
        case .failure(let error):
            return .failure(error)
        }
    }

    func stop() {
        stopObservingWorkspaceNotifications()
        stopSecureInputPolling()
        backend.stopBlocking()
        guard state.isActive || state.blockedKeyCount != 0 || state.secureInputDetected else {
            return
        }
        state = KeyboardCleaningUIState(
            isActive: false,
            blockedKeyCount: 0,
            secureInputDetected: false
        )
        onStateChanged?(state)
    }

    func handleSystemAutoStop() {
        guard state.isActive else { return }
        stop()
    }

    func refreshSecureInputStatus() {
        guard state.isActive else { return }
        let detected = backend.isSecureEventInputEnabled()
        if state.secureInputDetected != detected {
            state.secureInputDetected = detected
            onStateChanged?(state)
        }
    }

    private func recordBlockedKeyPress() {
        guard state.isActive else { return }
        state.blockedKeyCount += 1
        onStateChanged?(state)
    }

    private func startObservingWorkspaceNotifications() {
        guard observeWorkspaceNotifications, workspaceObservers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.willSleepNotification
        ]
        for name in names {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.handleSystemAutoStop()
            }
            workspaceObservers.append(token)
        }
    }

    private func stopObservingWorkspaceNotifications() {
        guard !workspaceObservers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            nc.removeObserver(token)
        }
        workspaceObservers.removeAll()
    }

    private func startSecureInputPolling() {
        stopSecureInputPolling()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshSecureInputStatus()
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        secureInputTimer = timer
    }

    private func stopSecureInputPolling() {
        secureInputTimer?.invalidate()
        secureInputTimer = nil
    }
}

// MARK: - Native Floating HUD Panel

final class KeyboardCleaningHUDController: NSWindowController, NSWindowDelegate {
    private let onExitRequested: () -> Void
    private var isProgrammaticClose = false

    private let titleLabel = NSTextField(labelWithString: "清理键盘模式已开启")
    private let subtitleLabel = NSTextField(labelWithString: "键盘与顶部功能键已屏蔽，触控板正常可用")
    private let counterLabel = NSTextField(labelWithString: "已拦截 0 次按键")
    private let secureInputWarningLabel = NSTextField(
        wrappingLabelWithString: "检测到其他应用开启了「安全键盘输入」，请先切换或关闭该窗口以确保完全拦截。"
    )
    private let footnoteLabel = NSTextField(
        wrappingLabelWithString: "提示：右上角电源 / 触控 ID 键由硬件控制，擦拭时请避开。"
    )
    let exitButton = NSButton(title: "结束清理并恢复键盘", target: nil, action: nil)

    init(onExitRequested: @escaping () -> Void) {
        self.onExitRequested = onExitRequested

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 396, height: 248),
            styleMask: [.titled, .closable, .fullSizeContentView, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "清理键盘模式"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        super.init(window: panel)
        panel.delegate = self
        setupUI(in: panel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present(state: KeyboardCleaningUIState) {
        update(state: state)
        positionNearTopCenter()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func update(state: KeyboardCleaningUIState) {
        counterLabel.stringValue = "已拦截 \(state.blockedKeyCount) 次按键"
        secureInputWarningLabel.isHidden = !state.secureInputDetected
    }

    func dismiss() {
        isProgrammaticClose = true
        window?.orderOut(nil)
        isProgrammaticClose = false
    }

    func windowWillClose(_ notification: Notification) {
        if !isProgrammaticClose {
            onExitRequested()
        }
    }

    private func positionNearTopCenter() {
        guard let panel = window else { return }
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let width = panel.frame.width
        let height = panel.frame.height
        let x = screenFrame.midX - width / 2.0
        let y = screenFrame.maxY - height - min(110.0, screenFrame.height * 0.14)
        panel.setFrameOrigin(NSPoint(x: round(x), y: round(y)))
    }

    private func setupUI(in panel: NSPanel) {
        let visualEffect = NSVisualEffectView(frame: panel.contentRect(forFrameRect: panel.frame))
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.autoresizingMask = [.width, .height]
        panel.contentView = visualEffect

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .centerX
        root.spacing = 10
        root.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: visualEffect.topAnchor, constant: 28),
            root.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 24),
            root.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -24),
            root.bottomAnchor.constraint(lessThanOrEqualTo: visualEffect.bottomAnchor, constant: -18)
        ])

        // Header row: icon + title
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8

        let iconConfig = NSImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
        if let iconImage = NSImage(systemSymbolName: "keyboard.fill", accessibilityDescription: "清理键盘")?
            .withSymbolConfiguration(iconConfig) {
            let iconView = NSImageView(image: iconImage)
            iconView.contentTintColor = .controlAccentColor
            headerRow.addArrangedSubview(iconView)
        }

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .labelColor
        headerRow.addArrangedSubview(titleLabel)
        root.addArrangedSubview(headerRow)

        // Subtitle
        subtitleLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.alignment = .center
        root.addArrangedSubview(subtitleLabel)

        // Live counter badge
        counterLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        counterLabel.textColor = .labelColor
        counterLabel.alignment = .center
        root.addArrangedSubview(counterLabel)

        // Optional Secure Event Input warning
        secureInputWarningLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        secureInputWarningLabel.textColor = .systemOrange
        secureInputWarningLabel.alignment = .center
        secureInputWarningLabel.preferredMaxLayoutWidth = 348
        secureInputWarningLabel.isHidden = true
        root.addArrangedSubview(secureInputWarningLabel)

        // Hardware power/Touch ID footnote
        footnoteLabel.font = .systemFont(ofSize: 11, weight: .regular)
        footnoteLabel.textColor = .tertiaryLabelColor
        footnoteLabel.alignment = .center
        footnoteLabel.preferredMaxLayoutWidth = 348
        root.addArrangedSubview(footnoteLabel)

        // Trackpad-only exit button (explicitly no keyboard shortcut)
        exitButton.target = self
        exitButton.action = #selector(exitClicked)
        exitButton.bezelStyle = .rounded
        exitButton.controlSize = .large
        exitButton.keyEquivalent = ""
        root.setCustomSpacing(14, after: footnoteLabel)
        root.addArrangedSubview(exitButton)
    }

    @objc private func exitClicked() {
        onExitRequested()
    }
}
