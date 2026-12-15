import AppKit
import Foundation

// MARK: - Window Manager (Zero Idle Overhead)

final class AppUninstallerWindowManager {
    private var controller: AppUninstallerWindowController?

    var isExecutingUninstall: Bool {
        controller?.isCurrentlyExecuting ?? false
    }

    func show() {
        if let existing = controller, let win = existing.window {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            win.orderFrontRegardless()
            return
        }

        let ctrl = AppUninstallerWindowController { [weak self] in
            self?.controller = nil
        }
        controller = ctrl
        ctrl.presentWindow()
    }

    func closeIfOpen() {
        controller?.window?.close()
        controller = nil
    }
}

// MARK: - Appearance-Aware Tinted View

private final class TintedBackgroundView: NSView {
    var colorProvider: () -> NSColor

    init(colorProvider: @escaping () -> NSColor) {
        self.colorProvider = colorProvider
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateLayer() {
        layer?.backgroundColor = colorProvider().cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

// MARK: - Drag-and-Drop Container

private final class AppDropContainerView: NSView {
    var onDropAppURL: ((URL) -> Void)?
    var isDropEnabled = true
    private var isDragHighlighted = false {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard isDropEnabled, extractAppURL(from: sender) != nil else { return [] }
        isDragHighlighted = true
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isDragHighlighted = false
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDropEnabled && extractAppURL(from: sender) != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDragHighlighted = false
        guard isDropEnabled, let url = extractAppURL(from: sender) else { return false }
        onDropAppURL?(url)
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isDragHighlighted else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.08).setFill()
        bounds.fill()
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 3), xRadius: 8, yRadius: 8)
        border.lineWidth = 2.5
        NSColor.controlAccentColor.withAlphaComponent(0.85).setStroke()
        border.stroke()
    }

    private func extractAppURL(from info: NSDraggingInfo) -> URL? {
        guard let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return nil
        }
        return urls.first(where: { $0.pathExtension.lowercased() == "app" })
    }
}

// MARK: - Remnant Row Representation

private enum RemnantRow {
    case header(category: UninstallerItemCategory, count: Int, totalBytes: UInt64)
    case item(UninstallerItem)
}

// MARK: - Window Controller

