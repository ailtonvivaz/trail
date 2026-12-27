//! Every test file of `trail-android-setup` in one program: each program links the whole crate again.

mod support;

mod avd_writer;
mod detector;
mod downloader;
mod host_adb;
mod installer;
mod license_store;
mod manifest;
mod provider;
