import DevCleanCore
import Foundation
import Observation

/// Sizes cleanup targets on demand and runs the selected ones, measuring real free-space change.
@MainActor
@Observable
final class StorageModel {
    let targets: [CleanupTarget]
    private(set) var sizes: [String: UInt64] = [:]
    private(set) var sizing: Set<String> = []
    private(set) var lastScan: Date?
    private(set) var plans: [String: CleanupPlan] = [:]
    var selected: Set<String>

    private(set) var runningTarget: String?
    private(set) var results: [CleanupResult] = []
    private(set) var summary: String?

    let log = CleanupLog.standard

    /// The Storage tab's other sections.
    let worktrees = WorktreeModel()
    let largeFiles = LargeFilesModel()
    let diskUsage = DiskUsageModel()

    var isRunning: Bool { runningTarget != nil }
    var selectedEstimate: UInt64 { selected.reduce(0) { $0 + (sizes[$1] ?? 0) } }

    init(targets: [CleanupTarget] = CleanupCatalog.standard()) {
        self.targets = targets
        selected = Set(targets.filter(\.selectedByDefault).map(\.id))
    }

    /// Sizes every target. Big caches (hundreds of thousands of files) take a while.
    func scan(_ level: LowPriority.Level = .waiting) async {
        guard sizing.isEmpty else { return }
        await size(targets, level)
        lastScan = Date()
    }

    private func size(_ chosen: [CleanupTarget], _ level: LowPriority.Level) async {
        guard sizing.isEmpty else { return }
        sizing = Set(chosen.map(\.id))
        refreshPlans()
        await withTaskGroup(of: (String, UInt64).self) { group in
            var pending = chosen[...]
            for _ in 0..<level.width {
                guard let target = pending.popFirst() else { break }
                group.addTask { (target.id, await LowPriority.run(level) { CleanupRunner.estimate(target) }) }
            }
            for await (id, size) in group {
                sizes[id] = size
                sizing.remove(id)
                if let target = pending.popFirst() {
                    group.addTask { (target.id, await LowPriority.run(level) { CleanupRunner.estimate(target) }) }
                }
            }
        }
    }

    /// Dry run: what each target would do and whether something running blocks it.
    func refreshPlans() {
        let running = RunningProcesses.current()
        plans = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, CleanupRunner.plan($0, running: running)) })
    }

    func clean(diskFree: @escaping @MainActor () -> UInt64?) async {
        await clean(targets.filter { selected.contains($0.id) }, automatic: false, diskFree: diskFree)
    }

    /// Runs `chosen` in order and returns the free space gained, or nil if a run was already going.
    @discardableResult
    func clean(_ chosen: [CleanupTarget], automatic: Bool,
               diskFree: @escaping @MainActor () -> UInt64?) async -> (freed: UInt64, failures: Int)? {
        guard !isRunning, !chosen.isEmpty else { return nil }

        results = []
        summary = nil
        let start = diskFree()

        for target in chosen {
            runningTarget = target.id
            let running = RunningProcesses.current()
            let plan = CleanupRunner.plan(target, running: running)
            let before = diskFree()
            let outcome = await CleanupRunner.run(target, running: running)
            // APFS can take a moment to return freed blocks.
            try? await Task.sleep(for: .seconds(1))
            let freed = Int64(diskFree() ?? 0) - Int64(before ?? 0)

            let result = CleanupResult(targetID: target.id, succeeded: outcome.error == nil,
                                       message: outcome.error ?? "Done", removedItems: outcome.removedItems,
                                       freedBytes: max(freed, 0))
            results.append(result)
            log.append(.init(date: Date(), target: target.name,
                             action: (automatic ? "Automatic: " : "") + plan.actions.joined(separator: "; "),
                             estimatedBytes: sizes[target.id] ?? 0, result: result))
        }
        runningTarget = nil

        let totalFreed = max(Int64(diskFree() ?? 0) - Int64(start ?? 0), 0)
        let estimated = chosen.reduce(0) { $0 + (sizes[$1.id] ?? 0) }
        let failures = results.filter { !$0.succeeded }.count
        var text = "Freed \(Format.disk(UInt64(totalFreed))) of an estimated \(Format.disk(estimated))."
        if UInt64(totalFreed) < estimated / 2 {
            text += " The rest was shared with installed projects (clones and hard links), so deleting it frees nothing."
        }
        if failures > 0 { text += " \(failures) didn't finish; see below." }
        summary = (automatic ? "Automatic cleanup: " : "") + text

        // Only what was cleaned changed size.
        await size(chosen, automatic ? .background : .waiting)
        return (UInt64(totalFreed), failures)
    }
}
