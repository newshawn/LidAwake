import CoreGraphics
import Darwin
import Foundation
import IOKit

// MARK: - Power Monitor Domain Models

enum PowerBarMetric: String, CaseIterable, Codable, Equatable {
    case realtime
    case avg1m
    case avg5m
    case runtimeAndTotal
    case hidden

    var menuTitle: String {
        switch self {
        case .realtime: return "实时功耗"
        case .avg1m: return "近 1 分钟均值"
        case .avg5m: return "近 5 分钟均值"
        case .runtimeAndTotal: return "剩余续航 + 整机功耗"
        case .hidden: return "不在菜单栏显示（仅展开查看）"
        }
    }
}

enum PowerBreakdownDisplayMode: String, CaseIterable, Codable, Equatable {
    case top3
    case allRails

    var menuTitle: String {
        switch self {
        case .top3: return "Top 3 精简（推荐）"
        case .allRails: return "全部硬件子轨展开"
        }
    }
}

enum PowerBreakdownWindow: String, CaseIterable, Codable, Equatable {
    case realtime
    case avg1m
    case avg5m

    var shortTitle: String {
        switch self {
        case .realtime: return "实时"
        case .avg1m: return "1分"
        case .avg5m: return "5分"
        }
    }

    var menuTitle: String {
        switch self {
        case .realtime: return "实时"
        case .avg1m: return "近 1 分钟均值"
        case .avg5m: return "近 5 分钟均值"
        }
    }
}

struct PowerMonitorPreferences: Codable, Equatable {
    var isEnabled: Bool = false
    var barMetric: PowerBarMetric = .realtime
    var refreshIntervalSeconds: Int = 2
    var breakdownMode: PowerBreakdownDisplayMode = .top3
    var breakdownWindow: PowerBreakdownWindow = .avg1m

    static let allowedIntervals: [Int] = [1, 2, 5]

    init(
        isEnabled: Bool = false,
        barMetric: PowerBarMetric = .realtime,
        refreshIntervalSeconds: Int = 2,
        breakdownMode: PowerBreakdownDisplayMode = .top3,
        breakdownWindow: PowerBreakdownWindow = .avg1m
    ) {
        self.isEnabled = isEnabled
        self.barMetric = barMetric
        self.refreshIntervalSeconds = refreshIntervalSeconds
        self.breakdownMode = breakdownMode
        self.breakdownWindow = breakdownWindow
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? false
        barMetric = (try? c.decodeIfPresent(PowerBarMetric.self, forKey: .barMetric)) ?? .realtime
        refreshIntervalSeconds = (try? c.decodeIfPresent(Int.self, forKey: .refreshIntervalSeconds)) ?? 2
        breakdownMode = (try? c.decodeIfPresent(PowerBreakdownDisplayMode.self, forKey: .breakdownMode)) ?? .top3
        breakdownWindow = (try? c.decodeIfPresent(PowerBreakdownWindow.self, forKey: .breakdownWindow)) ?? .avg1m
    }

    var clampedIntervalSeconds: Int {
        if Self.allowedIntervals.contains(refreshIntervalSeconds) {
            return refreshIntervalSeconds
        }
        return 2
    }

    var showsInMenuBar: Bool {
        isEnabled && barMetric != .hidden
    }
}

enum PowerSubComponentKind: String, Equatable {
    case soc
    case chargingLoss
    case memory
    case wirelessSystem
    case board5V
    case usbPeripherals
    case ssd
    case boardAndOther
    case otherRemainder

    var displayLabel: String {
        switch self {
        case .soc: return "芯片算力 (SoC)"
        case .chargingLoss: return "充电电路损耗"
        case .memory: return "统一内存 (DRAM)"
        case .wirelessSystem: return "无线与外围系统"
        case .board5V: return "板载 5V (音频/键盘)"
        case .usbPeripherals: return "USB 外设供电"
        case .ssd: return "SSD 闪存"
        case .boardAndOther: return "主板稳压与底噪"
        case .otherRemainder: return "其余硬件"
        }
    }

    var shortName: String {
        switch self {
        case .soc: return "芯片"
        case .chargingLoss: return "充电损耗"
        case .memory: return "内存"
        case .wirelessSystem: return "无线"
        case .board5V: return "板载"
        case .usbPeripherals: return "USB"
        case .ssd: return "SSD"
        case .boardAndOther: return "底噪"
        case .otherRemainder: return "其余"
        }
    }
}

struct PowerSubComponent: Equatable {
    var kind: PowerSubComponentKind
    var label: String
    var watts: Double
    var ratio: Double
}

enum PowerSampleSource: Equatable {
    case smc(totalKey: String, displayKey: String?, socKey: String?, extraRailCount: Int = 0)
    case batteryTelemetryFallback
    case unavailable

    var descriptionText: String {
        switch self {
        case .smc(let totalKey, let displayKey, let socKey, let extraRailCount):
            var parts = [totalKey, displayKey, socKey].compactMap { $0 }
            if extraRailCount > 0 {
                parts.append("+\(extraRailCount)子轨")
            }
            return "AppleSMC (\(parts.joined(separator: " / ")))"
        case .batteryTelemetryFallback:
            return "AppleSmartBattery (SystemLoad 降级)"
        case .unavailable:
            return "未检测到可用功耗传感器"
        }
    }
}

struct RawPowerSample: Equatable {
    var totalWatts: Double
    var displayWatts: Double?
    var socWatts: Double?
    var adapterWatts: Double?
    var source: PowerSampleSource
    var mainRailWatts: Double? = nil
    var memoryWatts: Double? = nil
    var wirelessSysWatts: Double? = nil
    var board5VWatts: Double? = nil
    var usb5VWatts: Double? = nil
    var ssdWatts: Double? = nil
    var builtInDisplayOff: Bool = false
}

struct PowerSample: Equatable {
    var monotonicTime: TimeInterval
    var totalWatts: Double
    var displayWatts: Double?
    var otherWatts: Double?
    var adapterWatts: Double?
    var subComponents: [PowerSubComponent]
    var source: PowerSampleSource

    static func compose(
        monotonicTime: TimeInterval,
        raw: RawPowerSample
    ) -> PowerSample {
        let cleanRawTotal = (raw.totalWatts.isFinite && raw.totalWatts > 0) ? raw.totalWatts : 0.0

        let cleanDisplay: Double?
        if let d = raw.displayWatts, d.isFinite {
            let floor = raw.builtInDisplayOff ? 0.15 : 0.03
            cleanDisplay = (d < floor) ? 0.0 : d
        } else {
            cleanDisplay = nil
        }

        // Guard against 1s SMC PSTR sliding-window lag causing momentary display > PSTR
        let effectiveTotal: Double
        let other: Double?
        if let d = cleanDisplay {
            effectiveTotal = max(cleanRawTotal, d)
            let diff = effectiveTotal - d
            other = (diff < 0.03) ? 0.0 : diff
        } else {
            effectiveTotal = cleanRawTotal
            other = nil
        }

        let cleanAdapter: Double?
        if let a = raw.adapterWatts, a.isFinite, a > 0.05 {
            cleanAdapter = a
        } else {
            cleanAdapter = nil
        }

        var components: [PowerSubComponent] = []

        if let o = other {
            let hasAnySubRail = [
                raw.socWatts,
                raw.memoryWatts,
                raw.wirelessSysWatts,
                raw.board5VWatts,
                raw.usb5VWatts,
                raw.ssdWatts,
                raw.mainRailWatts
            ].contains { $0 != nil && $0!.isFinite }

            if hasAnySubRail {
                var remaining = o
                var measuredItems: [(PowerSubComponentKind, Double)] = []

                func allocate(_ kind: PowerSubComponentKind, rawValue: Double?, floorZero: Double = 0.0) {
                    guard let v = rawValue, v.isFinite else { return }
                    let cleaned = max(0.0, v)
                    let taken = min(remaining, cleaned < floorZero ? 0.0 : cleaned)
                    remaining = max(0.0, remaining - taken)
                    measuredItems.append((kind, taken))
                }

                // 1. Allocate SoC core first (largest active compute rail)
                allocate(.soc, rawValue: raw.socWatts, floorZero: 0.03)

                // 2. Charging & DC-DC conversion overhead (only meaningful when AC adapter is supplying power).
                // Cap physically at ~12% of adapter input so 1s PSTR sliding-window lag after a CPU burst
                // is never misattributed to charging loss.
                if let adapterW = cleanAdapter, let pmvr = raw.mainRailWatts, pmvr.isFinite {
                    let rawLoss = max(0.0, o - max(0.0, pmvr))
                    let physicalCap = max(0.4, adapterW * 0.12)
                    let boundedLoss = min(rawLoss, physicalCap)
                    if boundedLoss > 0.20 {
                        let lossTaken = min(remaining, boundedLoss)
                        remaining = max(0.0, remaining - lossTaken)
                        measuredItems.append((.chargingLoss, lossTaken))
                    }
                }

                // 3. Dedicated hardware sub-rails under main logic board
                allocate(.memory, rawValue: raw.memoryWatts)
                allocate(.wirelessSystem, rawValue: raw.wirelessSysWatts)
                allocate(.board5V, rawValue: raw.board5VWatts)
                allocate(.usbPeripherals, rawValue: raw.usb5VWatts)
                allocate(.ssd, rawValue: raw.ssdWatts)

                // 4. Residual board VRM + panel TCON/120Hz driver + uninstrumented rails
                if remaining >= 0.03 || measuredItems.isEmpty {
                    measuredItems.append((.boardAndOther, remaining < 0.03 ? 0.0 : remaining))
                }

                let denom = o > 0.05 ? o : 1.0
                components = measuredItems
                    .map { (kind, w) in
                        PowerSubComponent(
                            kind: kind,
                            label: kind.displayLabel,
                            watts: w,
                            ratio: o > 0.05 ? max(0.0, min(1.0, w / denom)) : 0.0
                        )
                    }
                    .sorted { lhs, rhs in
                        if abs(lhs.watts - rhs.watts) > 0.001 {
                            return lhs.watts > rhs.watts
                        }
                        return lhs.kind.rawValue < rhs.kind.rawValue
                    }
            }
        }

        return PowerSample(
            monotonicTime: monotonicTime,
            totalWatts: effectiveTotal,
            displayWatts: cleanDisplay,
            otherWatts: other,
            adapterWatts: cleanAdapter,
            subComponents: components,
            source: raw.source
        )
    }

