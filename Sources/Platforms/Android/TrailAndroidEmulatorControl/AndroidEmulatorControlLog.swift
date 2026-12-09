import TrailRuntime

/// The emulator's control channel (gRPC): `android.emulator-control`.
enum AndroidEmulatorControlLog {
    static let connection = TrailLogger(.android, "emulator-control")
}
