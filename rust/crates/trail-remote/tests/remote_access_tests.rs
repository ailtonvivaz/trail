mod support;

use std::time::SystemTime;

use support::{adding, reason, record, refusal, signing_request};
use trail_base::TrailErrorCode;
use trail_host::DaemonSecureFile;
use trail_remote::testing::TestDeviceKey;
use trail_remote::{
    RemoteClientRecord, RemoteClientStore, RemotePairingCoordinator, RemotePairingKind, RemotePairingSecretKind,
    RemotePairingState,
};

/// Remote pairing.
mod remote_pairing {
    use super::*;

    #[tokio::test]
    async fn the_open_windows_secret_files_a_pending_request_with_a_six_digit_code() {
        let coordinator = RemotePairingCoordinator::new();
        let now = SystemTime::now();
        // A link request waits for the person (a QR one is allowed by the service as it comes in).
        let session = coordinator.start_session(RemotePairingSecretKind::Link, now).unwrap();
        let key = TestDeviceKey::generate();
        let request = coordinator
            .submit(
                &session.session_id,
                &session.secret,
                "iPhone",
                "iPhone18,1",
                &key.signing_request("iPhone"),
                None,
                now,
            )
            .unwrap();

        assert_eq!(request.state, RemotePairingState::Pending);
        assert_eq!(request.kind, RemotePairingKind::Link);
        assert_eq!(request.confirmation_code.chars().count(), 6);
        assert_eq!(
            request.confirmation_code,
            RemotePairingCoordinator::confirmation_code(&session.secret, &key.subject_public_key_info())
        );
        let pending: Vec<String> = coordinator.pending_requests(now).into_iter().map(|request| request.request_id).collect();
        assert_eq!(pending, vec![request.request_id.clone()]);
        // One device per window.
        let second = coordinator.submit(
            &session.session_id,
            &session.secret,
            "Other",
            "x",
            &signing_request(),
            None,
            now,
        );
        assert!(second.is_err());
    }

    #[tokio::test]
    async fn device_names_lose_control_and_format_characters_and_a_name_of_nothing_else_is_refused() {
        assert_eq!(
            RemotePairingCoordinator::printable("Ana\u{1B}[2J\u{202E}'s iPhone\n", 128).as_deref(),
            Some("Ana[2J's iPhone")
        );
        assert_eq!(RemotePairingCoordinator::printable("\u{1B}\u{7}", 128), None);
        assert_eq!(RemotePairingCoordinator::printable(&"a".repeat(65), 64), None);

        let coordinator = RemotePairingCoordinator::new();
        let now = SystemTime::now();
        let session = coordinator.start_session(RemotePairingSecretKind::Qr, now).unwrap();
        let refused = coordinator.submit(&session.session_id, &session.secret, "\u{1B}", "x", &signing_request(), None, now);
        assert!(refused.is_err());
        let request = coordinator
            .submit(
                &session.session_id,
                &session.secret,
                "Ana\u{1B}]0;x\u{7}",
                "iPhone18,1",
                &signing_request(),
                None,
                now,
            )
            .unwrap();
        assert_eq!(request.device_name, "Ana]0;x");
    }

    #[tokio::test]
    async fn five_wrong_secrets_close_the_window() {
        let coordinator = RemotePairingCoordinator::new();
        let now = SystemTime::now();
        let session = coordinator.start_session(RemotePairingSecretKind::Qr, now).unwrap();
        let csr = signing_request();
        for _ in 0..RemotePairingCoordinator::MAXIMUM_FAILED_ATTEMPTS {
            assert!(coordinator.submit(&session.session_id, "wrong", "a", "b", &csr, None, now).is_err());
        }
        assert!(coordinator.submit(&session.session_id, &session.secret, "a", "b", &csr, None, now).is_err());
        assert_eq!(coordinator.active_session(RemotePairingSecretKind::Qr, now), None);
    }

    #[tokio::test]
    async fn an_expired_window_refuses_its_secret() {
        let coordinator = RemotePairingCoordinator::new();
        let start = SystemTime::now();
        let session = coordinator.start_session(RemotePairingSecretKind::Qr, start).unwrap();
        let late = adding(start, RemotePairingCoordinator::SESSION_LIFETIME + 1.0);
        assert!(coordinator.submit(&session.session_id, &session.secret, "a", "b", &signing_request(), None, late).is_err());
    }