    /// Formats the non-display breakdown for either compact Top-3 (+ remainder) or full expanded rail list.
    func displayedSubComponents(mode: PowerBreakdownDisplayMode) -> [PowerSubComponent] {
        PowerSubComponent.formatForDisplay(subComponents, totalOtherWatts: otherWatts, mode: mode)
    }
}

extension PowerSubComponent {
    static func formatForDisplay(
        _ components: [PowerSubComponent],
        totalOtherWatts: Double?,
        mode: PowerBreakdownDisplayMode
    ) -> [PowerSubComponent] {
        guard !components.isEmpty else { return [] }
        switch mode {
        case .allRails:
            return components
        case .top3:
            let significant = components.filter { $0.watts >= 0.03 }
            let ordered = significant.isEmpty ? Array(components.prefix(3)) : significant
            if ordered.count <= 3 {
                return ordered
            }
            let top = Array(ordered.prefix(3))
            let tail = Array(ordered.dropFirst(3))
            let tailWatts = tail.reduce(0.0) { $0 + $1.watts }
            let totalOther = totalOtherWatts ?? (top.reduce(0.0) { $0 + $1.watts } + tailWatts)
            guard tailWatts >= 0.05 else {
                return top
            }
            let shortNames = tail.prefix(3).map(\.kind.shortName).joined(separator: "/")
            let tailLabel = shortNames.isEmpty ? "其余硬件" : "其余 (\(shortNames)\(tail.count > 3 ? "等" : ""))"
            let tailRatio = totalOther > 0.05 ? max(0.0, min(1.0, tailWatts / totalOther)) : 0.0
            return top + [
                PowerSubComponent(
                    kind: .otherRemainder,
                    label: tailLabel,
                    watts: tailWatts,
                    ratio: tailRatio
                )
            ]
        }
    }
}

struct PowerWindowAverage: Equatable {
    var totalWatts: Double
    var displayWatts: Double?
    var otherWatts: Double?
    var subComponents: [PowerSubComponent] = []
    var coveredSeconds: TimeInterval
    var sampleCount: Int
    var isFullWindow: Bool

    func displayedSubComponents(mode: PowerBreakdownDisplayMode) -> [PowerSubComponent] {
        PowerSubComponent.formatForDisplay(subComponents, totalOtherWatts: otherWatts, mode: mode)
    }
}

struct TopPowerApp: Equatable {
    var name: String
    var cpuPercent: Double
    var idleWakeupsPerSec: Double
    var processCount: Int

    var score: Double {
        cpuPercent + idleWakeupsPerSec * 0.15
    }
}

enum TopAppsStatus: Equatable {
    case idle
    case sampling
    case ready([TopPowerApp])
}

// MARK: - Battery Energy & Runtime Estimation Models

struct BatteryEnergySnapshot: Equatable {
    var percent: Int
    var rawCurrentCapacityMah: Int
    var rawMaxCapacityMah: Int
    var voltageMv: Int
    var instantAmperageMa: Int
    var externalConnected: Bool
    var isCharging: Bool
    var fullyCharged: Bool
    var bmsTimeToEmptyMinutes: Int?
    var bmsTimeToFullMinutes: Int?
}

enum BatteryRuntimeMode: Equatable {
    case discharging
    case charging
    case pluggedHold
}

struct BatteryRuntimeEstimate: Equatable {
    var mode: BatteryRuntimeMode
    var percent: Int
    var remainingWh: Double
    var fullWh: Double
    var netBatteryWatts: Double?
    var primaryRuntimeMinutes: Int?
    var avg1mReferenceMinutes: Int?
    var chargeToFullMinutes: Int?
    var unpluggedRuntimeMinutes: Int?
    var basisShortLabel: String
    var isCappedLow: Bool = false
    var isCappedHigh: Bool = false
}

enum BatteryRuntimeEstimator {
    static let minEffectiveDrainWatts: Double = 1.5
    static let minDisplayMinutes: Int = 5
    static let maxDisplayMinutes: Int = 1800 // 30 hours
    static let avg5mMinCoveredSeconds: TimeInterval = 45.0
    static let avg1mMinCoveredSeconds: TimeInterval = 10.0

    static func decodeSignedMilliAmps(_ raw: NSNumber) -> Int {
        Int(clamping: Int64(bitPattern: raw.uint64Value))
    }

    static func estimate(
        snapshot: BatteryEnergySnapshot,
        avg1m: PowerWindowAverage?,
        avg5m: PowerWindowAverage?
    ) -> BatteryRuntimeEstimate {
        let liveVoltage = max(3.0, Double(snapshot.voltageMv) / 1000.0)
        let seriesCells = max(1, Int((liveVoltage / 3.85).rounded()))
        let nominalPackVoltage = Double(seriesCells) * 3.80
        let effectiveDischargeVoltage = min(liveVoltage, nominalPackVoltage)

        let rawCurrentMah = max(0, snapshot.rawCurrentCapacityMah)
        let rawMaxMah = max(rawCurrentMah, max(1, snapshot.rawMaxCapacityMah))
        let remainingWh = (Double(rawCurrentMah) / 1000.0) * effectiveDischargeVoltage
        let fullWh = max(remainingWh, (Double(rawMaxMah) / 1000.0) * nominalPackVoltage)

        let netWatts = (Double(snapshot.instantAmperageMa) / 1000.0) * liveVoltage
        let cleanNetWatts: Double? = netWatts.isFinite ? netWatts : nil

        let mode: BatteryRuntimeMode
        if !snapshot.externalConnected {
            mode = .discharging
        } else if snapshot.isCharging && !snapshot.fullyCharged {
            mode = .charging
        } else {
            mode = .pluggedHold
        }

        // Select smoothed 5m / 1m window only (never use jumpy instant realtime watts)
        let chosen: (watts: Double, chargingLoss: Double, label: String)?
        if let a5 = avg5m, a5.coveredSeconds >= avg5mMinCoveredSeconds, a5.totalWatts > 0.1 {
            let loss = a5.subComponents.first(where: { $0.kind == .chargingLoss })?.watts ?? 0.0
            chosen = (a5.totalWatts, loss, "5分")
        } else if let a1 = avg1m, a1.coveredSeconds >= avg1mMinCoveredSeconds, a1.totalWatts > 0.1 {
            let loss = a1.subComponents.first(where: { $0.kind == .chargingLoss })?.watts ?? 0.0
            chosen = (a1.totalWatts, loss, "1分")
        } else {
            chosen = nil
        }

        func minutesFrom(energyWh: Double, drainWatts: Double) -> (mins: Int, low: Bool, high: Bool) {
            guard energyWh > 0.01 else { return (minDisplayMinutes, true, false) }
            let effW = max(minEffectiveDrainWatts, drainWatts)
            let rawMins = Int((energyWh / effW * 60.0).rounded())
            if rawMins < minDisplayMinutes {
                return (minDisplayMinutes, true, false)
            }
            if rawMins > maxDisplayMinutes {
                return (maxDisplayMinutes, false, true)
            }
            return (rawMins, false, false)
        }

        func computeUnpluggedEstimate() -> (mins: Int?, label: String, low: Bool, high: Bool) {
            guard let c = chosen else {
                return (nil, "计算中", false, false)
            }
            let eqDrain = max(minEffectiveDrainWatts, c.watts - c.chargingLoss)
            let res = minutesFrom(energyWh: remainingWh, drainWatts: eqDrain)
            return (res.mins, c.label, res.low, res.high)
        }

        switch mode {
        case .discharging:
            let primaryMins: Int?
            let basisLabel: String
            var cappedLow = false
            var cappedHigh = false

            if let c = chosen {
                let res = minutesFrom(energyWh: remainingWh, drainWatts: c.watts)
                primaryMins = res.mins
                cappedLow = res.low
                cappedHigh = res.high
                basisLabel = c.label
            } else if let bms = snapshot.bmsTimeToEmptyMinutes, bms > 0 {
                primaryMins = min(maxDisplayMinutes, max(minDisplayMinutes, bms))
                cappedLow = bms < minDisplayMinutes
                cappedHigh = bms > maxDisplayMinutes
                basisLabel = "系统BMS"
            } else {
                primaryMins = nil
                basisLabel = "计算中"
            }

            let avg1mRef: Int?
            if let a1 = avg1m, a1.coveredSeconds >= avg1mMinCoveredSeconds, a1.totalWatts > 0.1, basisLabel != "1分" {
                avg1mRef = minutesFrom(energyWh: remainingWh, drainWatts: a1.totalWatts).mins
            } else {
                avg1mRef = nil
            }

            return BatteryRuntimeEstimate(
                mode: .discharging,
                percent: snapshot.percent,
                remainingWh: remainingWh,
                fullWh: fullWh,
                netBatteryWatts: cleanNetWatts,
                primaryRuntimeMinutes: primaryMins,
                avg1mReferenceMinutes: avg1mRef,
                chargeToFullMinutes: nil,
                unpluggedRuntimeMinutes: primaryMins,
                basisShortLabel: basisLabel,
                isCappedLow: cappedLow,
                isCappedHigh: cappedHigh
            )

        case .charging, .pluggedHold:
            // Prefer Apple BMS AvgTimeToFull when valid (accounts for >80% constant-voltage taper);
            // fall back to linear Wh / netChargeWatts when BMS reports 65535 (unconverged).
            let chargeMins: Int?
            if mode == .charging {
                if let bmsFull = snapshot.bmsTimeToFullMinutes, bmsFull > 0 {
                    chargeMins = min(1440, bmsFull)
                } else if let netW = cleanNetWatts, netW >= 2.0 {
                    let missingWh = max(0.0, fullWh - remainingWh)
                    let est = Int((missingWh / netW * 60.0).rounded())
                    chargeMins = max(1, min(1440, est))
                } else {
                    chargeMins = nil
                }
            } else {
                chargeMins = nil
            }

            let unplugged = computeUnpluggedEstimate()
            return BatteryRuntimeEstimate(
                mode: mode,
                percent: snapshot.percent,
                remainingWh: remainingWh,
                fullWh: fullWh,
                netBatteryWatts: cleanNetWatts,
                primaryRuntimeMinutes: nil,
                avg1mReferenceMinutes: nil,
                chargeToFullMinutes: chargeMins,
                unpluggedRuntimeMinutes: unplugged.mins,
                basisShortLabel: unplugged.label,
                isCappedLow: unplugged.low,
                isCappedHigh: unplugged.high
            )
        }
    }
}

