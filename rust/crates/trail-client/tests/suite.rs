//! Every test file of `trail-client` in one program: each program links the whole crate again.

mod support;

mod action_batch_client;
mod camera_wire;
mod channel_identity;
mod client_work;
mod command_link;
mod daemon_lifecycle;
mod device_assets;
mod device_mappings;
mod device_wire;
mod errors;
mod facade;
mod facade_lifecycle;
mod host_mappings;
mod http_wire;
mod identity;
mod input_wire;
mod installation;
mod lifecycle_wire;
mod log_wire;
mod media_network_wire;
mod native_installation;
mod output_wire;
mod pairing_qr_code;
mod screen_image;
mod text_file;
