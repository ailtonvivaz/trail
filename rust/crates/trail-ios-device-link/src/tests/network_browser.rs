use std::collections::HashMap;
use std::net::Ipv4Addr;

use mdns_sd::{ServiceEvent, ServiceInfo};
use tokio::sync::watch;

use crate::bonjour_browsing::{IosBonjourAdvertisement, IosBonjourBrowserEvent, IosServiceResolving};
use crate::portable::network_browser::{IosMdnsBrowser, translate};

const SERVICE: &str = "_apple-mobdev2._tcp.local.";
const NAME: &str = "00:00:00:00:00:01@fe80::1-supportsRP";

fn resolved(addresses: &str, entries: &[(&str, &str)]) -> ServiceEvent {
    let info = ServiceInfo::new(SERVICE, NAME, "example-phone.local.", addresses, 32498, entries).unwrap();
    ServiceEvent::ServiceResolved(Box::new(info.as_resolved_service()))
}

fn advertisement(identifier: &str) -> IosBonjourAdvertisement {
    IosBonjourAdvertisement::new(NAME, identifier, vec!["b".to_owned(), "c".to_owned()])
}

#[test]
fn a_phone_is_added_changed_and_removed_and_keeps_its_address() {
    let (addresses, mut advertised) = (watch::Sender::new(HashMap::new()), HashMap::new());
    let mut read = |event| translate(event, &mut advertised, &addresses);
    let entries = |identifier| [("identifier", identifier), ("authTag", "b"), ("authTag#1", "c"), ("other", "d")];

    let found = read(resolved("169.254.7.7,192.0.2.5", &entries("a")));
    assert_eq!(found, Some(IosBonjourBrowserEvent::Added(advertisement("a"))));
    // Its own network's address, not the one it gives itself without one.
    assert_eq!(addresses.borrow().get(NAME), Some(&Ipv4Addr::new(192, 0, 2, 5)));

    // A new address alone is not another advertisement.
    assert_eq!(read(resolved("192.0.2.9", &entries("a"))), None);
    assert_eq!(addresses.borrow().get(NAME), Some(&Ipv4Addr::new(192, 0, 2, 9)));

    let changed = read(resolved("192.0.2.9", &entries("e")));
    assert_eq!(changed, Some(IosBonjourBrowserEvent::Changed(advertisement("e"))));

    let removed = |name: &str| ServiceEvent::ServiceRemoved(SERVICE.to_owned(), format!("{name}.{SERVICE}"));
    assert_eq!(read(removed("somebody-else")), None);
    assert_eq!(read(removed(NAME)), Some(IosBonjourBrowserEvent::Removed { name: NAME.to_owned() }));
    assert!(addresses.borrow().is_empty());
}

#[test]
fn a_service_without_an_identifier_is_not_a_phone() {
    let (addresses, mut advertised) = (watch::Sender::new(HashMap::new()), HashMap::new());
    assert_eq!(translate(resolved("192.0.2.5", &[("authTag", "b")]), &mut advertised, &addresses), None);
    assert!(advertised.is_empty());
}

#[tokio::test(start_paused = true)]
async fn a_phone_without_an_address_does_not_resolve() {
    assert_eq!(IosMdnsBrowser::default().resolve_ipv4(&advertisement("a")).await, None);
}
