use std::sync::Arc;

use futures_util::future::BoxFuture;
use trail_base::{Buffering, EventStream, event_stream};

/// One acquired hold on an iPhone's Wi-Fi heartbeat, released once the heartbeat ends or is
/// surrendered.
pub trait IosNetworkHeartbeatHold: Send + Sync {
    fn release(&self);
}

pub type IosHeartbeatReleaseHandler = Arc<dyn Fn(String) -> BoxFuture<'static, ()> + Send + Sync>;

/// Cross-daemon lease for opening a Wi-Fi heartbeat with a physical iOS device.
///
/// Bonjour browsing is passive and every Trail on this Mac can listen at once. Opening a lockdown
/// heartbeat is exclusive: a second daemon opening one causes the iPhone to close the first daemon's
/// socket, so the two daemons knock each other off every ~5 s. Only the daemon that holds this lease
/// opens the heartbeat; every other daemon stays on Bonjour and reports the device as held by another
/// Trail until the holder lets go or is asked to surrender (Take Over).
pub trait IosNetworkHeartbeatLease: Send + Sync {
    /// Acquires the heartbeat lease for `udid`, or `None` when another Trail holds the device
    /// (Session or Wi-Fi heartbeat) or has a standing release request for it.
    fn acquire(&self, udid: &str) -> Option<Arc<dyn IosNetworkHeartbeatHold>>;

    /// Signals whenever another Trail may have taken or released a device, waking deferred
    /// advertisements without polling.
    fn changes(&self) -> EventStream<()>;

    /// Registers a handler invoked when another Trail asks this daemon to surrender a device.
    fn watch_release_requests(&self, release: IosHeartbeatReleaseHandler);
}

/// Lease for a single-daemon or test environment with no other Trail to coordinate with.
#[derive(Debug, Clone, Copy, Default)]
pub struct UnsharedIosNetworkHeartbeatLease;

struct UnsharedHold;

impl IosNetworkHeartbeatHold for UnsharedHold {
    fn release(&self) {}
}

impl IosNetworkHeartbeatLease for UnsharedIosNetworkHeartbeatLease {
    fn acquire(&self, _udid: &str) -> Option<Arc<dyn IosNetworkHeartbeatHold>> {
        Some(Arc::new(UnsharedHold))
    }

    fn changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Unbounded);
        sender.finish();
        stream
    }

    fn watch_release_requests(&self, _release: IosHeartbeatReleaseHandler) {}
}
