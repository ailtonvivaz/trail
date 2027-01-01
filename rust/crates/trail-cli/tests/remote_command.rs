//! `trail remote`.

use crate::support;

use std::sync::Mutex;

use async_trait::async_trait;
use support::{Harness, locked, run};
use time::{Duration, OffsetDateTime};
use trail_cli::environment::{DaemonEnvironment, RemoteAccessAction};
use trail_client::TrailClientResult;
use trail_client_models::{
    Timestamp, TrailRemoteAccessStatus, TrailRemoteClient, TrailRemoteDirectPairing, TrailRemoteNearbyPairingState,
    TrailRemotePairingKind, TrailRemotePairingRequest, TrailRemotePairingSecretKind, TrailRemotePairingSession,
};

#[derive(Default)]
struct Fake {
    harness: Harness,
    actions: Mutex<Vec<RemoteAccessAction>>,
    /// The name of the device waiting to pair, when not the usual one.
    waiting_name: Option<String>,
    verified: bool,
    link: bool,
    unexpected_qr: bool,
}

fn fake() -> Fake {
    Fake { harness: Harness::new(), ..Fake::default() }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn status(pairing: bool, waiting_name: &str) -> TrailRemoteAccessStatus {
    let now = OffsetDateTime::now_utc();
    let at = |offset: i64| Timestamp(now + Duration::seconds(offset));
    TrailRemoteAccessStatus {
        enabled: true,
        listening: true,
        local_network_denied: false,
        port: 7411,
        addresses: vec!["192.0.2.20".to_owned()],
        daemon_id: "d1".to_owned(),
        fingerprint: "abcd".repeat(16),
        pairing_session: pairing.then(|| TrailRemotePairingSession {
            session_id: "s1".to_owned(),
            expires_at: at(120),
            kind: TrailRemotePairingSecretKind::Link,
            pairing_url: "trail://pair?v=1&s=s1&k=secret".to_owned(),
        }),
        pending_requests: vec![TrailRemotePairingRequest {
            request_id: "r1".to_owned(),
            device_name: waiting_name.to_owned(),
            device_model: "iPhone17,1".to_owned(),
            confirmation_code: "123456".to_owned(),
            requested_at: at(0),
            kind: TrailRemotePairingKind::Nearby,
            origin: Some("192.0.2.30".to_owned()),
            shown: false,
            code_verified: Some(false),
        }],
        clients: vec![TrailRemoteClient {
            client_id: "c1".to_owned(),
            device_name: "iPad".to_owned(),
            device_model: "iPad16,3".to_owned(),
            paired_at: at(0),
            last_seen_at: None,
            certificate_expires_at: None,
        }],
        recent_direct_pairings: vec![TrailRemoteDirectPairing {
            request_id: "r2".to_owned(),
            client_id: "c2".to_owned(),
            device_name: "Grace's iPad".to_owned(),
            device_model: "iPad16,3".to_owned(),
            origin: Some("192.0.2.31".to_owned()),
            paired_at: at(0),
        }],
        nearby_pairing: TrailRemoteNearbyPairingState {
            accepting: false,
            approver_present: true,
            paused_until: Some(at(60)),
        },
    }
}

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn remote_access(&self, action: RemoteAccessAction) -> TrailClientResult<TrailRemoteAccessStatus> {
        let pairing = action == RemoteAccessAction::Pair;
        locked(&self.actions).push(action);
        let mut status = status(pairing || self.unexpected_qr, self.waiting_name.as_deref().unwrap_or("Ada's iPhone"));
        if self.unexpected_qr {
            status.pairing_session.as_mut().unwrap().kind = TrailRemotePairingSecretKind::Qr;
        }
        let request = &mut status.pending_requests[0];
        if self.link {
            request.kind = TrailRemotePairingKind::Link;
            request.code_verified = None;
        } else if self.verified {
            request.shown = true;
            request.code_verified = Some(true);
        }
        Ok(status)
    }
}

#[tokio::test]
async fn each_subcommand_runs_its_remote_access_action() {
    let cases: [(&[&str], RemoteAccessAction); 9] = [
        (&["remote"], RemoteAccessAction::Status),
        (&["remote", "status"], RemoteAccessAction::Status),
        (&["remote", "enable"], RemoteAccessAction::Enable),
        (&["remote", "disable"], RemoteAccessAction::Disable),
        (&["remote", "pair"], RemoteAccessAction::Pair),
        (&["remote", "resume"], RemoteAccessAction::ResumeNearby),
        (
            &["remote", "allow", "r1", "--code", "123456"],
            RemoteAccessAction::Allow { request_id: "r1".to_owned(), code: Some("123456".to_owned()) },
        ),
        (&["remote", "refuse", "r1"], RemoteAccessAction::Refuse { request_id: "r1".to_owned() }),
        (&["remote", "revoke", "c1"], RemoteAccessAction::Revoke { client_id: "c1".to_owned() }),
    ];
    for (arguments, action) in cases {
        let fake = fake();
        assert_eq!(run(&fake, arguments).await, 0, "{arguments:?}: {}", fake.harness.errors());
        assert_eq!(*locked(&fake.actions), [action], "{arguments:?}");
    }
}

