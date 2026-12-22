//! Which addresses of the Mac the remote listener listens on, and who each one admits.

use trail_remote::{InterfaceAddress, RemoteListenAddresses, Subnet, TrailRemoteLocalNetwork};

#[test]
fn only_rfc_1918_addresses_count_as_private() {
    let cases = [
        ("10.0.0.7", true),
        ("172.16.4.1", true),
        ("172.31.255.254", true),
        ("192.168.1.20", true),
        ("172.15.0.1", false),
        ("172.32.0.1", false),
        ("192.169.1.1", false),
        ("169.254.3.4", false),
        ("100.64.0.9", false),
        ("8.8.8.8", false),
        ("127.0.0.1", false),
        ("0.0.0.0", false),
        ("10.0.0", false),
        ("10.0.0.256", false),
        ("fe80::1", false),
        ("", false),
    ];
    for (address, expected) in cases {
        assert_eq!(RemoteListenAddresses::is_private(address), expected, "{address:?}");
    }
}

#[test]
fn what_the_mac_offers_is_never_every_interface_and_only_a_public_range_address_is_bound_to_its_subnet() {
    for address in RemoteListenAddresses::current() {
        assert!(TrailRemoteLocalNetwork::is_eligible(&address.address), "{address:?}");
        assert_eq!(
            address.allowed_sources.is_none(),
            RemoteListenAddresses::is_private(&address.address),
            "{address:?}"
        );
        assert_ne!(address.address, "0.0.0.0");
    }
}

#[test]
fn a_private_address_takes_any_source_and_a_public_range_one_only_its_own_subnet() {
    let office = Subnet::new("192.0.2.180", "255.255.255.0").unwrap();
    let home = Subnet::new("192.168.1.20", "255.255.255.0").unwrap();
    let wide = Subnet::new("198.51.100.3", "255.255.0.0").unwrap();
    let resolved = RemoteListenAddresses::resolve(&[
        InterfaceAddress::new("en0", "192.0.2.180", office),
        InterfaceAddress::new("en7", "192.168.1.20", home),
        // A public range on a /16 is too wide to stand for "this building": not listened on.
        InterfaceAddress::new("en8", "198.51.100.3", wide),
    ]);
    let addresses: Vec<&str> = resolved.iter().map(|address| address.address.as_str()).collect();
    assert_eq!(addresses, ["192.0.2.180", "192.168.1.20"]);

    let open = &resolved[1];
    assert_eq!(open.allowed_sources, None);
    assert!(open.admits("10.9.9.9"));
    let bound = &resolved[0];
    assert_eq!(bound.allowed_sources, Some(office));
    assert!(bound.admits("192.0.2.78"));
    assert!(!bound.admits("192.0.3.78"));
    assert!(!bound.admits("8.8.8.8"));
    assert!(!bound.admits("unknown"));
}

#[test]
fn subnets_parse_from_address_and_netmask_and_hold_only_their_own_addresses() {
    let office = Subnet::new("192.0.2.180", "255.255.255.0").unwrap();
    assert_eq!(office.to_string(), "192.0.2.0/24");
    assert!(office.contains("192.0.2.1"));
    assert!(!office.contains("192.0.1.255"));
    assert!(!office.contains("fe80::1"));
    assert_eq!(Subnet::new("192.0.2.180", "255.0.255.0"), None);
    assert_eq!(Subnet::new("192.0.2.180", "0.0.0.0"), None);

    let interfaces = [InterfaceAddress::new("en0", "192.0.2.78", office)];
    assert!(TrailRemoteLocalNetwork::is_local("192.0.2.180", &interfaces));
    assert!(!TrailRemoteLocalNetwork::is_local("192.0.3.180", &interfaces));
    assert!(TrailRemoteLocalNetwork::is_local("192.168.0.4", &[]));
    assert!(!TrailRemoteLocalNetwork::is_local("169.254.1.1", &[]));
    assert!(!TrailRemoteLocalNetwork::is_local("127.0.0.1", &[]));

    let wide = Subnet::new("192.0.2.78", "255.255.0.0").unwrap();
    let wide_interfaces = [InterfaceAddress::new("en0", "192.0.2.78", wide)];
    assert!(!TrailRemoteLocalNetwork::is_local("192.0.9.1", &wide_interfaces));
}
