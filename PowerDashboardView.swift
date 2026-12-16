import AppKit
import Foundation

// MARK: - Menu Bar Two-Line Compact Renderer

enum PowerStatusBarRenderer {
    private struct SymbolCacheKey: Hashable {
        let name: String
        let pointSizeTenths: Int
    }

    private static let readoutFont = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
    private static let readoutAttributes: [NSAttributedString.Key: Any] = [
        .font: readoutFont,
        .foregroundColor: NSColor.black
    ]
    private static let cacheLock = NSLock()
    private static var symbolConfigCache: [Int: NSImage.SymbolConfiguration] = [:]
    private static var symbolImageCache: [SymbolCacheKey: NSImage] = [:]

    private static func cachedSymbolImage(named symbolName: String, pointSize: CGFloat) -> NSImage? {
        let tenths = Int((pointSize * 10.0).rounded())
        let key = SymbolCacheKey(name: symbolName, pointSizeTenths: tenths)
        cacheLock.lock()
        if let cached = symbolImageCache[key] {
            cacheLock.unlock()
            return cached
        }
        let config: NSImage.SymbolConfiguration
        if let existing = symbolConfigCache[tenths] {
            config = existing
        } else {
            config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
            symbolConfigCache[tenths] = config
        }
        cacheLock.unlock()

        guard let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else {
            return nil
        }
        image.isTemplate = true

        cacheLock.lock()
        symbolImageCache[key] = image
        cacheLock.unlock()
        return image
    }

    static func twoLineTexts(for state: PowerMonitorUIState) -> (top: String, bottom: String) {
        if state.preferences.barMetric == .runtimeAndTotal {
            let totalStr = state.activeBarValues.map { "总 \(PowerFormatters.watts($0.total))" } ?? "总 --"
            if let b = state.batteryEstimate {
                switch b.mode {
                case .discharging:
                    if let mins = b.primaryRuntimeMinutes {
                        return ("剩 \(PowerFormatters.runtimeCompact(mins, cappedLow: b.isCappedLow, cappedHigh: b.isCappedHigh))", totalStr)
                    }
                    return ("电池 \(b.percent)%", totalStr)
                case .charging:
                    if let chg = b.chargeToFullMinutes {
                        return ("充 \(PowerFormatters.runtimeCompact(chg))", totalStr)
                    }
                    return ("充电 \(b.percent)%", totalStr)
                case .pluggedHold:
                    if let unp = b.unpluggedRuntimeMinutes {
                        return ("拔 \(PowerFormatters.runtimeCompact(unp, cappedLow: b.isCappedLow, cappedHigh: b.isCappedHigh))", totalStr)
                    }
                    return ("插电 \(b.percent)%", totalStr)
                }
            }
            return ("续航 --", totalStr)
        }
        guard let values = state.activeBarValues else {
            return ("屏 --", "余 --")
        }
        if let disp = values.display, let other = values.other {
            return (
                "屏 \(PowerFormatters.watts(disp))",
                "余 \(PowerFormatters.watts(other))"
            )
        }
        return ("整机", PowerFormatters.watts(values.total))
    }

    /// Composes the existing SF Symbol mode icon alongside a crisp two-line monospaced
    /// template readout (`屏 5.7W` / `余 8.4W`) so macOS automatically handles Light/Dark
    /// mode tinting and menu selection highlight inversion.
    static func renderCompositeImage(
        symbolName: String,
        symbolPointSize: CGFloat,
        topLine: String,
        bottomLine: String
    ) -> NSImage {
        let iconImage = cachedSymbolImage(named: symbolName, pointSize: symbolPointSize)
        let topAttr = NSAttributedString(string: topLine, attributes: Self.readoutAttributes)
        let bottomAttr = NSAttributedString(string: bottomLine, attributes: Self.readoutAttributes)

        let iconSize = iconImage?.size ?? NSSize(width: 14, height: 14)
        let gap: CGFloat = 4.0
        let topSize = topAttr.size()
        let bottomSize = bottomAttr.size()
        let textWidth = max(44.0, ceil(max(topSize.width, bottomSize.width)))
        let totalWidth = ceil(iconSize.width + gap + textWidth + 1.0)
        let height: CGFloat = 22.0

        let image = NSImage(size: NSSize(width: totalWidth, height: height), flipped: false) { _ in
            if let icon = iconImage {
                let iconY = floor((height - iconSize.height) / 2.0)
                icon.draw(
                    in: NSRect(x: 0, y: iconY, width: iconSize.width, height: iconSize.height),
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 1.0
                )
            }

            let textX = ceil(iconSize.width + gap)
            // Top line sits cleanly in upper half, bottom line in lower half of 22pt menu bar
            topAttr.draw(at: NSPoint(x: textX, y: height - topSize.height - 0.5))
            bottomAttr.draw(at: NSPoint(x: textX, y: 0.5))
            return true
        }
        image.isTemplate = true
        return image
    }
}

// MARK: - 5-Minute Dual-Color Stacked Area Chart

final class PowerHistoryChartView: NSView {
    private var samples: [PowerSample] = []
    private var latestTime: TimeInterval = 0

    override var isFlipped: Bool { false }

