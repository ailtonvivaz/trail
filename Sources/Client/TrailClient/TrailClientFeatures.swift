/// Feature switches for what the user-facing surfaces (CLI, MCP, Desktop) expose.
public enum TrailClientFeatures {
    /// Pairing a physical Android over Wi-Fi WITHOUT a cable (QR code or pairing code):
    /// `trail devices pair|pairing`, the MCP `connect_device` operation `pair` and `get_pairing`/`cancel_pairing` and the Desktop's
    /// "Pair Android device over Wi-Fi…" sheet and `trail://pairing` link.
    ///
    /// Off for now. The implementation, the daemon/client/core
    /// endpoints and their tests stay; only the user-facing entry points are gated by this switch.
    /// "Use over Wi-Fi" (`trail devices wifi`), `connect` and `disconnect` are NOT pairing and stay.
    public static let androidWirelessPairing = false
}
