import Foundation
import Testing
@testable import DevCleanCore

private let GB: UInt64 = 1_000_000_000

@Suite struct FreeUpPlanTests {
    private let targets = CleanupCatalog.standard(home: "/Users/me", fileExists: { _ in true })

    private func plan(selected: Set<String>, sizes: [String: UInt64], blocked: Set<String> = [],
                      worktrees: [FreeUpPlan.Item] = []) -> FreeUpPlan {
        let plans = Dictionary(uniqueKeysWithValues: targets.map {
            ($0.id, CleanupPlan(targetID: $0.id, actions: [], blockedBy: blocked.contains($0.id) ? ["busy"] : []))
        })
        return FreeUpPlan(targets: targets, selected: selected, sizes: sizes, plans: plans, worktrees: worktrees)
    }

    @Test func onlyDefaultCachesThatAreTickedAndFree() {
        let sizes = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, GB) })
        let all = Set(targets.map(\.id))
        // Ticking simulators or old browsers in Caches doesn't add them here.
        #expect(Set(plan(selected: all, sizes: sizes).caches.map(\.id)) == Set(targets.filter(\.selectedByDefault).map(\.id)))
        #expect(plan(selected: ["npm", "uv"], sizes: sizes, blocked: ["npm"]).caches.map(\.id) == ["uv"])
        #expect(plan(selected: ["npm"], sizes: ["npm": 0]).caches.isEmpty)
        #expect(plan(selected: ["npm"], sizes: [:]).caches.isEmpty)
    }

    @Test func totalCountsOnlyWhatCanBePredicted() {
        let worktree = FreeUpPlan.Item(id: "/w", name: "5e1e · shop", bytes: 3 * GB)
        let plan = plan(selected: ["npm", "pnpm"], sizes: ["npm": GB, "pnpm": 20 * GB], worktrees: [worktree])
        #expect(plan.caches.map(\.id) == ["npm", "pnpm"])
        #expect(plan.total == 4 * GB && plan.isWorthwhile)
        #expect(plan.lines.last?.hasPrefix("Worktree 5e1e · shop") == true)
        #expect(!self.plan(selected: ["npm"], sizes: ["npm": GB / 10]).isWorthwhile)
    }

    @Test func sizesGoOutOfDateAfterADay() {
        let now = Date()
        #expect(ScanAge.isOutdated(nil, now: now))
        #expect(!ScanAge.isOutdated(now - 23 * 3_600, now: now))
        #expect(ScanAge.isOutdated(now - 24 * 3_600, now: now))
    }
}
