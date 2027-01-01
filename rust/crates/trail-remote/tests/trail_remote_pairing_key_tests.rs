//! The digests both sides name a key and an authority by.

use trail_remote::TrailRemotePairingKey;

#[test]
fn the_key_hash_is_the_sha256_of_the_subject_public_key_info() {
    // SHA-256("abc")
    let expected =
        TrailRemotePairingKey::bytes("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad").unwrap();
    assert_eq!(TrailRemotePairingKey::hash(b"abc"), expected);
}

#[test]
fn a_fingerprint_reads_in_either_case_and_only_as_whole_bytes_of_hex() {
    assert_eq!(TrailRemotePairingKey::bytes("00fFA1"), Some(vec![0, 255, 161]));
    for text in ["0", "0g", "é"] {
        assert_eq!(TrailRemotePairingKey::bytes(text), None, "{text}");
    }
}
