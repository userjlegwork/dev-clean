import Foundation
import IOKit.ps

/// Whether this is a good moment for work nobody is waiting for.
public struct ScanConditions: Sendable, Equatable {
    public var onBattery: Bool
    public var lowPowerMode: Bool
    /// macOS is already slowing things down to cool off.
    public var isHot: Bool
    /// One-minute load average divided by the number of cores.
    public var load: Double

    public static let busyLoad = 0.7

    public init(onBattery: Bool = false, lowPowerMode: Bool = false, isHot: Bool = false, load: Double = 0) {
        self.onBattery = onBattery
        self.lowPowerMode = lowPowerMode
        self.isHot = isHot
        self.load = load
    }

    public var isBusy: Bool { lowPowerMode || isHot || load >= Self.busyLoad }
    /// Plugged in and not busy: fine for routine work that can wait for hours.
    public var isIdle: Bool { !isBusy && !onBattery }

    public static func current() -> ScanConditions {
        let process = ProcessInfo.processInfo
        var averages = [0.0]
        let read = getloadavg(&averages, 1)
        let thermal = process.thermalState
        let power = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        let source = power.flatMap { IOPSGetProvidingPowerSourceType($0)?.takeUnretainedValue() }
        return ScanConditions(onBattery: (source as String?) == kIOPSBatteryPowerValue,
                              lowPowerMode: process.isLowPowerModeEnabled,
                              isHot: thermal == .serious || thermal == .critical,
                              load: read == 1 ? averages[0] / Double(max(process.activeProcessorCount, 1)) : 0)
    }
}
