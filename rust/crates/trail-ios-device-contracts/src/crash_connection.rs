//! The Session connection of a physical iPhone as the crash watcher sees it.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{Buffering, EventStream, TrailResult, event_stream};

use crate::{IosDeviceExpectedExits, IosDeviceProcessStartSignal, IosDeviceServiceFailure, IosDeviceServices};

/// The changes of something that never signals.
pub fn no_changes() -> EventStream<()> {
    let (sender, stream) = event_stream(Buffering::Unbounded);
    sender.finish();
    stream
}

/// The typed device tools (process list, `SystemCrashLogs` files), the exits Trail asked for and the
/// signals to read again. The watcher keeps the services, not the connection. The default signals
/// are ended: the watcher then reads processes only on its own events.
#[async_trait]
pub trait IosDeviceCrashConnection: Send + Sync {
    fn device_services(&self) -> Result<Arc<dyn IosDeviceServices>, IosDeviceServiceFailure>;

    fn expected_exits(&self) -> Arc<IosDeviceExpectedExits>;

    /// Fires when Trail launched, activated or opened a URL (with the launched pid when there is
    /// one): the watcher watches that pid at once, or re-reads the process list when there is none.
    fn process_starts(&self) -> Arc<IosDeviceProcessStartSignal> {
        Arc::new(IosDeviceProcessStartSignal::new())
    }

    /// Signals when the foreground reading sees the set of application processes change (an app a
    /// tap opened).
    fn application_process_changes(&self) -> EventStream<()> {
        no_changes()
    }

    /// Signals when the Session's selected application changes (the app under test gets a monitor at
    /// once).
    fn selected_application_changes(&self) -> EventStream<()> {
        no_changes()
    }

    /// The Session's selected application (the app under test), read locally; `None` when there is
    /// none or it is unbound.
    async fn selected_application_id(&self) -> Option<String> {
        None
    }

    /// Signals on every lock or unlock of the device (the watcher re-reads processes on it).
    async fn device_lock_changes(&self) -> TrailResult<EventStream<()>> {
        Ok(no_changes())
    }

    /// Signals when an app is installed, updated, or removed (the watcher reloads apps and re-reads
    /// processes).
    async fn application_inventory_changes(&self) -> TrailResult<EventStream<()>> {
        Ok(no_changes())
    }
}
