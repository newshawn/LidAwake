import AppKit
import CoreFoundation
import Foundation

// MARK: - System Menu Bar Spacing Model & Store

struct SystemMenuBarSpacing: Equatable {
    static let spacingKey = "NSStatusItemSpacing"
    static let selectionPaddingKey = "NSStatusItemSelectionPadding"

    static let defaultSpacing = 16
    static let defaultSelectionPadding = 12
    static let range: ClosedRange<Int> = 0...20

    var spacing: Int?
    var selectionPadding: Int?

    static let systemDefault = SystemMenuBarSpacing(spacing: nil, selectionPadding: nil)

    var isSystemDefault: Bool { spacing == nil && selectionPadding == nil }

    var effectiveSpacing: Int { Self.clamp(spacing ?? Self.defaultSpacing) }
    var effectiveSelectionPadding: Int { Self.clamp(selectionPadding ?? Self.defaultSelectionPadding) }

    var clamped: SystemMenuBarSpacing {
        SystemMenuBarSpacing(
            spacing: spacing.map(Self.clamp),
            selectionPadding: selectionPadding.map(Self.clamp)
        )
    }

    var matchingPreset: SystemMenuBarSpacingPreset? {
        if isSystemDefault { return .systemDefault }
        return SystemMenuBarSpacingPreset.allCases.first { preset in
            preset != .systemDefault && preset.value == self
        }
    }

    var summaryText: String {
        if isSystemDefault {
            return "系统默认（约 \(Self.defaultSpacing) / \(Self.defaultSelectionPadding) pt）"
        }
        return "\(effectiveSpacing) / \(effectiveSelectionPadding) pt"
    }

    static func clamp(_ value: Int) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

enum SystemMenuBarSpacingPreset: Int, CaseIterable {
    case systemDefault = 0
    case systemAligned = 1
    case balanced = 2
    case compact = 3
    case tight = 4

    var value: SystemMenuBarSpacing {
        switch self {
        case .systemDefault: return .systemDefault
        case .systemAligned: return SystemMenuBarSpacing(spacing: 12, selectionPadding: 8)
        case .balanced: return SystemMenuBarSpacing(spacing: 8, selectionPadding: 8)
        case .compact: return SystemMenuBarSpacing(spacing: 6, selectionPadding: 6)
        case .tight: return SystemMenuBarSpacing(spacing: 4, selectionPadding: 4)
        }
    }

    var menuTitle: String {
        switch self {
        case .systemDefault: return "系统默认（约 16 / 12）"
        case .systemAligned: return "对齐系统（12 / 8）"
        case .balanced: return "适中紧凑（8 / 8）"
        case .compact: return "高密度紧凑（6 / 6）"
        case .tight: return "极限紧凑（4 / 4）"
        }
    }

    var buttonTitle: String {
        switch self {
        case .systemDefault: return "默认"
        case .systemAligned: return "12 / 8"
        case .balanced: return "8 / 8"
        case .compact: return "6 / 6"
        case .tight: return "4 / 4"
        }
    }
}

enum MenuBarSpacingError: LocalizedError, Equatable {
    case synchronizeFailed
    case refreshFailed(code: Int32, detail: String)

    var errorDescription: String? {
        switch self {
        case .synchronizeFailed:
            return "写入系统偏好配置失败，未能同步到磁盘。"
        case .refreshFailed(let code, let detail):
            return detail.isEmpty
                ? "刷新控制中心失败（退出码 \(code)）。"
                : "刷新控制中心失败（退出码 \(code)）：\(detail)"
        }
    }
}

protocol MenuBarSpacingStore {
    func read() -> SystemMenuBarSpacing
    func write(_ value: SystemMenuBarSpacing) throws
    func refreshMenuBar() throws
}

struct MenuBarSpacingService {
    let store: MenuBarSpacingStore

    init(store: MenuBarSpacingStore = CFMenuBarSpacingStore.shared) {
        self.store = store
    }

    func current() -> SystemMenuBarSpacing {
        store.read()
    }

    func apply(_ value: SystemMenuBarSpacing) throws -> SystemMenuBarSpacing {
        let normalized = value.isSystemDefault ? .systemDefault : value.clamped
        try store.write(normalized)
        try store.refreshMenuBar()
        return store.read()
    }
}

struct CFMenuBarSpacingStore: MenuBarSpacingStore {
    static let shared = CFMenuBarSpacingStore()

