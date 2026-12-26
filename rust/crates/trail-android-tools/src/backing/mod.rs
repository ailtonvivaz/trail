//! What the tools of an emulator and of a phone share: the adb and Runner substrate, and the
//! provider built over it.

mod android_observability_support;
mod android_tools_backing;

pub(crate) use android_observability_support::LOG as OBSERVABILITY_LOG;
pub use android_tools_backing::{
    AndroidRunnerToolsReadiness, AndroidToolsBacking, AndroidToolsPlatform, AndroidToolsPolicy,
};