#[tokio::test]
async fn status_lists_addresses_the_grouped_fingerprint_waiting_devices_and_paired_devices() {
    let fake = fake();
    assert_eq!(run(&fake, &["remote", "status"]).await, 0, "{}", fake.harness.errors());
    let output = fake.harness.output();
    for expected in [
        "Remote access: on, port 7411",
        "Addresses: 192.0.2.20",
        "Fingerprint: abcd abcd",
        "r1  Ada's iPhone (iPhone17,1)  nearby, from 192.0.2.30  review in Trail Desktop",
        "c1  iPad (iPad16,3)",
    ] {
        assert!(output.contains(expected), "{expected}: {output}");
    }
    assert!(!output.contains("trail://"), "status never prints the one-time secret: {output}");
    assert!(!output.contains("123456"));
    assert!(!output.contains("--code"));
}

#[tokio::test]
async fn a_verified_request_still_needs_desktop_approval_and_never_prints_the_code() {
    let fake = Fake { verified: true, ..fake() };
    assert_eq!(run(&fake, &["remote", "status"]).await, 0);
    let output = fake.harness.output();
    assert!(output.contains("code verified, awaiting approval in Trail Desktop"));
    assert!(!output.contains("123456"));
    assert!(!output.contains("--code"));
}

#[tokio::test]
async fn link_requests_keep_the_comparison_code_and_allow_instructions() {
    let fake = Fake { link: true, ..fake() };
    assert_eq!(run(&fake, &["remote", "status"]).await, 0);
    let output = fake.harness.output();
    assert!(output.contains("link, from 192.0.2.30  code 123456"));
    assert!(output.contains("trail remote allow <request> --code <code>"));
}

#[tokio::test]
async fn a_qr_secret_is_kept_out_of_command_output() {
    for command in ["status", "pair"] {
        let fake = Fake { unexpected_qr: true, ..fake() };
        assert_eq!(run(&fake, &["remote", command, "--json"]).await, 0);
        assert_eq!(fake.harness.json()["data"].get("pairingSession"), None);
    }
}

#[tokio::test]
async fn pair_opens_a_link_window_with_the_qr_the_link_and_the_secret_warning() {
    let fake = fake();
    assert_eq!(run(&fake, &["remote", "pair"]).await, 0, "{}", fake.harness.errors());
    let output = fake.harness.output();
    for expected in ["▀", "Pairing link: trail://pair?v=1&s=s1&k=secret", "holds a secret", "--code"] {
        assert!(output.contains(expected), "{expected}: {output}");
    }
}

#[tokio::test]
async fn allow_refuses_without_a_six_digit_code_before_reaching_the_daemon() {
    for arguments in [
        &["remote", "allow", "r1"][..],
        &["remote", "allow", "r1", "--code", "12a456"],
        &["remote", "allow", "r1", "--code", "123"],
    ] {
        let fake = fake();
        assert_ne!(run(&fake, arguments).await, 0, "{arguments:?}");
        assert_eq!(*locked(&fake.actions), Vec::<RemoteAccessAction>::new(), "{arguments:?}");
    }
}

#[tokio::test]
async fn status_shows_each_requests_kind_and_origin_qr_pairings_and_the_nearby_state() {
    let fake = fake();
    assert_eq!(run(&fake, &["remote", "status"]).await, 0, "{}", fake.harness.errors());
    let output = fake.harness.output();
    for expected in [
        "r1  Ada's iPhone (iPhone17,1)  nearby, from 192.0.2.30  review in Trail Desktop",
        "c2  Grace's iPad (iPad16,3), from 192.0.2.31",
        "Nearby pairing: paused for",
        "trail remote resume",
    ] {
        assert!(output.contains(expected), "{expected}: {output}");
    }
    assert!(!output.contains("trail://"), "{output}");
}

#[tokio::test]
async fn text_output_drops_the_control_characters_a_device_could_put_in_its_name() {
    let fake = Fake { waiting_name: Some("Ada\u{1B}[31m\u{202E}".to_owned()), ..fake() };
    assert_eq!(run(&fake, &["remote", "status"]).await, 0, "{}", fake.harness.errors());
    let output = fake.harness.output();
    assert!(output.contains("r1  Ada[31m (iPhone17,1)"), "{output}");
}

#[tokio::test]
async fn json_carries_the_whole_state() {
    let fake = fake();
    assert_eq!(run(&fake, &["remote", "status", "--json"]).await, 0, "{}", fake.harness.errors());
    let envelope = fake.harness.json();
    assert_eq!(envelope["data"]["enabled"], true);
    assert_eq!(envelope["data"]["port"], 7411);
    assert_eq!(envelope["data"]["clients"].as_array().unwrap().len(), 1);
    let nearby = &envelope["data"]["pendingRequests"][0];
    assert_eq!(nearby["shown"], false);
    assert_eq!(nearby["codeVerified"], false);
    assert_eq!(nearby.get("confirmationCode"), None);
}