protocol BatteryTelemetryReading: AnyObject {
    func readBatterySnapshot() -> BatteryEnergySnapshot?
}

final class LiveBatteryTelemetryReader: BatteryTelemetryReading {
    func readBatterySnapshot() -> BatteryEnergySnapshot? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard svc != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(svc) }

        var propsRef: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(svc, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let props = propsRef?.takeRetainedValue() as? [String: Any] else {
            return nil
        }

        let battData = props["BatteryData"] as? [String: Any]

        func readInt(_ key: String) -> Int? {
            if let n = props[key] as? NSNumber { return n.intValue }
            if let n = battData?[key] as? NSNumber { return n.intValue }
            return nil
        }

        guard let voltageMv = readInt("Voltage") ?? readInt("AppleRawBatteryVoltage"), voltageMv > 0 else {
            return nil
        }
        guard let rawCurr = readInt("AppleRawCurrentCapacity") ?? readInt("RemainingCapacity"),
              let rawMax = readInt("AppleRawMaxCapacity") ?? readInt("FullChargeCapacity") ?? readInt("NominalChargeCapacity"),
              rawMax > 0 else {
            return nil
        }

        let percent = max(0, min(100, readInt("CurrentCapacity") ?? Int((Double(rawCurr) / Double(rawMax) * 100.0).rounded())))
        let externalConnected = (props["ExternalConnected"] as? Bool)
            ?? ((props["ExternalConnected"] as? NSNumber)?.boolValue ?? false)
        let isCharging = (props["IsCharging"] as? Bool)
            ?? ((props["IsCharging"] as? NSNumber)?.boolValue ?? false)
        let fullyCharged = (props["FullyCharged"] as? Bool)
            ?? ((props["FullyCharged"] as? NSNumber)?.boolValue ?? false)

        let ampNum = (props["InstantAmperage"] as? NSNumber) ?? (props["Amperage"] as? NSNumber)
        let instantAmperageMa = ampNum.map { BatteryRuntimeEstimator.decodeSignedMilliAmps($0) } ?? 0

        let rawEmpty = readInt("AvgTimeToEmpty")
        let bmsEmpty: Int? = (rawEmpty != nil && rawEmpty! > 0 && rawEmpty! < 65535 && rawEmpty! <= 2880) ? rawEmpty : nil

        let rawFull = readInt("AvgTimeToFull")
        let bmsFull: Int? = (rawFull != nil && rawFull! > 0 && rawFull! < 65535 && rawFull! <= 1440) ? rawFull : nil

        return BatteryEnergySnapshot(
            percent: percent,
            rawCurrentCapacityMah: rawCurr,
            rawMaxCapacityMah: rawMax,
            voltageMv: voltageMv,
            instantAmperageMa: instantAmperageMa,
            externalConnected: externalConnected,
            isCharging: isCharging,
            fullyCharged: fullyCharged,
            bmsTimeToEmptyMinutes: bmsEmpty,
            bmsTimeToFullMinutes: bmsFull
        )
    }
}

struct PowerMonitorUIState: Equatable {
    var isEnabled: Bool = false
    var preferences: PowerMonitorPreferences = PowerMonitorPreferences()
    var latest: PowerSample? = nil
    var avg1m: PowerWindowAverage? = nil
    var avg5m: PowerWindowAverage? = nil
    var batteryEstimate: BatteryRuntimeEstimate? = nil
    var history: [PowerSample] = []
    var latestMonotonicTime: TimeInterval = 0
    var topAppsStatus: TopAppsStatus = .idle
    var sensorDescription: String = "未开启（关闭时不采样，零后台开销）"
    var isDisplayAsleep: Bool = false
    var isMenuOpen: Bool = false
    var isTimerActive: Bool = false

    var showsInMenuBar: Bool {
        isEnabled && preferences.barMetric != .hidden
    }

    /// Metric selected for compact two-line menu bar display.
    var activeBarValues: (total: Double, display: Double?, other: Double?)? {
        guard showsInMenuBar else { return nil }
        switch preferences.barMetric {
        case .realtime:
            guard let s = latest else { return nil }
            return (s.totalWatts, s.displayWatts, s.otherWatts)
        case .avg1m:
            if let a = avg1m { return (a.totalWatts, a.displayWatts, a.otherWatts) }
            if let s = latest { return (s.totalWatts, s.displayWatts, s.otherWatts) }
            return nil
        case .avg5m, .runtimeAndTotal:
            if let a = avg5m { return (a.totalWatts, a.displayWatts, a.otherWatts) }
            if let a1 = avg1m { return (a1.totalWatts, a1.displayWatts, a1.otherWatts) }
            if let s = latest { return (s.totalWatts, s.displayWatts, s.otherWatts) }
            return nil
        case .hidden:
            return nil
        }
    }

    /// Rounded visual cache key so menu bar only redraws when visible values actually change.
    var barVisualCacheKey: String {
        guard isEnabled else { return "disabled" }
        guard showsInMenuBar else { return "hidden" }
        if preferences.barMetric == .runtimeAndTotal {
            let totalT = activeBarValues.map { Int(($0.total * 10.0).rounded()) } ?? -1
            let modeKey: String
            if let b = batteryEstimate {
                switch b.mode {
                case .discharging:
                    modeKey = "dis:\(b.primaryRuntimeMinutes ?? -1):\(b.isCappedLow):\(b.isCappedHigh)"
                case .charging:
                    modeKey = "chg:\(b.chargeToFullMinutes ?? -1):\(b.percent)"
                case .pluggedHold:
                    modeKey = "ac:\(b.unpluggedRuntimeMinutes ?? -1):\(b.percent)"
                }
            } else {
                modeKey = "nobatt"
            }
            return "runtime:\(modeKey):\(totalT)"
        }
        guard let vals = activeBarValues else { return "enabled:pending" }
        let t = Int((vals.total * 10.0).rounded())
        let d = vals.display.map { Int(($0 * 10.0).rounded()) }
        let o = vals.other.map { Int(($0 * 10.0).rounded()) }
        return "enabled:\(t):\(d.map(String.init) ?? "nil"):\(o.map(String.init) ?? "nil")"
    }
}

// MARK: - Formatting Helpers

enum PowerFormatters {
    static func watts(_ value: Double) -> String {
        let clamped = max(0.0, value.isFinite ? value : 0.0)
        if clamped >= 100.0 {
            return String(format: "%.0fW", clamped)
        }
        return String(format: "%.1fW", clamped)
    }

