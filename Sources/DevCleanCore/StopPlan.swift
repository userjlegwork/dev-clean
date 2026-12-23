import Darwin
import Foundation

/// What stopping one row of "Top memory" would do.
public struct StopPlan: Sendable, Equatable {
    /// Processes that may be stopped, with the signal that asks each to exit.
    public var targets: [StopTarget] = []
    /// PIDs of an app's own executable (not its helpers). If macOS knows one as a running app, it should be
    /// asked to quit instead of signalled, so it can offer to save.
    public var appPIDs: [Int32] = []
    /// Left out because they belong to a server in a protected folder.
    public var protectedCount = 0

    public var isApp: Bool { !appPIDs.isEmpty }
}

/// Decides which processes the "Top memory" list may stop. Never macOS itself, DevClean, or servers in
/// protected folders (and anything those servers started).
public struct StopPlanner: Sendable {
    private let byPID: [Int32: ProcessSample]
    private let protectedPIDs: Set<Int32>
    private let signals: [Int32: Int32]
    private let ownPID: Int32

    public init(samples: [ProcessSample], projects: [DevServerProject], ownPID: Int32 = getpid()) {
        byPID = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let protected = projects.filter(\.isProtected)
        protectedPIDs = Set(protected.flatMap(\.stopTargets).map(\.pid))
        signals = Dictionary(projects.flatMap(\.stopTargets).map { ($0.pid, $0.signal) }, uniquingKeysWith: { first, _ in first })
        self.ownPID = ownPID
    }

    public func plan(for pids: [Int32]) -> StopPlan {
        var plan = StopPlan()
        for sample in pids.compactMap({ byPID[$0] }) where sample.pid != ownPID && !Self.isSystem(sample.executablePath) {
            if isProtected(sample.pid) {
                plan.protectedCount += 1
            } else if !isPostgresChild(sample) {
                plan.targets.append(StopTarget(pid: sample.pid, startTime: sample.startTime, signal: signals[sample.pid] ?? SIGTERM))
                if Self.isMainExecutable(sample.executablePath) { plan.appPIDs.append(sample.pid) }
            }
        }
        return plan
    }

    /// Climbs the parents, because a server's own children (Postgres backends, worker pools) aren't
    /// recognised as servers themselves.
    private func isProtected(_ pid: Int32) -> Bool {
        var current: Int32? = pid
        var seen: Set<Int32> = []
        while let candidate = current, candidate > 1, seen.insert(candidate).inserted {
            if protectedPIDs.contains(candidate) { return true }
            current = byPID[candidate]?.parentPID
        }
        return false
    }

    /// Killing one Postgres child makes the server drop every connection and run crash recovery.
    /// The main process shuts its children down cleanly.
    private func isPostgresChild(_ sample: ProcessSample) -> Bool {
        sample.name == "postgres" && sample.parentPID.flatMap { byPID[$0] }?.name == "postgres"
    }

    /// Finder, Dock, system agents: macOS restarts them or logs you out. Apple's regular apps (Mail, Safari)
    /// are fine; they live under a "System/Applications" folder, Safari's inside a Cryptex volume.
    static func isSystem(_ path: String?) -> Bool {
        guard let path else { return true }
        if path.hasPrefix("/System/") { return !path.contains("/System/Applications/") }
        return ["/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"].contains { path.hasPrefix($0) }
    }

    /// ".../Slack.app/Contents/MacOS/Slack" is; a helper app nested in its Frameworks isn't.
    static func isMainExecutable(_ path: String?) -> Bool {
        guard let parts = path?.split(separator: "/"),
              let bundle = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return false }
        let inside = parts[(bundle + 1)...]
        return inside.count == 3 && inside.starts(with: ["Contents", "MacOS"])
    }
}
