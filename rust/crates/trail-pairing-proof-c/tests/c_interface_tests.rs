//! The C functions as an app calls them, against the computer's half in Rust.
#![allow(unsafe_code)]

use std::ffi::CStr;
use std::ptr::{null, null_mut};

use trail_pairing_proof::{ComputerAttempt, DeviceAttempt, NAME, PROOF_LENGTH, ProofContext, START_LENGTH};
use trail_pairing_proof_c::native::{
    MALFORMED, MISMATCH, OK, trail_pairing_proof_check, trail_pairing_proof_free, trail_pairing_proof_name,
    trail_pairing_proof_start,
};

const CONTEXT: ProofContext<'static> =
    ProofContext { authority_fingerprint: &[7; 32], device_key_hash: &[9; 32], request_id: "req-1", attempt: 2 };

fn start(code: &str) -> (i32, [u8; START_LENGTH], *mut DeviceAttempt) {
    let (mut message, mut attempt) = ([0; START_LENGTH], null_mut());
    // SAFETY: every pointer is to a live value of the size the function asks for.
    let result = unsafe { trail_pairing_proof_start(code.as_ptr(), code.len(), message.as_mut_ptr(), &mut attempt) };
    (result, message, attempt)
}

fn check(attempt: *mut DeviceAttempt, number: u64, answer: &[u8]) -> (i32, [u8; PROOF_LENGTH]) {
    let mut proof = [0; PROOF_LENGTH];
    // SAFETY: the attempt came from `start` and each test gives it back once.
    let result = unsafe {
        trail_pairing_proof_check(
            attempt,
            CONTEXT.authority_fingerprint.as_ptr(),
            CONTEXT.device_key_hash.as_ptr(),
            CONTEXT.request_id.as_ptr(),
            CONTEXT.request_id.len(),
            number,
            answer.as_ptr(),
            answer.len(),
            proof.as_mut_ptr(),
        )
    };
    (result, proof)
}

#[test]
fn an_app_and_the_computer_prove_the_same_digits() {
    // SAFETY: a static string.
    assert_eq!(unsafe { CStr::from_ptr(trail_pairing_proof_name()) }.to_str(), Ok(NAME));
    let (started, message, attempt) = start("048213");
    assert_eq!(started, OK);
    let (waiting, answer) = ComputerAttempt::answer("048213", &CONTEXT, &message).unwrap();
    let (checked, proof) = check(attempt, 2, &answer);
    assert_eq!(checked, OK);
    assert_eq!(waiting.confirm(&proof), Ok(()));
}

#[test]
fn a_refused_answer_writes_no_proof() {
    for (code, number, expected) in [("048214", 2, MISMATCH), ("048213", 1, MISMATCH)] {
        let (_, message, attempt) = start(code);
        let (_, answer) = ComputerAttempt::answer("048213", &CONTEXT, &message).unwrap();
        assert_eq!(check(attempt, number, &answer), (expected, [0; PROOF_LENGTH]));
    }
    let (_, _, attempt) = start("048213");
    assert_eq!(check(attempt, 2, &[1, 2, 3]), (MALFORMED, [0; PROOF_LENGTH]));
}

#[test]
fn null_and_malformed_input_is_refused() {
    let (result, message, attempt) = start("12345");
    assert_eq!((result, message, attempt), (MALFORMED, [0; START_LENGTH], null_mut()));
    assert_eq!(check(null_mut(), 1, &[]).0, MALFORMED);
    // SAFETY: null is allowed everywhere.
    unsafe {
        assert_eq!(trail_pairing_proof_start(null(), 0, null_mut(), null_mut()), MALFORMED);
        let (_, _, attempt) = start("048213");
        let result = trail_pairing_proof_check(attempt, null(), null(), null(), 0, 1, null(), 0, null_mut());
        assert_eq!(result, MALFORMED);
        let (_, _, attempt) = start("048213");
        trail_pairing_proof_free(attempt);
        trail_pairing_proof_free(null_mut());
    }
}
