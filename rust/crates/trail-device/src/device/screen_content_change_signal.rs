//! Optional signals a Session connection offers so observers re-read on a platform event.

use async_trait::async_trait;
use trail_base::{EventStream, TrailResult};
use trail_runtime::DeviceSessionConnection;

macro_rules! change_signal {
    ($(#[$meta:meta])* $name:ident, $method:ident) => {
        $(#[$meta])*
        #[async_trait]
        pub trait $name: DeviceSessionConnection {
            /// Signals until the stream is dropped; it ends with the source.
            async fn $method(&self) -> TrailResult<EventStream<()>>;
        }
    };
}

change_signal!(
    /// A Session connection that can tell when what is on screen may have changed, so an observer of
    /// the screen trees (Perception, accessibility) re-reads on a platform signal instead of on a
    /// blind timer.
    ///
    /// Optional: a connection without it is observed on the observer's interval alone. A signal
    /// carries no value, only "read again"; it may fire for a change the read does not show (the
    /// reader drops equal values), and should not miss one it can see. It must not cost a device
    /// round trip per signal. It ends by itself when the platform source or the Session goes away (a
    /// reboot, a lock that replaces the Runner) and fails `capability_unavailable` where the platform
    /// has no such signal.
    ScreenContentChangeObserving,
    screen_content_changes
);
change_signal!(
    /// A Session connection that can tell when the screen's geometry may have changed: the device
    /// turned (by Trail, a CLI, the Emulator's or Device Hub's controls, the guest itself), a panel
    /// of a foldable lit up, or the display was resized. A signal carries no value, only "read the
    /// geometry again", and may fire for a change that leaves the geometry as it was (the reader
    /// drops equal values). Fails `capability_unavailable` where the platform has no such signal.
    ScreenGeometryChangeObserving,
    screen_geometry_changes
);
change_signal!(
    /// A Session connection that can tell when an application's runtime permission was granted or
    /// revoked, wherever it came from (the permission dialog, Settings, a shell). A signal carries no
    /// value, only "read again".
    RuntimePermissionChangeObserving,
    runtime_permission_changes
);
change_signal!(
    /// A Session connection that can tell when the device's language, region, time zone or time
    /// changed, wherever it came from (its Settings app, a shell). A signal carries no value, only
    /// "read again".
    RegionalSettingsChangeObserving,
    regional_settings_changes
);
change_signal!(
    /// A Session connection that can tell when the device's accessibility, display or screen reader
    /// settings changed, wherever it came from (its Settings app, a shell). A signal carries no
    /// value, only "read again", and may fire for a setting the readers do not show.
    SystemSettingsChangeObserving,
    system_settings_changes
);
change_signal!(
    /// A Session connection that can tell when the device's own location fix moved, wherever it came
    /// from (the platform's location UI, a shell, a route). A signal carries no value, only "read
    /// again".
    DeviceLocationChangeObserving,
    device_location_changes
);
change_signal!(
    /// A Session connection that can tell when its screen reader said something (an utterance, an
    /// announcement, a focus move): read the speech journal again. A signal carries no value. Opened
    /// through `observe_connection_signal`, so a failure never retires the Session.
    DeviceScreenReaderSpeechChangeObserving,
    screen_reader_speech_changes
);
change_signal!(
    /// A Session connection that can tell when an application was installed, updated or removed on
    /// the device, wherever it came from. A signal carries no value, only "read again".
    ApplicationInventoryChangeObserving,
    application_inventory_changes
);
