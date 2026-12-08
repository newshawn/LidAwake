import AppKit
import Foundation

// MARK: - Menu Bar Two-Line Compact Renderer

enum PowerStatusBarRenderer {
    static func twoLineTexts(for state: PowerMonitorUIState) -> (top: String, bottom: String) {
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
        let iconConfig = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .medium)
        let iconImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(iconConfig)
        iconImage?.isTemplate = true

        let font = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black
        ]
        let topAttr = NSAttributedString(string: topLine, attributes: attrs)
        let bottomAttr = NSAttributedString(string: bottomLine, attributes: attrs)

        let iconSize = iconImage?.size ?? NSSize(width: 14, height: 14)
        let gap: CGFloat = 4.0
        let textWidth = max(44.0, ceil(max(topAttr.size().width, bottomAttr.size().width)))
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
            let topSize = topAttr.size()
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

// MARK: - Non-Display Composition Bar (SoC vs Board/Peripherals)

final class PowerSplitBarView: NSView {
    private var primaryRatio: CGFloat = 0.0

    override var isFlipped: Bool { true }

    func update(primaryRatio: Double) {
        let clamped = CGFloat(max(0.0, min(1.0, primaryRatio.isFinite ? primaryRatio : 0.0)))
        if abs(self.primaryRatio - clamped) > 0.005 {
            self.primaryRatio = clamped
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let r = bounds
        let radius = r.height / 2.0

        // Track (Board & Peripherals segment)
        let trackPath = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        NSColor.systemTeal.withAlphaComponent(0.55).setFill()
        trackPath.fill()

        // Primary segment (SoC Compute)
        let fillWidth = r.width * primaryRatio
        if fillWidth > 0.5 {
            NSGraphicsContext.saveGraphicsState()
            trackPath.addClip()
            NSColor.systemBlue.withAlphaComponent(0.88).setFill()
            NSRect(x: r.minX, y: r.minY, width: fillWidth, height: r.height).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}

// MARK: - Flipped Container Helper

private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Stats-Style Menu Dashboard Card View

final class PowerMenuCardView: NSView {
    static let cardWidth: CGFloat = 324.0
    private static let heightWithSplit: CGFloat = 294.0
    private static let heightWithoutSplit: CGFloat = 262.0

    private var currentState = PowerMonitorUIState()

    // Header
    private let totalValueLabel = NSTextField(labelWithString: "--.-W")
    private let adapterBadgeLabel = NSTextField(labelWithString: "")
    private let splitLegendLabel = NSTextField(labelWithString: "")

    // 3-Column Averages Strip (Realtime / 1m / 5m)
    private let statBoxes: [NSView]
    private let statTitles: [NSTextField]
    private let statTotals: [NSTextField]
    private let statSubtitles: [NSTextField]

    // 5-Min Chart + Legend
    private let chartView = PowerHistoryChartView(frame: .zero)
    private let chartLegendLabel = NSTextField(labelWithString: "")

    // Non-Display Hardware Split (SoC vs Board/Peripherals)
    private let splitSectionView = FlippedContainerView(frame: .zero)
    private let splitHeaderLeft = NSTextField(labelWithString: "屏幕外构成")
    private let splitHeaderRight = NSTextField(labelWithString: "")
    private let splitBarView = PowerSplitBarView(frame: .zero)

    // Divider + Top 3 Active Apps
    private let appsSeparator = NSBox(frame: .zero)
    private let appsHeaderLeft = NSTextField(labelWithString: "活跃应用（展开实时）")
    private let appsHeaderRight = NSTextField(labelWithString: "CPU · 空闲唤醒")
    private let appStatusLabel = NSTextField(labelWithString: "正在统计当前活跃应用…")
    private let appNameLabels: [NSTextField]
    private let appMetricLabels: [NSTextField]

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        var boxes: [NSView] = []
        var titles: [NSTextField] = []
        var totals: [NSTextField] = []
        var subs: [NSTextField] = []
        for _ in 0..<3 {
            let box = FlippedContainerView(frame: .zero)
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

        var names: [NSTextField] = []
        var metrics: [NSTextField] = []
        for _ in 0..<3 {
            names.append(NSTextField(labelWithString: ""))
            metrics.append(NSTextField(labelWithString: ""))
        }
        self.appNameLabels = names
        self.appMetricLabels = metrics

        super.init(frame: NSRect(x: 0, y: 0, width: Self.cardWidth, height: Self.heightWithSplit))
        setupSubviews()
        layoutSubviews(showSplitSection: true)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupSubviews() {
        // Header
        totalValueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 20, weight: .semibold)
        totalValueLabel.textColor = .labelColor
        addSubview(totalValueLabel)

        adapterBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        adapterBadgeLabel.textColor = .secondaryLabelColor
        adapterBadgeLabel.isHidden = true
        addSubview(adapterBadgeLabel)

        splitLegendLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        splitLegendLabel.alignment = .right
        addSubview(splitLegendLabel)

        // 3-Column Averages Strip
        for i in 0..<3 {
            let box = statBoxes[i]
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

        // Chart + Legend
        addSubview(chartView)
        chartLegendLabel.font = NSFont.systemFont(ofSize: 9.5, weight: .regular)
        chartLegendLabel.textColor = .secondaryLabelColor
        addSubview(chartLegendLabel)

        // Hardware Split Section
        splitHeaderLeft.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        splitHeaderLeft.textColor = .secondaryLabelColor
        splitHeaderRight.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        splitHeaderRight.textColor = .labelColor
        splitHeaderRight.alignment = .right
        splitSectionView.addSubview(splitHeaderLeft)
        splitSectionView.addSubview(splitHeaderRight)
        splitSectionView.addSubview(splitBarView)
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

    private func layoutSubviews(showSplitSection: Bool) {
        let padX: CGFloat = 14
        let contentW = Self.cardWidth - padX * 2
        var y: CGFloat = 8

        // 1. Header
        totalValueLabel.frame = NSRect(x: padX, y: y, width: 78, height: 24)
        adapterBadgeLabel.frame = NSRect(x: padX + 76, y: y + 6, width: 84, height: 14)
        splitLegendLabel.frame = NSRect(x: padX + 126, y: y + 5, width: contentW - 126, height: 16)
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
        y += boxH + 8

        // 3. 5-Minute Stacked Chart + micro legend
        chartView.frame = NSRect(x: padX, y: y, width: contentW, height: 66)
        y += 69
        chartLegendLabel.frame = NSRect(x: padX, y: y, width: contentW, height: 13)
        y += 16

        // 4. Optional Non-Display Hardware Split
        splitSectionView.isHidden = !showSplitSection
        if showSplitSection {
            splitSectionView.frame = NSRect(x: padX, y: y, width: contentW, height: 28)
            splitHeaderLeft.frame = NSRect(x: 0, y: 0, width: 72, height: 14)
            splitHeaderRight.frame = NSRect(x: 72, y: 0, width: contentW - 72, height: 14)
            splitBarView.frame = NSRect(x: 0, y: 17, width: contentW, height: 6)
            y += 32
        }

        // 5. Top 3 Active Apps
        appsSeparator.frame = NSRect(x: padX, y: y, width: contentW, height: 1)
        y += 6
        appsHeaderLeft.frame = NSRect(x: padX, y: y, width: 160, height: 14)
        appsHeaderRight.frame = NSRect(x: padX + 160, y: y, width: contentW - 160, height: 14)
        y += 17

        appStatusLabel.frame = NSRect(x: padX, y: y + 4, width: contentW, height: 16)
        for i in 0..<3 {
            let rowY = y + CGFloat(i) * 18
            appNameLabels[i].frame = NSRect(x: padX, y: rowY, width: contentW - 114, height: 16)
            appMetricLabels[i].frame = NSRect(x: padX + contentW - 112, y: rowY, width: 112, height: 16)
        }

        let targetH = showSplitSection ? Self.heightWithSplit : Self.heightWithoutSplit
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
            let border = NSColor.separatorColor.withAlphaComponent(isDark ? 0.34 : 0.22).cgColor
            for box in statBoxes {
                box.layer?.backgroundColor = fill
                box.layer?.borderColor = border
                box.layer?.borderWidth = 0.75
            }
        }
    }

    func update(state: PowerMonitorUIState) {
        currentState = state
        refreshThemeDependentColors()

        // 1. Header
        if let latest = state.latest {
            totalValueLabel.stringValue = PowerFormatters.watts(latest.totalWatts)
            if let adapter = latest.adapterWatts {
                adapterBadgeLabel.stringValue = "输入 \(PowerFormatters.watts(adapter))"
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

        // 3. 5-Minute Stacked Chart
        chartView.update(samples: state.history, latestTime: state.latestMonotonicTime)
        chartLegendLabel.attributedStringValue = makeChartLegend(
            hasDisplaySplit: state.latest?.displayWatts != nil
        )

        // 4. Non-Display Hardware Split (SoC vs Board/Peripherals)
        let showSplit: Bool
        if let latest = state.latest,
           let soc = latest.socWatts,
           let board = latest.boardWatts,
           let other = latest.otherWatts {
            showSplit = true
            let ratio = other > 0.05 ? (soc / other) : 0.0
            let socPct = Int((ratio * 100.0).rounded())
            let boardPct = max(0, 100 - socPct)
            splitHeaderRight.stringValue =
                "芯片 \(PowerFormatters.watts(soc)) (\(socPct)%) · 外设 \(PowerFormatters.watts(board)) (\(boardPct)%)"
            splitBarView.update(primaryRatio: ratio)
        } else {
            showSplit = false
        }
        layoutSubviews(showSplitSection: showSplit)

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
