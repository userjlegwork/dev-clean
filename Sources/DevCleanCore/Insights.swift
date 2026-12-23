import Foundation

public enum Severity: Int, Sendable, Comparable {
    case ok, info, warning, critical

    public static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// What the button on an insight does.
public enum InsightAction: Sendable, Equatable {
    case showServers, showDisk, showCaches, showWorktrees
    /// Offers to quit this "Top memory" row.
    case quit(AppGroup)
}

public struct Insight: Sendable, Identifiable, Equatable {
    public var id: String
    public var severity: Severity
    public var title: String
    public var detail: String
    public var action: InsightAction?
    /// What it's about when one ID covers several things (the folder that grew).
    public var subject: String?

    /// Notified and dismissed separately per subject.
    public var key: String { subject.map { "\(id):\($0)" } ?? id }
}

/// Alerts the user closed. One stays hidden for as long as it wouldn't notify again (a day, or 6 hours when
/// critical) and comes back at once if it gets worse.
public enum InsightDismissals {
    public static func visible(_ insights: [Insight], dismissed: [String: NotificationRecord],
                               policy: NotificationPolicy = NotificationPolicy(), now: Date = Date()) -> [Insight] {
        insights.filter { !policy.isCoolingDown($0, record: dismissed[$0.key], now: now) }
    }
}

public struct Thresholds: Sendable {
    /// Below this, disk is a warning; below half of it, critical (swap can no longer grow).
    public var minFreeDisk: UInt64 = 20_000_000_000
    public var swapWarningFraction: Double = 0.8
    public var maxUptimeDays: Int = 14
    /// Processes known to leak over long uptimes, with the footprint at which to flag them.
    public var leakyProcesses: [String: UInt64] = ["loginwindow": 1 << 30]

    public init() {}
}

public enum Insights {
    public static func evaluate(system: SystemSnapshot, processes: [ProcessSample],
                                staleProjects: [DevServerProject] = [],
                                growth: [FolderGrowth] = [],
                                biggest: AppGroup? = nil,
                                thresholds: Thresholds = Thresholds()) -> [Insight] {
        var insights: [Insight] = []

        if let top = growth.first {
            let others = growth.dropFirst().prefix(2)
                .map { "\(DiskUsage.displayPath($0.path)) +\(Format.disk($0.bytes))" }
            insights.append(Insight(
                id: "growth", severity: .warning,
                title: "\(DiskUsage.displayPath(top.path)) grew \(Format.disk(top.bytes)) in \(Growth.duration(top.interval))",
                detail: (others.isEmpty ? "" : "Also \(others.joined(separator: ", ")). ")
                    + growthAdvice(top.path),
                action: growthAction(top.path), subject: top.path))
        }

        if !staleProjects.isEmpty {
            let servers = staleProjects.reduce(0) { $0 + $1.instances.count }
            let footprint = staleProjects.reduce(0) { $0 + $1.footprint }
            insights.append(Insight(
                id: "stale-servers", severity: .info,
                title: "\(servers) stale dev server\(servers == 1 ? "" : "s") in \(staleProjects.count) project\(staleProjects.count == 1 ? "" : "s")",
                detail: "Using \(Format.memory(footprint)). They've been up longer than your limit.",
                action: .showServers))
        }

        let quit = biggest.map(InsightAction.quit)
        let culprit = biggest.map { "\($0.name) is using the most: \(Format.memory($0.footprint))." }
        switch system.memory.pressure {
        case .normal: break
        case .warning:
            insights.append(Insight(id: "pressure", severity: .warning, title: "Memory pressure is elevated",
                                    detail: "macOS is compressing and swapping memory. " + (culprit ?? "Quit apps you aren't using."),
                                    action: quit))
        case .critical:
            insights.append(Insight(id: "pressure", severity: .critical, title: "Memory pressure is critical",
                                    detail: "macOS may start force-quitting apps. " + (culprit ?? "Quit something large now."),
                                    action: quit))
        }

        let diskFree = system.disk.free
        if diskFree < thresholds.minFreeDisk {
            let critical = diskFree < thresholds.minFreeDisk / 2
            insights.append(Insight(
                id: "disk", severity: critical ? .critical : .warning,
                title: "Only \(Format.disk(diskFree)) of disk free",
                detail: critical
                    ? "Swap lives on this disk and can no longer grow. Free space before memory runs out."
                    : "Under \(Format.disk(thresholds.minFreeDisk)). Clear caches or old worktrees soon.",
                action: .showCaches))
        }

        if system.swap.total > 0, system.swap.usedFraction >= thresholds.swapWarningFraction {
            let percent = Int((system.swap.usedFraction * 100).rounded())
            insights.append(Insight(
                id: "swap", severity: .warning,
                title: "Swap is \(percent)% full",
                detail: "\(Format.memory(system.swap.used)) of \(Format.memory(system.swap.total)). A restart clears it."))
        }

        if system.uptimeDays > thresholds.maxUptimeDays {
            insights.append(Insight(
                id: "uptime", severity: .info,
                title: "Up \(system.uptimeDays) days. Restart recommended",
                detail: "Long uptimes let swap and leaking system processes grow."))
        }

        for (name, limit) in thresholds.leakyProcesses.sorted(by: { $0.key < $1.key }) {
            let total = processes.filter { $0.name == name }.reduce(0) { $0 + $1.footprint }
            if total > limit {
                insights.append(Insight(
                    id: "leak-\(name)", severity: .warning,
                    title: "\(name) is using \(Format.memory(total))",
                    detail: "Known to leak. Only logging out or restarting frees it."))
            }
        }

        return insights.sorted { $0.severity > $1.severity }
    }

    private static func growthAction(_ path: String) -> InsightAction {
        if isCodex(path) { return .showWorktrees }
        return DiskUsage.kind(of: path) == .rebuilds ? .showCaches : .showDisk
    }

    private static func growthAdvice(_ path: String) -> String {
        switch growthAction(path) {
        case .showWorktrees: "Idle worktrees can be removed."
        case .showCaches: "A cache: it rebuilds itself after a cleanup."
        default: DiskUsage.hint(for: path).map { $0 + "." } ?? "See what else is using space."
        }
    }

    private static func isCodex(_ path: String) -> Bool {
        let codex = NSHomeDirectory() + "/.codex"
        return path == codex || path.hasPrefix(codex + "/worktrees")
    }

    public static func overall(_ insights: [Insight]) -> Severity {
        insights.map(\.severity).max() ?? .ok
    }
}
