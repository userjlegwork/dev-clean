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
                    InsightRow(insight: insight)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            switch insight.id {
                            case "stale-servers": tab = .devServers
                            case "disk": tab = .storage
                            case "growth":
                                UserDefaults.standard.set("disk", forKey: "storageSection")
                                tab = .storage
                            default: break
                            }
                        }
                }
            }
        }

        if let system = monitor.system {
            gauges(system)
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
        monitor.insights.first { $0.id == id }?.severity ?? .ok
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

            if showProcesses {
                ForEach(monitor.processes.prefix(10)) { process in
                    ConsumerRow(monitor: monitor, id: "pid:\(process.pid)", pids: [process.pid],
                                name: process.name,
                                detail: process.startTime.map { "pid \(process.pid) · \(Format.age(since: $0))" } ?? "pid \(process.pid)",
                                bytes: process.footprint)
                }
            } else {
                ForEach(monitor.apps.prefix(10)) { app in
                    ConsumerRow(monitor: monitor, id: "app:\(app.name)", pids: app.pids,
                                name: app.name,
                                detail: app.processCount == 1 ? "1 process" : "\(app.processCount) processes",
                                bytes: app.footprint)
                }
            }

            // Wrapping text must ask for its full height, or the popover is sized a line short and the
            // footer ends up against the bottom edge.
            Text("Your processes only. System daemons and WindowServer need admin rights to read.")
                .font(.caption2).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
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

private struct InsightRow: View {
    let insight: Insight

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: insight.severity.symbolName)
                .foregroundStyle(insight.severity.color)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(insight.title).font(.callout.weight(.medium))
                Text(insight.detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
            stopControl.frame(minWidth: 18, alignment: .trailing)
        }
        .font(.callout)
        // Disarm on its own, so a row clicked earlier doesn't stop on a single click later.
        .task(id: confirm) {
            guard confirm, (try? await Task.sleep(for: .seconds(5))) != nil else { return }
            confirm = false
        }
    }

    @State private var confirm = false
    private var isStubborn: Bool { monitor.stubborn[id] != nil }

    /// ✕, then "Quit?" to confirm, then "Force stop" only if it didn't exit.
    @ViewBuilder
    private var stopControl: some View {
        let plan = monitor.stopPlan(for: pids)
        if monitor.stoppingRows.contains(id) {
            ProgressView().controlSize(.mini)
        } else if isStubborn {
            Button("Force stop") { Task { await monitor.forceStop(row: id) } }
                .buttonStyle(.borderedProminent).tint(.red).controlSize(.small)
                .help("Kills \(name) now. Unsaved work is lost.")
        } else if plan.targets.isEmpty {
            if plan.protectedCount > 0 {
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
