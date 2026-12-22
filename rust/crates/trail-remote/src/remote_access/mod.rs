//! Trail Remote's access to the daemon: its identity, the paired clients, pairing, the local
//! network the listener serves and its announcement.

pub mod daemon_remote_identity;
pub mod daemon_remote_request;
pub mod local_network_device_name;
pub mod remote_access_service;
pub mod remote_bonjour_advertiser;
pub mod remote_client_store;
pub mod remote_connection_registry;
pub mod remote_listen_addresses;
pub mod remote_pairing_coordinator;
