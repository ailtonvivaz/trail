/// Whether the person confirmed the operation in flight (CLI `--confirm`, MCP `confirm: true`, the Desktop dialog
/// answered). A surface sets it around the call with `$isConfirmed.withValue(true)`; the REST client then sends
/// `Trail-Confirm: true` on that request, and the daemon turns it back into `SessionCallConfirmation`.
public enum TrailCallConfirmation {
    @TaskLocal public static var isConfirmed = false

    /// The request header that carries the confirmation. Declared as a common parameter in the OpenAPI document.
    static let headerName = "Trail-Confirm"
}
