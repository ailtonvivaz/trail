#[allow(clippy::all, non_camel_case_types, dead_code)]
pub mod contract {
    include!(concat!(env!("OUT_DIR"), "/contract.rs"));
}
