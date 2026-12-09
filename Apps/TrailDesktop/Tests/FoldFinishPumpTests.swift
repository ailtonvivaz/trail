import TrailMedia
import Testing
import TrailMirror
@testable import TrailDesktop

@MainActor
@Suite("Fold finish pump")
struct FoldFinishPumpTests {
    /// A body whose finish change takes a while, as loading Apple's materials does.
    @MainActor
    final class SlowBody {
        var shell: FoldShellColor = .dark
        var applied: [FoldShellColor] = []

        func apply(_ shell: FoldShellColor) async {
            applied.append(shell)
            do {
                try await Task.sleep(for: .milliseconds(shell == .light ? 80 : 5))
            } catch {
                Issue.record("Finish change cancelled: \(error)")
            }
            self.shell = shell
        }
    }

    private func settle(_ body: SlowBody, applies: Int) async throws {
        for _ in 0 ..< 200 where body.applied.count < applies {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(120))
    }

    @Test("Dark → light → dark while light is still being applied ends dark")
    func endsInTheLastFinish() async throws {
        let body = SlowBody()
        let pump = FoldFinishPump()
        pump.request(.light) { await body.apply($0) }
        try await Task.sleep(for: .milliseconds(20))
        #expect(body.applied == [.light])
        pump.request(.dark) { await body.apply($0) }
        try await settle(body, applies: 2)
        #expect(body.applied == [.light, .dark])
        #expect(body.shell == .dark)
    }

    @Test("Requests made before the pump runs collapse to the last")
    func collapsesWaiting() async throws {
        let body = SlowBody()
        let pump = FoldFinishPump()
        pump.request(.light) { await body.apply($0) }
        pump.request(.dark) { await body.apply($0) }
        pump.request(.light) { await body.apply($0) }
        pump.request(.dark) { await body.apply($0) }
        try await settle(body, applies: 1)
        #expect(body.applied == [.dark])
        #expect(body.shell == .dark)
    }
}