    static func compactWatts(_ value: Double) -> String {
        let clamped = max(0.0, value.isFinite ? value : 0.0)
        if clamped >= 100.0 {
            return String(format: "%.0f", clamped)
        }
        return String(format: "%.1f", clamped)
    }

    static func durationTag(_ seconds: TimeInterval) -> String {
        let total = max(1, Int(seconds.rounded()))
        if total < 60 {
            return "\(total)s"
        }
        let mins = total / 60
        let secs = total % 60
        if secs == 0 {
            return "\(mins)m"
        }
        return "\(mins)m\(secs)s"
    }

    static func wattHours(_ wh: Double) -> String {
        let clamped = max(0.0, wh.isFinite ? wh : 0.0)
        return String(format: "%.1fWh", clamped)
    }

    static func runtimeLong(_ minutes: Int, cappedLow: Bool = false, cappedHigh: Bool = false) -> String {
        if cappedLow { return "< 5分钟" }
        if cappedHigh { return "> 30小时" }
        let m = max(1, minutes)
        let h = m / 60
        let rem = m % 60
        if h == 0 { return "\(rem)分钟" }
        if rem == 0 { return "\(h)小时" }
        return "\(h)小时\(rem)分"
    }

    static func runtimeCompact(_ minutes: Int, cappedLow: Bool = false, cappedHigh: Bool = false) -> String {
        if cappedLow { return "<5m" }
        if cappedHigh { return ">30h" }
        let m = max(1, minutes)
        let h = m / 60
        let rem = m % 60
        if h == 0 { return "\(rem)m" }
        return String(format: "%dh%02dm", h, rem)
    }
}

// MARK: - Pure Swift 80-Byte AppleSMC Codec

enum SMCPacketCodec {
    static let packetSize = 80
    static let selectorHandleYPCEvent: UInt32 = 2
    static let cmdReadKey: UInt8 = 5
    static let cmdGetKeyInfo: UInt8 = 9

    // Exact C ABI offsets for AppleSMC SMCKeyData_t (80 bytes on arm64)
    static let offsetKey = 0
    static let offsetDataSize = 28
    static let offsetDataType = 32
    static let offsetResult = 40
    static let offsetData8 = 42
    static let offsetBytes = 48

    static func fourCC(_ s: String) -> UInt32 {
        var result: UInt32 = 0
        for byte in s.utf8.prefix(4) {
            result = (result << 8) | UInt32(byte)
        }
        return result
    }

    static func writeUInt32LE(_ buffer: inout [UInt8], offset: Int, value: UInt32) {
        buffer[offset]     = UInt8(truncatingIfNeeded: value)
        buffer[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        buffer[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
        buffer[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }

    static func readUInt32LE(_ buffer: [UInt8], offset: Int) -> UInt32 {
        UInt32(buffer[offset])
            | (UInt32(buffer[offset + 1]) << 8)
            | (UInt32(buffer[offset + 2]) << 16)
            | (UInt32(buffer[offset + 3]) << 24)
    }

    static func fillKeyInfoPacket(_ buf: inout [UInt8], key: UInt32) {
        buf.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                memset(base, 0, min(ptr.count, packetSize))
            }
        }
        writeUInt32LE(&buf, offset: offsetKey, value: key)
        buf[offsetData8] = cmdGetKeyInfo
    }

    static func fillReadKeyPacket(_ buf: inout [UInt8], key: UInt32, dataSize: UInt32) {
        buf.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                memset(base, 0, min(ptr.count, packetSize))
            }
        }
        writeUInt32LE(&buf, offset: offsetKey, value: key)
        writeUInt32LE(&buf, offset: offsetDataSize, value: dataSize)
        buf[offsetData8] = cmdReadKey
    }

    static func makeKeyInfoPacket(key: UInt32) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: packetSize)
        fillKeyInfoPacket(&buf, key: key)
        return buf
    }

    static func makeReadKeyPacket(key: UInt32, dataSize: UInt32) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: packetSize)
        fillReadKeyPacket(&buf, key: key, dataSize: dataSize)
        return buf
    }

    static func parseKeyInfo(from response: [UInt8]) -> (dataSize: UInt32, dataType: UInt32)? {
        guard response.count >= packetSize, response[offsetResult] == 0 else { return nil }
        let size = readUInt32LE(response, offset: offsetDataSize)
        let type = readUInt32LE(response, offset: offsetDataType)
        guard size > 0, size <= 32 else { return nil }
        return (size, type)
    }

    static func decodePowerValue(dataType: UInt32, dataSize: UInt32, bytes: ArraySlice<UInt8>) -> Double? {
        guard bytes.count >= Int(dataSize) else { return nil }
        let base = bytes.startIndex
        switch dataType {
        case fourCC("flt "):
            guard dataSize == 4 else { return nil }
            let bits = UInt32(bytes[base])
                | (UInt32(bytes[base + 1]) << 8)
                | (UInt32(bytes[base + 2]) << 16)
                | (UInt32(bytes[base + 3]) << 24)
            let f = Float32(bitPattern: bits)
            return f.isFinite ? Double(f) : nil
        case fourCC("sp78"):
            guard dataSize == 2 else { return nil }
            let raw = Int16(bitPattern: (UInt16(bytes[base]) << 8) | UInt16(bytes[base + 1]))
            return Double(raw) / 256.0
        case fourCC("sp87"):
            guard dataSize == 2 else { return nil }
            let raw = Int16(bitPattern: (UInt16(bytes[base]) << 8) | UInt16(bytes[base + 1]))
            return Double(raw) / 128.0
        case fourCC("fpe2"):
            guard dataSize == 2 else { return nil }
            let raw = (UInt16(bytes[base]) << 8) | UInt16(bytes[base + 1])
            return Double(raw) / 4.0
        default:
            return nil
        }
    }
}

// MARK: - Live Hardware Telemetry Reader

protocol PowerTelemetryReading: AnyObject {
    func samplePower() -> RawPowerSample?
    func close()
}

final class LiveSMCPowerReader: PowerTelemetryReading {
    private struct CachedKey {
        let name: String
        let code: UInt32
        let dataSize: UInt32
        let dataType: UInt32
    }

    private static let totalKeyCandidates = ["PSTR"]
    private static let displayKeyCandidates = ["PBLR", "PDBR", "PBwo"]
    private static let socKeyCandidates = ["PHPC", "PHPS", "PM0R", "PC0R"]
    private static let adapterKeyCandidates = ["PDTR"]
    private static let mainRailKeyCandidates = ["PMVR"]
    private static let memoryKeyCandidates = ["PZD1"]
    private static let wirelessSysKeyCandidates = ["PPSR"]
    private static let board5VKeyCandidates = ["PO5R"]
    private static let usb5VKeyCandidates = ["PU5r"]
    private static let ssdKeyCandidates = ["PNan"]

    private var conn: io_connect_t = IO_OBJECT_NULL
    private var didProbeKeys = false
    private var inputBuf = [UInt8](repeating: 0, count: SMCPacketCodec.packetSize)
    private var outputBuf = [UInt8](repeating: 0, count: SMCPacketCodec.packetSize)
    private var totalKey: CachedKey?
    private var displayKey: CachedKey?
    private var socKey: CachedKey?
    private var adapterKey: CachedKey?
    private var mainRailKey: CachedKey?
    private var memoryKey: CachedKey?
    private var wirelessSysKey: CachedKey?
    private var board5VKey: CachedKey?
    private var usb5VKey: CachedKey?
    private var ssdKey: CachedKey?

    deinit {
        close()
    }

    func close() {
        if conn != IO_OBJECT_NULL {
            IOServiceClose(conn)
            conn = IO_OBJECT_NULL
        }
        didProbeKeys = false
        totalKey = nil
        displayKey = nil
        socKey = nil
        adapterKey = nil
        mainRailKey = nil
        memoryKey = nil
        wirelessSysKey = nil
        board5VKey = nil
        usb5VKey = nil
        ssdKey = nil
    }

