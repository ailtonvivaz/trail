use std::sync::Arc;

use crate::LaunchdSimProcessSampler;
use crate::native;
use crate::poster_gallery_reaper::{ExtensionIdentity, GuestProcesses, PosterGalleryReaper};

type Footprint = Arc<dyn Fn(i32) -> u64 + Send + Sync>;
type Identity = Arc<dyn Fn(&str) -> Option<ExtensionIdentity> + Send + Sync>;

/// What Apple's widget extensions hold in a running Simulator, so the offer to clear them can say
/// how much it saves.
///
/// One extension process serves every widget of its app (two Maps widgets are one process), so
/// this is a sum per process, never per widget, and a snapshot: the system starts an extension to
/// refresh its timeline and may stop it after.
#[derive(Clone)]
pub struct AppleWidgetMeter {
    processes: GuestProcesses,
    footprint: Footprint,
    identity: Identity,
}

impl Default for AppleWidgetMeter {
    fn default() -> Self {
        Self::new(
            Arc::new(|udid| LaunchdSimProcessSampler::default().guest_processes(udid)),
            Arc::new(native::physical_footprint),
            Arc::new(PosterGalleryReaper::extension_identity),
        )
    }
}

impl AppleWidgetMeter {
    pub(crate) const EXTENSION_POINT: &'static str = "com.apple.widgetkit-extension";

    pub(crate) fn new(processes: GuestProcesses, footprint: Footprint, identity: Identity) -> Self {
        Self { processes, footprint, identity }
    }

    /// `None` when the device is not running. Blocks.
    pub fn apple_widgets_footprint(&self, udid: &str) -> Option<u64> {
        let running = (self.processes)(udid)?;
        Some(
            running
                .iter()
                .filter(|process| {
                    (self.identity)(&process.executable_path).is_some_and(|identity| {
                        identity.point == Self::EXTENSION_POINT && identity.bundle_id.starts_with("com.apple.")
                    })
                })
                .fold(0u64, |total, process| total.wrapping_add((self.footprint)(process.pid))),
        )
    }
}
