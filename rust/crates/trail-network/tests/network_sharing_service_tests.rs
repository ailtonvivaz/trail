#[path = "support/network_sharing.rs"]
mod support;

use std::time::Duration;

use support::{Fixture, Get, MAC, OTHER, PHONE};
use trail_network::{
    NetworkSharingIssue, NetworkSharingRequest, NetworkSharingService, NetworkSharingSettings, NetworkSharingStore,
};

const ANDROID_AGENT: &str = "Mozilla/5.0 (Linux; Android 15)";

#[tokio::test]
async fn turning_on_needs_a_domain_and_removing_the_last_one_turns_it_off() {
    let fixture = Fixture::new(Duration::ZERO);
    let refused = fixture.service.set_enabled(true).await.unwrap_err();
    assert_eq!(refused.detail_value("reason"), Some("no_domains"));

    fixture.service.add_domain("https://example.com/").unwrap();
    let on = fixture.service.set_enabled(true).await.unwrap();
    assert!(on.enabled && on.listening() && on.issue.is_none());

    let off = fixture.service.remove_domain("example.com").await.unwrap();
    assert!(!off.enabled && off.domains.is_empty());
    assert!(off.addresses.is_empty());
}

#[tokio::test]
async fn an_invitation_adds_one_device_which_may_open_it_again() {
    let fixture = Fixture::sharing().await;
    let path = fixture.invitation_path();

    let setup = fixture.location(&path, PHONE, support::IPHONE_AGENT, None).await;
    assert!(setup.starts_with("/setup/"));
    assert_eq!(fixture.location(&path, PHONE, support::IPHONE_AGENT, None).await, setup);
    assert!(fixture.text(&path, OTHER).await.contains("Scan the code"));
    assert_eq!(fixture.service.snapshot().unwrap().devices.len(), 1);
}

#[tokio::test]
async fn a_device_that_reads_another_code_keeps_its_entry_and_address_set_up_or_not() {
    for is_set_up in [false, true] {
        let fixture = Fixture::sharing().await;
        let code = fixture.add_phone(PHONE).await;
        if is_set_up {
            fixture.text(&format!("/{code}"), PHONE).await;
        }
        assert_eq!(fixture.add_phone(PHONE).await, code);
        // Its browser says which device it is after its IP changed.
        assert_eq!(fixture.add_device(OTHER, support::IPHONE_AGENT, Some(&code)).await, code);
        assert_eq!(fixture.service.snapshot().unwrap().devices.len(), 1);
        assert_eq!(fixture.connect("example.com", PHONE).await.is_some(), is_set_up);
        assert_eq!(fixture.connect("example.com", OTHER).await, None);
    }
}

#[tokio::test]
async fn another_device_an_old_ip_and_a_removed_device_each_get_an_entry_of_their_own() {
    let fixture = Fixture::sharing().await;
    let code = fixture.add_phone(PHONE).await;
    fixture.text(&format!("/{code}"), PHONE).await;
    assert_ne!(fixture.add_phone(OTHER).await, code);
    assert_ne!(fixture.add_device(PHONE, ANDROID_AGENT, None).await, code);
    fixture.clock.advance(NetworkSharingService::RECOGNITION_LIFETIME + Duration::from_secs(1));
    assert_ne!(fixture.add_phone(PHONE).await, code);

    let devices = fixture.service.snapshot().unwrap().devices;
    let id = devices.into_iter().find(|entry| entry.device.code == code).unwrap().device.id;
    fixture.service.remove_device(&id).unwrap();
    assert_ne!(fixture.add_device(PHONE, support::IPHONE_AGENT, Some(&code)).await, code);
}