    func update(samples: [PowerSample], latestTime: TimeInterval) {
        self.samples = samples
        self.latestTime = latestTime
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let boundsRect = bounds
        let slotRect = boundsRect.insetBy(dx: 0.5, dy: 0.5)

        // Subtle chart container background
        let bgPath = NSBezierPath(roundedRect: slotRect, xRadius: 6, yRadius: 6)
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        (isDark ? NSColor.white.withAlphaComponent(0.05) : NSColor.black.withAlphaComponent(0.035)).setFill()
        bgPath.fill()
        NSColor.separatorColor.withAlphaComponent(isDark ? 0.35 : 0.25).setStroke()
        bgPath.lineWidth = 0.75
        bgPath.stroke()

        // Inner plotting area (reserve bottom 14pt for axis labels, left 2pt, top 6pt)
        let plotRect = NSRect(
            x: slotRect.minX + 6,
            y: slotRect.minY + 15,
            width: max(10, slotRect.width - 12),
            height: max(10, slotRect.height - 22)
        )

        let windowSpan = PowerRollingWindow.maxWindowSeconds // 300s
        let peakTotal = samples.map(\.totalWatts).max() ?? 0.0
        let yMax = max(10.0, ceil(peakTotal / 4.0) * 4.0)
        // Ensure even integer ceiling so midpoint label is always an exact integer
        let evenYMax = (Int(yMax) % 2 == 0) ? yMax : (yMax + 1.0)

        // Horizontal reference lines (50% and 100%)
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.separatorColor.withAlphaComponent(0.35).cgColor)
        ctx.setLineWidth(0.5)
        ctx.setLineDash(phase: 0, lengths: [2, 2])
        let midY = plotRect.minY + plotRect.height * 0.5
        ctx.move(to: CGPoint(x: plotRect.minX, y: midY))
        ctx.addLine(to: CGPoint(x: plotRect.maxX, y: midY))
        // Vertical -1m marker (at 4/5 of 5m axis)
        let oneMinX = plotRect.minX + plotRect.width * (240.0 / 300.0)
        ctx.move(to: CGPoint(x: oneMinX, y: plotRect.minY))
        ctx.addLine(to: CGPoint(x: oneMinX, y: plotRect.maxY))
        ctx.strokePath()
        ctx.restoreGState()

        // Plot stacked area series when we have samples
        if !samples.isEmpty {
            let refNow = max(latestTime, samples.last?.monotonicTime ?? 0)
            let startTime = refNow - windowSpan

            let hasDisplaySplit = samples.contains { $0.displayWatts != nil && $0.otherWatts != nil }

            func xPos(_ t: TimeInterval) -> CGFloat {
                let ratio = max(0.0, min(1.0, (t - startTime) / windowSpan))
                return plotRect.minX + CGFloat(ratio) * plotRect.width
            }
            func yPos(_ watts: Double) -> CGFloat {
                let ratio = max(0.0, min(1.0, watts / evenYMax))
                return plotRect.minY + CGFloat(ratio) * plotRect.height
            }

            var otherPoints: [CGPoint] = []
            var totalPoints: [CGPoint] = []
            otherPoints.reserveCapacity(samples.count)
            totalPoints.reserveCapacity(samples.count)

            for sample in samples {
                let x = xPos(sample.monotonicTime)
                let baseWatts = hasDisplaySplit ? (sample.otherWatts ?? sample.totalWatts) : sample.totalWatts
                otherPoints.append(CGPoint(x: x, y: yPos(baseWatts)))
                totalPoints.append(CGPoint(x: x, y: yPos(sample.totalWatts)))
            }

            // If only 1 sample exists, draw a tiny visible horizontal stub on the right edge
            if otherPoints.count == 1 {
                let pO = otherPoints[0]
                let pT = totalPoints[0]
                let leftX = max(plotRect.minX, pO.x - 4.0)
                otherPoints.insert(CGPoint(x: leftX, y: pO.y), at: 0)
                totalPoints.insert(CGPoint(x: leftX, y: pT.y), at: 0)
            }

            ctx.saveGState()
            ctx.clip(to: plotRect)

            let otherColor = NSColor.systemBlue
            let displayColor = NSColor.systemOrange

            // 1. Bottom stacked layer: Non-display (or total if no display sensor)
            let otherFill = CGMutablePath()
            otherFill.move(to: CGPoint(x: otherPoints[0].x, y: plotRect.minY))
            for pt in otherPoints { otherFill.addLine(to: pt) }
            otherFill.addLine(to: CGPoint(x: otherPoints[otherPoints.count - 1].x, y: plotRect.minY))
            otherFill.closeSubpath()
            ctx.addPath(otherFill)
            ctx.setFillColor(otherColor.withAlphaComponent(0.24).cgColor)
            ctx.fillPath()

            let otherLine = CGMutablePath()
            otherLine.move(to: otherPoints[0])
            for pt in otherPoints.dropFirst() { otherLine.addLine(to: pt) }
            ctx.addPath(otherLine)
            ctx.setStrokeColor(otherColor.withAlphaComponent(0.9).cgColor)
            ctx.setLineWidth(1.25)
            ctx.setLineJoin(.round)
            ctx.strokePath()

            // 2. Top stacked layer: Display backlight power stacked above non-display
            if hasDisplaySplit {
                let displayFill = CGMutablePath()
                displayFill.move(to: otherPoints[0])
                for pt in totalPoints { displayFill.addLine(to: pt) }
                for pt in otherPoints.reversed() { displayFill.addLine(to: pt) }
                displayFill.closeSubpath()
                ctx.addPath(displayFill)
                ctx.setFillColor(displayColor.withAlphaComponent(0.32).cgColor)
                ctx.fillPath()

                let totalLine = CGMutablePath()
                totalLine.move(to: totalPoints[0])
                for pt in totalPoints.dropFirst() { totalLine.addLine(to: pt) }
                ctx.addPath(totalLine)
                ctx.setStrokeColor(displayColor.withAlphaComponent(0.95).cgColor)
                ctx.setLineWidth(1.25)
                ctx.setLineJoin(.round)
                ctx.strokePath()
            }

            ctx.restoreGState()
        } else {
            let emptyAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10),
                .foregroundColor: NSColor.tertiaryLabelColor
            ]
            let emptyStr = NSAttributedString(string: "正在累计 5 分钟功耗曲线…", attributes: emptyAttrs)
            let sz = emptyStr.size()
            emptyStr.draw(at: NSPoint(
                x: plotRect.midX - sz.width / 2.0,
                y: plotRect.midY - sz.height / 2.0
            ))
        }

        // Y-axis top & mid labels (inside top-left, unobtrusive)
        let axisAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .regular),
            .foregroundColor: NSColor.tertiaryLabelColor
        ]
        NSAttributedString(string: "\(Int(evenYMax))W", attributes: axisAttrs)
            .draw(at: NSPoint(x: plotRect.minX + 1, y: plotRect.maxY - 10))
        NSAttributedString(string: "\(Int(evenYMax / 2))W", attributes: axisAttrs)
            .draw(at: NSPoint(x: plotRect.minX + 1, y: midY + 1))

        // Bottom X-axis labels: -5m, -1m, 现在
        let labelY = slotRect.minY + 2
        NSAttributedString(string: "-5m", attributes: axisAttrs)
            .draw(at: NSPoint(x: plotRect.minX, y: labelY))
        let oneMinLabel = NSAttributedString(string: "-1m", attributes: axisAttrs)
        oneMinLabel.draw(at: NSPoint(x: oneMinX - oneMinLabel.size().width / 2.0, y: labelY))
        let nowLabel = NSAttributedString(string: "现在", attributes: axisAttrs)
        nowLabel.draw(at: NSPoint(x: plotRect.maxX - nowLabel.size().width, y: labelY))
    }
}

