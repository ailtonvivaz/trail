//! Every test file of `trail-daemon-services` in one program: each program links the whole crate again.

mod daemon_action_batch_budget_tests;
mod daemon_capture_settings_store_tests;
mod daemon_capture_store_tests;
mod daemon_crash_monitor_passive_tests;
mod daemon_crash_monitor_tests;
mod daemon_crash_store_tests;
mod daemon_deep_link_store_tests;
mod daemon_device_frame_store_tests;
mod daemon_device_model_store_tests;
mod daemon_quit_settings_store_tests;
mod daemon_shutdown_stage_tests;
mod daemon_simulator_profile_store_tests;
mod daemon_toolsets_store_tests;
mod daemon_video_continuation_tests;
mod daemon_video_speech_recorder_tests;
mod device_catalog_tests;
mod file_device_ownership_registry;
mod file_known_device_store_permissions_tests;
mod following_watch_stream_tests;
mod known_device_tests;
mod physical_device_preferences_tests;
mod shared_ios_device_list_tests;
mod web_mirror_service_tests;
