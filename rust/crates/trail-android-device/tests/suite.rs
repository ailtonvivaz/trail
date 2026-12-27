//! Every test file of `trail-android-device` in one program: each program links the whole crate again.

mod support;

mod adb_server;
mod descriptor_mapper;
mod inventory;
mod local_network_recovery;
mod mock_location;
mod presence;