#[tokio::test]
async fn the_page_learns_through_the_proxy_that_the_wi_fi_settings_have_the_address() {
    let fixture = Fixture::sharing().await;
    let code = fixture.add_phone(PHONE).await;
    let check = format!("http://{}/{code}", NetworkSharingRequest::CHECK_HOST);
    assert!(fixture.text(&check, PHONE).await.contains("403"));
    assert!(fixture.text(&format!("/{code}"), PHONE).await.contains(NetworkSharingRequest::CHECK_HOST));
    assert!(fixture.text(&check, PHONE).await.contains("200 OK"));
    assert!(fixture.text(&check, OTHER).await.contains("403"));

    // Reading a code again asks anew: the person may have turned the Wi-Fi proxy off.
    fixture.add_phone(PHONE).await;
    let status = fixture.text(&format!("/setup/{code}/status"), PHONE).await;
    assert!(status.contains(r#"{"ready":false}"#));
}

#[tokio::test]
async fn an_android_device_is_called_by_its_model() {
    let fixture = Fixture::sharing().await;
    let code = fixture.add_device(PHONE, "Mozilla/5.0 (Linux; Android 10; K)", None).await;
    assert_eq!(fixture.first_device().device.name, None);
    let path = format!("/{code}");
    let system = "Dalvik/2.1.0 (Linux; U; Android 15; Pixel 9 Build/AP4A.250105.002)";
    fixture.get(Get { user_agent: system, ..Get::new(&path, PHONE) }).await;
    assert_eq!(fixture.first_device().device.name.as_deref(), Some("Pixel 9"));
}

#[tokio::test]
async fn a_replaced_invitation_works_until_it_expires_and_closing_the_sheet_ends_them_all() {
    let fixture = Fixture::sharing().await;
    let first = fixture.invitation_path();
    fixture.clock.advance(Duration::from_secs(60));
    let second = fixture.invitation_path();
    let location = fixture.location(&first, PHONE, support::IPHONE_AGENT, None).await;
    assert!(location.starts_with("/setup/"));

    fixture.clock.advance(Duration::from_secs(91));
    assert!(fixture.text(&second, OTHER).await.contains("Scan the code"));

    let third = fixture.invitation_path();
    fixture.service.end_invitations();
    assert!(fixture.text(&third, OTHER).await.contains("Scan the code"));
}

#[tokio::test]
async fn the_proxy_relays_only_for_the_ip_that_fetched_its_file_and_only_to_the_domains() {
    let fixture = Fixture::sharing().await;
    fixture.service.add_domain("*.example.com").unwrap();
    let code = fixture.add_phone(PHONE).await;
    assert_eq!(fixture.connect("api.example.com", PHONE).await, None);

    let file = fixture.text(&format!("/{code}"), PHONE).await;
    assert!(file.contains(r#"var domains = ["example.com", "*.example.com"];"#));
    assert!(file.contains(&format!(r#"return "PROXY {MAC}:{}";"#, NetworkSharingService::DEFAULT_PORT)));
    assert!(!file.contains("; DIRECT"));

    let id = fixture.first_device().device.id;
    assert_eq!(fixture.connect("api.example.com", PHONE).await, Some(id));
    assert_eq!(fixture.connect("other.test", PHONE).await, None);
    assert_eq!(fixture.connect("api.example.com", OTHER).await, None);
}

#[tokio::test]
async fn a_device_whose_ip_changed_is_known_at_its_next_file_and_the_old_ip_is_not() {
    let fixture = Fixture::sharing().await;
    let code = fixture.add_phone(PHONE).await;
    fixture.text(&format!("/{code}"), PHONE).await;
    fixture.text(&format!("/{code}"), OTHER).await;
    assert_eq!(fixture.connect("example.com", PHONE).await, None);
    assert!(fixture.connect("example.com", OTHER).await.is_some());
}

#[tokio::test]
async fn a_browser_that_opens_the_device_address_gets_the_steps() {
    let fixture = Fixture::sharing().await;
    let code = fixture.add_phone(PHONE).await;
    let location = fixture.location(&format!("/{code}"), PHONE, support::IPHONE_AGENT, None).await;
    assert_eq!(location, format!("/setup/{code}"));
    let status = format!("/setup/{code}/status");
    assert!(fixture.text(&status, PHONE).await.contains(r#"{"ready":false}"#));
    fixture.text(&format!("/{code}"), PHONE).await;
    assert!(fixture.text(&status, PHONE).await.contains(r#"{"ready":true}"#));
}

#[tokio::test]
async fn the_setup_page_is_in_the_device_language_and_has_its_steps() {
    for (language, title) in [
        ("pt-BR,pt;q=0.9", "Use a rede do"),
        ("zh-Hans-CN,zh;q=0.9", "使用Mac的网络"),
        ("fr-FR,en;q=0.8", "Use the Mac"),
        ("", "Use the Mac"),
    ] {
        let fixture = Fixture::sharing().await;
        let code = fixture.add_device(PHONE, ANDROID_AGENT, None).await;
        let path = format!("/setup/{code}");
        let page = fixture.get(Get { language, ..Get::new(&path, PHONE) }).await;
        assert!(page.contains(title), "{language}");
        assert!(page.contains(&format!("http://{MAC}:{}/{code}", NetworkSharingService::DEFAULT_PORT)));
        assert!(!page.contains("ⓘ"));
    }
}

#[tokio::test]
async fn only_android_is_offered_this_mac_name_in_its_address() {
    for (user_agent, is_offered) in
        [(ANDROID_AGENT, true), ("Mozilla/5.0 (iPhone)", false), ("Mozilla/5.0 (Macintosh)", false)]
    {
        let fixture = Fixture::sharing().await;
        let code = fixture.add_device(PHONE, user_agent, None).await;
        let path = format!("/setup/{code}");
        let page = fixture.get(Get { browser: true, user_agent, ..Get::new(&path, PHONE) }).await;
        assert_eq!(page.contains("ada-mac.local"), is_offered, "{user_agent}");
    }
}

#[tokio::test]
async fn removing_a_device_refuses_it_and_closes_its_connections_only() {
    let fixture = Fixture::sharing().await;
    let first = fixture.add_phone(PHONE).await;
    let second = fixture.add_phone(OTHER).await;
    fixture.text(&format!("/{first}"), PHONE).await;
    fixture.text(&format!("/{second}"), OTHER).await;
    let id = fixture.connect("example.com", PHONE).await.unwrap();
    let kept = fixture.connect("example.com", OTHER).await.unwrap();
    fixture.listener.watch(&id, "example.com");
    fixture.listener.watch(&kept, "example.com");

    let left = fixture.service.remove_device(&id).unwrap();
    assert_eq!(left.devices.iter().map(|entry| entry.device.id.clone()).collect::<Vec<_>>(), vec![kept.clone()]);
    assert_eq!(fixture.connect("example.com", PHONE).await, None);
    assert_eq!(fixture.connect("example.com", OTHER).await, Some(kept.clone()));
    assert!(fixture.listener.closed(&id, "example.com"));
    assert!(!fixture.listener.closed(&kept, "example.com"));
}

#[tokio::test]
async fn sharing_left_on_comes_back_at_boot() {
    let fixture = Fixture::sharing().await;
    let code = fixture.add_phone(PHONE).await;
    fixture.text(&format!("/{code}"), PHONE).await;

    let again = fixture.rebooted();
    again.service.restore().await;
    let snapshot = again.service.snapshot().unwrap();
    assert!(snapshot.enabled && snapshot.listening());
    assert!(again.connect("example.com", PHONE).await.is_some());
}

#[tokio::test]
async fn a_port_in_use_moves_to_the_next_one_when_turned_on_and_never_at_boot() {
    let fixture = Fixture::new(Duration::ZERO);
    fixture.service.add_domain("example.com").unwrap();
    fixture.listener.take(NetworkSharingService::DEFAULT_PORT);
    let on = fixture.service.set_enabled(true).await.unwrap();
    assert_eq!(on.port, NetworkSharingService::DEFAULT_PORT + 1);

    let again = fixture.rebooted();
    again.listener.take(on.port);
    again.service.restore().await;
    let snapshot = again.service.snapshot().unwrap();
    assert!(snapshot.enabled && snapshot.port == on.port);
    assert_eq!(snapshot.issue, Some(NetworkSharingIssue::PortUnavailable));
}

#[tokio::test]
async fn turning_on_without_being_able_to_save_it_leaves_no_port_open() {
    let fixture = Fixture::new(Duration::ZERO);
    fixture.service.add_domain("example.com").unwrap();
    // A file where the folder was: nothing can be saved there.
    std::fs::remove_dir_all(&fixture.directory).unwrap();
    std::fs::write(&fixture.directory, b"").unwrap();

    assert!(fixture.service.set_enabled(true).await.is_err());
    let snapshot = fixture.service.snapshot().unwrap();
    assert!(!snapshot.enabled && snapshot.addresses.is_empty());
}

#[tokio::test]
async fn a_saved_port_that_does_not_exist_becomes_the_default_one() {
    let fixture = Fixture::new(Duration::ZERO);
    let settings =
        NetworkSharingSettings { enabled: true, port: 0, domains: vec!["example.com".to_owned()], devices: Vec::new() };
    NetworkSharingStore::new(fixture.directory.clone()).save(&settings).unwrap();
    let file = fixture.directory.join("settings.json");
    let saved = std::fs::read_to_string(&file).unwrap().replace(r#""port":0"#, r#""port":70000"#);
    std::fs::write(&file, saved).unwrap();

    fixture.service.restore().await;
    let snapshot = fixture.service.snapshot().unwrap();
    assert!(snapshot.listening());
    assert_eq!(snapshot.port, NetworkSharingService::DEFAULT_PORT);
}

#[tokio::test]
async fn a_device_set_up_with_an_address_this_mac_no_longer_has_says_so() {
    let fixture = Fixture::sharing().await;
    fixture.add_phone(PHONE).await;
    assert!(!fixture.first_device().address_changed);
    fixture.listener.move_to(&["192.0.2.2"]);
    assert!(fixture.first_device().address_changed);
    fixture.listener.move_to(&[]);
    assert_eq!(fixture.service.snapshot().unwrap().issue, Some(NetworkSharingIssue::NoLocalNetwork));
}

#[tokio::test]
async fn a_device_set_up_with_this_mac_name_keeps_working_when_the_address_changes() {
    let fixture = Fixture::sharing().await;
    let code = fixture.add_phone(PHONE).await;
    let path = format!("/{code}");
    let file = fixture.get(Get { mac: "Ada-Mac.local", ..Get::new(&path, PHONE) }).await;
    let by_name = format!(r#"return "PROXY ada-mac.local:{}";"#, NetworkSharingService::DEFAULT_PORT);
    assert!(file.contains(&by_name));
    fixture.listener.move_to(&["192.0.2.2"]);
    assert!(!fixture.first_device().address_changed);
    // Only this Mac's own name goes into the file, never whatever the request says.
    let other = fixture.get(Get { mac: "evil.test", ..Get::new(&path, PHONE) }).await;
    assert!(other.contains(&format!("PROXY {MAC}:")));
}

#[tokio::test]
async fn a_device_is_in_use_only_while_it_has_a_relay_open_and_each_change_is_announced() {
    let fixture = Fixture::sharing().await;
    let code = fixture.add_phone(PHONE).await;
    fixture.text(&format!("/{code}"), PHONE).await;
    assert!(!fixture.first_device().in_use);
    let id = fixture.connect("example.com", PHONE).await.unwrap();

    let mut changes = fixture.service.changes();
    assert!(fixture.service.relay_opened(&id, "example.com"));
    changes.next().await;
    assert!(fixture.first_device().in_use);
    fixture.service.relay_closed(&id);
    changes.next().await;
    assert!(!fixture.first_device().in_use);
    assert!(!fixture.service.relay_opened(&id, "other.test"));
}

#[tokio::test]
async fn a_file_fetch_marks_the_device_ready_and_a_relay_holds_it_in_use_through_the_grace() {
    let fixture = Fixture::new(Duration::from_secs(600));
    fixture.service.add_domain("example.com").unwrap();
    fixture.service.set_enabled(true).await.unwrap();
    let code = fixture.add_phone(PHONE).await;
    assert!(!fixture.first_device().in_use);
    fixture.text(&format!("/{code}"), PHONE).await;
    assert!(!fixture.first_device().in_use);
    assert!(fixture.first_device().device.last_used_at.is_some());
    let status = fixture.text(&format!("/setup/{code}/status"), PHONE).await;
    assert!(status.contains(r#"{"ready":true}"#));
    let id = fixture.connect("example.com", PHONE).await.unwrap();
    assert!(fixture.service.relay_opened(&id, "example.com"));
    assert!(fixture.first_device().in_use);
    fixture.service.relay_closed(&id);
    assert!(fixture.first_device().in_use);
    assert!(!fixture.service.set_enabled(false).await.unwrap().devices[0].in_use);
}
