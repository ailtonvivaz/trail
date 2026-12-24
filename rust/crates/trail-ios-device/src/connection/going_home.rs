//! iOS drops a request to open an application that reaches it while it is still going Home: the
//! Home Screen stays in front, and the request says it worked. Measured on an iPhone 15 Pro with
//! iOS 27.3: one sent within 0.2 s of the button is lost, one sent from 0.4 s on is not.

use std::sync::Mutex;
use std::time::Duration;

use trail_base::{RuntimeClock, monotonic_deadline};

use super::locked;

const GOING_HOME: Duration = Duration::from_millis(500);

/// The last time Trail pressed Home, on the Session's clock.
#[derive(Default)]
pub(super) struct IosDeviceHomePress(Mutex<Option<u64>>);

impl IosDeviceHomePress {
    pub fn record(&self, clock: &dyn RuntimeClock) {
        *locked(&self.0) = Some(clock.now());
    }

    /// Waits until the device takes a request to open an application.
    pub async fn settle(&self, clock: &dyn RuntimeClock) {
        let pressed_at = *locked(&self.0);
        if let Some(pressed_at) = pressed_at {
            clock.sleep_until(monotonic_deadline(GOING_HOME, pressed_at)).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use trail_base::testing::FakeRuntimeClock;

    use super::*;

    const MILLISECOND: u64 = 1_000_000;

    #[tokio::test]
    async fn an_application_opens_once_the_device_went_home_and_at_once_when_home_was_not_pressed() {
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let home = Arc::new(IosDeviceHomePress::default());
        home.settle(clock.as_ref()).await;

        home.record(clock.as_ref());
        clock.advance_to(100 * MILLISECOND);
        let opening = tokio::spawn({
            let (home, clock) = (home.clone(), clock.clone());
            async move { home.settle(clock.as_ref()).await }
        });
        clock.advance_to_sleep_until(500 * MILLISECOND).await;
        opening.await.unwrap();

        home.settle(clock.as_ref()).await;
    }
}