final class AppUninstallerWindowController: NSWindowController,
    NSWindowDelegate,
    NSTableViewDataSource,
    NSTableViewDelegate,
    NSSearchFieldDelegate,
    NSMenuDelegate {

    private static let frameDefaultsKey = "LidAwake.AppUninstallerWindowFrame"
    private static let defaultSize = NSSize(width: 840, height: 540)
    private static let minSize = NSSize(width: 680, height: 440)

    private let scanner = AppUninstallerScanner()
    private let executor = AppUninstallerExecutor()
    private let workQueue = DispatchQueue(label: "com.local.lidawake.uninstaller", qos: .userInitiated)
    private let onClosed: () -> Void

    private var allApps: [InstalledAppInfo] = []
    private var filteredApps: [InstalledAppInfo] = []
    private var selectedApp: InstalledAppInfo?
    private var currentScanResult: UninstallerScanResult?
    private var selectedItemIDs: Set<String> = []
    private var remnantRows: [RemnantRow] = []
    private var iconCache: [String: NSImage] = [:]

    private let generationLock = NSLock()
    private var scanGeneration: UInt64 = 0
    private(set) var isCurrentlyExecuting = false

    // UI Elements
    private var dropContainer: AppDropContainerView!
    private let searchField = NSSearchField()
    private let refreshButton = NSButton()
    private let browseButton = NSButton()
    private let appsTableView = NSTableView()

    private let emptyStateView = NSView()
    private let detailContainer = NSView()
    private let scanningOverlay = TintedBackgroundView { NSColor.windowBackgroundColor.withAlphaComponent(0.88) }
    private let scanningSpinner = NSProgressIndicator()
    private let scanningLabel = NSTextField(labelWithString: "正在扫描残留文件…")

    private let appIconView = NSImageView()
    private let appTitleLabel = NSTextField(labelWithString: "")
    private let appSubtitleLabel = NSTextField(labelWithString: "")
    private let runningBadge = NSTextField(labelWithString: "运行中")
    private let selectUserAllButton = NSButton()
    private let clearSelectionButton = NSButton()

    private let tccBanner = TintedBackgroundView { NSColor.systemOrange.withAlphaComponent(0.10) }
    private let tccLabel = NSTextField(wrappingLabelWithString: "")
    private var tccZeroHeightConstraint: NSLayoutConstraint!

    private let remnantsTableView = NSTableView()
    private let summaryLabel = NSTextField(labelWithString: "")
    private let uninstallButton = NSButton()
    private let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        return f
    }()

    init(onClosed: @escaping () -> Void) {
        self.onClosed = onClosed
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "彻底卸载软件"
        window.minSize = Self.minSize
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildUI()
        restoreWindowFrame()
        reloadInstalledApps()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func presentWindow() {
        guard let win = window else { return }
        // Briefly raise above active browser/IDE in .accessory policy, then drop to .normal on resign key
        win.level = .floating
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.orderFrontRegardless()
    }

    // MARK: - Window Lifecycle & Frame Persistence

    func windowDidMove(_ notification: Notification) {
        saveWindowFrame()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        saveWindowFrame()
    }

    func windowDidResignKey(_ notification: Notification) {
        if !NSApp.isActive {
            window?.level = .normal
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isCurrentlyExecuting {
            NSSound.beep()
            return false
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        saveWindowFrame()
        bumpGeneration()
        iconCache.removeAll()
        allApps.removeAll()
        filteredApps.removeAll()
        remnantRows.removeAll()
        onClosed()
    }

    private func saveWindowFrame() {
        guard let win = window else { return }
        UserDefaults.standard.set(NSStringFromRect(win.frame), forKey: Self.frameDefaultsKey)
    }

    private func restoreWindowFrame() {
        guard let win = window else { return }
        let screens = NSScreen.screens
        let mouseScreen = screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main ?? screens.first

        if let savedStr = UserDefaults.standard.string(forKey: Self.frameDefaultsKey) {
            var rect = NSRectFromString(savedStr)
            if rect.width >= Self.minSize.width && rect.height >= Self.minSize.height {
                let targetScreen = screens.max(by: {
                    $0.visibleFrame.intersection(rect).area < $1.visibleFrame.intersection(rect).area
                }).flatMap { $0.visibleFrame.intersection(rect).area > 0 ? $0 : nil } ?? mouseScreen

                if let visible = targetScreen?.visibleFrame {
                    rect.size.width = min(rect.width, visible.width)
                    rect.size.height = min(rect.height, visible.height)
                    rect.origin.x = min(max(rect.origin.x, visible.minX), visible.maxX - rect.width)
                    rect.origin.y = min(max(rect.origin.y, visible.minY), visible.maxY - rect.height)
                }
                win.setFrame(rect, display: false)
                return
            }
        }

        if let visible = mouseScreen?.visibleFrame {
            let size = NSSize(
                width: min(Self.defaultSize.width, visible.width - 40),
                height: min(Self.defaultSize.height, visible.height - 40)
            )
            let origin = NSPoint(
                x: visible.midX - size.width / 2,
                y: visible.midY - size.height / 2
            )
            win.setFrame(NSRect(origin: origin, size: size), display: false)
        }
    }

    // MARK: - UI Construction

    private func buildUI() {
        guard let win = window else { return }

        dropContainer = AppDropContainerView(frame: win.contentView?.bounds ?? .zero)
        dropContainer.autoresizingMask = [.width, .height]
        dropContainer.onDropAppURL = { [weak self] url in
            self?.handleExternalAppURL(url)
        }
        win.contentView = dropContainer

        let splitView = NSSplitView()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.translatesAutoresizingMaskIntoConstraints = false
        dropContainer.addSubview(splitView)

        NSLayoutConstraint.activate([
            splitView.leadingAnchor.constraint(equalTo: dropContainer.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: dropContainer.trailingAnchor),
            splitView.topAnchor.constraint(equalTo: dropContainer.topAnchor),
            splitView.bottomAnchor.constraint(equalTo: dropContainer.bottomAnchor)
        ])

        let leftPane = buildLeftPane()
        let rightPane = buildRightPane()
        splitView.addArrangedSubview(leftPane)
        splitView.addArrangedSubview(rightPane)
        splitView.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 1)

        NSLayoutConstraint.activate([
            leftPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 230),
            leftPane.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            rightPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 420)
        ])
        splitView.setPosition(255, ofDividerAt: 0)
    }

    private func buildLeftPane() -> NSView {
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false

        searchField.placeholderString = "搜索已安装应用…"
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        refreshButton.bezelStyle = .texturedRounded
        refreshButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "刷新列表")
        refreshButton.toolTip = "刷新已安装应用列表"
        refreshButton.target = self
        refreshButton.action = #selector(refreshAppsAction)
        refreshButton.translatesAutoresizingMaskIntoConstraints = false

        browseButton.title = "选择 .app…"
        browseButton.bezelStyle = .rounded
        browseButton.controlSize = .small
        browseButton.target = self
        browseButton.action = #selector(browseAppAction)
        browseButton.translatesAutoresizingMaskIntoConstraints = false

        let topBar = NSStackView(views: [searchField, refreshButton])
        topBar.orientation = .horizontal
        topBar.spacing = 6
        topBar.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("AppCol"))
        col.resizingMask = .autoresizingMask
        appsTableView.addTableColumn(col)
        appsTableView.headerView = nil
        appsTableView.rowHeight = 40
        appsTableView.style = .sourceList
        appsTableView.dataSource = self
        appsTableView.delegate = self

        let scroll = NSScrollView()
        scroll.documentView = appsTableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let bottomHint = NSTextField(labelWithString: "也可直接拖入 .app")
        bottomHint.font = .systemFont(ofSize: 11)
        bottomHint.textColor = .secondaryLabelColor
        bottomHint.translatesAutoresizingMaskIntoConstraints = false

        let bottomBar = NSStackView(views: [browseButton, NSView(), bottomHint])
        bottomBar.orientation = .horizontal
        bottomBar.alignment = .centerY
        bottomBar.translatesAutoresizingMaskIntoConstraints = false

        pane.addSubview(topBar)
        pane.addSubview(scroll)
        pane.addSubview(bottomBar)

        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 10),
            topBar.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -10),
            topBar.topAnchor.constraint(equalTo: pane.topAnchor, constant: 10),
            refreshButton.widthAnchor.constraint(equalToConstant: 28),

            scroll.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -6),

            bottomBar.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 10),
            bottomBar.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -10),
            bottomBar.bottomAnchor.constraint(equalTo: pane.bottomAnchor, constant: -10)
        ])

        return pane
    }

    private func buildRightPane() -> NSView {
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false

        // Empty state
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        let emptyIcon = NSImageView()
        emptyIcon.image = NSImage(systemSymbolName: "trash.circle", accessibilityDescription: nil)
        emptyIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 38, weight: .light)
        emptyIcon.contentTintColor = .tertiaryLabelColor
        emptyIcon.translatesAutoresizingMaskIntoConstraints = false

        let emptyTitle = NSTextField(labelWithString: "从左侧选择应用，或将 .app 拖入此窗口")
        emptyTitle.font = .systemFont(ofSize: 14, weight: .medium)
        emptyTitle.textColor = .secondaryLabelColor
        emptyTitle.alignment = .center

        let emptySub = NSTextField(labelWithString: "自动扫描应用本体、数据配置、缓存日志与后台启动项\n用户级文件默认移入废纸篓（可恢复），系统级残留需手动勾选并授权")
        emptySub.font = .systemFont(ofSize: 12)
        emptySub.textColor = .tertiaryLabelColor
        emptySub.alignment = .center
        emptySub.maximumNumberOfLines = 3

        let emptyStack = NSStackView(views: [emptyIcon, emptyTitle, emptySub])
        emptyStack.orientation = .vertical
        emptyStack.alignment = .centerX
        emptyStack.spacing = 10
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.addSubview(emptyStack)

        NSLayoutConstraint.activate([
            emptyStack.centerXAnchor.constraint(equalTo: emptyStateView.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: emptyStateView.centerYAnchor),
            emptyStack.leadingAnchor.constraint(greaterThanOrEqualTo: emptyStateView.leadingAnchor, constant: 24),
            emptyStack.trailingAnchor.constraint(lessThanOrEqualTo: emptyStateView.trailingAnchor, constant: -24)
        ])

        // Detail container
        detailContainer.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.isHidden = true

        // Header
        appIconView.imageScaling = .scaleProportionallyUpOrDown
        appIconView.translatesAutoresizingMaskIntoConstraints = false

        appTitleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        appTitleLabel.lineBreakMode = .byTruncatingTail
        appSubtitleLabel.font = .systemFont(ofSize: 11.5)
        appSubtitleLabel.textColor = .secondaryLabelColor
        appSubtitleLabel.lineBreakMode = .byTruncatingMiddle

        runningBadge.font = .systemFont(ofSize: 11, weight: .medium)
        runningBadge.textColor = .systemOrange
        runningBadge.isHidden = true

        let titleRow = NSStackView(views: [appTitleLabel, runningBadge])
        titleRow.orientation = .horizontal
        titleRow.spacing = 8
        titleRow.alignment = .firstBaseline

        let titleStack = NSStackView(views: [titleRow, appSubtitleLabel])
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 2

        selectUserAllButton.title = "全选用户项"
        selectUserAllButton.bezelStyle = .rounded
        selectUserAllButton.controlSize = .small
        selectUserAllButton.target = self
        selectUserAllButton.action = #selector(selectAllUserItemsAction)

        clearSelectionButton.title = "清空选择"
        clearSelectionButton.bezelStyle = .rounded
        clearSelectionButton.controlSize = .small
        clearSelectionButton.target = self
        clearSelectionButton.action = #selector(clearSelectionAction)

        let headerActions = NSStackView(views: [selectUserAllButton, clearSelectionButton])
        headerActions.orientation = .horizontal
        headerActions.spacing = 6

        let headerView = NSView()
        headerView.translatesAutoresizingMaskIntoConstraints = false
        headerView.addSubview(appIconView)
        headerView.addSubview(titleStack)
        headerView.addSubview(headerActions)
        titleStack.translatesAutoresizingMaskIntoConstraints = false
        headerActions.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            appIconView.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 14),
            appIconView.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            appIconView.widthAnchor.constraint(equalToConstant: 36),
            appIconView.heightAnchor.constraint(equalToConstant: 36),

            titleStack.leadingAnchor.constraint(equalTo: appIconView.trailingAnchor, constant: 10),
            titleStack.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            titleStack.trailingAnchor.constraint(lessThanOrEqualTo: headerActions.leadingAnchor, constant: -10),

            headerActions.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -14),
            headerActions.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            headerView.heightAnchor.constraint(equalToConstant: 56)
        ])

        let headerSep = NSBox()
        headerSep.boxType = .separator
        headerSep.translatesAutoresizingMaskIntoConstraints = false

        // TCC Permission Banner (dynamic height when shown, collapsed when hidden)
        tccBanner.translatesAutoresizingMaskIntoConstraints = false
        tccBanner.isHidden = true

        tccLabel.font = .systemFont(ofSize: 11)
        tccLabel.textColor = .secondaryLabelColor
        tccLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tccLabel.translatesAutoresizingMaskIntoConstraints = false

        let openFDA = NSButton(title: "前往授权", target: self, action: #selector(openFullDiskAccessSettings))
        openFDA.bezelStyle = .rounded
        openFDA.controlSize = .mini
        openFDA.setContentCompressionResistancePriority(.required, for: .horizontal)
        openFDA.translatesAutoresizingMaskIntoConstraints = false

        tccBanner.addSubview(tccLabel)
        tccBanner.addSubview(openFDA)
        tccZeroHeightConstraint = tccBanner.heightAnchor.constraint(equalToConstant: 0)
        tccZeroHeightConstraint.isActive = true

        let tccTop = tccLabel.topAnchor.constraint(equalTo: tccBanner.topAnchor, constant: 6)
        tccTop.priority = .defaultHigh
        let tccBottom = tccLabel.bottomAnchor.constraint(equalTo: tccBanner.bottomAnchor, constant: -6)
        tccBottom.priority = .defaultHigh

        NSLayoutConstraint.activate([
            tccTop,
            tccBottom,
            tccLabel.leadingAnchor.constraint(equalTo: tccBanner.leadingAnchor, constant: 12),
            tccLabel.trailingAnchor.constraint(lessThanOrEqualTo: openFDA.leadingAnchor, constant: -8),
            openFDA.trailingAnchor.constraint(equalTo: tccBanner.trailingAnchor, constant: -12),
            openFDA.centerYAnchor.constraint(equalTo: tccBanner.centerYAnchor)
        ])

        // Remnants table
        let remCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("RemnantCol"))
        remCol.resizingMask = .autoresizingMask
        remnantsTableView.addTableColumn(remCol)
        remnantsTableView.headerView = nil
        remnantsTableView.usesAlternatingRowBackgroundColors = false
        remnantsTableView.selectionHighlightStyle = .none
        remnantsTableView.intercellSpacing = NSSize(width: 0, height: 2)
        remnantsTableView.dataSource = self
        remnantsTableView.delegate = self

        let contextMenu = NSMenu()
        contextMenu.delegate = self
        let revealItem = NSMenuItem(title: "在 Finder 中显示", action: #selector(revealRemnantInFinder), keyEquivalent: "")
        revealItem.target = self
        let copyPathItem = NSMenuItem(title: "拷贝路径", action: #selector(copyRemnantPath), keyEquivalent: "")
        copyPathItem.target = self
        contextMenu.addItem(revealItem)
        contextMenu.addItem(copyPathItem)
        remnantsTableView.menu = contextMenu

        let remScroll = NSScrollView()
        remScroll.documentView = remnantsTableView
        remScroll.hasVerticalScroller = true
        remScroll.autohidesScrollers = true
        remScroll.borderType = .noBorder
        remScroll.translatesAutoresizingMaskIntoConstraints = false

        // Footer
        let footerSep = NSBox()
        footerSep.boxType = .separator
        footerSep.translatesAutoresizingMaskIntoConstraints = false

        summaryLabel.font = .systemFont(ofSize: 12)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false

        uninstallButton.title = "移到废纸篓"
        uninstallButton.bezelStyle = .rounded
        uninstallButton.hasDestructiveAction = true
        // Never bind Return key to a destructive action so typing/IME confirmation in search cannot trigger uninstall
        uninstallButton.keyEquivalent = ""
        uninstallButton.target = self
        uninstallButton.action = #selector(confirmAndUninstallAction)
        uninstallButton.translatesAutoresizingMaskIntoConstraints = false

        let footerView = NSView()
        footerView.translatesAutoresizingMaskIntoConstraints = false
        footerView.addSubview(summaryLabel)
        footerView.addSubview(uninstallButton)

        NSLayoutConstraint.activate([
            footerView.heightAnchor.constraint(equalToConstant: 48),
            summaryLabel.leadingAnchor.constraint(equalTo: footerView.leadingAnchor, constant: 14),
            summaryLabel.centerYAnchor.constraint(equalTo: footerView.centerYAnchor),
            summaryLabel.trailingAnchor.constraint(lessThanOrEqualTo: uninstallButton.leadingAnchor, constant: -12),
            uninstallButton.trailingAnchor.constraint(equalTo: footerView.trailingAnchor, constant: -14),
            uninstallButton.centerYAnchor.constraint(equalTo: footerView.centerYAnchor)
        ])

        detailContainer.addSubview(headerView)
        detailContainer.addSubview(headerSep)
        detailContainer.addSubview(tccBanner)
        detailContainer.addSubview(remScroll)
        detailContainer.addSubview(footerSep)
        detailContainer.addSubview(footerView)

        NSLayoutConstraint.activate([
            headerView.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
            headerView.topAnchor.constraint(equalTo: detailContainer.topAnchor),

            headerSep.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
            headerSep.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
            headerSep.topAnchor.constraint(equalTo: headerView.bottomAnchor),

            tccBanner.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
            tccBanner.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
            tccBanner.topAnchor.constraint(equalTo: headerSep.bottomAnchor),

            remScroll.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
            remScroll.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
            remScroll.topAnchor.constraint(equalTo: tccBanner.bottomAnchor),
            remScroll.bottomAnchor.constraint(equalTo: footerSep.topAnchor),

            footerSep.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
            footerSep.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
            footerSep.bottomAnchor.constraint(equalTo: footerView.topAnchor),

            footerView.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
            footerView.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
            footerView.bottomAnchor.constraint(equalTo: detailContainer.bottomAnchor)
        ])

        // Scanning / execution overlay
        scanningOverlay.translatesAutoresizingMaskIntoConstraints = false
        scanningOverlay.isHidden = true

        scanningSpinner.style = .spinning
        scanningSpinner.controlSize = .regular
        scanningLabel.font = .systemFont(ofSize: 13)
        scanningLabel.textColor = .secondaryLabelColor

        let scanStack = NSStackView(views: [scanningSpinner, scanningLabel])
        scanStack.orientation = .vertical
        scanStack.alignment = .centerX
        scanStack.spacing = 10
        scanStack.translatesAutoresizingMaskIntoConstraints = false
        scanningOverlay.addSubview(scanStack)

        NSLayoutConstraint.activate([
            scanStack.centerXAnchor.constraint(equalTo: scanningOverlay.centerXAnchor),
            scanStack.centerYAnchor.constraint(equalTo: scanningOverlay.centerYAnchor)
        ])

        pane.addSubview(emptyStateView)
        pane.addSubview(detailContainer)
        pane.addSubview(scanningOverlay)

        for sub in [emptyStateView, detailContainer, scanningOverlay] {
            NSLayoutConstraint.activate([
                sub.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
                sub.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
                sub.topAnchor.constraint(equalTo: pane.topAnchor),
                sub.bottomAnchor.constraint(equalTo: pane.bottomAnchor)
            ])
        }

        return pane
    }

    private func setControlsEnabled(_ enabled: Bool) {
        searchField.isEnabled = enabled
        refreshButton.isEnabled = enabled
        browseButton.isEnabled = enabled
        appsTableView.isEnabled = enabled
        selectUserAllButton.isEnabled = enabled
        clearSelectionButton.isEnabled = enabled
        remnantsTableView.isEnabled = enabled
        dropContainer.isDropEnabled = enabled
    }

    // MARK: - Data Loading & Scanning

    @discardableResult
    private func bumpGeneration() -> UInt64 {
        generationLock.lock()
        scanGeneration &+= 1
        let gen = scanGeneration
        generationLock.unlock()
        return gen
    }

    private func isGenerationCurrent(_ gen: UInt64) -> Bool {
        generationLock.lock()
        let current = (scanGeneration == gen)
        generationLock.unlock()
        return current
    }

    private func reloadInstalledApps(selectingPath: String? = nil) {
        workQueue.async { [weak self] in
            guard let self else { return }
            let apps = self.scanner.listInstalledApps()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.allApps = apps
                self.applySearchFilter()
                if let path = selectingPath,
                   let idx = self.filteredApps.firstIndex(where: { $0.url.path == path }) {
                    self.appsTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
                    self.appsTableView.scrollRowToVisible(idx)
                }
            }
        }
    }

    private func applySearchFilter() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.isEmpty {
            filteredApps = allApps
        } else {
            filteredApps = allApps.filter { app in
                app.displayName.lowercased().contains(query) ||
                    app.bundleName.lowercased().contains(query) ||
                    app.fileNameWithoutExtension.lowercased().contains(query) ||
                    (app.bundleIdentifier?.lowercased().contains(query) ?? false)
            }
        }
        appsTableView.reloadData()
        if let sel = selectedApp,
           let idx = filteredApps.firstIndex(where: { $0.url.path == sel.url.path }) {
            appsTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        }
    }

    private func handleExternalAppURL(_ url: URL) {
        guard !isCurrentlyExecuting else { return }
        if scanner.isSymlinkBundle(at: url) {
            showSheetAlert(
                title: "不支持直接卸载替身",
                message: UninstallerError.symlinkAppUnsupported(url.deletingPathExtension().lastPathComponent).localizedDescription
            )
            return
        }
        guard let info = scanner.inspectApp(at: url) else {
            showSheetAlert(title: "无法识别应用", message: "请选择有效的 .app 应用程序包。")
            return
        }
        if info.isSystemProtected {
            showSheetAlert(title: "受系统保护的应用", message: UninstallerError.protectedSystemApp(info.displayName).localizedDescription)
            return
        }
        if AppRemnantMatcher.isSelfApp(info, env: scanner.env) {
            showSheetAlert(title: "不支持自我卸载", message: UninstallerError.selfUninstallForbidden.localizedDescription)
            return
        }
        if !allApps.contains(where: { $0.url.path == info.url.path }) {
            allApps.insert(info, at: 0)
            applySearchFilter()
        }
        if let idx = filteredApps.firstIndex(where: { $0.url.path == info.url.path }) {
            appsTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            appsTableView.scrollRowToVisible(idx)
        }
        startScan(for: info)
    }

    private func startScan(for app: InstalledAppInfo) {
        guard !isCurrentlyExecuting else { return }
        selectedApp = app
        currentScanResult = nil
        remnantRows = []
        selectedItemIDs = []

        emptyStateView.isHidden = true
        detailContainer.isHidden = false
        scanningLabel.stringValue = "正在扫描「\(app.displayName)」的残留文件…"
        scanningOverlay.isHidden = false
        scanningSpinner.startAnimation(nil)

        appIconView.image = cachedIcon(for: app.url.path, size: 36)
        let verStr = app.version.map { " v\($0)" } ?? ""
        appTitleLabel.stringValue = app.displayName + verStr
        appSubtitleLabel.stringValue = [app.bundleIdentifier, scanner.displayPath(app.url.path)]
            .compactMap { $0 }
            .joined(separator: " · ")
        runningBadge.isHidden = true
        remnantsTableView.reloadData()
        updateFooterSummary()

        let peersSnapshot = allApps
        let gen = bumpGeneration()
        workQueue.async { [weak self] in
            guard let self else { return }
            let result = self.scanner.scan(
                app: app,
                otherInstalledApps: peersSnapshot,
                isCancelled: { [weak self] in
                    guard let self else { return true }
                    return !self.isGenerationCurrent(gen)
                }
            )
            guard self.isGenerationCurrent(gen) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isGenerationCurrent(gen) else { return }
                self.applyScanResult(result)
            }
        }
    }

    private func applyScanResult(_ result: UninstallerScanResult) {
        currentScanResult = result
        selectedItemIDs = Set(result.items.filter { $0.defaultSelected }.map { $0.id })
        runningBadge.isHidden = !result.isCurrentlyRunning
        emptyStateView.isHidden = true
        detailContainer.isHidden = false

        var rows: [RemnantRow] = []
        for category in UninstallerItemCategory.allCases {
            let group = result.items.filter { $0.category == category }
            guard !group.isEmpty else { continue }
            let totalBytes = group.reduce(UInt64(0)) { $0 &+ $1.sizeBytes }
            rows.append(.header(category: category, count: group.count, totalBytes: totalBytes))
            for item in group {
                rows.append(.item(item))
            }
        }
        remnantRows = rows

        if result.skippedProtectedDirs.isEmpty {
            tccBanner.isHidden = true
            tccZeroHeightConstraint.isActive = true
        } else {
            let dirs = result.skippedProtectedDirs.prefix(2).joined(separator: "、")
            let suffix = result.skippedProtectedDirs.count > 2 ? " 等 \(result.skippedProtectedDirs.count) 个目录" : ""
            tccLabel.stringValue = "无权限读取 \(dirs)\(suffix)，授予「完全磁盘访问权限」可扫得更全。"
            tccZeroHeightConstraint.isActive = false
            tccBanner.isHidden = false
        }

        scanningSpinner.stopAnimation(nil)
        scanningOverlay.isHidden = true
        remnantsTableView.reloadData()
        updateFooterSummary()
    }

    private func updateFooterSummary() {
        guard let result = currentScanResult else {
            summaryLabel.stringValue = ""
            uninstallButton.isEnabled = false
            return
        }
        let chosen = result.items.filter { selectedItemIDs.contains($0.id) }
        let totalBytes = chosen.reduce(UInt64(0)) { $0 &+ $1.sizeBytes }
        let adminCount = chosen.filter { $0.requiresAdmin }.count

        if chosen.isEmpty {
            summaryLabel.stringValue = "未勾选任何项目"
            uninstallButton.title = "移到废纸篓"
            uninstallButton.isEnabled = false
        } else {
            let sizeText = byteFormatter.string(fromByteCount: Int64(min(totalBytes, UInt64(Int64.max))))
            if adminCount > 0 {
                summaryLabel.stringValue = "已选 \(chosen.count) 项 · 预计释放 \(sizeText)（含 \(adminCount) 项需管理员授权）"
                uninstallButton.title = "移到废纸篓并清理系统项"
            } else {
                summaryLabel.stringValue = "已选 \(chosen.count) 项 · 预计释放 \(sizeText)"
                uninstallButton.title = "移到废纸篓"
            }
            uninstallButton.isEnabled = !isCurrentlyExecuting
        }
    }

    private func cachedIcon(for path: String, size: CGFloat) -> NSImage {
        let key = "\(path)#\(Int(size))"
        if let existing = iconCache[key] {
            return existing
        }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: size, height: size)
        iconCache[key] = icon
        return icon
    }

    // MARK: - Actions

    @objc private func refreshAppsAction() {
        guard !isCurrentlyExecuting else { return }
        reloadInstalledApps(selectingPath: selectedApp?.url.path)
    }

    @objc private func browseAppAction() {
        guard !isCurrentlyExecuting, let win = window else { return }
        let panel = NSOpenPanel()
        panel.title = "选择要卸载的应用程序"
        panel.prompt = "扫描残留"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle]

        panel.beginSheetModal(for: win) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.handleExternalAppURL(url)
        }
    }

    @objc private func selectAllUserItemsAction() {
        guard !isCurrentlyExecuting, let result = currentScanResult else { return }
        selectedItemIDs = Set(result.items.filter { $0.defaultSelected }.map { $0.id })
        remnantsTableView.reloadData()
        updateFooterSummary()
    }

    @objc private func clearSelectionAction() {
        guard !isCurrentlyExecuting else { return }
        selectedItemIDs.removeAll()
        remnantsTableView.reloadData()
        updateFooterSummary()
    }

    @objc private func openFullDiskAccessSettings() {
        window?.level = .normal
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleItemCheckbox(_ sender: NSButton) {
        guard !isCurrentlyExecuting else { return }
        let row = remnantsTableView.row(for: sender)
        guard row >= 0, row < remnantRows.count,
              case .item(let item) = remnantRows[row] else { return }
        if sender.state == .on {
            selectedItemIDs.insert(item.id)
        } else {
            selectedItemIDs.remove(item.id)
        }
        updateFooterSummary()
    }

    @objc private func revealRemnantInFinder() {
        let row = remnantsTableView.clickedRow
        guard row >= 0, row < remnantRows.count,
              case .item(let item) = remnantRows[row] else { return }
        window?.level = .normal
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    @objc private func copyRemnantPath() {
        let row = remnantsTableView.clickedRow
        guard row >= 0, row < remnantRows.count,
              case .item(let item) = remnantRows[row] else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.url.path, forType: .string)
    }

    @objc private func confirmAndUninstallAction() {
        guard let result = currentScanResult, let win = window, !isCurrentlyExecuting else { return }
        let chosen = result.items.filter { selectedItemIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }

        let userCount = chosen.filter { !$0.requiresAdmin }.count
        let adminCount = chosen.filter { $0.requiresAdmin }.count
        let totalBytes = chosen.reduce(UInt64(0)) { $0 &+ $1.sizeBytes }
        let sizeText = byteFormatter.string(fromByteCount: Int64(min(totalBytes, UInt64(Int64.max))))

        var lines: [String] = []
        if adminCount > 0 {
            lines.append("• 将先弹出管理员授权，直接删除 \(adminCount) 项系统级残留（不可恢复）；若取消授权则不会删除任何文件。")
        }
        if result.isCurrentlyRunning && userCount > 0 {
            lines.append("• 检测到「\(result.app.displayName)」正在运行，卸载前将尝试优雅退出。")
        }
        if userCount > 0 {
            lines.append("• \(userCount) 项用户文件将移入废纸篓（可在废纸篓中恢复）。")
        }
        lines.append("• 预计释放空间：\(sizeText)")

        let alert = NSAlert()
        alert.messageText = "确认卸载「\(result.app.displayName)」？"
        alert.informativeText = lines.joined(separator: "\n")
        alert.alertStyle = adminCount > 0 ? .critical : .warning

        let confirmBtn = alert.addButton(withTitle: adminCount > 0 ? "授权清理并移到废纸篓" : "移到废纸篓")
        let cancelBtn = alert.addButton(withTitle: "取消")
        // Do not bind Return key to destructive confirmation
        confirmBtn.keyEquivalent = ""
        cancelBtn.keyEquivalent = "\u{1b}"

        alert.beginSheetModal(for: win) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.performUninstall(app: result.app, items: chosen)
        }
    }

    private func performUninstall(app: InstalledAppInfo, items: [UninstallerItem]) {
        bumpGeneration()
        isCurrentlyExecuting = true
        setControlsEnabled(false)
        uninstallButton.isEnabled = false
        scanningLabel.stringValue = "正在清理「\(app.displayName)」…"
        scanningOverlay.isHidden = false
        scanningSpinner.startAnimation(nil)

        workQueue.async { [weak self] in
            guard let self else { return }
            do {
                let report = try self.executor.execute(app: app, selectedItems: items)
                DispatchQueue.main.async { [weak self] in
                    self?.finishUninstall(app: app, report: report, error: nil)
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.finishUninstall(app: app, report: nil, error: error)
                }
            }
        }
    }

    private func finishUninstall(app: InstalledAppInfo, report: UninstallerExecutionReport?, error: Error?) {
        isCurrentlyExecuting = false
        setControlsEnabled(true)
        scanningSpinner.stopAnimation(nil)
        scanningOverlay.isHidden = true

        if let error {
            if case UninstallerError.adminCancelled = error {
                // Admin runs first, so zero files were touched on cancel
                updateFooterSummary()
                return
            }
            // Refresh state in case partial progress occurred before error
            if FileManager.default.fileExists(atPath: app.url.path) {
                startScan(for: app)
            } else {
                selectedApp = nil
                currentScanResult = nil
                remnantRows = []
                selectedItemIDs = []
                detailContainer.isHidden = true
                emptyStateView.isHidden = false
                reloadInstalledApps()
            }
            showSheetAlert(title: "卸载未完成", message: error.localizedDescription)
            return
        }

        guard let report else { return }
        let freedText = byteFormatter.string(fromByteCount: Int64(min(report.freedBytes, UInt64(Int64.max))))
        var summaryLines: [String] = []
        if !report.trashedPaths.isEmpty {
            summaryLines.append("已移入废纸篓：\(report.trashedPaths.count) 项")
        }
        if !report.adminRemovedPaths.isEmpty {
            summaryLines.append("已清理系统级残留：\(report.adminRemovedPaths.count) 项")
        }
        if !report.unloadedLaunchAgents.isEmpty {
            summaryLines.append("已停用后台启动项：\(report.unloadedLaunchAgents.count) 项")
        }
        summaryLines.append("释放空间：\(freedText)")
        if !report.failedItems.isEmpty {
            let failedList = report.failedItems.prefix(4).map { "• \(scanner.displayPath($0.path))：\($0.reason)" }.joined(separator: "\n")
            summaryLines.append("\n以下 \(report.failedItems.count) 项未能清理：\n\(failedList)")
        }

        let appBundleRemoved = report.trashedPaths.contains(app.url.path) || report.adminRemovedPaths.contains(app.url.path)
        if appBundleRemoved {
            selectedApp = nil
            currentScanResult = nil
            remnantRows = []
            selectedItemIDs = []
            detailContainer.isHidden = true
            emptyStateView.isHidden = false
            reloadInstalledApps()
        } else {
            startScan(for: app)
        }

        showSheetAlert(
            title: report.failedItems.isEmpty ? "「\(app.displayName)」清理完成" : "「\(app.displayName)」部分清理完成",
            message: summaryLines.joined(separator: "\n")
        )
    }

    private func showSheetAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        if let win = window, win.isVisible {
            alert.beginSheetModal(for: win, completionHandler: nil)
        } else {
            alert.runModal()
        }
    }

    // MARK: - NSSearchFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        applySearchFilter()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            return true
        }
        return false
    }

    // MARK: - NSMenuDelegate (Context Menu Validation)

    func menuNeedsUpdate(_ menu: NSMenu) {
        let row = remnantsTableView.clickedRow
        let validItem: Bool
        if !isCurrentlyExecuting, row >= 0, row < remnantRows.count, case .item = remnantRows[row] {
            validItem = true
        } else {
            validItem = false
        }
        for item in menu.items {
            item.isEnabled = validItem
        }
    }

    // MARK: - NSTableViewDataSource & Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === appsTableView {
            return filteredApps.count
        }
        return remnantRows.count
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        guard tableView === remnantsTableView, row >= 0, row < remnantRows.count else { return false }
        if case .header = remnantRows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if tableView === appsTableView {
            return 40
        }
        guard row >= 0, row < remnantRows.count else { return 34 }
        switch remnantRows[row] {
        case .header: return 26
        case .item: return 38
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === appsTableView {
            return makeAppCell(for: filteredApps[row])
        }
        guard row >= 0, row < remnantRows.count else { return nil }
        switch remnantRows[row] {
        case .header(let category, let count, let totalBytes):
            return makeGroupHeaderCell(category: category, count: count, totalBytes: totalBytes)
        case .item(let item):
            return makeRemnantItemCell(item: item)
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isCurrentlyExecuting,
              let tv = notification.object as? NSTableView,
              tv === appsTableView else { return }
        let row = appsTableView.selectedRow
        guard row >= 0, row < filteredApps.count else { return }
        let app = filteredApps[row]
        if selectedApp?.url.path != app.url.path {
            startScan(for: app)
        }
    }

    private func makeAppCell(for app: InstalledAppInfo) -> NSView {
        let cell = NSTableCellView()
        let iconView = NSImageView(image: cachedIcon(for: app.url.path, size: 24))
        iconView.translatesAutoresizingMaskIntoConstraints = false

        let nameLabel = NSTextField(labelWithString: app.displayName)
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        let subText = app.version.map { "v\($0)" } ?? (app.bundleIdentifier ?? "")
        let subLabel = NSTextField(labelWithString: subText)
        subLabel.font = .systemFont(ofSize: 10.5)
        subLabel.textColor = .secondaryLabelColor
        subLabel.lineBreakMode = .byTruncatingMiddle
        subLabel.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(iconView)
        cell.addSubview(nameLabel)
        cell.addSubview(subLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            iconView.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 24),
            iconView.heightAnchor.constraint(equalToConstant: 24),

            nameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            nameLabel.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            nameLabel.topAnchor.constraint(equalTo: cell.topAnchor, constant: 4),

            subLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            subLabel.trailingAnchor.constraint(equalTo: nameLabel.trailingAnchor),
            subLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 1)
        ])
        return cell
    }

    private func makeGroupHeaderCell(category: UninstallerItemCategory, count: Int, totalBytes: UInt64) -> NSView {
        let cell = NSView()
        let sizeStr = byteFormatter.string(fromByteCount: Int64(min(totalBytes, UInt64(Int64.max))))
        let label = NSTextField(labelWithString: "\(category.title) · \(count) 项 · \(sizeStr)")
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = category == .systemFiles ? .systemOrange : .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    private func makeRemnantItemCell(item: UninstallerItem) -> NSView {
        let cell = NSView()

        let checkbox = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleItemCheckbox(_:)))
        checkbox.state = selectedItemIDs.contains(item.id) ? .on : .off
        checkbox.isEnabled = !isCurrentlyExecuting
        checkbox.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView(image: cachedIcon(for: item.url.path, size: 18))
        iconView.translatesAutoresizingMaskIntoConstraints = false

        let pathLabel = NSTextField(labelWithString: scanner.displayPath(item.url.path))
        pathLabel.font = .systemFont(ofSize: 12)
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.toolTip = item.url.path
        pathLabel.translatesAutoresizingMaskIntoConstraints = false

        let reasonText = item.requiresAdmin ? "\(item.matchReason) · 需管理员权限" : item.matchReason
        let reasonLabel = NSTextField(labelWithString: reasonText)
        reasonLabel.font = .systemFont(ofSize: 10.5)
        reasonLabel.textColor = item.requiresAdmin ? .systemOrange : .tertiaryLabelColor
        reasonLabel.translatesAutoresizingMaskIntoConstraints = false

        let sizeStr = item.isSymlink
            ? "替身"
            : byteFormatter.string(fromByteCount: Int64(min(item.sizeBytes, UInt64(Int64.max))))
        let sizeLabel = NSTextField(labelWithString: sizeStr)
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        sizeLabel.textColor = .secondaryLabelColor
        sizeLabel.alignment = .right
        sizeLabel.setContentHuggingPriority(.required, for: .horizontal)
        sizeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        sizeLabel.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(checkbox)
        cell.addSubview(iconView)
        cell.addSubview(pathLabel)
        cell.addSubview(reasonLabel)
        cell.addSubview(sizeLabel)

        NSLayoutConstraint.activate([
            checkbox.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
            checkbox.centerYAnchor.constraint(equalTo: cell.centerYAnchor),

            iconView.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: 6),
            iconView.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),

            pathLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            pathLabel.trailingAnchor.constraint(lessThanOrEqualTo: sizeLabel.leadingAnchor, constant: -10),
            pathLabel.topAnchor.constraint(equalTo: cell.topAnchor, constant: 4),

            reasonLabel.leadingAnchor.constraint(equalTo: pathLabel.leadingAnchor),
            reasonLabel.trailingAnchor.constraint(lessThanOrEqualTo: sizeLabel.leadingAnchor, constant: -10),
            reasonLabel.topAnchor.constraint(equalTo: pathLabel.bottomAnchor, constant: 1),

            sizeLabel.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -14),
            sizeLabel.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])

        return cell
    }
}

private extension NSRect {
    var area: CGFloat {
        isNull || isEmpty ? 0 : width * height
    }
}