// MARK: - Non-Display Multi-Segment Composition Bar

enum PowerSubComponentPalette {
    static func color(for kind: PowerSubComponentKind) -> NSColor {
        switch kind {
        case .soc: return NSColor.systemBlue.withAlphaComponent(0.88)
        case .chargingLoss: return NSColor.systemYellow.withAlphaComponent(0.88)
        case .memory: return NSColor.systemPurple.withAlphaComponent(0.85)
        case .wirelessSystem: return NSColor.systemTeal.withAlphaComponent(0.85)
        case .board5V: return NSColor.systemGreen.withAlphaComponent(0.82)
        case .usbPeripherals: return NSColor.systemRed.withAlphaComponent(0.85)
        case .ssd: return NSColor.systemIndigo.withAlphaComponent(0.85)
        case .boardAndOther: return NSColor.systemGray.withAlphaComponent(0.75)
        case .otherRemainder: return NSColor.systemGray.withAlphaComponent(0.35)
        }
    }
}

final class PowerSplitBarView: NSView {
    struct Segment {
        var ratio: Double
        var color: NSColor
    }

    private var segments: [Segment] = []

    override var isFlipped: Bool { true }

    func update(segments: [Segment]) {
        self.segments = segments
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let r = bounds
        let radius = r.height / 2.0

        let trackPath = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        NSColor.quaternaryLabelColor.withAlphaComponent(0.28).setFill()
        trackPath.fill()

        guard !segments.isEmpty else { return }

        NSGraphicsContext.saveGraphicsState()
        trackPath.addClip()

        let totalRatio = max(1.0, segments.reduce(0.0) { $0 + max(0.0, $1.ratio) })
        var cursorX = r.minX
        for (idx, seg) in segments.enumerated() {
            let clamped = max(0.0, seg.ratio) / totalRatio
            let segWidth: CGFloat
            if idx == segments.count - 1 {
                segWidth = max(0.0, r.maxX - cursorX)
            } else {
                segWidth = r.width * CGFloat(clamped)
            }
            if segWidth > 0.4 {
                seg.color.setFill()
                NSRect(x: cursorX, y: r.minY, width: segWidth, height: r.height).fill()
                cursorX += segWidth
            }
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

// MARK: - Clickable Flipped Box Helper

private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}

private final class ClickableStatBoxView: NSView {
    var onClick: (() -> Void)?
    override var isFlipped: Bool { true }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onClick?()
        }
    }
}

/// Crisp pill selector that stays vivid inside non-key NSMenu windows in both Light & Dark modes.
private final class PowerPillSegmentedView: NSView {
    let labels: [String]
    var selectedIndex: Int = 1 {
        didSet {
            if oldValue != selectedIndex { needsDisplay = true }
        }
    }
    var onSelect: ((Int) -> Void)?

    override var isFlipped: Bool { true }

    init(labels: [String]) {
        self.labels = labels
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseUp(with event: NSEvent) {
        guard !labels.isEmpty else { return }
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt) else { return }
        let idx = min(labels.count - 1, max(0, Int(floor(pt.x / (bounds.width / CGFloat(labels.count))))))
        if idx != selectedIndex {
            selectedIndex = idx
        }
        onSelect?(idx)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !labels.isEmpty else { return }
        let r = bounds
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        let trackPath = NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5)
        (isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.06)).setFill()
        trackPath.fill()

        let segW = r.width / CGFloat(labels.count)
        let font = NSFont.systemFont(ofSize: 9.5, weight: .medium)

        for (idx, title) in labels.enumerated() {
            let segRect = NSRect(x: CGFloat(idx) * segW, y: 0, width: segW, height: r.height)
            let isSelected = (idx == selectedIndex)
            if isSelected {
                let pillRect = segRect.insetBy(dx: 1.0, dy: 1.0)
                let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 4, yRadius: 4)
                NSColor.systemBlue.withAlphaComponent(isDark ? 0.85 : 0.90).setFill()
                pillPath.fill()
            }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: isSelected ? NSColor.white : NSColor.secondaryLabelColor
            ]
            let attr = NSAttributedString(string: title, attributes: attrs)
            let sz = attr.size()
            attr.draw(at: NSPoint(
                x: segRect.minX + (segRect.width - sz.width) / 2.0,
                y: segRect.minY + (segRect.height - sz.height) / 2.0
            ))
        }
    }
}

// MARK: - Stats-Style Menu Dashboard Card View

final class PowerMenuCardView: NSView {
    static let cardWidth: CGFloat = 340.0
    private static let maxSubRailRows = 8
    private static let fixedTop3Rows = 4

    var onBreakdownWindowSelected: ((PowerBreakdownWindow) -> Void)?

    private var currentState = PowerMonitorUIState()

    // Header
    private let totalValueLabel = NSTextField(labelWithString: "--.-W")
    private let adapterBadgeLabel = NSTextField(labelWithString: "")
    private let splitLegendLabel = NSTextField(labelWithString: "")

