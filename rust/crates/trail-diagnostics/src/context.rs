//! What a diagnostics provider is told about the Session it reads for.

use trail_base::DeviceId;

/// The identity of one Session generation. Whatever a provider receives to reach the device
/// implements this, so results and errors can be bound to the Session that produced them.
pub trait DiagnosticsContext: Send + Sync {
    fn device_id(&self) -> &DeviceId;
    fn session_id(&self) -> &str;
    fn generation(&self) -> u64;
    /// Changes when the device boots again, so state of a retired runtime is never shared.
    fn boot_identity(&self) -> String;
}
