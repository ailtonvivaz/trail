//! The device's screen lock, and the errors a locked or vanished device answers with.

use async_trait::async_trait;
use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::DeviceSessionConnection;

use crate::{PhysicalDeviceDiagnostic, SafeDiagnostic};

string_enum! {
    /// Whether the device's screen lock keeps the Session from its full capability set.
    ///
    /// A locked device still streams its screen, takes screenshots and accepts touch and keyboard
    /// input, so its user (or an agent the user gave the PIN to) can unlock it through Trail. What
    /// needs the unlocked user (perception, accessibility, clipboard, app context) fails with
    /// `device_not_ready` and the `device_locked` reason until then. Trail never unlocks a device.
    pub enum DeviceLockState {
        /// The lock screen is showing: the device waits for its user to unlock it.
        Locked = "locked",
        /// The device was unlocked; what it needs unlocked (the Runner) is still starting.
        Unlocking = "unlocking",
        /// The device is unlocked and the Session has its full capability set.
        Unlocked = "unlocked",
    }
}

/// Platform capability of a Session that can come up while its device is locked.
#[async_trait]
pub trait DeviceLockConnection: DeviceSessionConnection {
    /// The lock state the Session knows now, without a platform round-trip.
    async fn device_lock_state(&self) -> DeviceLockState;
}

/// A lock connection that can tell when the device's lock state may have changed (the screen locked
/// or unlocked, the passcode was entered), so an observer re-reads it on a platform signal instead of
/// on a blind timer.
///
/// Optional: a lock connection without it is observed on the observer's interval alone. A signal
/// carries no value, only "read again"; it may fire for a change the read does not show (the reader
/// drops equal values), and should not miss one it can see. It must not cost a device round trip per
/// signal.
#[async_trait]
pub trait DeviceLockChangeObserving: DeviceLockConnection {
    /// Signals until the stream is dropped, which releases whatever the connection holds for it. It
    /// ends by itself when the platform source or the Session goes away.
    async fn device_lock_changes(&self) -> TrailResult<EventStream<()>>;
}

/// The errors of an operation that needs the device unlocked.
pub trait DeviceLockErrors: Sized {
    /// The `reason` detail of an operation refused because the device is locked.
    const DEVICE_LOCKED_REASON: &'static str = "device_locked";

    /// The operation needs the unlocked device; the lock screen is showing.
    fn device_locked(capability: &str) -> Self;

    /// The device was unlocked and the capability is still starting.
    fn device_unlocking(capability: &str) -> Self;
}

/// The errors of a device that was disconnected, or is otherwise unusable.
pub trait DeviceDisconnection: Sized {
    /// The transport the Session's generation rode on is gone (cable out, Wi‑Fi dropped): the
    /// physical device is no longer connected through it (`device_disconnected`). The next lease
    /// opens a new generation on whatever transport remains.
    fn device_disconnected(device_id: &DeviceId) -> Self;

    /// Whether the error says the device was disconnected (`device_disconnected`, or an
    /// outcome-unknown action marked by `disconnecting`).
    fn is_device_disconnection(&self) -> bool;

    /// This error, failed because the device was disconnected under it. An action whose outcome is
    /// unknown keeps that code and stays non-retryable (it may have reached the device; a blind
    /// retry could run it twice), gaining the `device_disconnected` reason; anything else becomes
    /// `device_disconnected`.
    fn disconnecting(&self, device_id: &DeviceId) -> Self;

    /// Why a physical device whose generation's transport is gone cannot be used now, from the
    /// adapter's diagnostic: disconnected, or still connected but not usable (no longer trusted, OS
    /// unsupported), which reconnecting does not fix.
    fn physical_device_unavailable(
        device_id: &DeviceId,
        diagnostic: Option<&SafeDiagnostic>,
    ) -> Self;
}

impl DeviceLockErrors for TrailError {
    fn device_locked(capability: &str) -> Self {
        TrailError::new(
            TrailErrorCode::DeviceNotReady,
            "The device is locked: its lock screen is showing. Ask the user to unlock it \
             (or for the PIN, and enter it with tap and type input), then retry. \
             Screenshots, the screen stream and input work while the device is locked.",
        )
        .retryable(true)
        .detail("reason", Self::DEVICE_LOCKED_REASON)
        .detail("capability", capability)
    }

    fn device_unlocking(capability: &str) -> Self {
        TrailError::new(
            TrailErrorCode::DeviceNotReady,
            "The device was just unlocked and Trail is still preparing it. Retry in a few seconds.",
        )
        .retryable(true)
        .detail("reason", "device_unlocking")
        .detail("capability", capability)
    }
}

impl DeviceDisconnection for TrailError {
    fn device_disconnected(device_id: &DeviceId) -> Self {
        TrailError::new(
            TrailErrorCode::DeviceNotReady,
            "The device was disconnected. Reconnect it (cable or Wi‑Fi), then retry.",
        )
        .retryable(true)
        .detail(
            "reason",
            PhysicalDeviceDiagnostic::DeviceDisconnected.as_str(),
        )
        .detail("deviceId", device_id.as_str())
    }

    fn is_device_disconnection(&self) -> bool {
        self.details.iter().any(|detail| {
            detail.key == "reason"
                && detail.value == PhysicalDeviceDiagnostic::DeviceDisconnected.as_str()
        })
    }

    fn disconnecting(&self, device_id: &DeviceId) -> Self {
        if self.code != TrailErrorCode::ActionOutcomeUnknown {
            return Self::device_disconnected(device_id);
        }
        let mut error = TrailError::new(
            TrailErrorCode::ActionOutcomeUnknown,
            "The device was disconnected while the action ran; whether it took effect is unknown. Reconnect it and read the screen before repeating the action.",
        );
        error.details = self
            .details
            .iter()
            .filter(|detail| detail.key != "reason" && detail.key != "deviceId")
            .cloned()
            .collect();
        error.causes = self.causes.clone();
        error
            .detail(
                "reason",
                PhysicalDeviceDiagnostic::DeviceDisconnected.as_str(),
            )
            .detail("deviceId", device_id.as_str())
    }

    fn physical_device_unavailable(
        device_id: &DeviceId,
        diagnostic: Option<&SafeDiagnostic>,
    ) -> Self {
        let Some(diagnostic) = diagnostic.filter(|diagnostic| {
            diagnostic.code != PhysicalDeviceDiagnostic::DeviceDisconnected.as_str()
                && diagnostic.code != PhysicalDeviceDiagnostic::LocalNetworkDenied.as_str()
        }) else {
            return Self::device_disconnected(device_id);
        };
        let error = TrailError::new(TrailErrorCode::DeviceNotReady, &diagnostic.message)
            .retryable(true)
            .detail("reason", &diagnostic.code)
            .detail("deviceId", device_id.as_str());
        diagnostic
            .fields
            .iter()
            .fold(error, |error, field| error.detail(&field.key, &field.value))
    }
}