    // 3-Column Averages Strip (Realtime / 1m / 5m)
    private let statBoxes: [ClickableStatBoxView]
    private let statTitles: [NSTextField]
    private let statTotals: [NSTextField]
    private let statSubtitles: [NSTextField]

    // Battery Runtime / Charge Estimate Strip (fixed 24pt slot)
    private let runtimeStripView = FlippedContainerView(frame: .zero)
    private let runtimeLeftLabel = NSTextField(labelWithString: "")
    private let runtimeRightLabel = NSTextField(labelWithString: "")

    // 5-Min Chart + Legend
    private let chartView = PowerHistoryChartView(frame: .zero)
    private let chartLegendLabel = NSTextField(labelWithString: "")

    // Non-Display Hardware Breakdown (Top 3 or All Rails)
    private let splitSectionView = FlippedContainerView(frame: .zero)
    private let splitHeaderLeft = NSTextField(labelWithString: "屏幕外构成")
    private let breakdownWindowControl: PowerPillSegmentedView
    private let splitHeaderRight = NSTextField(labelWithString: "")
    private let splitBarView = PowerSplitBarView(frame: .zero)
    private let subRailNameLabels: [NSTextField]
    private let subRailMetricLabels: [NSTextField]

    // Divider + Top 3 Active Apps
    private let appsSeparator = NSBox(frame: .zero)
    private let appsHeaderLeft = NSTextField(labelWithString: "活跃应用（展开实时）")
    private let appsHeaderRight = NSTextField(labelWithString: "CPU · 空闲唤醒")
    private let appStatusLabel = NSTextField(labelWithString: "正在统计当前活跃应用…")
    private let appNameLabels: [NSTextField]
    private let appMetricLabels: [NSTextField]

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        var boxes: [ClickableStatBoxView] = []
        var titles: [NSTextField] = []
        var totals: [NSTextField] = []
        var subs: [NSTextField] = []
        for _ in 0..<3 {
            let box = ClickableStatBoxView(frame: .zero)
            box.wantsLayer = true
            box.layer?.cornerRadius = 6
            let t = NSTextField(labelWithString: "")
            let v = NSTextField(labelWithString: "--")
            let s = NSTextField(labelWithString: "")
            boxes.append(box)
            titles.append(t)
            totals.append(v)
            subs.append(s)
        }
        self.statBoxes = boxes
        self.statTitles = titles
        self.statTotals = totals
        self.statSubtitles = subs

        self.breakdownWindowControl = PowerPillSegmentedView(
            labels: PowerBreakdownWindow.allCases.map(\.shortTitle)
        )

        var railNames: [NSTextField] = []
        var railMetrics: [NSTextField] = []
        for _ in 0..<Self.maxSubRailRows {
            railNames.append(NSTextField(labelWithString: ""))
            railMetrics.append(NSTextField(labelWithString: ""))
        }
        self.subRailNameLabels = railNames
        self.subRailMetricLabels = railMetrics

        var names: [NSTextField] = []
        var metrics: [NSTextField] = []
        for _ in 0..<3 {
            names.append(NSTextField(labelWithString: ""))
            metrics.append(NSTextField(labelWithString: ""))
        }
        self.appNameLabels = names
        self.appMetricLabels = metrics

        // Start at stable Top-3 height so NSMenu never clips top header on first open
        super.init(frame: NSRect(x: 0, y: 0, width: Self.cardWidth, height: 392))
        setupSubviews()
        layoutSubviews(slotSubRailCount: Self.fixedTop3Rows)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupSubviews() {
        // Header
        totalValueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 20, weight: .semibold)
        totalValueLabel.textColor = .labelColor
        addSubview(totalValueLabel)

        adapterBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        adapterBadgeLabel.textColor = .secondaryLabelColor
        adapterBadgeLabel.isHidden = true
        addSubview(adapterBadgeLabel)

        splitLegendLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        splitLegendLabel.alignment = .right
        addSubview(splitLegendLabel)

        // 3-Column Averages Strip (clickable to switch breakdown window in place)
        let windows = PowerBreakdownWindow.allCases
        for i in 0..<3 {
            let box = statBoxes[i]
            let targetWindow = windows[i]
            box.onClick = { [weak self] in
                self?.selectBreakdownWindow(targetWindow)
            }
            statTitles[i].font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
            statTitles[i].textColor = .secondaryLabelColor

            statTotals[i].font = NSFont.monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
            statTotals[i].textColor = .labelColor

            statSubtitles[i].font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
            statSubtitles[i].textColor = .secondaryLabelColor

            box.addSubview(statTitles[i])
            box.addSubview(statTotals[i])
            box.addSubview(statSubtitles[i])
            addSubview(box)
        }

        // Battery Runtime Strip
        runtimeStripView.wantsLayer = true
        runtimeStripView.layer?.cornerRadius = 6
        runtimeLeftLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        runtimeLeftLabel.textColor = .labelColor
        runtimeLeftLabel.lineBreakMode = .byTruncatingTail
        runtimeLeftLabel.maximumNumberOfLines = 1
        runtimeRightLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        runtimeRightLabel.textColor = .secondaryLabelColor
        runtimeRightLabel.alignment = .right
        runtimeRightLabel.lineBreakMode = .byTruncatingHead
        runtimeRightLabel.maximumNumberOfLines = 1
        runtimeStripView.addSubview(runtimeLeftLabel)
        runtimeStripView.addSubview(runtimeRightLabel)
        addSubview(runtimeStripView)

        // Chart + Legend
        addSubview(chartView)
        chartLegendLabel.font = NSFont.systemFont(ofSize: 9.5, weight: .regular)
        chartLegendLabel.textColor = .secondaryLabelColor
        addSubview(chartLegendLabel)

        // Hardware Breakdown Section
        splitHeaderLeft.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        splitHeaderLeft.textColor = .secondaryLabelColor
        breakdownWindowControl.selectedIndex = 1
        breakdownWindowControl.onSelect = { [weak self] idx in
            let all = PowerBreakdownWindow.allCases
            guard idx >= 0 && idx < all.count else { return }
            self?.selectBreakdownWindow(all[idx])
        }
        splitHeaderRight.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        splitHeaderRight.textColor = .secondaryLabelColor
        splitHeaderRight.alignment = .right
        splitSectionView.addSubview(splitHeaderLeft)
        splitSectionView.addSubview(breakdownWindowControl)
        splitSectionView.addSubview(splitHeaderRight)
        splitSectionView.addSubview(splitBarView)

