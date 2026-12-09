import SwiftUI

/// Where a section that applies on request is: waiting for Apply, in flight, done, or failed.
/// Shared by the sections that never apply on pick (Language & Region, Toolsets).
enum PendingChangePhase: Equatable {
    case idle
    /// In flight; the label says the step ("Applying…", "Restarting Home Screen…").
    case applying(LocalizedStringResource)
    case applied
    case failed
}

/// Section title with small borderless Discard/Apply (Apply tinted) while something waits; then
/// the step, Applied, or the failure with a retry.
struct PendingChangeSectionHeader: View {
    let title: LocalizedStringResource
    let phase: PendingChangePhase
    let hasPending: Bool
    let discard: () -> Void
    let apply: () -> Void
    /// What applying does, shown as the Apply button's help.
    var applyHelp: LocalizedStringResource?

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
            Spacer()
            trailing
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .animation(.default, value: phase)
    }

    @ViewBuilder
    private var trailing: some View {
        switch phase {
        case .applying(let step):
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(step)
            }
        case .applied:
            Label("info.regional.applied", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Label("info.regional.failed", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Button("info.regional.retry", action: apply)
                .foregroundStyle(.tint)
        case .idle:
            if hasPending {
                Button("info.regional.discard", action: discard)
                    .foregroundStyle(.secondary)
                Button("info.regional.apply", action: apply)
                    .foregroundStyle(.tint)
                    .help(applyHelp.map { Text($0) } ?? Text(verbatim: ""))
            }
        }
    }
}

/// Label with the blue "not applied yet" dot (like Mail's unread dot). The dot sits beside the
/// title without taking layout space: the row never changes size.
struct PendingChangeRowLabel: View {
    let title: LocalizedStringResource
    let pending: Bool

    var body: some View {
        Text(title)
            .overlay(alignment: .trailing) {
                Image(systemName: "circle.fill")
                    .font(.system(size: 6))
                    .foregroundStyle(.tint)
                    .offset(x: 11)
                    .opacity(pending ? 1 : 0)
                    .accessibilityHidden(!pending)
                    .accessibilityLabel(Text("info.regional.not_applied"))
            }
    }
}