    private static func isBuiltInDisplayOff() -> Bool {
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(displayIDs.count), &displayIDs, &count) == .success else {
            return false
        }
        let n = min(Int(count), displayIDs.count)
        for i in 0..<n {
            let id = displayIDs[i]
            if CGDisplayIsBuiltin(id) != 0 {
                return CGDisplayIsAsleep(id) != 0
            }
        }
        // No online built-in display exists (e.g., clamshell closed or CGS-disabled built-in panel)
        return true
    }

    private func buildSampleFromActiveKeys() -> RawPowerSample? {
        guard let tKey = totalKey, let totalVal = readPowerKey(tKey) else { return nil }
        let dispVal = displayKey.flatMap { readPowerKey($0) }
        let socVal = socKey.flatMap { readPowerKey($0) }
        let adapterVal = adapterKey.flatMap { readPowerKey($0) }
        let mainRailVal = mainRailKey.flatMap { readPowerKey($0) }
        let memVal = memoryKey.flatMap { readPowerKey($0) }
        let wirelessVal = wirelessSysKey.flatMap { readPowerKey($0) }
        let board5VVal = board5VKey.flatMap { readPowerKey($0) }
        let usb5VVal = usb5VKey.flatMap { readPowerKey($0) }
        let ssdVal = ssdKey.flatMap { readPowerKey($0) }

        let extraCount = [mainRailKey, memoryKey, wirelessSysKey, board5VKey, usb5VKey, ssdKey]
            .compactMap { $0 }
            .count

        return RawPowerSample(
            totalWatts: totalVal,
            displayWatts: dispVal,
            socWatts: socVal,
            adapterWatts: adapterVal,
            source: .smc(
                totalKey: tKey.name,
                displayKey: displayKey?.name,
                socKey: socKey?.name,
                extraRailCount: extraCount
            ),
            mainRailWatts: mainRailVal,
            memoryWatts: memVal,
            wirelessSysWatts: wirelessVal,
            board5VWatts: board5VVal,
            usb5VWatts: usb5VVal,
            ssdWatts: ssdVal,
            builtInDisplayOff: Self.isBuiltInDisplayOff()
        )
    }

    func samplePower() -> RawPowerSample? {
        if ensureOpen() {
            if !didProbeKeys {
                probeKeys()
            }
            if let sample = buildSampleFromActiveKeys() {
                return sample
            }
            // Retry once on transient connection reset
            close()
            if ensureOpen() {
                probeKeys()
                if let sample = buildSampleFromActiveKeys() {
                    return sample
                }
            }
        }

        // Explicit fallback to AppleSmartBattery SystemLoad if AppleSMC PSTR is unavailable
        if let fallbackTotal = readBatterySystemLoadFallback() {
            return RawPowerSample(
                totalWatts: fallbackTotal,
                displayWatts: nil,
                socWatts: nil,
                adapterWatts: nil,
                source: .batteryTelemetryFallback
            )
        }

        return nil
    }

    private func ensureOpen() -> Bool {
        if conn != IO_OBJECT_NULL { return true }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(service) }
        var newConn: io_connect_t = IO_OBJECT_NULL
        let kr = IOServiceOpen(service, mach_task_self_, 0, &newConn)
        guard kr == KERN_SUCCESS, newConn != IO_OBJECT_NULL else { return false }
        conn = newConn
        return true
    }

    private func callSMCInPlace() -> Bool {
        guard conn != IO_OBJECT_NULL else { return false }
        outputBuf.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                memset(base, 0, min(ptr.count, SMCPacketCodec.packetSize))
            }
        }
        var outSize = SMCPacketCodec.packetSize
        let kr = inputBuf.withUnsafeBytes { inPtr in
            outputBuf.withUnsafeMutableBytes { outPtr in
                IOConnectCallStructMethod(
                    conn,
                    SMCPacketCodec.selectorHandleYPCEvent,
                    inPtr.baseAddress,
                    SMCPacketCodec.packetSize,
                    outPtr.baseAddress,
                    &outSize
                )
            }
        }
        return kr == KERN_SUCCESS && outputBuf[SMCPacketCodec.offsetResult] == 0
    }

    private func probeFirstKey(in candidates: [String]) -> CachedKey? {
        for name in candidates {
            let code = SMCPacketCodec.fourCC(name)
            SMCPacketCodec.fillKeyInfoPacket(&inputBuf, key: code)
            guard callSMCInPlace(),
                  let info = SMCPacketCodec.parseKeyInfo(from: outputBuf) else {
                continue
            }
            let cached = CachedKey(name: name, code: code, dataSize: info.dataSize, dataType: info.dataType)
            if readPowerKey(cached) != nil {
                return cached
            }
        }
        return nil
    }

    private func probeKeys() {
        didProbeKeys = true
        totalKey = probeFirstKey(in: Self.totalKeyCandidates)
        displayKey = probeFirstKey(in: Self.displayKeyCandidates)
        socKey = probeFirstKey(in: Self.socKeyCandidates)
        adapterKey = probeFirstKey(in: Self.adapterKeyCandidates)
        mainRailKey = probeFirstKey(in: Self.mainRailKeyCandidates)
        memoryKey = probeFirstKey(in: Self.memoryKeyCandidates)
        wirelessSysKey = probeFirstKey(in: Self.wirelessSysKeyCandidates)
        board5VKey = probeFirstKey(in: Self.board5VKeyCandidates)
        usb5VKey = probeFirstKey(in: Self.usb5VKeyCandidates)
        ssdKey = probeFirstKey(in: Self.ssdKeyCandidates)
    }

    private func readPowerKey(_ key: CachedKey) -> Double? {
        SMCPacketCodec.fillReadKeyPacket(&inputBuf, key: key.code, dataSize: key.dataSize)
        guard callSMCInPlace() else {
            return nil
        }
        let end = SMCPacketCodec.offsetBytes + Int(key.dataSize)
        guard end <= outputBuf.count else { return nil }
        return SMCPacketCodec.decodePowerValue(
            dataType: key.dataType,
            dataSize: key.dataSize,
            bytes: outputBuf[SMCPacketCodec.offsetBytes..<end]
        )
    }

    private func readBatterySystemLoadFallback() -> Double? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard svc != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(svc) }
        guard let prop = IORegistryEntryCreateCFProperty(
            svc,
            "PowerTelemetryData" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? [String: Any],
              let sysLoadMw = prop["SystemLoad"] as? NSNumber else {
            return nil
        }
        let watts = sysLoadMw.doubleValue / 1000.0
        return (watts.isFinite && watts >= 0) ? watts : nil
    }
}

// MARK: - Rolling Window Statistics

struct PowerRollingWindow {
    static let maxWindowSeconds: TimeInterval = 300.0
    static let shortWindowSeconds: TimeInterval = 60.0
    static let maxGapSeconds: TimeInterval = 15.0

    private var buffer: [PowerSample?] = []
    private var head: Int = 0
    private(set) var count: Int = 0

    var isEmpty: Bool { count == 0 }

    /// Ordered snapshot of samples in the rolling window (materialized on demand).
    var samples: [PowerSample] {
        guard count > 0 else { return [] }
        let cap = buffer.count
        var result: [PowerSample] = []
        result.reserveCapacity(count)
        for offset in 0..<count {
            if let sample = buffer[(head + offset) % cap] {
                result.append(sample)
            }
        }
        return result
    }

    private var lastSample: PowerSample? {
        guard count > 0 else { return nil }
        return buffer[(head + count - 1) % buffer.count]
    }

    mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        head = 0
        count = 0
    }

    private mutating func clearKeepingCapacity() {
        let cap = buffer.count
        for offset in 0..<count {
            buffer[(head + offset) % cap] = nil
        }
        head = 0
        count = 0
    }

    private mutating func growIfNeeded() {
        guard count == buffer.count else { return }
        let oldCap = buffer.count
        let newCap = max(64, oldCap * 2)
        var newBuf = [PowerSample?](repeating: nil, count: newCap)
        for offset in 0..<count {
            newBuf[offset] = buffer[(head + offset) % oldCap]
        }
        buffer = newBuf
        head = 0
    }

    mutating func append(_ sample: PowerSample) {
        if let last = lastSample {
            let delta = sample.monotonicTime - last.monotonicTime
            if delta < 0 || delta > Self.maxGapSeconds {
                // Sleep/wake gap or clock discontinuity: start fresh window cleanly
                clearKeepingCapacity()
            }
        }
        prune(now: sample.monotonicTime)
        growIfNeeded()
        let tail = (head + count) % buffer.count
        buffer[tail] = sample
        count += 1
    }

    mutating func prune(now: TimeInterval) {
        guard count > 0 else { return }
        let cutoff = now - Self.maxWindowSeconds
        let cap = buffer.count
        while count > 0 {
            if let oldest = buffer[head], oldest.monotonicTime >= cutoff {
                break
            }
            buffer[head] = nil
            head = (head + 1) % cap
            count -= 1
        }
        if count == 0 {
            head = 0
        }
    }

    func average(
        windowSeconds: TimeInterval,
        now: TimeInterval,
        assumedSampleInterval: TimeInterval
    ) -> PowerWindowAverage? {
        guard count > 0 else { return nil }
        let cutoff = now - windowSeconds
        let cap = buffer.count

        var subsetCount = 0
        var firstTime: TimeInterval?
        var totalSum = 0.0
        var displaySum = 0.0
        var displayCount = 0
        var sumsByKind: [PowerSubComponentKind: Double] = [:]
        var samplesWithSubs = 0

        for offset in 0..<count {
            guard let s = buffer[(head + offset) % cap], s.monotonicTime >= cutoff else { continue }
            if firstTime == nil {
                firstTime = s.monotonicTime
            }
            subsetCount += 1
            totalSum += s.totalWatts
            if let d = s.displayWatts {
                displaySum += d
                displayCount += 1
            }
            if !s.subComponents.isEmpty {
                samplesWithSubs += 1
                for comp in s.subComponents {
                    sumsByKind[comp.kind, default: 0.0] += comp.watts
                }
            }
        }

        guard subsetCount > 0, let first = firstTime else { return nil }
        let denomCount = Double(subsetCount)
        let avgTotal = totalSum / denomCount

        let avgDisplay: Double?
        let avgOther: Double?
        if displayCount == subsetCount {
            let d = displaySum / denomCount
            avgDisplay = d
            avgOther = max(0.0, avgTotal - d)
        } else {
            avgDisplay = nil
            avgOther = nil
        }

        let span = max(0.0, now - first)
        let step = max(1.0, assumedSampleInterval)
        let covered = min(windowSeconds, max(step, span + step))
        let isFull = subsetCount >= 2 && span >= (windowSeconds - max(2.0, step))

        // Linear average of per-sample hardware sub-components over the window (eliminates 1s SMC phase lag)
        var avgSubComponents: [PowerSubComponent] = []
        if let o = avgOther, samplesWithSubs > 0 {
            let subDenom = Double(samplesWithSubs)
            let denomW = o > 0.05 ? o : 1.0
            avgSubComponents = sumsByKind
                .map { (kind, sumW) -> PowerSubComponent in
                    let avgW = sumW / subDenom
                    return PowerSubComponent(
                        kind: kind,
                        label: kind.displayLabel,
                        watts: avgW,
                        ratio: o > 0.05 ? max(0.0, min(1.0, avgW / denomW)) : 0.0
                    )
                }
                .sorted { lhs, rhs in
                    if abs(lhs.watts - rhs.watts) > 0.001 {
                        return lhs.watts > rhs.watts
                    }
                    return lhs.kind.rawValue < rhs.kind.rawValue
                }
        }

        return PowerWindowAverage(
            totalWatts: avgTotal,
            displayWatts: avgDisplay,
            otherWatts: avgOther,
            subComponents: avgSubComponents,
            coveredSeconds: covered,
            sampleCount: subsetCount,
            isFullWindow: isFull
        )
    }
}