        for i in 0..<Self.maxSubRailRows {
            let nLbl = subRailNameLabels[i]
            nLbl.font = NSFont.systemFont(ofSize: 11, weight: .regular)
            nLbl.textColor = .labelColor
            nLbl.lineBreakMode = .byTruncatingTail
            nLbl.maximumNumberOfLines = 1
            nLbl.isHidden = true
            splitSectionView.addSubview(nLbl)

            let mLbl = subRailMetricLabels[i]
            mLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
            mLbl.textColor = .secondaryLabelColor
            mLbl.alignment = .right
            mLbl.maximumNumberOfLines = 1
            mLbl.isHidden = true
            splitSectionView.addSubview(mLbl)
        }
        addSubview(splitSectionView)

        // Apps Section
        appsSeparator.boxType = .separator
        addSubview(appsSeparator)

        appsHeaderLeft.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        appsHeaderLeft.textColor = .secondaryLabelColor
        addSubview(appsHeaderLeft)

        appsHeaderRight.font = NSFont.systemFont(ofSize: 9.5, weight: .regular)
        appsHeaderRight.textColor = .tertiaryLabelColor
        appsHeaderRight.alignment = .right
        addSubview(appsHeaderRight)

        appStatusLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        appStatusLabel.textColor = .tertiaryLabelColor
        addSubview(appStatusLabel)

