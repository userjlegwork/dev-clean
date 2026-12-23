import Foundation

/// What one click on "Free up space" would remove: the caches ticked by default that nothing is using, and
/// worktrees that pass the strict checks of automatic cleanup (`Worktrees.keepReasons`).
public struct FreeUpPlan: Sendable, Equatable {
    public struct Item: Sendable, Equatable {
        public var id: String
        public var name: String
        /// nil when there's no telling beforehand (`pnpm store prune` keeps everything still in use).
        public var bytes: UInt64?

        public init(id: String, name: String, bytes: UInt64?) {
            self.id = id
            self.name = name
            self.bytes = bytes
        }
    }

    public var caches: [Item]
    public var worktrees: [Item]

    /// Not worth interrupting anyone for less.
    static let minimum: UInt64 = 500_000_000
    static let unpredictable: Set<String> = ["pnpm"]

    /// `selected`: what's ticked in Caches. Ticking more there doesn't add to this, unticking takes away.
    public init(targets: [CleanupTarget], selected: Set<String>, sizes: [String: UInt64],
                plans: [String: CleanupPlan], worktrees: [Item]) {
        caches = targets.compactMap { target in
            guard target.selectedByDefault, selected.contains(target.id), plans[target.id]?.canRun == true,
                  let size = sizes[target.id], size > 0 else { return nil }
            return Item(id: target.id, name: target.name, bytes: Self.unpredictable.contains(target.id) ? nil : size)
        }
        self.worktrees = worktrees
    }

    /// An upper bound: packages shared with installed projects free nothing.
    public var total: UInt64 { (caches + worktrees).reduce(0) { $0 + ($1.bytes ?? 0) } }
    public var isWorthwhile: Bool { total >= Self.minimum }

    /// One line per kind of thing, biggest cache first.
    public var lines: [String] {
        func line(_ item: Item) -> String { item.name + (item.bytes.map { " · \(Format.disk($0))" } ?? "") }
        return caches.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }.map(line)
            + worktrees.map { "Worktree " + line($0) }
    }
}

public enum ScanAge {
    /// Sizes older than this are measured again before they're shown.
    public static let limit: TimeInterval = 24 * 3_600

    public static func isOutdated(_ date: Date?, now: Date = Date()) -> Bool {
        date.map { now.timeIntervalSince($0) >= limit } ?? true
    }
}
