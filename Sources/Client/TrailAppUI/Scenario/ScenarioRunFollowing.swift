import SwiftUI
import TrailClient
import TrailMirror

extension TrailScenarioRun {
    /// The step it is on, counted from one.
    public var position: Int {
        let current = steps.firstIndex { $0.verdict == "running" } ?? steps.firstIndex { $0.verdict == "pending" } ?? steps.count - 1
        return min(current + 1, max(steps.count, 1))
    }
}

extension TrailScenarioRun.Starter {
    /// Who started the Run, as presence names a client.
    public var author: TrailClientAuthor {
        TrailClientAuthor(kind: clientKind, instanceID: "", name: clientName)
    }

    public var displayName: String { author.displayName }

    public var isAgent: Bool { clientKind == .cli || clientKind == .mcp }
}

/// Whether a list keeps the current step in view. The person's scroll wins; it comes back by itself a
/// little after they stop, as a song's lyrics do.
public struct ListFollowing: Equatable {
    public var isPaused: Bool
    /// The person's scroll ended: counts towards coming back.
    public var isIdle: Bool

    public init(isPaused: Bool = false, isIdle: Bool = true) {
        self.isPaused = isPaused
        self.isIdle = isIdle
    }

    static let returnDelay: Duration = .seconds(3)
}

/// Keeps `current` in view while the Scenario runs (`ListFollowing`).
public struct FollowsCurrentStep: ViewModifier {
    let current: Int?
    let isRunning: Bool
    @Binding var following: ListFollowing
    let show: (Int) -> Void

    public init(current: Int?, isRunning: Bool, following: Binding<ListFollowing>, show: @escaping (Int) -> Void) {
        self.current = current
        self.isRunning = isRunning
        _following = following
        self.show = show
    }

    public func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, phase in
                guard isRunning else { return }
                switch phase {
                case .tracking, .interacting: following = ListFollowing(isPaused: true, isIdle: false)
                case .idle: following.isIdle = true
                default: break
                }
            }
            .onChange(of: isRunning) { _, running in if running { following = ListFollowing() } }
            .onChange(of: current, initial: true) { _, step in
                guard !following.isPaused, let step else { return }
                withAnimation(.smooth(duration: 0.35)) { show(step) }
            }
            .task(id: following) {
                guard following.isPaused, following.isIdle else { return }
                do {
                    try await Task.sleep(for: ListFollowing.returnDelay)
                } catch {
                    return
                }
                following = ListFollowing()
            }
            .onChange(of: following.isPaused) { _, paused in
                guard !paused, let current else { return }
                withAnimation(.smooth(duration: 0.35)) { show(current) }
            }
    }
}

/// The step's number, then how it went.
public struct ScenarioStepMark: View {
    let index: Int
    let verdict: String

    public init(index: Int, verdict: String) {
        self.index = index
        self.verdict = verdict
    }

    public var body: some View {
        switch verdict {
        case "running":
            ProgressView().controlSize(.small)
        case "passed":
            Image(symbol: "trail.success-fill").foregroundStyle(.green)
                .accessibilityLabel(Text("scenario.step.passed"))
        case "failed":
            Image(symbol: "trail.error-fill").foregroundStyle(.red)
                .accessibilityLabel(Text("scenario.step.failed"))
        case "skipped":
            Image(systemName: "minus.circle").foregroundStyle(.secondary)
                .accessibilityLabel(Text("scenario.step.skipped"))
        default:
            Text(index + 1, format: .number).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}
