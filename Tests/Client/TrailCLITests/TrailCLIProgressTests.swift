import Synchronization
import Testing
@testable import TrailCommandLine

@Suite("CLI progress renderer")
struct TrailCLIProgressTests {
    @Test("Fast operations never flicker")
    func delayedAppearance() async {
        let clock = TestProgressClock(now: 0)
        let output = Mutex<[String]>([])
        let progress = TrailCLIProgress(
            enabled: true,
            now: { clock.now() },
            write: { value in output.withLock { $0.append(value) } },
            automaticUpdates: false
        )

        await progress.start(stage: "Discovering devices")
        clock.set(199_999_999)
        await progress.renderIfDue()
        await progress.finish()

        #expect(output.withLock { $0 }.isEmpty)
    }

    @Test("Visible progress is bounded and restores the terminal")
    func renderingAndRestore() async {
        let clock = TestProgressClock(now: 0)
        let output = Mutex<[String]>([])
        let progress = TrailCLIProgress(
            enabled: true,
            now: { clock.now() },
            write: { value in output.withLock { $0.append(value) } },
            automaticUpdates: false
        )

        await progress.start(stage: "Preparing Runner")
        clock.set(200_000_000)
        await progress.renderIfDue()
        clock.set(250_000_000)
        await progress.renderIfDue()
        clock.set(300_000_000)
        await progress.renderIfDue()
        await progress.finish()

        let writes = output.withLock { $0 }
        #expect(writes.count == 3)
        #expect(writes[0].contains("Preparing Runner"))
        #expect(writes[0].contains("\u{001B}[?25l"))
        #expect(writes[2].contains("\u{001B}[?25h"))
    }

    @Test("JSON, pipes, CI and dumb terminals disable progress", arguments: [
        ProgressCapability(json: true, tty: true, variables: [:]),
        ProgressCapability(json: false, tty: false, variables: [:]),
        ProgressCapability(json: false, tty: true, variables: ["CI": "1"]),
        ProgressCapability(json: false, tty: true, variables: ["TERM": "dumb"]),
    ])
    fileprivate func disabledCapabilities(capability: ProgressCapability) {
        #expect(!TrailCLIProgress.isEnabled(
            json: capability.json,
            variables: capability.variables,
            standardErrorIsTTY: capability.tty
        ))
    }
}

fileprivate struct ProgressCapability: Sendable, CustomTestStringConvertible {
    let json: Bool
    let tty: Bool
    let variables: [String: String]

    var testDescription: String {
        "json=\(json),tty=\(tty),variables=\(variables)"
    }
}

private final class TestProgressClock: Sendable {
    private let value: Mutex<UInt64>

    init(now: UInt64) {
        value = Mutex(now)
    }

    func now() -> UInt64 {
        value.withLock { $0 }
    }

    func set(_ newValue: UInt64) {
        value.withLock { $0 = newValue }
    }
}
