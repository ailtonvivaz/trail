//! The nearby pairing code against the shared vectors in `Tests/Support/pairing-sas-vectors.json`
//! (inputs and expected outputs as hex, computed independently with Python `hashlib`), which the
//! device's tests read too.

use std::path::PathBuf;

use serde::Deserialize;
use trail_remote::{TrailRemotePairingSAS, TrailRemotePairingSASInputError};

#[derive(Debug, Deserialize)]
struct Vector {
    name: String,
    fp: String,
    kh: String,
    np: String,
    nm: String,
    commitment: String,
    code: String,
}

#[derive(Deserialize)]
struct VectorFile {
    vectors: Vec<Vector>,
}

fn vectors() -> Vec<Vector> {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../Tests/Support/pairing-sas-vectors.json");
    let data = std::fs::read(&path).unwrap_or_else(|error| panic!("Cannot load the SAS vectors at {path:?}: {error}"));
    serde_json::from_slice::<VectorFile>(&data).unwrap().vectors
}

fn bytes(hex: &str) -> Vec<u8> {
    TrailRemotePairingSAS::bytes(hex).unwrap()
}

fn nonce() -> Vec<u8> {
    TrailRemotePairingSAS::make_nonce().unwrap()
}

#[test]
fn the_vector_file_loads() {
    assert!(vectors().len() >= 2);
}

#[test]
fn fixed_vectors_give_the_expected_commitment_and_code() {
    for vector in vectors() {
        let (fp, kh, np, nm) = (bytes(&vector.fp), bytes(&vector.kh), bytes(&vector.np), bytes(&vector.nm));
        let commitment = TrailRemotePairingSAS::commitment(&fp, &kh, &nm).unwrap();
        assert_eq!(commitment, bytes(&vector.commitment), "{}", vector.name);
        let code = TrailRemotePairingSAS::code(&fp, &kh, &np, &nm).unwrap();
        assert_eq!(code, vector.code, "{}", vector.name);
        assert_eq!(code.chars().count(), 6, "{}", vector.name);
    }
}

/// What the daemon computes matches the vectors the device is tested with.
#[test]
fn the_daemon_computes_the_same_commitments_and_codes_as_the_shared_vectors() {
    let vectors = vectors();
    assert!(vectors.len() >= 2);
    for vector in vectors {
        let (fp, kh, np, nm) = (bytes(&vector.fp), bytes(&vector.kh), bytes(&vector.np), bytes(&vector.nm));
        let commitment = TrailRemotePairingSAS::commitment(&fp, &kh, &nm).unwrap();
        let hex: String = commitment.iter().map(|byte| format!("{byte:02x}")).collect();
        assert_eq!(hex, vector.commitment, "{}", vector.name);
        assert_eq!(TrailRemotePairingSAS::code(&fp, &kh, &np, &nm).unwrap(), vector.code, "{}", vector.name);
    }
}

#[test]
fn a_commitment_verifies_only_for_its_own_nonce_fingerprint_and_key_hash() {
    let fp = bytes(&format!("00{}", "11".repeat(31)));
    let kh = vec![7u8; 32];
    let nm = nonce();
    let commitment = TrailRemotePairingSAS::commitment(&fp, &kh, &nm).unwrap();

    assert!(TrailRemotePairingSAS::verify(&commitment, &fp, &kh, &nm));
    assert!(!TrailRemotePairingSAS::verify(&commitment, &fp, &kh, &nonce()));
    let mut other_fp = fp.clone();
    other_fp[31] ^= 1;
    assert!(!TrailRemotePairingSAS::verify(&commitment, &other_fp, &kh, &nm));
    let mut other_key = kh.clone();
    other_key[0] ^= 1;
    assert!(!TrailRemotePairingSAS::verify(&commitment, &fp, &other_key, &nm));
    assert!(!TrailRemotePairingSAS::verify(&commitment[..commitment.len() - 1], &fp, &kh, &nm));
    assert!(!TrailRemotePairingSAS::verify(&commitment, &[1], &kh, &nm));
}

#[test]
fn the_code_is_stable_for_the_same_inputs_and_changes_with_either_nonce() {
    let (fp, kh) = (vec![1u8; 32], vec![2u8; 32]);
    let (np, nm) = (vec![3u8; 32], vec![4u8; 32]);
    let code = |np: &[u8], nm: &[u8]| TrailRemotePairingSAS::code(&fp, &kh, np, nm).unwrap();
    assert_eq!(code(&np, &nm), code(&np, &nm));
    // Swapping the nonces is a different input (order matters), unlike a symmetric mix.
    assert_ne!(code(&np, &nm), code(&nm, &np));
    assert!(code(&np, &nm).chars().all(|character| character.is_ascii_digit()));
}

#[test]
fn wrong_lengths_are_refused_not_hashed() {
    assert!(matches!(
        TrailRemotePairingSAS::commitment(&[], &[], &[]),
        Err(TrailRemotePairingSASInputError::InvalidLength { .. })
    ));
}

#[test]
fn nonces_are_32_bytes_and_not_repeated() {
    let (a, b) = (nonce(), nonce());
    assert!(a.len() == 32 && b.len() == 32);
    assert_ne!(a, b);
}

#[test]
fn the_key_hash_is_the_sha256_of_the_subject_public_key_info() {
    // SHA-256("abc")
    let expected = bytes("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    assert_eq!(TrailRemotePairingSAS::key_hash(b"abc"), expected);
}