// MARK: - On-Demand Process Activity Attribution

struct ProcessRawSnapshotEntry: Equatable {
    var pid: Int32
    var name: String
    var path: String
    var cpuNanos: UInt64
    var idleWakeups: UInt64
}

struct ProcessRawSnapshot: Equatable {
    var monotonicTime: TimeInterval
    var entries: [Int32: ProcessRawSnapshotEntry]
}

protocol ProcessSnapshotReading: AnyObject {
    func captureSnapshot(monotonicTime: TimeInterval) -> ProcessRawSnapshot
    func clearCache()
}

extension ProcessSnapshotReading {
    func clearCache() {}
}

enum ProcessActivityAggregator {
    /// Extracts outermost host `.app` bundle name from executable path so multi-process apps
    /// (e.g. Chrome Helper Renderer/GPU, Electron Helpers) aggregate cleanly into one app row.
    static func resolvedAppName(executablePath: String, processName: String) -> String {
        if let appRange = executablePath.range(of: ".app/") {
            let prefix = executablePath[..<appRange.lowerBound]
            if let slashIdx = prefix.lastIndex(of: "/") {
                let candidate = String(prefix[prefix.index(after: slashIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    return candidate
                }
            } else {
                let candidate = String(prefix).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    return candidate
                }
            }
        }
        let trimmed = processName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Unknown" : trimmed
    }

    static func computeTopApps(
        previous: ProcessRawSnapshot,
        current: ProcessRawSnapshot,
        limit: Int = 3
    ) -> [TopPowerApp] {
        let dt = current.monotonicTime - previous.monotonicTime
        guard dt >= 0.05 else { return [] }

        var aggregated: [String: (cpu: Double, wakeups: Double, count: Int)] = [:]

        for (pid, curr) in current.entries {
            guard let prev = previous.entries[pid] else { continue }
            // Protect against PID reuse across snapshots
            if !prev.path.isEmpty && !curr.path.isEmpty && prev.path != curr.path { continue }
            if prev.path.isEmpty && prev.name != curr.name { continue }

            let dCpuNanos = curr.cpuNanos >= prev.cpuNanos ? (curr.cpuNanos - prev.cpuNanos) : 0
            let cpuPct = (Double(dCpuNanos) / (dt * 1_000_000_000.0)) * 100.0
            let dWakeups = curr.idleWakeups >= prev.idleWakeups ? (curr.idleWakeups - prev.idleWakeups) : 0
            let wakeupsPerSec = Double(dWakeups) / dt

            guard cpuPct >= 0.05 || wakeupsPerSec >= 1.0 else { continue }

            let appName = resolvedAppName(executablePath: curr.path, processName: curr.name)
            var existing = aggregated[appName] ?? (0.0, 0.0, 0)
            existing.cpu += cpuPct
            existing.wakeups += wakeupsPerSec
            existing.count += 1
            aggregated[appName] = existing
        }

        let items = aggregated.compactMap { (name, stats) -> TopPowerApp? in
            guard stats.cpu >= 0.3 || stats.wakeups >= 10.0 else { return nil }
            return TopPowerApp(
                name: name,
                cpuPercent: stats.cpu,
                idleWakeupsPerSec: stats.wakeups,
                processCount: stats.count
            )
        }

        return items
            .sorted { lhs, rhs in
                if abs(lhs.score - rhs.score) > 0.001 {
                    return lhs.score > rhs.score
                }
                return lhs.name < rhs.name
            }
            .prefix(max(0, limit))
            .map { $0 }
    }
}

final class LiveProcessSnapshotReader: ProcessSnapshotReading {
    private struct CachedProcessMeta {
        let startTime: UInt64
        let name: String
        let path: String
    }

    private let timebaseNumer: UInt64
    private let timebaseDenom: UInt64
    private var metaCache: [pid_t: CachedProcessMeta] = [:]

    init() {
        var tb = mach_timebase_info_data_t(numer: 1, denom: 1)
        mach_timebase_info(&tb)
        self.timebaseNumer = UInt64(max(1, tb.numer))
        self.timebaseDenom = UInt64(max(1, tb.denom))
    }

    func clearCache() {
        metaCache.removeAll(keepingCapacity: false)
    }

    func captureSnapshot(monotonicTime: TimeInterval) -> ProcessRawSnapshot {
        let pids = SystemProcessLister.listAllPIDs()
        guard !pids.isEmpty else {
            metaCache.removeAll()
            return ProcessRawSnapshot(monotonicTime: monotonicTime, entries: [:])
        }

        var entries: [Int32: ProcessRawSnapshotEntry] = [:]
        entries.reserveCapacity(pids.count)
        var nextCache: [pid_t: CachedProcessMeta] = [:]
        nextCache.reserveCapacity(pids.count)

        var nameBuf: [CChar] = []
        var pathBuf: [CChar] = []

        for pid in pids {
            if pid <= 0 { continue }

            var ru = rusage_info_v6()
            let ret = withUnsafeMutablePointer(to: &ru) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rPtr in
                    proc_pid_rusage(pid, RUSAGE_INFO_V6, rPtr)
                }
            }
            guard ret == 0 else { continue }

            let totalTicks = ru.ri_user_time &+ ru.ri_system_time
            let cpuNanos = (totalTicks / timebaseDenom) &* timebaseNumer
                &+ ((totalTicks % timebaseDenom) &* timebaseNumer) / timebaseDenom

            let startTime = ru.ri_proc_start_abstime
            let procName: String
            let procPath: String
            if startTime != 0, let cached = metaCache[pid], cached.startTime == startTime {
                procName = cached.name
                procPath = cached.path
                nextCache[pid] = cached
            } else {
                if nameBuf.isEmpty {
                    nameBuf = [CChar](repeating: 0, count: 256)
                    pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
                }

                nameBuf[0] = 0
                let nameLen = proc_name(pid, &nameBuf, UInt32(nameBuf.count))
                if nameLen > 0 {
                    procName = String(cString: nameBuf)
                } else {
                    procName = "pid_\(pid)"
                }

                pathBuf[0] = 0
                let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
                procPath = pathLen > 0 ? String(cString: pathBuf) : ""

                if startTime != 0 {
                    nextCache[pid] = CachedProcessMeta(startTime: startTime, name: procName, path: procPath)
                }
            }

            entries[pid] = ProcessRawSnapshotEntry(
                pid: pid,
                name: procName,
                path: procPath,
                cpuNanos: cpuNanos,
                idleWakeups: ru.ri_pkg_idle_wkups
            )
        }

        metaCache = nextCache
        return ProcessRawSnapshot(monotonicTime: monotonicTime, entries: entries)
    }
}

// MARK: - Preferences Store

protocol PowerMonitorPreferencesStore {
    func load() -> PowerMonitorPreferences?
    func save(_ prefs: PowerMonitorPreferences)
}

final class UserDefaultsPowerMonitorStore: PowerMonitorPreferencesStore {
    private let defaults: UserDefaults
    private let key = "lidawake.powerMonitor.preferences.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> PowerMonitorPreferences? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(PowerMonitorPreferences.self, from: data)
    }

    func save(_ prefs: PowerMonitorPreferences) {
        if let data = try? JSONEncoder().encode(prefs) {
            defaults.set(data, forKey: key)
        }
    }
}

// MARK: - Power Monitor Controller

