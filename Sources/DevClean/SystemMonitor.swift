import AppKit
import DevCleanCore
import Foundation
import Observation

/// Polls system metrics and processes off the main thread and publishes the latest sample.
@MainActor
@Observable
final class SystemMonitor {
    private(set) var system: SystemSnapshot?
    private(set) var processes: [ProcessSample] = []
    private(set) var apps: [AppGroup] = []
    private(set) var projects: [DevServerProject] = []
    /// Everything worth knowing right now; colors the gauges.
    private(set) var allInsights: [Insight] = []
    /// The same without the ones you dismissed: what the alerts, menu-bar icon and notifications show.
    var insights: [Insight] { InsightDismissals.visible(allInsights, dismissed: dismissed) }
    private var dismissed: [String: NotificationRecord] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(dismissed), forKey: Keys.dismissed) }
    }
    /// Folders that grew fast, from the latest disk-usage scan.
    var growth: [FolderGrowth] = [] {
        didSet { updateInsights() }
    }
    private(set) var lastError: String?

    /// Project roots currently being stopped.
    private(set) var stopping: Set<String> = []
    /// Single instances currently being stopped.
    private(set) var stoppingInstances: Set<Int32> = []
    private(set) var lastStopSummary: String?

    /// "Top memory" rows being stopped, by row ID.
    private(set) var stoppingRows: Set<String> = []
    /// Rows that were asked to stop and didn't, so they offer Force stop.
    private(set) var stubborn: [String: StubbornRow] = [:]
    private var planner = StopPlanner(samples: [], projects: [])

    struct StubbornRow {
        /// Everything Force stop would kill.
        var targets: [StopTarget]
        /// The processes that were asked to exit.
        var waitingFor: [StopTarget]
        var since = Date()
    }

    var protectedPaths: [String] {
        didSet { UserDefaults.standard.set(protectedPaths, forKey: Keys.protectedPaths) }
    }
    var staleAfterHours: Int {
        didSet { UserDefaults.standard.set(staleAfterHours, forKey: Keys.staleAfterHours) }
    }

    var rules: DevServerRules {
        DevServerRules(protectedPaths: protectedPaths, staleAfter: TimeInterval(staleAfterHours) * 3_600)
    }

    var staleProjects: [DevServerProject] {
        let rules = rules
        return projects.filter { $0.isStale(after: rules.staleAfter) }
    }

    private enum Keys {
        static let protectedPaths = "protectedPaths"
        static let staleAfterHours = "staleAfterHours"
        static let dismissed = "dismissedInsights"
    }

    private var pollTask: Task<Void, Never>?

    /// Called after every successful poll (notifications and automatic cleanup hang off this).
    var onRefresh: (@MainActor () -> Void)?

    private var lastRefresh = Date.distantPast
    /// Nobody sees the lists while the dashboard is closed, and reading every process costs CPU.
    private static let closedInterval: TimeInterval = 30

    init(interval: Duration = .seconds(5)) {
        let defaults = UserDefaults.standard
        protectedPaths = defaults.stringArray(forKey: Keys.protectedPaths) ?? DevServerRules.defaultProtectedPaths
        let hours = defaults.integer(forKey: Keys.staleAfterHours)
        staleAfterHours = hours > 0 ? hours : 24
        dismissed = defaults.data(forKey: Keys.dismissed)
            .flatMap { try? JSONDecoder().decode([String: NotificationRecord].self, from: $0) } ?? [:]

        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(for: interval)
            }
        }
        // Opening the dashboard shows fresh numbers right away.
        _ = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.lastRefresh.timeIntervalSinceNow < -5 else { return }
                await self.refresh()
            }
        }
    }

    private func poll() async {
        guard isDashboardVisible || -lastRefresh.timeIntervalSinceNow >= Self.closedInterval else { return }
        await refresh()
    }

    /// The popover or the window. The menu-bar icon is a window too, just a short one.
    private var isDashboardVisible: Bool {
        NSApplication.shared.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) && $0.frame.height > 100 }
    }

    func refresh() async {
        lastRefresh = Date()
        let rules = rules
        let (snapshot, samples, projects, apps) = await Task.detached(priority: .utility) {
            let samples = ProcessScanner.scan()
            let projects = DevServerScanner.scan(samples, rules: rules)
            let apps = ProjectGrouper(rules: rules).group(samples, projects: projects)
            return (Result { try SystemMetrics.snapshot() }, samples, projects, apps)
        }.value

        processes = samples.sorted { $0.footprint > $1.footprint }
        self.apps = apps
        self.projects = projects
        planner = StopPlanner(samples: samples, projects: projects)
        // Force stop is only offered for a while: if you cancelled the quit to keep working, one click
        // shouldn't be able to kill the app an hour later.
        stubborn = stubborn.filter { _, row in
            row.since.timeIntervalSinceNow > -120 && row.waitingFor.contains(where: ProcessStopper.isRunning)
        }
        switch snapshot {
        case .success(let system):
            self.system = system
            updateInsights()
            lastError = nil
            onRefresh?()
        case .failure(let error):
            lastError = String(describing: error)
        }
    }

    private func updateInsights() {
        guard let system else { return }
        let biggest = apps.first { !$0.isProtected && !planner.plan(for: $0.pids).targets.isEmpty }
        allInsights = Insights.evaluate(system: system, processes: processes, staleProjects: staleProjects,
                                        growth: growth, biggest: biggest)
    }

    /// Hides an alert until it gets worse or its cooldown passes.
    func dismiss(_ insight: Insight) {
        let now = Date()
        dismissed = dismissed.filter { now.timeIntervalSince($0.value.sent) < 86_400 }
        dismissed[insight.key] = NotificationRecord(severity: insight.severity, sent: now)
    }

    /// Reads free disk space now, without waiting for the next poll.
    func liveDiskFree() -> UInt64? {
        (try? SystemMetrics.disk(volume: URL(fileURLWithPath: "/")))?.free
    }

    /// Stops every server in the given projects. Protected projects are skipped even if passed in.
    func stop(_ projects: [DevServerProject]) async {
        let targets = projects.filter { !$0.isProtected && !stopping.contains($0.root) }
        guard !targets.isEmpty else { return }
        let roots = Set(targets.map(\.root))
        stopping.formUnion(roots)
        defer { stopping.subtract(roots) }

        let report = await ProcessStopper.stop(targets.flatMap(\.stopTargets))
        let names = targets.count == 1 ? targets[0].displayName() : "\(targets.count) projects"
        lastStopSummary = "\(names): \(report.summary)"
        await refresh()
    }

    /// Stops one launch (with its launchers and children). In a protected project only older duplicates
    /// can be stopped, so the newest server of each kind there keeps running.
    func stop(_ instance: DevServerInstance, in project: DevServerProject) async {
        guard !stoppingInstances.contains(instance.id),
              !project.isProtected || project.duplicateInstanceIDs.contains(instance.id) else { return }
        stoppingInstances.insert(instance.id)
        defer { stoppingInstances.remove(instance.id) }

        let report = await ProcessStopper.stop(instance.stopTargets)
        lastStopSummary = "\(instance.label) in \(project.displayName()): \(report.summary)"
        await refresh()
    }

    func stopPlan(for pids: [Int32]) -> StopPlan { planner.plan(for: pids) }

    /// Asks a "Top memory" row to exit: apps quit as if from their menu, so they can offer to save, and
    /// everything else gets its stop signal. Never kills; a row that stays is marked for `forceStop`.
    func stop(row id: String, pids: [Int32]) async {
        let plan = planner.plan(for: pids)
        guard !plan.targets.isEmpty, stoppingRows.insert(id).inserted else { return }
        defer { stoppingRows.remove(id) }

        // Checked against the start time, so a PID reused since the last poll isn't told to quit.
        let apps = plan.targets
            .filter { plan.appPIDs.contains($0.pid) && ProcessStopper.isRunning($0) }
            .compactMap { target in NSRunningApplication(processIdentifier: target.pid).map { (target, $0) } }
        let remaining: [StopTarget]
        if apps.isEmpty {
            let failed = await ProcessStopper.stop(plan.targets, escalate: false).failed
            remaining = plan.targets.filter { failed.contains($0.pid) }
        } else {
            for (_, app) in apps { app.terminate() }
            remaining = await ProcessStopper.stillRunning(apps.map { $0.0 }, within: .seconds(10))
        }
        stubborn[id] = remaining.isEmpty ? nil : StubbornRow(targets: apps.isEmpty ? remaining : plan.targets, waitingFor: remaining)
        await refresh()
    }

    /// Kills what `stop(row:pids:)` left running, minus anything protected since.
    func forceStop(row id: String) async {
        guard let row = stubborn[id], stoppingRows.insert(id).inserted else { return }
        defer { stoppingRows.remove(id) }

        let allowed = Set(planner.plan(for: row.targets.map(\.pid)).targets.map(\.pid))
        let targets = row.targets.filter { allowed.contains($0.pid) }
            .map { StopTarget(pid: $0.pid, startTime: $0.startTime, signal: SIGKILL) }
        _ = await ProcessStopper.stop(targets, escalate: false, grace: .seconds(2))
        await refresh()
    }

    func addProtectedPath(_ path: String) {
        let abbreviated = (path as NSString).abbreviatingWithTildeInPath
        guard !protectedPaths.contains(abbreviated) else { return }
        protectedPaths.append(abbreviated)
        Task { await refresh() }
    }

    func removeProtectedPath(_ path: String) {
        protectedPaths.removeAll { $0 == path }
        Task { await refresh() }
    }
}
