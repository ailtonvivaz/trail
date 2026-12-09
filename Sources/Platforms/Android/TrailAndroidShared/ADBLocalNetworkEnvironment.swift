import Synchronization
import TrailRuntime

/// The environment every child of Trail gets so an adb it starts (a `start-server`, or any `adb` command that
/// finds no server) does not browse mDNS, which makes macOS ask the user for Local Network on Trail's behalf.
/// mDNS is on only after the user's Wi-Fi gesture (`LocalNetworkIntent`); nothing bound means off, so a process
/// that never bound it (the CLI, tests) is safe by default. A server another program started is not affected.
public enum ADBLocalNetworkEnvironment {
    private static let intent = Mutex<LocalNetworkIntent?>(nil)

    /// The daemon binds its intent once at startup.
    public static func bind(_ localNetwork: LocalNetworkIntent) {
        intent.withLock { $0 = localNetwork }
    }

    public static var isMDNSAllowed: Bool {
        intent.withLock { $0?.isGranted ?? false }
    }

    /// `ADB_MDNS=0` turns adb's mDNS off; `ADB_MDNS_OPENSCREEN=0` keeps the other backend off too.
    /// Empty once the user opted in, so the person's own environment decides then.
    public static var overrides: [String: String] {
        isMDNSAllowed ? [:] : ["ADB_MDNS": "0", "ADB_MDNS_OPENSCREEN": "0"]
    }
}
