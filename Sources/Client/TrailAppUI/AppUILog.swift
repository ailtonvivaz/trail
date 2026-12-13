import TrailLogging

/// Loggers of the client UI both apps share.
enum AppUILog {
    static let canvas = TrailLogger(.app, "canvas")
    static let state = TrailLogger(.app, "state")
    static let frame = TrailLogger(.app, "frame")
    static let files = TrailLogger(.app, "files")
    static let presence = TrailLogger(.app, "presence")
}
