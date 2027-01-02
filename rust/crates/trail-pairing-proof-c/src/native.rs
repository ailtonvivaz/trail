//! The C functions. Each one accepts null, never unwinds into its caller and writes nothing unless it succeeds.

use std::ffi::{CStr, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};

use trail_pairing_proof::{DeviceAttempt, NAME, PROOF_LENGTH, ProofContext, ProofError, START_LENGTH};

/// The results, as `include/trail_pairing_proof.h` numbers them.
pub const OK: i32 = 0;
pub const MISMATCH: i32 = 1;
pub const MALFORMED: i32 = 2;
pub const FAILED: i32 = 3;

const C_NAME: &CStr = c"opaque-ristretto255-sha512-v1";
const _: () = assert!(C_NAME.to_bytes().len() == NAME.len());

/// The name of the proof. Static: never freed.
#[unsafe(no_mangle)]
pub extern "C" fn trail_pairing_proof_name() -> *const c_char {
    C_NAME.as_ptr()
}

/// Starts an attempt with the digits the person entered. On success `message` holds the first message and
/// `attempt` the attempt, which `trail_pairing_proof_check` or `trail_pairing_proof_free` takes back.
///
/// # Safety
/// `code` points to `code_length` bytes, `message` to room for `START_LENGTH` bytes and `attempt` to room for a
/// pointer; any of them may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_pairing_proof_start(
    code: *const u8,
    code_length: usize,
    message: *mut u8,
    attempt: *mut *mut DeviceAttempt,
) -> i32 {
    guarded(|| {
        if message.is_null() || attempt.is_null() {
            return Err(MALFORMED);
        }
        // SAFETY: the caller's contract above.
        let code = unsafe { bytes(code, code_length) }?;
        let code = std::str::from_utf8(code).map_err(|_| MALFORMED)?;
        let (started, first) = DeviceAttempt::start(code).map_err(result)?;
        let first: [u8; START_LENGTH] = first.try_into().map_err(|_| FAILED)?;
        // SAFETY: not null, and the caller gives the room.
        unsafe {
            message.cast::<[u8; START_LENGTH]>().write_unaligned(first);
            attempt.write(Box::into_raw(Box::new(started)));
        }
        Ok(())
    })
}

/// Checks the computer's answer and, only when it knows the digits, writes the device's proof. Takes the attempt
/// back, whatever the result.
///
/// # Safety
/// `attempt` came from `trail_pairing_proof_start` and was not given back before. `authority_fingerprint` and
/// `device_key_hash` point to 32 bytes, `request_id` and `answer` to as many as their lengths say, and `proof` to
/// room for `PROOF_LENGTH` bytes. Any of them may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_pairing_proof_check(
    attempt: *mut DeviceAttempt,
    authority_fingerprint: *const u8,
    device_key_hash: *const u8,
    request_id: *const u8,
    request_id_length: usize,
    number: u64,
    answer: *const u8,
    answer_length: usize,
    proof: *mut u8,
) -> i32 {
    guarded(|| {
        if attempt.is_null() {
            return Err(MALFORMED);
        }
        // SAFETY: the caller's contract above; from here on the attempt is this function's.
        let attempt = unsafe { Box::from_raw(attempt) };
        if proof.is_null() {
            return Err(MALFORMED);
        }
        // SAFETY: the caller's contract above.
        let (fingerprint, key_hash, request_id, answer) = unsafe {
            (
                bytes(authority_fingerprint, 32)?,
                bytes(device_key_hash, 32)?,
                bytes(request_id, request_id_length)?,
                bytes(answer, answer_length)?,
            )
        };
        let context = ProofContext {
            authority_fingerprint: fingerprint.try_into().map_err(|_| MALFORMED)?,
            device_key_hash: key_hash.try_into().map_err(|_| MALFORMED)?,
            request_id: std::str::from_utf8(request_id).map_err(|_| MALFORMED)?,
            attempt: usize::try_from(number).map_err(|_| MALFORMED)?,
        };
        let made: [u8; PROOF_LENGTH] =
            attempt.check(&context, answer).map_err(result)?.try_into().map_err(|_| FAILED)?;
        // SAFETY: not null, and the caller gives the room.
        unsafe { proof.cast::<[u8; PROOF_LENGTH]>().write_unaligned(made) };
        Ok(())
    })
}

/// Gives back an attempt that will not be checked.
///
/// # Safety
/// `attempt` is null, or came from `trail_pairing_proof_start` and was not given back before.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_pairing_proof_free(attempt: *mut DeviceAttempt) {
    if !attempt.is_null() {
        // SAFETY: the caller's contract above.
        drop(unsafe { Box::from_raw(attempt) });
    }
}

/// # Safety
/// `pointer` is null or points to `length` bytes that outlive the use of the result.
unsafe fn bytes<'a>(pointer: *const u8, length: usize) -> Result<&'a [u8], i32> {
    if pointer.is_null() {
        return Err(MALFORMED);
    }
    // SAFETY: the caller's contract above.
    Ok(unsafe { std::slice::from_raw_parts(pointer, length) })
}

fn result(error: ProofError) -> i32 {
    match error {
        ProofError::Mismatch => MISMATCH,
        ProofError::Malformed => MALFORMED,
        ProofError::Randomness => FAILED,
    }
}

fn guarded(work: impl FnOnce() -> Result<(), i32>) -> i32 {
    match catch_unwind(AssertUnwindSafe(work)) {
        Ok(Ok(())) => OK,
        Ok(Err(code)) => code,
        Err(_) => FAILED,
    }
}
