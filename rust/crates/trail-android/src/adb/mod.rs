//! The adb server: wire format, client and device list.

mod client;
mod device_list;
mod pairing;
mod wire;

pub use client::{AdbServerClient, DEFAULT_ADDRESS, DEFAULT_SHELL_OUTPUT_LIMIT, DEFAULT_TIMEOUT};
pub use device_list::{
    AdbConnectionState, AdbDeviceEntry, AdbTransportKind, mdns_serial_number, parse_device_line, parse_device_list,
};
pub use pairing::*;
pub use wire::{AdbServerError, LengthPrefixedDecoder, MAXIMUM_PAYLOAD_BYTES, decode_length, encode_request};