        for i in 0..<3 {
            let nameLbl = appNameLabels[i]
            nameLbl.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
            nameLbl.textColor = .labelColor
            nameLbl.lineBreakMode = .byTruncatingTail
            nameLbl.maximumNumberOfLines = 1
            addSubview(nameLbl)

            let metricLbl = appMetricLabels[i]
            metricLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            metricLbl.textColor = .secondaryLabelColor
            metricLbl.alignment = .right
            metricLbl.maximumNumberOfLines = 1
            addSubview(metricLbl)
        }
    }

    private func layoutHeaderRow(padX: CGFloat, contentW: CGFloat, y: CGFloat) {
        totalValueLabel.sizeToFit()
        let totalW = min(84.0, ceil(totalValueLabel.frame.width) + 2.0)
        totalValueLabel.frame = NSRect(x: padX, y: y, width: totalW, height: 24)

        let rightLegendW: CGFloat = 152.0
        let rightLegendX = padX + contentW - rightLegendW
        splitLegendLabel.frame = NSRect(x: rightLegendX, y: y + 5, width: rightLegendW, height: 16)

        let badgeX = padX + totalW + 6.0
        let maxBadgeW = max(0.0, rightLegendX - badgeX - 6.0)
        adapterBadgeLabel.frame = NSRect(x: badgeX, y: y + 6, width: maxBadgeW, height: 14)
    }

    private func selectBreakdownWindow(_ window: PowerBreakdownWindow) {
        if currentState.preferences.breakdownWindow != window {
            var optimistic = currentState
            optimistic.preferences.breakdownWindow = window
            update(state: optimistic)
        }
        onBreakdownWindowSelected?(window)
    }

    private func layoutSubviews(slotSubRailCount: Int) {
        let padX: CGFloat = 14
        let contentW = Self.cardWidth - padX * 2
        var y: CGFloat = 8

        // 1. Header
        layoutHeaderRow(padX: padX, contentW: contentW, y: y)
        y += 28

        // 2. Three-column summary boxes
        let boxGap: CGFloat = 6
        let boxW = floor((contentW - boxGap * 2) / 3.0)
        let boxH: CGFloat = 46
        for i in 0..<3 {
            let bx = padX + CGFloat(i) * (boxW + boxGap)
            statBoxes[i].frame = NSRect(x: bx, y: y, width: boxW, height: boxH)
            statTitles[i].frame = NSRect(x: 7, y: 4, width: boxW - 14, height: 12)
            statTotals[i].frame = NSRect(x: 7, y: 16, width: boxW - 14, height: 16)
            statSubtitles[i].frame = NSRect(x: 7, y: 32, width: boxW - 14, height: 12)
        }
        y += boxH + 6

        // 2b. Compact Battery Runtime / Charge Strip (fixed 24pt slot prevents NSMenu open-state resize)
        let runtimeH: CGFloat = 24
        runtimeStripView.frame = NSRect(x: padX, y: y, width: contentW, height: runtimeH)
        let rightW: CGFloat = 94
        runtimeLeftLabel.frame = NSRect(x: 8, y: 4.5, width: contentW - rightW - 14, height: 15)
        runtimeRightLabel.frame = NSRect(x: contentW - rightW - 6, y: 5.5, width: rightW, height: 13)
        y += runtimeH + 7

        // 3. 5-Minute Stacked Chart + micro legend
        chartView.frame = NSRect(x: padX, y: y, width: contentW, height: 66)
        y += 69
        chartLegendLabel.frame = NSRect(x: padX, y: y, width: contentW, height: 13)
        y += 16

        // 4. Optional Non-Display Hardware Sub-Rails Breakdown (fixed slot height per mode prevents NSMenu top clipping)
        let clampedSubRows = min(Self.maxSubRailRows, max(0, slotSubRailCount))
        let showSplit = clampedSubRows > 0
        splitSectionView.isHidden = !showSplit
        if showSplit {
            let rowsHeight = CGFloat(clampedSubRows) * 16.5
            let sectionH = 29.0 + rowsHeight + 2.0
            splitSectionView.frame = NSRect(x: padX, y: y, width: contentW, height: sectionH)
            splitHeaderLeft.frame = NSRect(x: 0, y: 2, width: 70, height: 14)
            breakdownWindowControl.frame = NSRect(x: 70, y: 0, width: 102, height: 17)
            splitHeaderRight.frame = NSRect(x: 176, y: 2, width: contentW - 176, height: 14)
            splitBarView.frame = NSRect(x: 0, y: 20, width: contentW, height: 6)
            for i in 0..<Self.maxSubRailRows {
                let rowY = 29.0 + CGFloat(i) * 16.5
                subRailNameLabels[i].frame = NSRect(x: 0, y: rowY, width: contentW - 96, height: 15)
                subRailMetricLabels[i].frame = NSRect(x: contentW - 94, y: rowY, width: 94, height: 15)
            }
            y += sectionH + 5
        }

        // 5. Top 3 Active Apps
        appsSeparator.frame = NSRect(x: padX, y: y, width: contentW, height: 1)
        y += 6
        appsHeaderLeft.frame = NSRect(x: padX, y: y, width: 170, height: 14)
        appsHeaderRight.frame = NSRect(x: padX + 170, y: y, width: contentW - 170, height: 14)
        y += 17

        appStatusLabel.frame = NSRect(x: padX, y: y + 4, width: contentW, height: 16)
        for i in 0..<3 {
            let rowY = y + CGFloat(i) * 18
            appNameLabels[i].frame = NSRect(x: padX, y: rowY, width: contentW - 114, height: 16)
            appMetricLabels[i].frame = NSRect(x: padX + contentW - 112, y: rowY, width: 112, height: 16)
        }
        y += 3 * 18 + 8

        let targetH = ceil(y)
        if abs(frame.size.height - targetH) > 0.5 || abs(frame.size.width - Self.cardWidth) > 0.5 {
            setFrameSize(NSSize(width: Self.cardWidth, height: targetH))
        }
    }

    override func updateLayer() {
        super.updateLayer()
        refreshThemeDependentColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshThemeDependentColors()
    }

    private func refreshThemeDependentColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let fill = (isDark ? NSColor.white.withAlphaComponent(0.055) : NSColor.black.withAlphaComponent(0.035)).cgColor
            let activeFill = (isDark ? NSColor.systemBlue.withAlphaComponent(0.14) : NSColor.systemBlue.withAlphaComponent(0.07)).cgColor
            let border = NSColor.separatorColor.withAlphaComponent(isDark ? 0.34 : 0.22).cgColor
            let activeBorder = NSColor.systemBlue.withAlphaComponent(isDark ? 0.65 : 0.45).cgColor
            let selectedIdx = PowerBreakdownWindow.allCases.firstIndex(of: currentState.preferences.breakdownWindow) ?? 1
            for (idx, box) in statBoxes.enumerated() {
                let isSelected = (idx == selectedIdx)
                box.layer?.backgroundColor = isSelected ? activeFill : fill
                box.layer?.borderColor = isSelected ? activeBorder : border
                box.layer?.borderWidth = isSelected ? 1.0 : 0.75
            }
            runtimeStripView.layer?.backgroundColor = fill
            runtimeStripView.layer?.borderColor = border
            runtimeStripView.layer?.borderWidth = 0.75
        }
    }

    func update(state: PowerMonitorUIState) {
        currentState = state
        refreshThemeDependentColors()

        // 1. Header
        if let latest = state.latest {
            totalValueLabel.stringValue = PowerFormatters.watts(latest.totalWatts)
            if let adapter = latest.adapterWatts {
                adapterBadgeLabel.stringValue = "⚡\(PowerFormatters.watts(adapter))"
                adapterBadgeLabel.isHidden = false
            } else {
                adapterBadgeLabel.isHidden = true
            }
            splitLegendLabel.attributedStringValue = makeColoredSplitLegend(
                displayWatts: latest.displayWatts,
                otherWatts: latest.otherWatts
            )
        } else {
            totalValueLabel.stringValue = "--.-W"
            adapterBadgeLabel.isHidden = true
            splitLegendLabel.stringValue = state.sensorDescription
            splitLegendLabel.textColor = .secondaryLabelColor
        }

        // 2. Three-column averages
        statTitles[0].stringValue = "实时"
        if let latest = state.latest {
            statTotals[0].stringValue = PowerFormatters.watts(latest.totalWatts)
            statSubtitles[0].stringValue = formatSubSplit(display: latest.displayWatts, other: latest.otherWatts)
        } else {
            statTotals[0].stringValue = "--"
            statSubtitles[0].stringValue = "采集首帧中"
        }

        if let avg1 = state.avg1m {
            statTitles[1].stringValue = avg1.isFullWindow
                ? "近 1 分钟"
                : "近 1 分 · \(PowerFormatters.durationTag(avg1.coveredSeconds))"
            statTotals[1].stringValue = PowerFormatters.watts(avg1.totalWatts)
            statSubtitles[1].stringValue = formatSubSplit(display: avg1.displayWatts, other: avg1.otherWatts)
        } else {
            statTitles[1].stringValue = "近 1 分钟"
            statTotals[1].stringValue = "--"
            statSubtitles[1].stringValue = "累计中"
        }

        if let avg5 = state.avg5m {
            statTitles[2].stringValue = avg5.isFullWindow
                ? "近 5 分钟"
                : "近 5 分 · \(PowerFormatters.durationTag(avg5.coveredSeconds))"
            statTotals[2].stringValue = PowerFormatters.watts(avg5.totalWatts)
            statSubtitles[2].stringValue = formatSubSplit(display: avg5.displayWatts, other: avg5.otherWatts)
        } else {
            statTitles[2].stringValue = "近 5 分钟"
            statTotals[2].stringValue = "--"
            statSubtitles[2].stringValue = "累计中"
        }

        // 2b. Battery Runtime / Charge Strip
        updateRuntimeStrip(state.batteryEstimate)

        // 3. 5-Minute Stacked Chart
        chartView.update(samples: state.history, latestTime: state.latestMonotonicTime)
        chartLegendLabel.attributedStringValue = makeChartLegend(
            hasDisplaySplit: state.latest?.displayWatts != nil
        )

        // 4. Non-Display Hardware Sub-Rails Breakdown (Realtime / 1m / 5m + Top 3 or All Rails)
        let mode = state.preferences.breakdownMode
        let windowKind = state.preferences.breakdownWindow
        if let segIdx = PowerBreakdownWindow.allCases.firstIndex(of: windowKind),
           breakdownWindowControl.selectedIndex != segIdx {
            breakdownWindowControl.selectedIndex = segIdx
        }

        let displayed: [PowerSubComponent]
        let otherTotal: Double?
        switch windowKind {
        case .realtime:
            displayed = state.latest?.displayedSubComponents(mode: mode) ?? []
            otherTotal = state.latest?.otherWatts
        case .avg1m:
            if let a1 = state.avg1m, !a1.subComponents.isEmpty {
                displayed = a1.displayedSubComponents(mode: mode)
                otherTotal = a1.otherWatts
            } else {
                displayed = state.latest?.displayedSubComponents(mode: mode) ?? []
                otherTotal = state.latest?.otherWatts
            }
        case .avg5m:
            if let a5 = state.avg5m, !a5.subComponents.isEmpty {
                displayed = a5.displayedSubComponents(mode: mode)
                otherTotal = a5.otherWatts
            } else {
                displayed = state.latest?.displayedSubComponents(mode: mode) ?? []
                otherTotal = state.latest?.otherWatts
            }
        }

        let clampedCount = min(Self.maxSubRailRows, displayed.count)
        let hasNoSubRailSupport = (state.latest != nil && (state.latest?.subComponents.isEmpty ?? true))

        // Reserve deterministic slot height per display mode so NSMenu NEVER resizes vertically while open
        let slotRows: Int
        if hasNoSubRailSupport {
            slotRows = 0
        } else {
            slotRows = (mode == .top3) ? Self.fixedTop3Rows : max(Self.fixedTop3Rows, clampedCount)
        }

        if clampedCount > 0, let totalW = otherTotal {
            splitHeaderLeft.stringValue = "屏幕外构成"
            splitHeaderRight.stringValue = "合计 \(PowerFormatters.watts(totalW))"

            let segments = displayed.map {
                PowerSplitBarView.Segment(
                    ratio: $0.ratio,
                    color: PowerSubComponentPalette.color(for: $0.kind)
                )
            }
            splitBarView.update(segments: segments)

            for i in 0..<Self.maxSubRailRows {
                if i < clampedCount {
                    let item = displayed[i]
                    subRailNameLabels[i].attributedStringValue = makeSubRailName(item)
                    subRailNameLabels[i].isHidden = false
                    let pct = Int((item.ratio * 100.0).rounded())
                    subRailMetricLabels[i].stringValue = "\(PowerFormatters.watts(item.watts)) · \(pct)%"
                    subRailMetricLabels[i].isHidden = false
                } else {
                    subRailNameLabels[i].isHidden = true
                    subRailMetricLabels[i].isHidden = true
                }
            }
        } else {
            splitHeaderLeft.stringValue = "屏幕外构成"
            splitHeaderRight.stringValue = "--"
            splitBarView.update(segments: [])
            for i in 0..<Self.maxSubRailRows {
                subRailNameLabels[i].isHidden = true
                subRailMetricLabels[i].isHidden = true
            }
        }
        layoutSubviews(slotSubRailCount: slotRows)

        // 5. Top 3 Active Apps
        switch state.topAppsStatus {
        case .idle, .sampling:
            appStatusLabel.stringValue = "正在统计当前活跃应用…"
            appStatusLabel.isHidden = false
            for i in 0..<3 {
                appNameLabels[i].isHidden = true
                appMetricLabels[i].isHidden = true
            }
        case .ready(let apps):
            if apps.isEmpty {
                appStatusLabel.stringValue = "当前系统空闲，无明显耗电应用"
                appStatusLabel.isHidden = false
                for i in 0..<3 {
                    appNameLabels[i].isHidden = true
                    appMetricLabels[i].isHidden = true
                }
            } else {
                appStatusLabel.isHidden = true
                for i in 0..<3 {
                    if i < apps.count {
                        let app = apps[i]
                        appNameLabels[i].stringValue = "\(i + 1). \(app.name)"
                        appNameLabels[i].isHidden = false
                        appMetricLabels[i].stringValue = formatAppMetric(app)
                        appMetricLabels[i].isHidden = false
                    } else {
                        appNameLabels[i].isHidden = true
                        appMetricLabels[i].isHidden = true
                    }
                }
            }
        }
    }

    private func updateRuntimeStrip(_ estimate: BatteryRuntimeEstimate?) {
        guard let b = estimate else {
            runtimeLeftLabel.attributedStringValue = makeRuntimeLeftText(
                dotColor: NSColor.tertiaryLabelColor,
                text: "续航估算：读取电池能量中…"
            )
            runtimeRightLabel.stringValue = ""
            return
        }

        let whStr = PowerFormatters.wattHours(b.remainingWh)
        switch b.mode {
        case .discharging:
            let dotColor: NSColor
            if b.percent <= 20 {
                dotColor = .systemRed
            } else if b.percent <= 40 {
                dotColor = .systemOrange
            } else {
                dotColor = .systemGreen
            }
            if let mins = b.primaryRuntimeMinutes {
                let dur = PowerFormatters.runtimeLong(mins, cappedLow: b.isCappedLow, cappedHigh: b.isCappedHigh)
                let prefix = (b.basisShortLabel == "5分" || b.basisShortLabel == "1分")
                    ? "\(b.basisShortLabel)续航"
                    : "预计续航"
                runtimeLeftLabel.attributedStringValue = makeRuntimeLeftText(
                    dotColor: dotColor,
                    text: "\(prefix) \(dur) · 剩 \(whStr)"
                )
            } else {
                runtimeLeftLabel.attributedStringValue = makeRuntimeLeftText(
                    dotColor: dotColor,
                    text: "电池 \(b.percent)% · 剩 \(whStr)"
                )
            }
            if let ref1m = b.avg1mReferenceMinutes {
                runtimeRightLabel.stringValue = "1分约 \(PowerFormatters.runtimeCompact(ref1m))"
            } else if b.basisShortLabel == "1分" {
                runtimeRightLabel.stringValue = "5分累计中"
            } else {
                runtimeRightLabel.stringValue = "口径：\(b.basisShortLabel)"
            }

        case .charging:
            let dotColor = NSColor.systemGreen
            if let chg = b.chargeToFullMinutes {
                let dur = PowerFormatters.runtimeLong(chg)
                if let netW = b.netBatteryWatts, netW >= 0.5 {
                    runtimeLeftLabel.attributedStringValue = makeRuntimeLeftText(
                        dotColor: dotColor,
                        text: "约 \(dur) 充满 · +\(PowerFormatters.watts(netW))"
                    )
                } else {
                    runtimeLeftLabel.attributedStringValue = makeRuntimeLeftText(
                        dotColor: dotColor,
                        text: "约 \(dur) 充满 · \(b.percent)%"
                    )
                }
            } else if let netW = b.netBatteryWatts, netW >= 0.5 {
                runtimeLeftLabel.attributedStringValue = makeRuntimeLeftText(
                    dotColor: dotColor,
                    text: "充电中 +\(PowerFormatters.watts(netW)) · 剩 \(whStr)"
                )
            } else {
                runtimeLeftLabel.attributedStringValue = makeRuntimeLeftText(
                    dotColor: dotColor,
                    text: "充电中 \(b.percent)% · 剩 \(whStr)"
                )
            }
            if let unp = b.unpluggedRuntimeMinutes {
                runtimeRightLabel.stringValue = "拔电约 \(PowerFormatters.runtimeCompact(unp, cappedLow: b.isCappedLow, cappedHigh: b.isCappedHigh))"
            } else {
                runtimeRightLabel.stringValue = "剩 \(whStr)"
            }

        case .pluggedHold:
            let dotColor = NSColor.systemBlue
            let statusPrefix = b.percent >= 99 ? "已充满" : "插电保持 \(b.percent)%"
            runtimeLeftLabel.attributedStringValue = makeRuntimeLeftText(
                dotColor: dotColor,
                text: "\(statusPrefix) · \(whStr)"
            )
            if let unp = b.unpluggedRuntimeMinutes {
                runtimeRightLabel.stringValue = "拔电约 \(PowerFormatters.runtimeCompact(unp, cappedLow: b.isCappedLow, cappedHigh: b.isCappedHigh))"
            } else {
                runtimeRightLabel.stringValue = "\(b.percent)%"
            }
        }
    }

    private func makeRuntimeLeftText(dotColor: NSColor, text: String) -> NSAttributedString {
        let res = NSMutableAttributedString()
        res.append(NSAttributedString(string: "● ", attributes: [
            .font: NSFont.systemFont(ofSize: 8.5, weight: .bold),
            .foregroundColor: dotColor
        ]))
        res.append(NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: NSColor.labelColor
        ]))
        return res
    }

    private func formatSubSplit(display: Double?, other: Double?) -> String {
        guard let d = display, let o = other else {
            return "无内置屏轨"
        }
        return "屏 \(PowerFormatters.compactWatts(d)) · 余 \(PowerFormatters.compactWatts(o))"
    }

    private func formatAppMetric(_ app: TopPowerApp) -> String {
        let cpuStr = String(format: "%.1f%%", app.cpuPercent)
        if app.idleWakeupsPerSec >= 1.0 {
            return "\(cpuStr) · \(Int(app.idleWakeupsPerSec.rounded()))/s"
        }
        return cpuStr
    }

    private func makeSubRailName(_ item: PowerSubComponent) -> NSAttributedString {
        let res = NSMutableAttributedString()
        res.append(NSAttributedString(string: "● ", attributes: [
            .font: NSFont.systemFont(ofSize: 8.5, weight: .bold),
            .foregroundColor: PowerSubComponentPalette.color(for: item.kind)
        ]))
        res.append(NSAttributedString(string: item.label, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: item.kind == .otherRemainder ? NSColor.secondaryLabelColor : NSColor.labelColor
        ]))
        return res
    }

    private func makeColoredSplitLegend(displayWatts: Double?, otherWatts: Double?) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let baseFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        let dotFont = NSFont.systemFont(ofSize: 9, weight: .bold)

        if let disp = displayWatts, let other = otherWatts {
            result.append(NSAttributedString(string: "● ", attributes: [
                .font: dotFont, .foregroundColor: NSColor.systemOrange
            ]))
            result.append(NSAttributedString(string: "屏 \(PowerFormatters.watts(disp))   ", attributes: [
                .font: baseFont, .foregroundColor: NSColor.labelColor
            ]))
            result.append(NSAttributedString(string: "● ", attributes: [
                .font: dotFont, .foregroundColor: NSColor.systemBlue
            ]))
            result.append(NSAttributedString(string: "余 \(PowerFormatters.watts(other))", attributes: [
                .font: baseFont, .foregroundColor: NSColor.labelColor
            ]))
        } else {
            result.append(NSAttributedString(string: "无内置屏背光传感器", attributes: [
                .font: baseFont, .foregroundColor: NSColor.secondaryLabelColor
            ]))
        }
        return result
    }

    private func makeChartLegend(hasDisplaySplit: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let textAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        if hasDisplaySplit {
            result.append(NSAttributedString(string: "■ ", attributes: [
                .font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.systemOrange
            ]))
            result.append(NSAttributedString(string: "屏幕   ", attributes: textAttrs))
            result.append(NSAttributedString(string: "■ ", attributes: [
                .font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.systemBlue
            ]))
            result.append(NSAttributedString(string: "屏幕外（堆叠为整机 · 近 5 分钟）", attributes: textAttrs))
        } else {
            result.append(NSAttributedString(string: "■ ", attributes: [
                .font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.systemBlue
            ]))
            result.append(NSAttributedString(string: "整机总功耗（近 5 分钟）", attributes: textAttrs))
        }
        return result
    }
}