final class PowerMonitorController {
    private let queue = DispatchQueue(label: "com.local.lidawake.powermonitor", qos: .utility)
    private let reader: PowerTelemetryReading
    private let batteryReader: BatteryTelemetryReading
    private let processReader: ProcessSnapshotReading
    private let store: PowerMonitorPreferencesStore
    private let monotonicNow: () -> TimeInterval
    private let scheduleTimers: Bool
    private let deliverOnCommonMainRunLoop: Bool

    // All mutable state strictly accessed on `queue`:
    private var preferences: PowerMonitorPreferences
    private var window = PowerRollingWindow()
    private var latestSample: PowerSample?
    private var latestBatterySnapshot: BatteryEnergySnapshot?
    private var lastBatteryReadTime: TimeInterval = -1000.0
    private var lastProcessSnapshot: ProcessRawSnapshot?
    private var topAppsStatus: TopAppsStatus = .idle
    private var isDisplayAsleep = false
    private var isScreenLocked = false
    private var isSystemAsleep = false
    private var isMenuOpen = false
    private var isStopped = false
    private var sampleTimer: DispatchSourceTimer?
    private var activeTimerInterval: TimeInterval?
    private var activeTimerLeewayMs: Int?
    private var menuQuickProcWorkItem: DispatchWorkItem?

    private let stateLock = NSLock()
    private var cachedState: PowerMonitorUIState

    var onStateChanged: ((PowerMonitorUIState) -> Void)?

    init(
        reader: PowerTelemetryReading = LiveSMCPowerReader(),
        batteryReader: BatteryTelemetryReading = LiveBatteryTelemetryReader(),
        processReader: ProcessSnapshotReading = LiveProcessSnapshotReader(),
        store: PowerMonitorPreferencesStore = UserDefaultsPowerMonitorStore(),
        monotonicNow: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        scheduleTimers: Bool = true,
        deliverOnCommonMainRunLoop: Bool = true
    ) {
        self.reader = reader
        self.batteryReader = batteryReader
        self.processReader = processReader
        self.store = store
        self.monotonicNow = monotonicNow
        self.scheduleTimers = scheduleTimers
        self.deliverOnCommonMainRunLoop = deliverOnCommonMainRunLoop

        let loaded = store.load() ?? PowerMonitorPreferences()
        var normalized = loaded
        normalized.refreshIntervalSeconds = loaded.clampedIntervalSeconds
        self.preferences = normalized
        self.cachedState = PowerMonitorUIState(
            isEnabled: normalized.isEnabled,
            preferences: normalized
        )
    }

    deinit {
        stop()
    }

