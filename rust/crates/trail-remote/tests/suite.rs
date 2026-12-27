//! Every test file of `trail-remote` in one program: each program links the whole crate again.

mod support;

mod daemon_remote_identity_tests;
mod remote_access_tests;
mod remote_listen_addresses_tests;
mod remote_nearby_pairing_tests;
mod trail_pairing_link_format_tests;
mod trail_remote_pairing_sas_tests;
