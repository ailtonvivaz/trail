//! The Android Emulator's network proxy: the global HTTP proxy and the certificate authority.

mod android_network_certificate_authority;
mod android_network_coordinator;
mod android_network_device;
mod android_network_rollback;
mod android_network_tool_provider;
mod debug;

use trail_logging::{Area, Logger};

pub use android_network_certificate_authority::AndroidCertificateFileNameResolver;
pub use android_network_coordinator::{AndroidNetworkCoordinator, AndroidNetworkOwnerIdentity};

static LOG: Logger = Logger::new(Area::Android, "network");

#[cfg(test)]
mod tests;
