//! `trail-pairing-proof` for an app that is not Rust: the device's half, as the C functions that
//! `include/trail_pairing_proof.h` declares. No rule of the protocol lives here.

#[allow(unsafe_code)]
pub mod native;
