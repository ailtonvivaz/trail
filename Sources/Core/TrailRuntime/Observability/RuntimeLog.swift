@_exported import TrailLogging

/// Diagnostic channel of the Runtime: the `runtime.*` categories.
///
/// `TrailRuntime` must not import a platform logger (R1 import boundary), so every line goes
/// through `TrailLogger` and lands wherever the process installed its destinations.
enum RuntimeLog {
    static let session = logger(category: "session")

    static func logger(category: StaticString) -> TrailLogger {
        TrailLogger(.runtime, category)
    }

    static func debug(category: StaticString, _ message: @autoclosure () -> TrailLogMessage) {
        logger(category: category).debug(message())
    }

    static func notice(category: StaticString, _ message: @autoclosure () -> TrailLogMessage) {
        logger(category: category).notice(message())
    }
}

/// In a release log an error of Trail's is its code: the message and the details can repeat what
/// the app under test showed or what the user typed.
extension TrailError: TrailLogCodedError {
    public var trailLogCode: TrailLogValue { .public(code) }
}

/// A device id is its namespace, which is Trail's, and the platform's identifier: a simulator's
/// UDID is random and written out; the name a user gave an Android virtual device is hashed.
extension DeviceID: TrailLogSafe {
    public var trailLogText: String {
        TrailLog.revealsPrivateValues ? rawValue : TrailLogID.render(rawValue)
    }
}
