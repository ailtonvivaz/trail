//! Android physical device presence, over a fake adb server.

mod support;

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use support::{identities, moto};
use tokio::sync::mpsc;
use trail_android::adb::{AdbDeviceEntry, AdbServerError, parse_device_list};
use trail_android_device::{
    AdbDeviceTracking, AndroidDeviceIdentity, AndroidDeviceIdentityReading, AndroidPhysicalDevicePresence,
    AndroidPhysicalPresenceSnapshot, AndroidPresenceBackoff,
};
use trail_base::ContinuousRuntimeClock;
use trail_device::{DeviceTransport, PhysicalDeviceDiagnostic};

type Update = Result<Vec<AdbDeviceEntry>, AdbServerError>;

/// Hands out one controllable stream per subscription, like reconnecting to the adb server.
#[derive(Default)]
struct FakeTracker {
    streams: Mutex<Vec<mpsc::Sender<Update>>>,
}

impl FakeTracker {
    fn subscriptions(&self) -> usize {
        self.streams.lock().unwrap().len()
    }

    async fn subscribed(&self, count: usize) {
        while self.subscriptions() < count {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }

    fn push(&self, update: Update) {
        self.streams.lock().unwrap().last().expect("a subscription").try_send(update).expect("room");
    }

    fn send(&self, text: &str) {
        self.push(Ok(parse_device_list(text)));
    }

    fn drop_server(&self) {
        self.push(Err(AdbServerError::Closed { service: "host:track-devices-l".to_owned() }));
    }
}

impl AdbDeviceTracking for FakeTracker {
    fn track_devices(&self) -> mpsc::Receiver<Update> {
        let (sender, receiver) = mpsc::channel(16);
        self.streams.lock().unwrap().push(sender);
        receiver
    }
}

/// Fails the first `failures` reads of any transport, and every read of one it does not know.
#[derive(Default)]
struct FakeIdentities {
    by_serial: std::collections::HashMap<String, AndroidDeviceIdentity>,
    reads: Mutex<Vec<String>>,
    failures: usize,
    attempts: AtomicUsize,
}

impl FakeIdentities {
    fn knowing(serials: &[&str]) -> Self {
        let pairs: Vec<_> = serials.iter().map(|serial| (*serial, moto())).collect();
        Self { by_serial: identities(&pairs), ..Self::default() }
    }
}

#[async_trait]
impl AndroidDeviceIdentityReading for FakeIdentities {
    async fn read(&self, adb_serial: &str) -> Result<AndroidDeviceIdentity, AdbServerError> {
        self.reads.lock().unwrap().push(adb_serial.to_owned());
        let attempt = self.attempts.fetch_add(1, Ordering::SeqCst);
        match self.by_serial.get(adb_serial) {
            Some(identity) if attempt >= self.failures => Ok(identity.clone()),
            _ => Err(AdbServerError::Failed {
                service: format!("host:transport:{adb_serial}"),
                reason: "device offline".to_owned(),
            }),
        }
    }
}

const FAST: AndroidPresenceBackoff =
    AndroidPresenceBackoff { initial_nanoseconds: 10_000_000, maximum_nanoseconds: 40_000_000 };

async fn started(identities: FakeIdentities) -> (Arc<FakeTracker>, Arc<FakeIdentities>, AndroidPhysicalDevicePresence) {
    let tracker = Arc::new(FakeTracker::default());
    let identities = Arc::new(identities);
    let presence = AndroidPhysicalDevicePresence::new(
        Arc::clone(&tracker) as Arc<dyn AdbDeviceTracking>,
        Arc::clone(&identities) as Arc<dyn AndroidDeviceIdentityReading>,
        FAST,
        FAST,
        ContinuousRuntimeClock::shared(),
    );
    presence.start();
    tracker.subscribed(1).await;
    (tracker, identities, presence)
}

async fn wait_for(
    presence: &AndroidPhysicalDevicePresence,
    condition: impl Fn(&AndroidPhysicalPresenceSnapshot) -> bool,
) -> AndroidPhysicalPresenceSnapshot {
    let mut updates = presence.updates();
    let found = tokio::time::timeout(Duration::from_secs(20), async {
        while let Some(snapshot) = updates.next().await {
            if condition(&snapshot) {
                return Some(snapshot);
            }
        }
        None
    });
    found.await.expect("in time").expect("a snapshot")
}

fn identified(snapshot: &AndroidPhysicalPresenceSnapshot) -> bool {
    snapshot.devices.first().is_some_and(|device| device.identity.is_some())
}

#[tokio::test]
async fn a_trusted_phone_appears_identified_and_unplug_and_replug_keep_its_identity() {
    let (tracker, identities, presence) = started(FakeIdentities::knowing(&["TESTSERIAL01"])).await;
    tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44");
    let ready = wait_for(&presence, identified).await;
    assert!(ready.server_reachable);
    assert_eq!(ready.devices[0].device_id.as_str(), "android-device:TESTSERIAL01");

    tracker.send("");
    let gone = wait_for(&presence, |snapshot| snapshot.devices.is_empty()).await;
    assert!(gone.generation > ready.generation);

    tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:54");
    let back = wait_for(&presence, identified).await;
    assert_eq!(back.devices[0].routes[0].transport_id.as_deref(), Some("54"));
    // A new transport id is a new transport: its identity is read again.
    assert_eq!(*identities.reads.lock().unwrap(), ["TESTSERIAL01", "TESTSERIAL01"]);
    presence.stop();
}

#[tokio::test]
async fn a_phone_whose_identity_reads_keep_failing_is_read_again_until_it_answers() {
    let (tracker, identities, presence) =
        started(FakeIdentities { failures: 8, ..FakeIdentities::knowing(&["TESTSERIAL01"]) }).await;
    // With the USB debugging prompt still on screen the transport lists as `device`, but reads
    // fail; the user accepting the prompt changes nothing `track-devices` pushes.
    tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44");
    let ready = wait_for(&presence, identified).await;
    assert_eq!(ready.devices[0].device_id.as_str(), "android-device:TESTSERIAL01");
    assert!(identities.attempts.load(Ordering::SeqCst) > 8);
    presence.stop();
}

#[tokio::test]
async fn an_unauthorized_phone_is_present_and_untrusted_without_trying_to_read_it() {
    let (tracker, identities, presence) = started(FakeIdentities::default()).await;
    tracker.send("TESTSERIAL01 unauthorized usb:1 transport_id:44");
    let snapshot = wait_for(&presence, |snapshot| !snapshot.devices.is_empty()).await;
    assert_eq!(
        snapshot.devices[0].diagnostic().map(|diagnostic| diagnostic.code),
        Some(PhysicalDeviceDiagnostic::DeviceUntrusted.as_str().to_owned())
    );
    assert!(identities.reads.lock().unwrap().is_empty());
    presence.stop();
}

#[tokio::test]
async fn losing_the_adb_server_empties_the_inventory_and_resubscribes() {
    let (tracker, _, presence) = started(FakeIdentities::knowing(&["TESTSERIAL01"])).await;
    tracker.send("TESTSERIAL01 device usb:1 transport_id:44");
    wait_for(&presence, identified).await;

    tracker.drop_server();
    let down = wait_for(&presence, |snapshot| !snapshot.server_reachable).await;
    assert!(down.devices.is_empty());
    tracker.subscribed(2).await;
    tracker.send("TESTSERIAL01 device usb:1 transport_id:44");
    let up = wait_for(&presence, |snapshot| snapshot.server_reachable && !snapshot.devices.is_empty()).await;
    assert_eq!(up.devices[0].serial_number, "TESTSERIAL01");
    presence.stop();
}

#[tokio::test]
async fn usb_and_wifi_of_one_phone_are_one_device_and_unplugging_usb_leaves_it_on_wifi() {
    let (tracker, _, presence) = started(FakeIdentities::knowing(&["TESTSERIAL01", "192.0.2.116:43007"])).await;
    tracker.send("TESTSERIAL01 device usb:1 transport_id:55\n192.0.2.116:43007 device transport_id:56");
    let both = wait_for(&presence, |snapshot| {
        snapshot.devices.len() == 1 && snapshot.devices[0].routes.len() == 2 && snapshot.pending_identification == 0
    })
    .await;
    assert_eq!(both.devices[0].active_route().map(|route| route.transport), Some(DeviceTransport::Usb));

    tracker.send("192.0.2.116:43007 device transport_id:56");
    let wifi = wait_for(&presence, |snapshot| {
        snapshot.devices.first().is_some_and(|device| device.routes.len() == 1)
    })
    .await;
    assert_eq!(wifi.devices[0].device_id.as_str(), "android-device:TESTSERIAL01");
    assert_eq!(wifi.devices[0].active_route().map(|route| route.transport), Some(DeviceTransport::Network));
    presence.stop();
}
