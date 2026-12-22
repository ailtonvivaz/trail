//! iOS devices through a private provider process that speaks the Trail protocol.
//!
//! The simulators and iPhones need Apple's own frameworks, so another `traild` drives them: a child
//! of this daemon with its own data folder, reached over the same REST and WebSocket contract every
//! client uses. It starts the first time something needs an iOS device and stops with this daemon.
//! Its port and token never leave this process.

mod configuration;
mod inventory;
mod merge;
mod provider;
mod topics;

pub use configuration::IosProviderConfiguration;
pub use inventory::IosInventory;
pub use merge::{crash_list, health, host_readiness, ios_devices, is_ios, merged_devices, session_list, sessions};
pub use provider::{IosProvider, IosProviderCall};
pub use topics::{ContractTopic, TOPICS, contract_topic};
