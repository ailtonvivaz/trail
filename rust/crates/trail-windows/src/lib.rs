//! The Windows system calls Trail needs, each behind a safe function. `trail-host` is the only
//! crate that decides with them; here is only how Windows is asked.
#![cfg(windows)]

mod clock;
mod com;
mod connectivity;
mod file;
mod folder_watch;
mod graphics;
mod network;
mod process;
mod protection;
mod service;
mod usb;
mod version;

pub use clock::uptime_nanoseconds;
pub use com::ComApartment;
pub use connectivity::ConnectivityWatch;
pub use file::{EntryIdentity, entry_identity, open_entry_identity};
pub use folder_watch::{FolderChange, FolderWatch};
pub use graphics::has_gpu;
pub use network::{InterfaceAddress, interface_addresses, listening_process, nameservers};
pub use process::{has_console_window, keep_standard_handles_from_children, process_exists, process_start_time};
pub use protection::{Protection, create_private_file, open_entry, protection, restrict_to_user};
pub use service::{ServiceState, service_state};
pub use usb::{UsbDevice, usb_devices};
pub use version::system_version;
