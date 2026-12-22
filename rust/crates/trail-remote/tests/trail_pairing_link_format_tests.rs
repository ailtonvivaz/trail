use trail_remote::{PairingLinkItem, TrailPairingLinkFormat};

fn items() -> Vec<PairingLinkItem> {
    vec![
        PairingLinkItem::new("v", "1"),
        PairingLinkItem::new("h", "192.168.0.2,mac.local"),
        PairingLinkItem::new("k", "se+cret/=&x"),
        PairingLinkItem::new("n", "Ana's Mac"),
    ]
}

#[test]
fn the_universal_link_keeps_every_field_the_secret_included_in_the_fragment() {
    let text = TrailPairingLinkFormat::universal_url(&items());
    // What an HTTP request for this URL carries: everything before the "#". No field in it, and no
    // query.
    assert_eq!(text.split_once('#').map(|(head, _)| head), Some("https://gettrail.dev/pair"));
    assert_eq!(TrailPairingLinkFormat::items(&text), Some(items()));
}

#[test]
fn the_own_scheme_still_reads() {
    assert_eq!(
        TrailPairingLinkFormat::items("trail://pair?v=1&k=abc"),
        Some(vec![PairingLinkItem::new("v", "1"), PairingLinkItem::new("k", "abc")])
    );
}

#[test]
fn a_universal_link_that_leaks_a_field_to_the_server_is_refused() {
    for text in [
        "https://gettrail.dev/pair?v=1&k=abc",
        "https://gettrail.dev/pair?k=abc#v=1",
        "https://gettrail.dev/pair/k=abc#v=1",
        "https://gettrail.dev/pair",
        "https://gettrail.dev/pair#",
        "https://gettrail.dev/other#v=1",
        "https://evil.example/pair#v=1&k=abc",
        "https://gettrail.dev:8443/pair#v=1",
        "https://user:@gettrail.dev/pair#v=1",
        "http://gettrail.dev/pair#v=1",
        "trail://other?v=1",
    ] {
        assert_eq!(TrailPairingLinkFormat::items(text), None, "{text}");
    }
}
