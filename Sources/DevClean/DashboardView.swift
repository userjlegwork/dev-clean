import AppKit
import DevCleanCore
import SwiftUI

struct DashboardView: View {
    let monitor: SystemMonitor
    let storage: StorageModel
    let automation: Automation

    private enum Tab: String { case overview, devServers, storage, settings }

    @AppStorage("dashboardTab") private var tab = Tab.overview
    @State private var showProcesses = false
    /// Row order while the pointer is over "Top memory".
    @State private var frozenOrder: [AnyHashable]?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            Picker("", selection: $tab) {
                Text("Overview").tag(Tab.overview)
                Text(monitor.staleProjects.isEmpty ? "Servers" : "Servers (\(monitor.staleProjects.count))")
                    .tag(Tab.devServers)
                Text("Storage").tag(Tab.storage)
                Image(systemName: "gearshape").tag(Tab.settings).help("Settings")
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if let error = monitor.lastError {
                Label(error, systemImage: "xmark.octagon").foregroundStyle(.red).font(.callout)
            }

            switch tab {
            case .overview: overview
            case .devServers: DevServersView(monitor: monitor)
            case .storage: StorageView(monitor: monitor, storage: storage)
            case .settings: SettingsView(monitor: monitor, storage: storage, automation: automation)
            }

            Divider()
            footer
        }
        .padding(14)
        .frame(width: 380)
        // SwiftUI grows the menu-bar popover when content gets taller but never shrinks it, so a
        // shorter tab sat in empty space. Measure the content and fit the window to it.
        .background(GeometryReader { proxy in WindowHeightFitter(height: proxy.size.height) })
    }

    @ViewBuilder
    private var overview: some View {
        if !monitor.insights.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(monitor.insights) { insight in
                    InsightRow(monitor: monitor, insight: insight) { action in
                        if let section = action.storageSection {
                            UserDefaults.standard.set(section, forKey: "storageSection")
                            tab = .storage
                        } else {
                            tab = .devServers
                        }
                    }
                }
            }
        }

        if let system = monitor.system {
            gauges(system)
            FreeUpView(monitor: monitor, storage: storage)
        } else {
            ProgressView().frame(maxWidth: .infinity)
        }

        Divider()
        topConsumers
    }

    private var header: some View {
        HStack {
            Text("DevClean").font(.headline)
            Spacer()
            if let system = monitor.system {
                Text("Up \(Format.age(since: system.bootTime))")
                    .font(.caption).foregroundStyle(.secondary)
                    .help("Last restart: \(system.bootTime.formatted(date: .abbreviated, time: .shortened))")
            }
        }
    }

    @ViewBuilder
    private func gauges(_ system: SystemSnapshot) -> some View {
        let memory = system.memory
        MetricGauge(
            title: "Memory",
            value: "\(Format.memory(memory.used)) of \(Format.memory(memory.total))",
            fraction: Double(memory.used) / Double(max(memory.total, 1)),
            detail: "Compressed \(Format.memory(memory.compressed)) · \(memory.freePercent)% free · pressure \(memory.pressure.label)",
            severity: memory.pressure.severity)

        let swap = system.swap
        MetricGauge(
            title: "Swap",
            value: "\(Format.memory(swap.used)) of \(Format.memory(swap.total))",
            fraction: swap.usedFraction,
            detail: "Grows on disk when RAM runs out. Only a restart fully clears it.",
            severity: severity(for: "swap"))

        let disk = system.disk
        MetricGauge(
            title: "Disk",
            value: "\(Format.disk(disk.free)) free of \(Format.disk(disk.total))",
            fraction: disk.usedFraction,
            detail: "Finder counts \(Format.disk(disk.availableForImportantUsage)) available, including purgeable space.",
            severity: severity(for: "disk"))
    }

    private func severity(for id: String) -> Severity {
        monitor.allInsights.first { $0.id == id }?.severity ?? .ok
    }

    private var topConsumers: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Top memory").font(.subheadline.weight(.semibold))
                Spacer()
                Picker("", selection: $showProcesses) {
                    Text("Apps").tag(false)
                    Text("Processes").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)
            }

            VStack(alignment: .leading, spacing: 6) { consumers }
                // Rows stay put while you aim for a ✕; the numbers keep updating.
                .onHover { inside in
                    frozenOrder = !inside ? nil : showProcesses
                        ? monitor.processes.prefix(10).map { AnyHashable($0.id) } : monitor.apps.prefix(10).map { AnyHashable($0.id) }
                }
                // In case the popover closes under the pointer and never reports it leaving.
                .task(id: frozenOrder) {
                    guard frozenOrder != nil, (try? await Task.sleep(for: .seconds(30))) != nil else { return }
                    frozenOrder = nil
                }

            // Wrapping text must ask for its full height, or the popover is sized a line short and the
            // footer ends up against the bottom edge.
            Text("Your processes only. System daemons and WindowServer need admin rights to read.")
                .font(.caption2).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The top 10, or the ones that were on top when the pointer moved in.
    private func top<Item: Identifiable>(_ items: [Item]) -> [Item] {
        guard let frozenOrder else { return Array(items.prefix(10)) }
        let byID = Dictionary(items.map { (AnyHashable($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        return frozenOrder.compactMap { byID[$0] }
    }

    @ViewBuilder
    private var consumers: some View {
        if showProcesses {
            ForEach(top(monitor.processes)) { process in
                ConsumerRow(monitor: monitor, id: "pid:\(process.pid)", pids: [process.pid],
                            name: process.name,
                            detail: process.startTime.map { "pid \(process.pid) · \(Format.age(since: $0))" } ?? "pid \(process.pid)",
                            bytes: process.footprint)
            }
        } else {
            ForEach(top(monitor.apps)) { app in
                ConsumerRow(monitor: monitor, id: "app:\(app.name)", pids: app.pids,
                            name: app.name,
                            detail: [app.contents, app.processCount == 1 ? "1 process" : "\(app.processCount) processes"]
                                .compactMap { $0 }.joined(separator: " · "),
                            bytes: app.footprint, isProtected: app.isProtected)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Refresh") { Task { await monitor.refresh() } }
                Button("Activity Monitor") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
    }
}

private struct MetricGauge: View {
    let title: String
    let value: String
    let fraction: Double
    let detail: String
    let severity: Severity

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                Text(value).font(.subheadline.monospacedDigit())
            }
            ProgressView(value: min(max(fraction, 0), 1))
                .tint(severity == .ok ? .accentColor : severity.color)
            Text(detail).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension InsightAction {
    /// The Storage section to open, or nil if the action isn't about storage.
    var storageSection: String? {
        switch self {
        case .showDisk: "disk"
        case .showCaches: "caches"
        case .showWorktrees: "worktrees"
        case .showServers, .quit: nil
        }
    }
}

private struct InsightRow: View {
    let monitor: SystemMonitor
    let insight: Insight
    let open: (InsightAction) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: insight.severity.symbolName)
                .foregroundStyle(insight.severity.color)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(insight.title).font(.callout.weight(.medium))
                Text(insight.detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let action = insight.action { button(for: action).controlSize(.small).padding(.top, 2) }
            }
            Spacer(minLength: 0)
            Button { monitor.dismiss(insight) } label: { Image(systemName: "xmark").font(.caption2) }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .help("Hide until it gets worse, or for \(insight.severity == .critical ? "6 hours" : "a day")")
                .accessibilityLabel("Dismiss \(insight.title)")
        }
    }

    @ViewBuilder
    private func button(for action: InsightAction) -> some View {
        switch action {
        case .showServers: Button("Review servers") { open(action) }
        case .showDisk: Button("Show disk usage") { open(action) }
        case .showCaches: Button("Review caches") { open(action) }
        case .showWorktrees: Button("Review worktrees") { open(action) }
        case .quit(let app):
            // Same row ID as in "Top memory", so both show the same progress and Force stop.
            StopControl(monitor: monitor, id: "app:\(app.name)", pids: app.pids, name: app.name, isProtected: app.isProtected,
                        startLabel: app.projectRoot == nil ? "Quit \(app.name)" : "Stop \(app.name)")
        }
    }
}

private struct ConsumerRow: View {
    let monitor: SystemMonitor
    let id: String
    let pids: [Int32]
    let name: String
    let detail: String
    let bytes: UInt64
    var isProtected = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 0) {
                Text(name).lineLimit(1).truncationMode(.middle)
                Text(isStubborn ? "Still running, may need to save" : detail)
                    .font(.caption2).foregroundStyle(isStubborn ? .orange : .secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(Format.memory(bytes)).monospacedDigit()
            StopControl(monitor: monitor, id: id, pids: pids, name: name, isProtected: isProtected)
                .frame(minWidth: 18, alignment: .trailing)
        }
        .font(.callout)
    }

    private var isStubborn: Bool { monitor.stubborn[id] != nil }
}

/// ✕, then "Quit?" to confirm, then "Force stop" only if it didn't exit.
private struct StopControl: View {
    let monitor: SystemMonitor
    let id: String
    let pids: [Int32]
    let name: String
    let isProtected: Bool
    /// Shown instead of ✕ where the control stands on its own.
    var startLabel: String?

    var body: some View {
        // Disarm on its own, so a row clicked earlier doesn't stop on a single click later.
        control.task(id: confirm) {
            guard confirm, (try? await Task.sleep(for: .seconds(5))) != nil else { return }
            confirm = false
        }
    }

    @State private var confirm = false

    @ViewBuilder
    private var control: some View {
        let plan = monitor.stopPlan(for: pids)
        if monitor.stoppingRows.contains(id) {
            ProgressView().controlSize(.mini)
        } else if monitor.stubborn[id] != nil {
            Button("Force stop") { Task { await monitor.forceStop(row: id) } }
                .buttonStyle(.borderedProminent).tint(.red).controlSize(.small)
                .help("Kills \(name) now. Unsaved work is lost.")
        } else if isProtected || plan.targets.isEmpty {
            if isProtected || plan.protectedCount > 0 {
                Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary)
                    .help("Runs in a protected folder (see Servers).")
            } else {
                Color.clear.frame(width: 18, height: 1)
            }
        } else if confirm {
            Button(confirmLabel(plan)) {
                confirm = false
                Task { await monitor.stop(row: id, pids: pids) }
            }
            .buttonStyle(.borderedProminent).tint(.red).controlSize(.small)
            .help(stopHelp(plan))
        } else if let startLabel {
            Button(startLabel) { confirm = true }.help(stopHelp(plan))
        } else {
            Button { confirm = true } label: { Image(systemName: "xmark.circle") }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .help(stopHelp(plan))
                .accessibilityLabel("Stop \(name)")
        }
    }

    private func confirmLabel(_ plan: StopPlan) -> String {
        if plan.isApp { return "Quit?" }
        return plan.targets.count == 1 ? "Stop?" : "Stop \(plan.targets.count)?"
    }

    private func stopHelp(_ plan: StopPlan) -> String {
        let action = plan.isApp ? "Quit \(name)" : "Stop \(name)"
        return plan.protectedCount == 0 ? action : "\(action), except \(plan.protectedCount) in protected folders"
    }
}

private extension MemoryPressure {
    var label: String {
        switch self {
        case .normal: "normal"
        case .warning: "elevated"
        case .critical: "critical"
        }
    }

    var severity: Severity {
        switch self {
        case .normal: .ok
        case .warning: .warning
        case .critical: .critical
        }
    }
}

/// Sets its window's content height to `height`, keeping the top edge where it is (the popover hangs
/// from the menu bar; the standalone window keeps its title bar in place).
private struct WindowHeightFitter: NSViewRepresentable {
    let height: CGFloat

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let height = height
        // After this layout pass: resizing the window during it would re-enter SwiftUI's layout.
        DispatchQueue.main.async {
            guard height > 1, let window = view.window,
                  let content = window.contentView, abs(content.frame.height - height) > 1 else { return }
            var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: content.frame.width, height: height)))
            frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
            window.setFrame(frame, display: true)
        }
    }
}
