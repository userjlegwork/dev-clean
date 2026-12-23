import DevCleanCore
import Foundation
import Observation

struct DiskUsageRow: Identifiable {
    var path: String
    var bytes: UInt64
    /// Change since the growth baseline, when there is one.
    var change: Int64?
    var kind: UsageKind
    var hint: String?

    var id: String { path }
}

/// Sizes the big folders now and then, keeps a short history on disk, and reports what grew fast.
/// Scans are slow, so they run at background priority, at moments picked by `Growth.shouldScan`.
@MainActor
@Observable
final class DiskUsageModel {
    private(set) var history: [UsageSnapshot]
    private(set) var isScanning = false
    private(set) var growth: [FolderGrowth] = []
    private(set) var saveError: String?
    /// Off: scan only on Rescan. Growth warnings need the background scans, so they stop too.
    var scansInBackground: Bool {
        didSet { UserDefaults.standard.set(scansInBackground, forKey: "scansInBackground") }
    }

    /// Receives the growth found by each scan (the monitor turns it into an insight).
    var onScan: (@MainActor ([FolderGrowth]) -> Void)? {
        didSet { onScan?(growth) }
    }

    private let launched = Date()
    private let url: URL

    var latest: UsageSnapshot? { history.last }

    init(url: URL = UsageHistory.standardURL) {
        self.url = url
        scansInBackground = UserDefaults.standard.object(forKey: "scansInBackground") as? Bool ?? true
        history = UsageHistory.trimmed(UsageHistory.load(from: url))
        // Growth found shortly before a relaunch still counts.
        if let latest, Date().timeIntervalSince(latest.date) < 6 * 3_600 {
            growth = Growth.detect(latest: latest, history: Array(history.dropLast()))
        }
    }

    /// Called after each poll; starts a scan when one is due.
    func check(diskFree: UInt64?) {
        guard scansInBackground, !isScanning,
              Growth.shouldScan(now: Date(), free: diskFree, last: latest, launched: launched, conditions: .current()) else { return }
        Task { await scan(.background) }
    }

    func scan(_ level: LowPriority.Level = .waiting) async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }

        let folders = await LowPriority.run(level) { DiskUsage.folders() }
        let snapshot = await DiskUsage.scan(folders, level: level) {
            (try? SystemMetrics.disk(volume: URL(fileURLWithPath: "/")))?.free
        }

        growth = Growth.detect(latest: snapshot, history: history)
        history = UsageHistory.trimmed(history + [snapshot])
        do {
            try UsageHistory.save(history, to: url)
            saveError = nil
        } catch {
            saveError = "Couldn't save size history: \(error.localizedDescription)"
        }
        onScan?(growth)
    }

    /// Biggest folders from the latest scan, with how much each changed since the growth baseline.
    func rows(limit: Int = 20) -> [DiskUsageRow] {
        guard let latest else { return [] }
        let base = Growth.baseline(for: latest, in: history)
        return latest.folders.sorted { $0.value > $1.value }.prefix(limit).map { path, bytes in
            DiskUsageRow(path: path, bytes: bytes,
                         change: base.flatMap { Growth.before(path, in: $0) }.map { Int64(bytes) - Int64($0) },
                         kind: DiskUsage.kind(of: path), hint: DiskUsage.hint(for: path))
        }
    }

    /// When the change column is measured from.
    var baselineDate: Date? { latest.flatMap { Growth.baseline(for: $0, in: history)?.date } }
}