    #[tokio::test]
    async fn guessing_is_rate_limited_across_windows() {
        let coordinator = RemotePairingCoordinator::new();
        let now = SystemTime::now();
        let csr = signing_request();
        let mut reasons = Vec::new();
        // Unknown sessions spend no budget.
        for _ in 0..50 {
            let _ = coordinator.submit("pair-unknown", "x", "a", "b", &csr, None, now);
        }
        for _ in 0..=RemotePairingCoordinator::MAXIMUM_ATTEMPTS_PER_MINUTE {
            let session = coordinator.start_session(RemotePairingSecretKind::Qr, now).unwrap();
            if let Err(error) = coordinator.submit(&session.session_id, "wrong", "a", "b", &csr, None, now) {
                reasons.push(reason(&error).unwrap_or_default());
            }
        }
        assert_eq!(reasons.last().map(String::as_str), Some("pairing_rate_limited"));
    }
}

/// Paired remote clients.
mod paired_remote_clients {
    use super::*;

    #[test]
    fn clients_survive_a_restart_and_revoking_forgets_them() {
        let directory = tempfile::tempdir().unwrap();
        let record = record();
        RemoteClientStore::new(directory.path()).add(record.clone()).unwrap();

        let reloaded = RemoteClientStore::new(directory.path());
        assert_eq!(
            reloaded.client(&record.key_fingerprint).unwrap().map(|client| client.client_id),
            Some(record.client_id.clone())
        );
        assert!(reloaded.revoke(&record.client_id).unwrap());
        assert!(RemoteClientStore::new(directory.path()).list().unwrap().is_empty());
    }

    #[test]
    fn a_key_paired_again_replaces_its_older_record_so_revoking_one_id_leaves_nothing() {
        let directory = tempfile::tempdir().unwrap();
        let store = RemoteClientStore::new(directory.path());
        let first = record();
        let second = RemoteClientRecord {
            client_id: "client-again".to_owned(),
            paired_at: SystemTime::now(),
            last_seen_at: None,
            ..first.clone()
        };
        assert!(store.add(first.clone()).unwrap().is_empty());
        assert_eq!(store.add(second).unwrap(), vec![first.client_id.clone()]);
        let listed: Vec<String> = RemoteClientStore::new(directory.path())
            .list()
            .unwrap()
            .into_iter()
            .map(|client| client.client_id)
            .collect();
        assert_eq!(listed, vec!["client-again".to_owned()]);
        assert!(store.revoke("client-again").unwrap());
        assert_eq!(store.client(&first.key_fingerprint).unwrap(), None);
    }

    #[tokio::test]
    async fn a_request_being_allowed_takes_no_second_decision_and_refusing_gives_it_back() {
        let coordinator = RemotePairingCoordinator::new();
        let now = SystemTime::now();
        let session = coordinator.start_session(RemotePairingSecretKind::Qr, now).unwrap();
        let request = coordinator
            .submit(&session.session_id, &session.secret, "iPhone", "iPhone18,1", &signing_request(), None, now)
            .unwrap();
        coordinator.begin_allowing(&request.request_id, now).unwrap();
        assert!(coordinator.begin_allowing(&request.request_id, now).is_err());
        assert!(coordinator.decide(&request.request_id, false, None, None, now).is_err());
        coordinator.abandon_decision(&request.request_id);
        assert_eq!(
            coordinator.decide(&request.request_id, false, None, None, now).unwrap().state,
            RemotePairingState::Refused
        );
    }

    #[tokio::test]
    async fn turning_access_off_ends_the_pairing_window_and_the_waiting_requests() {
        let coordinator = RemotePairingCoordinator::new();
        let now = SystemTime::now();
        let session = coordinator.start_session(RemotePairingSecretKind::Qr, now).unwrap();
        coordinator
            .submit(&session.session_id, &session.secret, "iPhone", "iPhone18,1", &signing_request(), None, now)
            .unwrap();
        coordinator.reset();
        assert_eq!(coordinator.active_session(RemotePairingSecretKind::Qr, now), None);
        assert!(coordinator.pending_requests(now).is_empty());
    }

    #[test]
    fn a_damaged_record_is_ignored_not_fatal() {
        let directory = tempfile::tempdir().unwrap();
        let clients = directory.path().join("clients");
        DaemonSecureFile::prepare_directory(&clients).unwrap();
        DaemonSecureFile::write_atomically(b"{", &clients.join("client-bad.json")).unwrap();
        assert!(RemoteClientStore::new(&clients).list().unwrap().is_empty());
    }

    /// A refusal names why; an unknown request is not found.
    #[tokio::test]
    async fn refusals_carry_their_reason_and_unknown_requests_are_not_found() {
        let coordinator = RemotePairingCoordinator::new();
        let now = SystemTime::now();
        assert_eq!(
            refusal(coordinator.submit("pair-unknown", "x", "a", "b", &signing_request(), None, now)).as_deref(),
            Some("pairing_session_unavailable")
        );
        assert_eq!(coordinator.begin_allowing("req-unknown", now).unwrap_err().code, TrailErrorCode::TargetNotFound);
    }
}
