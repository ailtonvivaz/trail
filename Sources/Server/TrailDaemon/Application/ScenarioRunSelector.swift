import TrailRuntime

/// How a request names a Run: by its id, or by the device it runs (or last ran) on.
enum ScenarioRunSelector: Sendable, Hashable {
    case run(String)
    case device(DeviceID)
}
