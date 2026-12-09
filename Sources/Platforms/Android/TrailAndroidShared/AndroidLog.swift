import TrailRuntime

/// The Android adapters' log (emulator and device): the `android.*` categories, one per part.
///
/// What it writes is Trail's own: serials, AVD names, adb and Runner outcomes, error types. The
/// adapter never logs what an app shows.
package enum AndroidLog {
    /// Which devices exist, which tools drive them, and how a Session's device is set up.
    package static let device = TrailLogger(.android, "device")
    /// Building, staging and installing the Runner APK.
    package static let runnerArtifact = TrailLogger(.android, "runner.artifact")
    /// The Runner's process, connection and teardown.
    package static let runner = TrailLogger(.android, "runner")
    package static let stream = TrailLogger(.android, "stream")
    package static let screenshot = TrailLogger(.android, "screenshot")
    package static let display = TrailLogger(.android, "display")
    /// What Trail changed for TalkBack and put back.
    package static let screenReader = TrailLogger(.android, "screen-reader")
    package static let deviceFrame = TrailLogger(.android, "device-frame")
    package static let fold = TrailLogger(.android, "fold")
    package static let input = TrailLogger(.android, "input")
    package static let applications = TrailLogger(.android, "applications")
    package static let logs = TrailLogger(.android, "logs")
    package static let devServer = TrailLogger(.android, "dev-server")
}
