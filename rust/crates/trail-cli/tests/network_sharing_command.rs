//! `trail network-sharing`.

#[macro_use]
mod support;

use std::sync::Mutex;

use async_trait::async_trait;
use support::{Harness, locked, run};
use time::OffsetDateTime;
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    Timestamp, TrailNetworkSharingChange, TrailNetworkSharingDevice, TrailNetworkSharingDeviceKind,
    TrailNetworkSharingInvitation, TrailNetworkSharingStatus,
};

#[derive(Default)]
struct Fake {
    harness: Harness,
    changes: Mutex<Vec<TrailNetworkSharingChange>>,
}

fn fake() -> Fake {
    Fake { harness: Harness::new(), ..Fake::default() }
}

fn device(id: &str, name: Option<&str>, kind: TrailNetworkSharingDeviceKind) -> TrailNetworkSharingDevice {
    TrailNetworkSharingDevice {
        id: id.to_owned(),
        name: name.map(str::to_owned),
        kind,
        ip_address: None,
        added_at: Timestamp::from_unix_seconds(1_800_000_000).unwrap(),
        last_used_at: None,
        in_use: false,
        address_changed: false,
    }
}

fn status() -> TrailNetworkSharingStatus {
    let date = Timestamp::from_unix_seconds(1_800_000_000).unwrap();
    let mut first = device("share-1", Some("Ada\u{1B}[31m"), TrailNetworkSharingDeviceKind::Iphone);
    first.ip_address = Some("192.0.2.20".to_owned());
    first.last_used_at = Some(date);
    first.in_use = true;
    let mut second = device("share-2", None, TrailNetworkSharingDeviceKind::Android);
    second.last_used_at = Some(date);
    let third = device("share-3", None, TrailNetworkSharingDeviceKind::Ipad);
    let mut fourth = device("share-4", None, TrailNetworkSharingDeviceKind::Iphone);
    fourth.last_used_at = Some(date);
    fourth.address_changed = true;
    TrailNetworkSharingStatus {
        enabled: true,
        listening: true,
        issue: None,
        port: 7412,
        addresses: vec!["192.0.2.1".to_owned()],
        domains: vec!["example.com".to_owned()],
        devices: vec![first, second, third, fourth],
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn network_sharing(&self) -> TrailClientResult<TrailNetworkSharingStatus> {
        Ok(status())
    }

    async fn change_network_sharing(
        &self,
        change: TrailNetworkSharingChange,
    ) -> TrailClientResult<TrailNetworkSharingStatus> {
        locked(&self.changes).push(change);
        Ok(status())
    }

    async fn start_network_sharing_invitation(&self) -> TrailClientResult<TrailNetworkSharingInvitation> {
        Ok(TrailNetworkSharingInvitation {
            url: "http://192.0.2.1:7412/add/token".to_owned(),
            expires_at: Timestamp(OffsetDateTime::now_utc() + time::Duration::seconds(90)),
        })
    }
}

#[tokio::test]
async fn each_subcommand_makes_its_change() {
    let cases: [(&[&str], Option<TrailNetworkSharingChange>); 7] = [
        (&[], None),
        (&["status"], None),
        (&["enable"], Some(TrailNetworkSharingChange::Enabled(true))),
        (&["disable"], Some(TrailNetworkSharingChange::Enabled(false))),
        (&["add-domain", "example.com"], Some(TrailNetworkSharingChange::AddDomain("example.com".to_owned()))),
        (&["remove-domain", "example.com"], Some(TrailNetworkSharingChange::RemoveDomain("example.com".to_owned()))),
        (&["remove-device", "share-1"], Some(TrailNetworkSharingChange::RemoveDevice { id: "share-1".to_owned() })),
    ];
    for (rest, change) in cases {
        let fake = fake();
        let mut arguments = vec!["network-sharing"];
        arguments.extend_from_slice(rest);
        assert_eq!(run(&fake, &arguments).await, 0, "{rest:?}: {}", fake.harness.errors());
        assert_eq!(*locked(&fake.changes), change.into_iter().collect::<Vec<_>>(), "{rest:?}");
        let output = fake.harness.output();
        assert!(output.contains("Network sharing: on, at 192.0.2.1 port 7412"), "{rest:?}: {output}");
    }
}

#[tokio::test]
async fn status_lists_the_domains_and_each_device_with_its_use_without_control_characters() {
    let fake = fake();
    assert_eq!(run(&fake, &["network-sharing", "status"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(
        fake.harness.output().replace(trail_base::THIS_HOST, "this Mac"),
        "Network sharing: on, at 192.0.2.1 port 7412\n\
         Domains: example.com\n\
         Devices:\n  \
         share-1  Ada[31m, 192.0.2.20, in use\n  \
         share-2  Android device, last used 2027-01-15T08:00:00Z\n  \
         share-3  iPad, its Wi-Fi settings do not use this Mac yet\n  \
         share-4  iPhone, set up with an address this Mac no longer has, add it again\n"
    );
}

#[tokio::test]
async fn adding_a_device_shows_the_qr_code_and_the_one_time_link() {
    let fake = fake();
    assert_eq!(run(&fake, &["network-sharing", "add-device"]).await, 0, "{}", fake.harness.errors());
    let output = fake.harness.output();
    assert!(output.contains('▀'), "{output}");
    assert!(output.contains("Link: http://192.0.2.1:7412/add/token"), "{output}");
}
