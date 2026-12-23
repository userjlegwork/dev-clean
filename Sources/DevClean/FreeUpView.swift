import DevCleanCore
import SwiftUI

/// "Free up to 14 GB", then the list of what goes and a confirm. Hidden when there's little to gain.
struct FreeUpView: View {
    let monitor: SystemMonitor
    let storage: StorageModel

    /// What was listed when the button was clicked, so confirming removes that and nothing newer.
    @State private var armed: FreeUpPlan?

    var body: some View {
        content
            .font(.caption)
            .task(id: armed) {
                guard armed != nil, (try? await Task.sleep(for: .seconds(60))) != nil else { return }
                armed = nil
            }
    }

    @ViewBuilder
    private var content: some View {
        let plan = storage.freeUpPlan
        if storage.isFreeingUp {
            progress("Freeing up space…")
        } else if storage.isChecking {
            progress("Checking what can be freed…")
        } else if let armed {
            confirmation(armed)
        } else if !storage.hasChecked {
            Button("Check what can be freed") {
                Task { await storage.check(.waiting, protectedPaths: monitor.protectedPaths, staleAfter: monitor.rules.staleAfter) }
            }
            .controlSize(.small)
        } else if plan.isWorthwhile {
            HStack {
                Button("Free up to \(Format.disk(plan.total))…") {
                    // Something may have started using a cache since the last check.
                    storage.refreshPlans()
                    armed = storage.freeUpPlan
                }
                .controlSize(.small)
                Text("\(plan.caches.count) cache\(plan.caches.count == 1 ? "" : "s")"
                     + (plan.worktrees.isEmpty ? "" : ", \(plan.worktrees.count) idle worktree\(plan.worktrees.count == 1 ? "" : "s")"))
                    .foregroundStyle(.secondary)
            }
        } else if let result = storage.freeUpResult {
            Text(result).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text(text).foregroundStyle(.secondary)
        }
    }

    private func confirmation(_ plan: FreeUpPlan) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(plan.lines.prefix(8), id: \.self) { Text($0).lineLimit(1).truncationMode(.middle) }
            if plan.lines.count > 8 { Text("and \(plan.lines.count - 8) more") }
            Text("Caches rebuild when needed. Worktrees are clean, pushed and unused for 7 days.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Free up to \(Format.disk(plan.total))") {
                    armed = nil
                    Task {
                        await storage.freeUp(plan, protectedPaths: monitor.protectedPaths) { [monitor] in monitor.liveDiskFree() }
                        await monitor.refresh()
                    }
                }
                .buttonStyle(.borderedProminent).tint(.red)
                .disabled(plan.caches.isEmpty && plan.worktrees.isEmpty)
                Button("Cancel") { armed = nil }
            }
            .controlSize(.small)
        }
    }
}