    let applicationID: CFString

    init(applicationID: CFString = kCFPreferencesAnyApplication) {
        self.applicationID = applicationID
    }

    func read() -> SystemMenuBarSpacing {
        CFPreferencesSynchronize(
            applicationID,
            kCFPreferencesCurrentUser,
            kCFPreferencesCurrentHost
        )
        CFPreferencesSynchronize(
            applicationID,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        return SystemMenuBarSpacing(
            spacing: readInt(forKey: SystemMenuBarSpacing.spacingKey),
            selectionPadding: readInt(forKey: SystemMenuBarSpacing.selectionPaddingKey)
        )
    }

    func write(_ value: SystemMenuBarSpacing) throws {
        setInt(value.spacing, forKey: SystemMenuBarSpacing.spacingKey)
        setInt(value.selectionPadding, forKey: SystemMenuBarSpacing.selectionPaddingKey)
        let syncedCurrent = CFPreferencesSynchronize(
            applicationID,
            kCFPreferencesCurrentUser,
            kCFPreferencesCurrentHost
        )
        let syncedAny = CFPreferencesSynchronize(
            applicationID,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        guard syncedCurrent && syncedAny else {
            throw MenuBarSpacingError.synchronizeFailed
        }
    }

    func refreshMenuBar() throws {
        let ccRes = SafeProcessRunner.run("/usr/bin/killall", arguments: ["ControlCenter"], timeout: 5.0)
        guard ccRes.exitCode == 0 else {
            let detail = ccRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw MenuBarSpacingError.refreshFailed(code: ccRes.exitCode, detail: detail)
        }

        // Best-effort refresh for SystemUIServer so legacy system status items also pick up new spacing
        _ = SafeProcessRunner.run("/usr/bin/killall", arguments: ["SystemUIServer"], timeout: 5.0)
    }

    private func readInt(forKey key: String) -> Int? {
        if let rawCurrent = CFPreferencesCopyValue(
            key as CFString,
            applicationID,
            kCFPreferencesCurrentUser,
            kCFPreferencesCurrentHost
        ) {
            if let parsed = parseInt(rawCurrent) { return parsed }
        }
        if let rawAny = CFPreferencesCopyValue(
            key as CFString,
            applicationID,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) {
            if let parsed = parseInt(rawAny) { return parsed }
        }
        return nil
    }

    private func parseInt(_ raw: CFPropertyList) -> Int? {
        if let number = raw as? NSNumber { return number.intValue }
        if let text = raw as? String { return Int(text) }
        return nil
    }

    private func setInt(_ value: Int?, forKey key: String) {
        let cfValue: CFPropertyList? = value.map { NSNumber(value: SystemMenuBarSpacing.clamp($0)) }
        CFPreferencesSetValue(
            key as CFString,
            cfValue,
            applicationID,
            kCFPreferencesCurrentUser,
            kCFPreferencesCurrentHost
        )
        if value == nil {
            // Also clear AnyHost (e.g., settings created via `defaults write -g`) so reset truly restores system default
            CFPreferencesSetValue(
                key as CFString,
                nil,
                applicationID,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
        }
    }
}

// MARK: - Control Center Wi-Fi & Battery Visibility Service

struct SystemTrayItemsService {
    private static let domain = "com.apple.controlcenter" as CFString
    private static let wifiKey = "WiFi" as CFString
    private static let batteryKey = "Battery" as CFString

    private static let hiddenValue = 8
    private static let visibleFallbackValue = 2
    static let backupWifiDefaultsKey = "backupControlCenterWiFi"
    static let backupBatteryDefaultsKey = "backupControlCenterBattery"
    private static let unsetSentinel = -1

    private let defaults: UserDefaults
    private let readIntImpl: (CFString) -> Int?
    private let setRawIntImpl: (Int?, CFString) -> Void
    private let synchronizeImpl: () -> Bool
    private let refreshMenuBarImpl: () throws -> Void

    init(
        defaults: UserDefaults = .standard,
        readInt: ((CFString) -> Int?)? = nil,
        setRawInt: ((Int?, CFString) -> Void)? = nil,
        synchronize: (() -> Bool)? = nil,
        refreshMenuBar: (() throws -> Void)? = nil
    ) {
        self.defaults = defaults
        self.readIntImpl = readInt ?? Self.liveReadInt
        self.setRawIntImpl = setRawInt ?? Self.liveSetRawInt
        self.synchronizeImpl = synchronize ?? {
            CFPreferencesSynchronize(Self.domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        }
        self.refreshMenuBarImpl = refreshMenuBar ?? {
            try CFMenuBarSpacingStore.shared.refreshMenuBar()
        }
    }

    func isWifiAndBatteryHidden() -> Bool {
        _ = synchronizeImpl()
        let wifi = readIntImpl(Self.wifiKey)
        let battery = readIntImpl(Self.batteryKey)
        return wifi == Self.hiddenValue && battery == Self.hiddenValue
    }

    func setWifiAndBatteryHidden(_ hidden: Bool) throws {
        _ = synchronizeImpl()

        if hidden {
            if defaults.object(forKey: Self.backupWifiDefaultsKey) == nil {
                defaults.set(readIntImpl(Self.wifiKey) ?? Self.unsetSentinel, forKey: Self.backupWifiDefaultsKey)
            }
            if defaults.object(forKey: Self.backupBatteryDefaultsKey) == nil {
                defaults.set(readIntImpl(Self.batteryKey) ?? Self.unsetSentinel, forKey: Self.backupBatteryDefaultsKey)
            }
            setRawIntImpl(Self.hiddenValue, Self.wifiKey)
            setRawIntImpl(Self.hiddenValue, Self.batteryKey)
        } else {
            restoreKey(Self.wifiKey, backupDefaultsKey: Self.backupWifiDefaultsKey)
            restoreKey(Self.batteryKey, backupDefaultsKey: Self.backupBatteryDefaultsKey)
        }

        guard synchronizeImpl() else {
            throw MenuBarSpacingError.synchronizeFailed
        }

        if !hidden {
            defaults.removeObject(forKey: Self.backupWifiDefaultsKey)
            defaults.removeObject(forKey: Self.backupBatteryDefaultsKey)
        }
        try refreshMenuBarImpl()
    }

    private func restoreKey(_ key: CFString, backupDefaultsKey: String) {
        if defaults.object(forKey: backupDefaultsKey) != nil {
            let saved = defaults.integer(forKey: backupDefaultsKey)
            if saved == Self.unsetSentinel {
                setRawIntImpl(nil, key)
            } else if saved != Self.hiddenValue {
                setRawIntImpl(saved, key)
            } else {
                setRawIntImpl(Self.visibleFallbackValue, key)
            }
        } else {
            setRawIntImpl(Self.visibleFallbackValue, key)
        }
    }

    private static func liveReadInt(forKey key: CFString) -> Int? {
        guard let raw = CFPreferencesCopyValue(
            key,
            Self.domain,
            kCFPreferencesCurrentUser,
            kCFPreferencesCurrentHost
        ) else {
            return nil
        }
        if let number = raw as? NSNumber { return number.intValue }
        if let text = raw as? String { return Int(text) }
        return nil
    }

    private static func liveSetRawInt(_ value: Int?, forKey key: CFString) {
        let cfValue: CFPropertyList? = value.map { NSNumber(value: $0) }
        CFPreferencesSetValue(
            key,
            cfValue,
            Self.domain,
            kCFPreferencesCurrentUser,
            kCFPreferencesCurrentHost
        )
    }
}

// MARK: - Native AppKit Custom Spacing Window

final class MenuBarSpacingWindowController: NSWindowController, NSWindowDelegate {
    private let service: MenuBarSpacingService
    private let onApplied: () -> Void
    private let onClosed: () -> Void

    private var saved: SystemMenuBarSpacing = .systemDefault
    private var draftIsDefault = true
    private var draftSpacing = SystemMenuBarSpacing.defaultSpacing
    private var draftPadding = SystemMenuBarSpacing.defaultSelectionPadding
    private var isApplying = false

    private let currentValueLabel = NSTextField(labelWithString: "")
    private var presetButtons: [SystemMenuBarSpacingPreset: NSButton] = [:]
    private let spacingSlider = NSSlider()
    private let spacingValueLabel = NSTextField(labelWithString: "")
    private let paddingSlider = NSSlider()
    private let paddingValueLabel = NSTextField(labelWithString: "")
    private let feedbackLabel = NSTextField(wrappingLabelWithString: "")
    private let resetButton = NSButton(title: "恢复系统默认", target: nil, action: nil)
    private let applyButton = NSButton(title: "应用并刷新", target: nil, action: nil)

    private var draftValue: SystemMenuBarSpacing {
        if draftIsDefault { return .systemDefault }
        return SystemMenuBarSpacing(spacing: draftSpacing, selectionPadding: draftPadding)
    }

    init(
        service: MenuBarSpacingService = MenuBarSpacingService(),
        onApplied: @escaping () -> Void,
        onClosed: @escaping () -> Void
    ) {
        self.service = service
        self.onApplied = onApplied
        self.onClosed = onClosed

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 450, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "菜单栏间距调节"
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self
        setupUI()
        reloadFromSystem()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present() {
        reloadFromSystem()
        window?.center()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        onClosed()
    }

    private func setupUI() {
        guard let contentView = window?.contentView else { return }

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 14
        root.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 18),
            root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            root.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -16)
        ])

        // Row 1: Current system value
        currentValueLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        currentValueLabel.textColor = .secondaryLabelColor
        root.addArrangedSubview(makeLabeledRow(title: "当前已应用", content: currentValueLabel))

        // Row 2: Preset buttons
        let presetStack = NSStackView()
        presetStack.orientation = .horizontal
        presetStack.spacing = 8
        for preset in SystemMenuBarSpacingPreset.allCases {
            let button = NSButton(title: preset.buttonTitle, target: self, action: #selector(presetClicked(_:)))
            button.tag = preset.rawValue
            button.bezelStyle = .rounded
            button.controlSize = .small
            presetButtons[preset] = button
            presetStack.addArrangedSubview(button)
        }
        root.addArrangedSubview(makeLabeledRow(title: "快捷档位", content: presetStack))

        // Row 3: Icon spacing slider
        configureSlider(spacingSlider, action: #selector(spacingSliderChanged(_:)))
        configureValueLabel(spacingValueLabel)
        root.addArrangedSubview(makeSliderRow(title: "图标间距", slider: spacingSlider, valueLabel: spacingValueLabel))

        // Row 4: Selection padding slider
        configureSlider(paddingSlider, action: #selector(paddingSliderChanged(_:)))
        configureValueLabel(paddingValueLabel)
        root.addArrangedSubview(makeSliderRow(title: "点击底框留白", slider: paddingSlider, valueLabel: paddingValueLabel))

        // Row 5: Footnote
        let footnote = NSTextField(wrappingLabelWithString: "右侧 Wi-Fi/电池/控制中心受 macOS 最小宽度限制无法极限压缩，推荐「对齐系统（12 / 8）」或「默认」以获得均匀的左右间距。应用后系统图标立即刷新，已运行的第三方菜单栏应用需重启对应应用或注销重登后全量对齐。")
        footnote.font = .systemFont(ofSize: 11)
        footnote.textColor = .secondaryLabelColor
        footnote.preferredMaxLayoutWidth = 410
        root.addArrangedSubview(footnote)

        // Row 6: Feedback (shown after apply/error)
        feedbackLabel.font = .systemFont(ofSize: 12)
        feedbackLabel.preferredMaxLayoutWidth = 410
        feedbackLabel.isHidden = true
        root.addArrangedSubview(feedbackLabel)

        // Row 7: Action buttons
        resetButton.target = self
        resetButton.action = #selector(resetClicked)
        resetButton.bezelStyle = .rounded

        applyButton.target = self
        applyButton.action = #selector(applyClicked)
        applyButton.bezelStyle = .rounded
        applyButton.keyEquivalent = "\r"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions = NSStackView(views: [spacer, resetButton, applyButton])
        actions.orientation = .horizontal
        actions.spacing = 10
        actions.widthAnchor.constraint(equalToConstant: 410).isActive = true
        root.addArrangedSubview(actions)
    }

    private func makeLabeledRow(title: String, content: NSView) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13)
        label.alignment = .right
        label.widthAnchor.constraint(equalToConstant: 86).isActive = true

        let row = NSStackView(views: [label, content])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        return row
    }

    private func makeSliderRow(title: String, slider: NSSlider, valueLabel: NSTextField) -> NSStackView {
        let container = NSStackView(views: [slider, valueLabel])
        container.orientation = .horizontal
        container.alignment = .centerY
        container.spacing = 10
        slider.widthAnchor.constraint(equalToConstant: 248).isActive = true
        return makeLabeledRow(title: title, content: container)
    }

    private func configureSlider(_ slider: NSSlider, action: Selector) {
        slider.minValue = Double(SystemMenuBarSpacing.range.lowerBound)
        slider.maxValue = Double(SystemMenuBarSpacing.range.upperBound)
        slider.numberOfTickMarks = SystemMenuBarSpacing.range.count
        slider.allowsTickMarkValuesOnly = true
        slider.isContinuous = true
        slider.target = self
        slider.action = action
    }

    private func configureValueLabel(_ label: NSTextField) {
        label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.alignment = .right
        label.widthAnchor.constraint(equalToConstant: 44).isActive = true
    }

    private func reloadFromSystem() {
        saved = service.current()
        draftIsDefault = saved.isSystemDefault
        draftSpacing = saved.effectiveSpacing
        draftPadding = saved.effectiveSelectionPadding
        updateControls()
    }

    private func updateControls() {
        currentValueLabel.stringValue = saved.summaryText
        spacingSlider.integerValue = draftSpacing
        spacingValueLabel.stringValue = "\(draftSpacing) pt"
        paddingSlider.integerValue = draftPadding
        paddingValueLabel.stringValue = "\(draftPadding) pt"

        let activePreset = draftValue.matchingPreset
        for (preset, button) in presetButtons {
            button.isEnabled = !isApplying
            button.contentTintColor = (preset == activePreset) ? .controlAccentColor : nil
            button.font = .systemFont(ofSize: 11, weight: (preset == activePreset) ? .semibold : .regular)
        }

        spacingSlider.isEnabled = !isApplying
        paddingSlider.isEnabled = !isApplying
        resetButton.isEnabled = !isApplying && !(saved.isSystemDefault && draftIsDefault)
        applyButton.isEnabled = !isApplying
        applyButton.hasDestructiveAction = false
    }

    @objc private func presetClicked(_ sender: NSButton) {
        guard let preset = SystemMenuBarSpacingPreset(rawValue: sender.tag) else { return }
        let value = preset.value
        draftIsDefault = value.isSystemDefault
        draftSpacing = value.effectiveSpacing
        draftPadding = value.effectiveSelectionPadding
        feedbackLabel.isHidden = true
        updateControls()
    }

    @objc private func spacingSliderChanged(_ sender: NSSlider) {
        draftSpacing = SystemMenuBarSpacing.clamp(sender.integerValue)
        draftIsDefault = false
        feedbackLabel.isHidden = true
        updateControls()
    }

    @objc private func paddingSliderChanged(_ sender: NSSlider) {
        draftPadding = SystemMenuBarSpacing.clamp(sender.integerValue)
        draftIsDefault = false
        feedbackLabel.isHidden = true
        updateControls()
    }

    @objc private func resetClicked() {
        applyTarget(.systemDefault)
    }

    @objc private func applyClicked() {
        applyTarget(draftValue)
    }

    private func applyTarget(_ target: SystemMenuBarSpacing) {
        isApplying = true
        feedbackLabel.isHidden = true
        updateControls()

        let service = self.service
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<SystemMenuBarSpacing, Error>
            do {
                result = .success(try service.apply(target))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isApplying = false
                switch result {
                case .success(let updated):
                    self.saved = updated
                    self.draftIsDefault = updated.isSystemDefault
                    self.draftSpacing = updated.effectiveSpacing
                    self.draftPadding = updated.effectiveSelectionPadding
                    self.feedbackLabel.textColor = .secondaryLabelColor
                    self.feedbackLabel.stringValue = updated.isSystemDefault
                        ? "已恢复系统默认间距并刷新系统菜单栏。"
                        : "已应用 \(updated.summaryText) 并刷新系统菜单栏。"
                    self.feedbackLabel.isHidden = false
                    self.onApplied()
                case .failure(let error):
                    self.feedbackLabel.textColor = .systemOrange
                    self.feedbackLabel.stringValue = "应用失败：\(error.localizedDescription)"
                    self.feedbackLabel.isHidden = false
                }
                self.updateControls()
            }
        }
    }
}
