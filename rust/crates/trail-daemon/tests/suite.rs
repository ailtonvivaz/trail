//! Every test file of `trail-daemon` in one program: each program links the whole crate again.

mod remote_support;
mod support;

mod client_identity_wire_tests;
mod daemon_host_transport_tests;
mod daemon_registry_security_tests;
mod device_pairing_topic_tests;
mod foreign_watch_stream_relay_tests;
mod ios_bridge_tests;
mod log_follow_route_tests;
mod log_follow_wire_tests;
mod network_event_outbound_sequencer_tests;
mod network_event_route_tests;
mod network_event_wire_tests;
mod observation_channel_wire_tests;
mod observation_hub_tests;
#[path = "observation_topics/main.rs"]
mod observation_topics;
mod remote_listener_tests;
mod remote_listener_tls_tests;
mod remote_pairing_client_tests;
mod remote_pairing_relay_tests;
mod remote_request_policy_tests;
mod runner_sources_tests;
mod screen_stream_outbound_mailbox_tests;
mod screen_stream_route_tests;
mod screen_stream_wire_codec_tests;
mod screen_stream_wire_tests;
mod security_boundary_matrix_tests;
mod session_hold_wire_tests;
mod traild_boot_tests;
mod web_mirror_tests;