    var state: PowerMonitorUIState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedState
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            if self.preferences.isEnabled {
                self.sampleOnceOnQueue(includeProcesses: self.isMenuOpen)
                self.reconcileTimerOnQueue()
            } else {
                self.emitStateOnQueue()
            }
        }
    }

    func stop() {
        queue.sync {
            isStopped = true
            cancelTimersOnQueue()
            lastProcessSnapshot = nil
            processReader.clearCache()
            topAppsStatus = .idle
            window.reset()
            latestSample = nil
            latestBatterySnapshot = nil
            lastBatteryReadTime = -1000.0
            reader.close()
            emitStateOnQueue(notify: false)
        }
    }

    func setEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            self?.setEnabledOnQueue(enabled)
        }
    }

    func setBarMetric(_ metric: PowerBarMetric) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            guard self.preferences.barMetric != metric else { return }
            self.preferences.barMetric = metric
            self.store.save(self.preferences)
            self.reconcileTimerOnQueue()
            if self.preferences.isEnabled && !self.isDisplayAsleep && !self.isScreenLocked && metric == .runtimeAndTotal {
                let now = self.monotonicNow()
                if (now - self.lastBatteryReadTime) >= 4.0 || self.latestBatterySnapshot == nil {
                    self.latestBatterySnapshot = self.batteryReader.readBatterySnapshot()
                    self.lastBatteryReadTime = now
                }
            }
            self.emitStateOnQueue()
        }
    }

    func setBreakdownMode(_ mode: PowerBreakdownDisplayMode) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            guard self.preferences.breakdownMode != mode else { return }
            self.preferences.breakdownMode = mode
            self.store.save(self.preferences)
            self.emitStateOnQueue()
        }
    }

    func setBreakdownWindow(_ window: PowerBreakdownWindow) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            guard self.preferences.breakdownWindow != window else { return }
            self.preferences.breakdownWindow = window
            self.store.save(self.preferences)
            self.emitStateOnQueue()
        }
    }

    func setRefreshInterval(_ seconds: Int) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            let clamped = PowerMonitorPreferences.allowedIntervals.contains(seconds) ? seconds : 2
            guard self.preferences.refreshIntervalSeconds != clamped else { return }
            self.preferences.refreshIntervalSeconds = clamped
            self.store.save(self.preferences)
            self.reconcileTimerOnQueue()
            self.emitStateOnQueue()
        }
    }

    func resetHistory() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.window.reset()
            self.latestSample = nil
            if self.preferences.isEnabled {
                self.sampleOnceOnQueue(includeProcesses: self.isMenuOpen)
            } else {
                self.emitStateOnQueue()
            }
        }
    }

    func setMenuOpen(_ open: Bool) {
        queue.async { [weak self] in
            self?.setMenuOpenOnQueue(open)
        }
    }

    func setDisplayAsleep(_ asleep: Bool) {
        queue.async { [weak self] in
            self?.setDisplayAsleepOnQueue(asleep)
        }
    }

    func setScreenLocked(_ locked: Bool) {
        queue.async { [weak self] in
            self?.setScreenLockedOnQueue(locked)
        }
    }

    func setSystemAsleep(_ asleep: Bool) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            guard self.isSystemAsleep != asleep else { return }
            self.isSystemAsleep = asleep
            self.reconcileTimerOnQueue()
            if !asleep && self.preferences.isEnabled {
                self.sampleOnceOnQueue(includeProcesses: self.isMenuOpen)
            } else {
                self.emitStateOnQueue()
            }
        }
    }

    /// Synchronous test helper for deterministic unit tests (bypasses async races).
    func performSynchronouslyForTesting(_ block: (PowerMonitorController) -> Void) {
        queue.sync {
            block(self)
        }
    }

    func tickForTesting() {
        sampleOnceOnQueue(includeProcesses: isMenuOpen)
    }

    func setEnabledSyncForTesting(_ enabled: Bool) {
        setEnabledOnQueue(enabled)
    }

    func setMenuOpenSyncForTesting(_ open: Bool) {
        setMenuOpenOnQueue(open)
    }

    func setDisplayAsleepSyncForTesting(_ asleep: Bool) {
        setDisplayAsleepOnQueue(asleep)
    }

    func setScreenLockedSyncForTesting(_ locked: Bool) {
        setScreenLockedOnQueue(locked)
    }

    func windowSampleCountSyncForTesting() -> Int {
        window.count
    }

    func activeTimerIntervalSyncForTesting() -> TimeInterval? {
        activeTimerInterval
    }

    func setSystemAsleepSyncForTesting(_ asleep: Bool) {
        isSystemAsleep = asleep
        reconcileTimerOnQueue()
        if !asleep && preferences.isEnabled {
            sampleOnceOnQueue(includeProcesses: isMenuOpen)
        } else {
            emitStateOnQueue()
        }
    }

    // MARK: - Internal Queue Logic

    private var isSilentCollectionOnQueue: Bool {
        !isMenuOpen && (!preferences.showsInMenuBar || isDisplayAsleep || isScreenLocked)
    }

    private func currentSensorDescriptionOnQueue() -> String {
        if !preferences.isEnabled {
            return "未开启（关闭时不采样，零后台开销）"
        } else if let latest = latestSample {
            return latest.source.descriptionText
        } else {
            return "正在读取传感器…"
        }
    }

    private func setDisplayAsleepOnQueue(_ asleep: Bool) {
        guard !isStopped else { return }
        guard isDisplayAsleep != asleep else { return }
        isDisplayAsleep = asleep
        reconcileTimerOnQueue()
        if !asleep && preferences.isEnabled && !isScreenLocked && preferences.barMetric == .runtimeAndTotal {
            let now = monotonicNow()
            if (now - lastBatteryReadTime) >= 4.0 || latestBatterySnapshot == nil {
                latestBatterySnapshot = batteryReader.readBatterySnapshot()
                lastBatteryReadTime = now
            }
        }
        // Keep background SMC sampling running while enabled so closed-lid averages remain accurate;
        // UI layer checks `isDisplayAsleep` to skip menu bar redraws while screen is off.
        emitStateOnQueue()
    }

    private func setScreenLockedOnQueue(_ locked: Bool) {
        guard !isStopped else { return }
        guard isScreenLocked != locked else { return }
        isScreenLocked = locked
        reconcileTimerOnQueue()
        if !locked && preferences.isEnabled && !isSystemAsleep {
            if !isDisplayAsleep && preferences.barMetric == .runtimeAndTotal {
                let now = monotonicNow()
                if (now - lastBatteryReadTime) >= 4.0 || latestBatterySnapshot == nil {
                    latestBatterySnapshot = batteryReader.readBatterySnapshot()
                    lastBatteryReadTime = now
                }
            }
            emitStateOnQueue()
        } else {
            emitStateOnQueue(notify: !isSilentCollectionOnQueue)
        }
    }

    private func setEnabledOnQueue(_ enabled: Bool) {
        guard !isStopped else { return }
        guard preferences.isEnabled != enabled else {
            emitStateOnQueue()
            return
        }
        preferences.isEnabled = enabled
        store.save(preferences)

        if enabled {
            window.reset()
            latestSample = nil
            latestBatterySnapshot = nil
            lastBatteryReadTime = -1000.0
            lastProcessSnapshot = nil
            topAppsStatus = isMenuOpen ? .sampling : .idle
            sampleOnceOnQueue(includeProcesses: isMenuOpen)
            reconcileTimerOnQueue()
            if isMenuOpen {
                scheduleMenuQuickProcessFollowUpOnQueue()
            }
        } else {
            cancelTimersOnQueue()
            window.reset()
            latestSample = nil
            latestBatterySnapshot = nil
            lastBatteryReadTime = -1000.0
            lastProcessSnapshot = nil
            processReader.clearCache()
            topAppsStatus = .idle
            reader.close()
            emitStateOnQueue()
        }
    }

    private func setMenuOpenOnQueue(_ open: Bool) {
        guard !isStopped else { return }
        guard isMenuOpen != open else { return }
        isMenuOpen = open

        if open {
            if preferences.isEnabled && !isSystemAsleep {
                lastProcessSnapshot = nil
                topAppsStatus = .sampling
                sampleOnceOnQueue(includeProcesses: true)
                reconcileTimerOnQueue()
                scheduleMenuQuickProcessFollowUpOnQueue()
            } else {
                emitStateOnQueue()
            }
        } else {
            menuQuickProcWorkItem?.cancel()
            menuQuickProcWorkItem = nil
            lastProcessSnapshot = nil
            processReader.clearCache()
            topAppsStatus = .idle
            reconcileTimerOnQueue()
            emitStateOnQueue()
        }
    }

    private func scheduleMenuQuickProcessFollowUpOnQueue() {
        menuQuickProcWorkItem?.cancel()
        menuQuickProcWorkItem = nil
        guard scheduleTimers, preferences.isEnabled, isMenuOpen, !isSystemAsleep else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopped, self.preferences.isEnabled, self.isMenuOpen, !self.isSystemAsleep else {
                return
            }
            self.sampleProcessesOnlyOnQueue()
            self.emitStateOnQueue()
        }
        menuQuickProcWorkItem = work
        queue.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func desiredTimerIntervalOnQueue() -> TimeInterval? {
        guard !isStopped, preferences.isEnabled, !isSystemAsleep else { return nil }
        if isMenuOpen {
            return 1.0
        }
        if isSilentCollectionOnQueue {
            return max(5.0, TimeInterval(preferences.clampedIntervalSeconds))
        }
        return TimeInterval(preferences.clampedIntervalSeconds)
    }

    private func reconcileTimerOnQueue() {
        guard let desired = desiredTimerIntervalOnQueue() else {
            cancelTimersOnQueue()
            return
        }
        let leewayMs: Int
        if isMenuOpen {
            leewayMs = 100
        } else if isSilentCollectionOnQueue {
            leewayMs = 1500
        } else {
            leewayMs = desired >= 5 ? 1000 : 500
        }
        if activeTimerInterval == desired && activeTimerLeewayMs == leewayMs && (sampleTimer != nil || !scheduleTimers) {
            return
        }
        sampleTimer?.cancel()
        sampleTimer = nil
        activeTimerInterval = desired
        activeTimerLeewayMs = leewayMs

        guard scheduleTimers else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + desired,
            repeating: desired,
            leeway: .milliseconds(leewayMs)
        )
        timer.setEventHandler { [weak self] in
            guard let self, !self.isStopped, self.preferences.isEnabled, !self.isSystemAsleep else {
                return
            }
            self.sampleOnceOnQueue(includeProcesses: self.isMenuOpen)
        }
        timer.resume()
        sampleTimer = timer
    }

    private func cancelTimersOnQueue() {
        menuQuickProcWorkItem?.cancel()
        menuQuickProcWorkItem = nil
        sampleTimer?.cancel()
        sampleTimer = nil
        activeTimerInterval = nil
        activeTimerLeewayMs = nil
    }

    private func sampleProcessesOnlyOnQueue() {
        let now = monotonicNow()
        let currentSnap = processReader.captureSnapshot(monotonicTime: now)
        if let prev = lastProcessSnapshot {
            let apps = ProcessActivityAggregator.computeTopApps(previous: prev, current: currentSnap, limit: 3)
            topAppsStatus = .ready(apps)
        } else {
            topAppsStatus = .sampling
        }
        lastProcessSnapshot = currentSnap
    }

    private func sampleOnceOnQueue(includeProcesses: Bool) {
        let now = monotonicNow()
        if let raw = reader.samplePower() {
            let sample = PowerSample.compose(monotonicTime: now, raw: raw)
            latestSample = sample
            window.append(sample)
        } else if latestSample != nil {
            window.prune(now: now)
        }

        let isSilentCollection = isSilentCollectionOnQueue

        // Only read AppleSmartBattery IORegistry tree when the menu dashboard is open or
        // runtime-and-total is actively visible on an awake, unlocked display.
        let shouldReadBattery = isMenuOpen
            || (preferences.barMetric == .runtimeAndTotal && !isDisplayAsleep && !isScreenLocked)
        if shouldReadBattery {
            // Throttle AppleSmartBattery IORegistry reads to 4s while menu closed, 1.5s when open
            let batteryStale = (now - lastBatteryReadTime) >= (isMenuOpen ? 1.5 : 4.0) || latestBatterySnapshot == nil
            if batteryStale {
                latestBatterySnapshot = batteryReader.readBatterySnapshot()
                lastBatteryReadTime = now
            }
        }

        if includeProcesses {
            sampleProcessesOnlyOnQueue()
        } else if lastProcessSnapshot != nil {
            lastProcessSnapshot = nil
            topAppsStatus = .idle
        }

        if isSilentCollection {
            // Keep latest sample & rolling window updated without avg1m/avg5m math, history copies, or main-thread wakeup.
            let sensorDesc = currentSensorDescriptionOnQueue()
            stateLock.lock()
            cachedState.isEnabled = preferences.isEnabled
            cachedState.preferences = preferences
            cachedState.latest = latestSample
            cachedState.history = []
            cachedState.latestMonotonicTime = latestSample?.monotonicTime ?? now
            cachedState.topAppsStatus = preferences.isEnabled ? topAppsStatus : .idle
            cachedState.sensorDescription = sensorDesc
            cachedState.isDisplayAsleep = isDisplayAsleep
            cachedState.isMenuOpen = isMenuOpen
            cachedState.isTimerActive = desiredTimerIntervalOnQueue() != nil
            stateLock.unlock()
            return
        }

        emitStateOnQueue()
    }

    private func buildUIStateOnQueue() -> PowerMonitorUIState {
        let now = latestSample?.monotonicTime ?? monotonicNow()
        let interval = TimeInterval(isMenuOpen ? 1 : preferences.clampedIntervalSeconds)
        let avg1m = preferences.isEnabled
            ? window.average(windowSeconds: PowerRollingWindow.shortWindowSeconds, now: now, assumedSampleInterval: interval)
            : nil
        let avg5m = preferences.isEnabled
            ? window.average(windowSeconds: PowerRollingWindow.maxWindowSeconds, now: now, assumedSampleInterval: interval)
            : nil

        let batteryEstimate: BatteryRuntimeEstimate?
        if preferences.isEnabled, let batt = latestBatterySnapshot {
            batteryEstimate = BatteryRuntimeEstimator.estimate(
                snapshot: batt,
                avg1m: avg1m,
                avg5m: avg5m
            )
        } else {
            batteryEstimate = nil
        }

        return PowerMonitorUIState(
            isEnabled: preferences.isEnabled,
            preferences: preferences,
            latest: latestSample,
            avg1m: avg1m,
            avg5m: avg5m,
            batteryEstimate: batteryEstimate,
            history: (preferences.isEnabled && isMenuOpen) ? window.samples : [],
            latestMonotonicTime: now,
            topAppsStatus: preferences.isEnabled ? topAppsStatus : .idle,
            sensorDescription: currentSensorDescriptionOnQueue(),
            isDisplayAsleep: isDisplayAsleep,
            isMenuOpen: isMenuOpen,
            isTimerActive: desiredTimerIntervalOnQueue() != nil
        )
    }

    private func emitStateOnQueue(notify: Bool = true) {
        let next = buildUIStateOnQueue()
        stateLock.lock()
        cachedState = next
        stateLock.unlock()

        guard notify, let callback = onStateChanged else { return }
        if deliverOnCommonMainRunLoop {
            // Schedule on CFRunLoop commonModes so updates fire smoothly even while NSMenu is open (eventTracking mode)
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                callback(next)
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        } else {
            callback(next)
        }
    }
}
