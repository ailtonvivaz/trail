use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;

use crate::pairing_auth_tag::IosPairingAuthTag;

const HOST_ID: &str = "8DA9C676-A19B-5D3C-44FD-8E3CF6B2BB6C";
const IDENTIFIER: &str = "971DC496-F4A5-48D1-A648-7AFA0FD06B87";

#[test]
fn a_real_advertisement_matches_its_pair_record() {
    assert!(IosPairingAuthTag::matches(HOST_ID, IDENTIFIER, &["ElaUX91grE8="]));
    assert!(IosPairingAuthTag::matches(HOST_ID, "94CD2416-573D-4925-AAAE-23F9DAE6E84F", &["8ue708GEkzY="]));
}

#[test]
fn an_advertisement_from_another_pairing_does_not_match() {
    assert!(!IosPairingAuthTag::matches(HOST_ID, "EA3391D0-0AF8-47C6-BF1E-E9004D532627", &["tlmyG/Hlqz8="]));
}

#[test]
fn one_matching_tag_among_several_is_enough() {
    assert!(IosPairingAuthTag::matches(HOST_ID, IDENTIFIER, &["tlmyG/Hlqz8=", " ElaUX91grE8=\n"]));
}

#[test]
fn malformed_or_wrong_length_tags_never_match() {
    assert!(!IosPairingAuthTag::matches(HOST_ID, IDENTIFIER, &["not base64 !!"]));
    assert!(!IosPairingAuthTag::matches(HOST_ID, IDENTIFIER, &[""]));
    assert!(!IosPairingAuthTag::matches(HOST_ID, IDENTIFIER, &["ElaU"]));
    let mut longer = IosPairingAuthTag::derive(HOST_ID, IDENTIFIER);
    longer.push(0);
    assert!(!IosPairingAuthTag::matches(HOST_ID, IDENTIFIER, &[STANDARD.encode(longer)]));
    assert!(!IosPairingAuthTag::matches::<&str>(HOST_ID, IDENTIFIER, &[]));
}

#[test]
fn derive_yields_8_bytes() {
    assert_eq!(IosPairingAuthTag::derive(HOST_ID, "x").len(), 8);
}
