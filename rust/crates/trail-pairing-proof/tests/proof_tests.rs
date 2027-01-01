//! The two halves against each other: what makes them agree and everything that must not.

use trail_pairing_proof::{
    ANSWER_LENGTH, ComputerAttempt, DeviceAttempt, PROOF_LENGTH, ProofContext, ProofError, START_LENGTH,
};

const CODE: &str = "048213";
const AUTHORITY: [u8; 32] = [7; 32];
const KEY: [u8; 32] = [9; 32];
const OTHER: [u8; 32] = [8; 32];

fn context() -> ProofContext<'static> {
    ProofContext { authority_fingerprint: &AUTHORITY, device_key_hash: &KEY, request_id: "req-1", attempt: 1 }
}

/// What the device makes of the Mac's answer, and what the Mac makes of the device's proof.
fn run(
    (mac_code, mac): (&str, ProofContext<'_>),
    (device_code, device): (&str, ProofContext<'_>),
) -> Result<Result<(), ProofError>, ProofError> {
    let (entered, start) = DeviceAttempt::start(device_code).unwrap();
    let (waiting, answer) = ComputerAttempt::answer(mac_code, &mac, &start).unwrap();
    assert_eq!((start.len(), answer.len()), (START_LENGTH, ANSWER_LENGTH));
    let proof = entered.check(&device, &answer)?;
    assert_eq!(proof.len(), PROOF_LENGTH);
    Ok(waiting.confirm(&proof))
}

#[test]
fn the_same_digits_over_the_same_connection_prove_both_sides() {
    assert_eq!(run((CODE, context()), (CODE, context())), Ok(Ok(())));
}

#[test]
fn another_code_stops_at_the_device_before_it_proves_anything() {
    assert_eq!(run((CODE, context()), ("048214", context())), Err(ProofError::Mismatch));
}

#[test]
fn another_certificate_key_request_or_attempt_stops_at_the_device() {
    let changed = [
        ProofContext { authority_fingerprint: &OTHER, ..context() },
        ProofContext { device_key_hash: &OTHER, ..context() },
        // The two identities in each other's place.
        ProofContext { authority_fingerprint: &KEY, device_key_hash: &AUTHORITY, ..context() },
        ProofContext { request_id: "req-2", ..context() },
        ProofContext { attempt: 2, ..context() },
    ];
    for other in changed {
        assert_eq!(run((CODE, context()), (CODE, other)), Err(ProofError::Mismatch), "{other:?}");
        assert_eq!(run((CODE, other), (CODE, context())), Err(ProofError::Mismatch), "{other:?}");
    }
}

#[test]
fn a_proof_is_good_for_its_own_attempt_only() {
    let (entered, start) = DeviceAttempt::start(CODE).unwrap();
    let (first, answer) = ComputerAttempt::answer(CODE, &context(), &start).unwrap();
    // The same first message again: the Mac's part is new every time.
    let (second, other_answer) = ComputerAttempt::answer(CODE, &context(), &start).unwrap();
    assert_ne!(answer, other_answer);
    let proof = entered.check(&context(), &answer).unwrap();
    assert_eq!(second.confirm(&proof), Err(ProofError::Mismatch));
    assert_eq!(first.confirm(&proof), Ok(()));
}

#[test]
fn a_side_cannot_be_answered_with_its_own_messages() {
    let (entered, start) = DeviceAttempt::start(CODE).unwrap();
    let (waiting, mut answer) = ComputerAttempt::answer(CODE, &context(), &start).unwrap();
    // The Mac's own proof is no proof of the device's.
    assert_eq!(waiting.confirm(&answer[ANSWER_LENGTH - PROOF_LENGTH..]), Err(ProofError::Mismatch));
    answer[..32].copy_from_slice(&start[..32]);
    assert_eq!(entered.check(&context(), &answer), Err(ProofError::Mismatch));
}

#[test]
fn a_changed_byte_in_any_part_of_a_message_is_refused() {
    // No part is shorter than 32 bytes: every one is changed at least twice.
    for index in (0..ANSWER_LENGTH).step_by(16) {
        let (entered, start) = DeviceAttempt::start(CODE).unwrap();
        let (_, mut answer) = ComputerAttempt::answer(CODE, &context(), &start).unwrap();
        answer[index] ^= 1;
        assert!(entered.check(&context(), &answer).is_err(), "answer byte {index}");
    }
    for index in (0..PROOF_LENGTH).step_by(16) {
        let (entered, start) = DeviceAttempt::start(CODE).unwrap();
        let (waiting, answer) = ComputerAttempt::answer(CODE, &context(), &start).unwrap();
        let mut proof = entered.check(&context(), &answer).unwrap();
        proof[index] ^= 1;
        assert_eq!(waiting.confirm(&proof), Err(ProofError::Mismatch), "proof byte {index}");
    }
}

#[test]
fn points_off_the_group_the_identity_and_wrong_lengths_are_malformed() {
    let (_, start) = DeviceAttempt::start(CODE).unwrap();
    let refused = |message: &[u8]| ComputerAttempt::answer(CODE, &context(), message).err();
    for point in [[0u8; 32], [0xff; 32]] {
        // The blinded digits, then the device's share of the key.
        for offset in [0, START_LENGTH - 32] {
            let mut message = start.clone();
            message[offset..offset + 32].copy_from_slice(&point);
            assert_eq!(refused(&message), Some(ProofError::Malformed), "{offset}");
        }
    }
    assert_eq!(refused(&[]), Some(ProofError::Malformed));
    assert_eq!(refused(&start[1..]), Some(ProofError::Malformed));
    assert_eq!(refused(&[start.as_slice(), &[0]].concat()), Some(ProofError::Malformed));

    let (_, answer) = ComputerAttempt::answer(CODE, &context(), &start).unwrap();
    for message in [Vec::new(), answer[1..].to_vec(), [answer.as_slice(), &[0]].concat()] {
        let (entered, _) = DeviceAttempt::start(CODE).unwrap();
        assert_eq!(entered.check(&context(), &message), Err(ProofError::Malformed));
    }
    for message in [&[][..], &[0; PROOF_LENGTH - 1], &[0; PROOF_LENGTH + 1]] {
        let (waiting, _) = ComputerAttempt::answer(CODE, &context(), &start).unwrap();
        assert_eq!(waiting.confirm(message), Err(ProofError::Malformed));
    }
}

#[test]
fn only_six_ascii_digits_are_a_code() {
    let (_, start) = DeviceAttempt::start("000000").unwrap();
    for code in ["", "12345", "1234567", "12a456", "１２３４５６", "+12345"] {
        assert_eq!(DeviceAttempt::start(code).err(), Some(ProofError::Malformed), "{code}");
        assert_eq!(ComputerAttempt::answer(code, &context(), &start).err(), Some(ProofError::Malformed), "{code}");
    }
}
