import TrailLogging

enum DesktopLog {
    static let runtime = TrailLogger(.desktop, "runtime")
    static let stream = TrailLogger(.desktop, "stream")
    static let application = TrailLogger(.desktop, "application")
    static let tools = TrailLogger(.desktop, "tools")
    static let window = TrailLogger(.desktop, "window")
}
