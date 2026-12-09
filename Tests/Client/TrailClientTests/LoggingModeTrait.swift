import Testing
import TrailLogging

/// Runs a suite or a test as a release process (`releaseLogging`) or a development process
/// (`developmentLogging`) logs, through the task-local override: tests running side by side never
/// see each other's mode.
struct LoggingModeTrait: SuiteTrait, TestTrait, TestScoping {
    let reveals: Bool

    var isRecursive: Bool { true }

    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        try await TrailLog.$revealsOverride.withValue(reveals) { try await function() }
    }
}

extension Trait where Self == LoggingModeTrait {
    static var releaseLogging: Self { LoggingModeTrait(reveals: false) }
    static var developmentLogging: Self { LoggingModeTrait(reveals: true) }
}
