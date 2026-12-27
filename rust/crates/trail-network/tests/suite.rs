//! Every test file of `trail-network` in one program: each program links the whole crate again.

#[path = "support/network_sharing.rs"]
mod support;

mod network_direct_dns_tests;
mod network_event_broker_tests;
mod network_proxy_server_tests;
mod network_sharing_listener_tests;
mod network_sharing_parsing_tests;
mod network_sharing_service_tests;
mod react_native_network_mapper_tests;
