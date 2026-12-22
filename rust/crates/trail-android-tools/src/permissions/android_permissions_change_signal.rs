use std::time::Duration;

use async_trait::async_trait;
use trail_base::{Buffering, EventStream, OwnedTask, TrailResult, event_stream};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{PermissionContract, PermissionsChangeObserving, ToolSessionContext};

use crate::backing::{AndroidToolsBacking, AndroidToolsPlatform};

static LOG: Logger = Logger::new(Area::Android, "environment");

#[async_trait]
impl<P: AndroidToolsPlatform> PermissionsChangeObserving for AndroidToolsBacking<P> {
    /// One read is one `adb shell dumpsys package`. The Runner's permission listener signals every
    /// grant and revoke (a `pm grant` from a shell included), so this is only a net.
    fn permissions_safety_interval(&self) -> Duration {
        Duration::from_secs(30)
    }

    /// Android has no host file to watch: a person changes a permission in the app's own dialog
    /// (a system surface over the app) or in Settings, and both move the foreground. The signal is
    /// the Session's application context changing what is in front, borrowed from the Session's
    /// own observer (no second observer, no device round trip per signal). The caller keeps the
    /// lease behind `context` while it consumes the stream; the stream ends with the Session.
    async fn permission_changes(&self, bundle_id: &str, context: &ToolSessionContext) -> TrailResult<EventStream<()>> {
        PermissionContract::validate(bundle_id)?;
        self.validate(context)?;
        let mut snapshots = context.access.observe_application_context()?;
        let device_id = context.device_id().clone();
        // Every grant and revoke, from the Runner's PackageManager listener; optional (a Runner
        // that cannot listen leaves the foreground signal and the safety interval).
        let granted = match context.access.observe_runtime_permission_changes().await {
            Ok(granted) => Some(granted),
            Err(error) => {
                LOG.debug(
                    "Runtime permission listener unavailable; foreground signal and safety interval only.",
                    &[("deviceId", LogValue::id(device_id.as_str())), ("cause", LogValue::error(&error))],
                );
                None
            }
        };
        let (sender, changes) = event_stream(Buffering::Newest(1));
        let relayed = sender.clone();
        let listener = OwnedTask::spawn(async move {
            let Some(mut granted) = granted else { return };
            while granted.next().await.is_some() {
                relayed.send(());
            }
        });
        let relayed = sender.clone();
        let application = bundle_id.to_owned();
        let relay = OwnedTask::spawn(async move {
            let mut previous = None;
            while let Some(snapshot) = snapshots.next().await {
                // What is in front of the device, as far as a permission change goes.
                let foreground = Some((snapshot.surface, snapshot.visible_application_ids));
                if previous.is_some() && previous != foreground {
                    relayed.send(());
                }
                previous = foreground;
            }
            LOG.debug(
                "Application context stream ended; permission change signal stops.",
                &[("deviceId", LogValue::id(device_id.as_str())), ("bundleId", LogValue::hash(&application))],
            );
            relayed.finish();
        });
        // Both tasks live as long as the stream has a consumer.
        sender.on_termination(move |_| drop((relay, listener)));
        Ok(changes)
    }
}
