use std::time::{Duration, UNIX_EPOCH};

use trail_application::{SavedDeepLink, SavedDeepLinkCollection, absolute_url_string};
use trail_base::TrailResult;

const APP: &str = "com.example.app";

fn link(id: &str, application: &str, name: &str, url: &str) -> TrailResult<SavedDeepLink> {
    SavedDeepLink::new(
        id,
        application,
        name,
        url,
        UNIX_EPOCH + Duration::from_secs(1),
    )
}

#[test]
fn a_named_absolute_custom_scheme_url_is_accepted() {
    let url = "exampleapp://profile/42?source=test";
    let saved = link("dl_0123456789abcdef", APP, "Profile", url).unwrap();

    assert_eq!(saved.id, "dl_0123456789abcdef");
    assert_eq!(saved.application_id, APP);
    assert_eq!(saved.name, "Profile");
    assert_eq!(saved.url, url);
    assert_eq!(saved.created_at, UNIX_EPOCH + Duration::from_secs(1));
}

#[test]
fn invalid_identifiers_are_refused() {
    for id in [
        "",
        " leading",
        "trailing ",
        "../escape",
        "id.with.dot",
        "💥",
    ] {
        assert!(link(id, APP, "Home", "sample://home").is_err(), "{id}");
    }
}

#[test]
fn a_relative_url_is_refused() {
    assert!(link("dl_valid", APP, "Profile", "profile/42").is_err());
}

#[test]
fn non_canonical_application_ids_and_names_are_refused() {
    assert!(link("dl_valid", " com.example.app", "Home", "sample://home").is_err());
    assert!(link("dl_valid", APP, " ", "sample://home").is_err());
}

#[test]
fn a_collection_holds_one_application_and_unique_ids() {
    let first = link("dl_first", "com.example.one", "Home", "sample://home").unwrap();
    let other = link("dl_second", "com.example.two", "Home", "sample://home").unwrap();

    assert!(SavedDeepLinkCollection::new("com.example.one", vec![first.clone(), other]).is_err());
    assert!(SavedDeepLinkCollection::new("com.example.one", vec![first.clone(), first]).is_err());
}

#[test]
fn decoding_cannot_bypass_the_model_invariants() {
    let payload = r#"{"id":"../unsafe","applicationId":"com.example.app","name":"Home",
        "url":"sample://home","createdAt":0}"#;
    assert!(serde_json::from_str::<SavedDeepLink>(payload).is_err());

    let saved: SavedDeepLink =
        serde_json::from_str(&payload.replace("../unsafe", "dl_valid")).unwrap();
    assert_eq!(
        saved.created_at,
        UNIX_EPOCH + Duration::from_secs(978_307_200)
    );
    assert_eq!(
        serde_json::to_string(&saved).unwrap(),
        r#"{"id":"dl_valid","applicationId":"com.example.app","name":"Home","url":"sample://home","createdAt":0}"#
    );
}

#[test]
fn a_typed_url_is_encoded_into_its_absolute_string() {
    let cases = [
        (
            "sample://h/💥?q=ü#f g",
            Some("sample://h/%F0%9F%92%A5?q=%C3%BC#f%20g"),
        ),
        ("sample://h/%zz a", Some("sample://h/%25zz%20a")),
        ("sample://h/%20 x", Some("sample://h/%2520%20x")),
        ("sample://h/%20x", Some("sample://h/%20x")),
        (
            "sample://h/a\"<>\\^`{|}b",
            Some("sample://h/a%22%3C%3E%5C%5E%60%7B%7C%7Db"),
        ),
        ("sample://[x]/[y]?[z]", Some("sample://[x]/%5By%5D?%5Bz%5D")),
        (
            "sample://café.com/é",
            Some("sample://xn--caf-dma.com/%C3%A9"),
        ),
        ("sample://h/a#b#c", Some("sample://h/a#b%23c")),
        ("sample://u@h@x/", Some("sample://u%40h@x/")),
        ("sample:\tx", Some("sample:%09x")),
        ("https://EXAMPLE.com", Some("https://EXAMPLE.com")),
        ("sample:", Some("sample:")),
        ("://x", Some("://x")),
        ("", None),
        ("sample://a b", None),
        ("1ab://x", None),
        ("a b://x", None),
        ("sample://h:port/x", None),
        (" sample://x", None),
        ("s://x\ny", None),
    ];
    for (typed, expected) in cases {
        assert_eq!(absolute_url_string(typed).as_deref(), expected, "{typed:?}");
    }
}
