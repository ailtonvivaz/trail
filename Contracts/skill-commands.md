# Commands

MCP tools and related `trail` commands by toolset. Check the operation before acting. Erase data only when the task asks for it. Use `confirm: true` or `--confirm` only for an effect the person agreed to.
MCP lists the toolsets that are on in this session. Check `list_toolsets` and turn on what the task needs with `set_toolsets`, without asking. CLI commands are independent of MCP selection.

## basic

- `list_devices` (read) → `trail devices list`
- `start_device` (changes) → `trail devices start`
- `stop_device` (changes) → `trail devices stop|restart`
- `get_screen` (read) → `trail screen info|protected`
- `take_screenshot` (read) → `trail screen image`
- `snapshot` (read) → `trail snapshot`
- `tap` (changes) → `trail tap`
- `double_tap` (changes) → `trail double-tap`
- `long_press` (changes) → `trail long-press`
- `swipe` (changes) → `trail swipe`
- `drag` (changes) → `trail drag`
- `pinch` (changes) → `trail pinch`
- `type_text` (changes) → `trail type`
- `fill` (changes) → `trail fill`
- `clear_text` (changes) → `trail clear-text`
- `press_key` (changes) → `trail press-key <key> [--modifier shift|control|option|command]`
- `press_button` (changes) → `trail press-button`
- `go_home` (changes) → `trail home`
- `go_back` (changes) → `trail back`
- `open_app_switcher` (changes) → `trail app-switcher`
- `shake` (changes) → `trail shake`
- `wait_for_screen_change` (read) → `trail wait screen-change`
- `wait_for_settled` (read) → `trail wait settled`
- `wait_for_element` (read) → `trail wait element`
- `run_batch` (changes) → `trail batch run <file|-> [--env NAME=value] [--env-file <path>] [--confirm]`
- `get_batch` (read) → `trail batch show <batchId>`
- `assert_element` (read) → `trail assert element <until> <query>`
- `scroll` (changes) → `trail scroll`
- `use_device` (changes) → `trail devices use <device>`
- `list_apps` (read) → `trail app list`
- `get_app` (read) → `trail app context|icon|info`
- `launch_app` (changes) → `trail app launch|activate`
- `terminate_app` (changes) → `trail app terminate`
- `install_app` (changes) → `trail app install [--launch]`
- `open_url` (changes) → `trail app open-url`
- `select_app` (changes) → `trail app select`
- `list_capabilities` (read) → `trail tools`
- `list_toolsets` (read) → `trail integrations toolsets get`
- `set_toolsets` (changes) → `trail integrations toolsets set`

## device

- `get_device_model` (read) → `trail devices model`
- `list_sessions` (read) → `trail sessions`
- `probe_session` (read) → `trail session probe`
- `get_fold` (read) → `trail fold`
- `set_fold` (changes) → `trail fold`
- `rotate_device` (changes) → `trail rotate`
- `get_rotation_lock` (read) → `trail rotation`
- `set_rotation_lock` (changes) → `trail rotation`
- `show_device` (changes) → `trail devices show`
- `get_device_frame` (read) → `trail devices frame diagnose`
- `repair_device_frame` (changes) → `trail devices frame repair`
- `connect_device` (changes) → `trail devices wifi|connect`
- `disconnect_device` (changes) → `trail devices disconnect [--device]`
- `restart_adb_server` (changes) → `trail doctor --fix adb-server --confirm`
- `forget_device` (erases) → `trail devices forget <device>`
- `delete_device` (erases) → `trail devices delete <device> [--confirm]`
- `open_instance` (changes) → `trail instance open --build <path>`
- `list_instances` (read) → `trail instance list`
- `get_instance` (read) → `trail instance show --device <id>`
- `discard_instance` (erases) → `trail instance discard --device <id> --confirm`
- `prepare_device` (changes) → `trail devices prepare <device> --confirm`
- `release_device` (changes) → `trail devices release <device> [--confirm]`
- `take_over_device` (changes) → `trail devices take-over <device> [--confirm]`
- `get_device_control` (read) → `trail devices control [--device <device>]`
- `release_device_control` (changes) → `trail devices control release [--device <device>] [--confirm]`
- `get_device_preferences` (read) → `trail devices wifi-on-plug`
- `set_device_preferences` (changes) → `trail devices wifi-on-plug on|off`
- `send_push` (changes) → `trail app send-push <application-id> [--title <title>] [--body <body>] [--data <json>] or --payload <json|@file>`
- `open_notifications` (changes) → `trail devices open-notifications`
- `erase_app` (erases) → `trail app uninstall|reset|clear-data [--confirm]`
- `export_app` (changes) → `trail app export`
- `get_accessibility_settings` (read) → `trail accessibility settings`
- `set_accessibility_settings` (changes) → `trail accessibility set|restore [--confirm]`
- `restart_accessibility_service` (changes) → `trail accessibility restart-service [--confirm]`
- `list_permissions` (read) → `trail permissions`
- `set_permission` (changes) → `trail permissions`
- `reset_permissions` (changes) → `trail permissions`
- `get_biometrics` (read) → `trail biometrics`
- `set_biometric_enrollment` (changes) → `trail biometrics`
- `respond_biometric_prompt` (changes) → `trail biometrics`
- `get_regional_settings` (read) → `trail regional`
- `set_regional_settings` (changes) → `trail regional`

## inspector

- `get_app_data` (read) → `trail app-data`
- `list_deep_links` (read) → `trail app links`
- `save_deep_link` (changes) → `trail app links`
- `delete_deep_link` (erases) → `trail app links`
- `get_accessibility_tree` (read) → `trail accessibility tree|hit-test`
- `get_clipboard` (read) → `trail clipboard`
- `set_clipboard` (changes) → `trail clipboard [--confirm]`

## screen-reader

- `get_screen_reader` (read) → `trail screen-reader`
- `set_screen_reader` (changes) → `trail screen-reader [--confirm]`
- `perform_screen_reader_action` (changes) → `trail screen-reader [--confirm]`

## location-camera

- `get_location` (read) → `trail location get | search <query> | places | trip status`
- `set_location` (changes) → `trail location set --latitude --longitude [--confirm] | clear`
- `save_location_place` (changes) → `trail location place save | pin | unpin`
- `delete_location_place` (erases) → `trail location place delete <id>`
- `control_location_trip` (changes) → `trail location trip start <lat,lon | text> --mode <mode> [--place-id <id>] [--confirm] | pause | resume | stop | configure --mode <mode>`
- `get_camera` (read) → `trail camera`
- `set_camera_source` (changes) → `trail camera`
- `reset_camera_runtime` (changes) → `trail camera`
- `confirm_camera_active` (changes) → `trail camera`
- `get_microphone` (read) → `trail microphone get`
- `set_microphone` (changes) → `trail microphone set <source>`
- `get_sound_output` (read) → `trail sound`
- `set_sound_output` (changes) → `trail sound mute|unmute|output|agents`
- `list_microphone_presets` (read) → `trail microphone presets list --app <app>`
- `save_microphone_preset` (changes) → `trail microphone presets save <source> --app <app> --name <name>`
- `delete_microphone_preset` (erases) → `trail microphone presets delete <id> --app <app> --confirm`

## network

- `get_network_sharing` (read) → `trail network-sharing status`
- `set_network_sharing` (changes) → `trail network-sharing enable|add-domain|remove-domain|remove-device`
- `invite_network_sharing_device` (changes) → `trail network-sharing add-device`
- `disable_network_sharing` (changes) → `trail network-sharing disable`
- `get_network_proxy` (read) → `trail network`
- `set_network_proxy` (changes) → `trail network`
- `get_network_traffic` (read) → `trail network`
- `set_network_traffic` (changes) → `trail network`
- `list_network_flows` (read) → `trail network`
- `get_network_condition` (read) → `trail network`
- `set_network_condition` (changes) → `trail network`
- `export_network_flows` (changes) → `trail network`
- `get_react_native` (read) → `trail rn`
- `connect_react_native` (changes) → `trail rn`

## logs

- `list_crashes` (read) → `trail crash list`
- `get_crash` (read) → `trail crash show`
- `get_logs` (read) → `trail logs`
- `export_logs` (changes) → `trail logs export --archive <dir> [--lookback <s>]`
- `sample_performance` (read) → `trail performance`
- `wait_for_state_change` (read) → `trail observe`

## capture

- `list_captures` (read) → `trail capture list`
- `get_capture` (read) → `trail capture show`
- `capture_screen` (changes) → `trail capture image|video`
- `take_full_page_screenshot` (changes) → `trail screen image <path> --full-page`
- `transfer_capture` (changes) → `trail capture import|export`
- `delete_capture` (erases) → `trail capture delete`
- `get_capture_settings` (read) → `trail capture settings`
- `set_capture_settings` (changes) → `trail capture settings --device-sound on|off`
- `get_scenario` (read) → `trail scenario validate|show|schema`
- `run_scenario` (changes) → `trail scenario run [--confirm]`
- `cancel_scenario` (changes) → `trail scenario cancel [<run-id>]`

## advanced

- `probe_stream` (read) → `trail stream`
- `get_command_link` (read) → `trail cli status`
- `set_command_link` (changes) → `trail cli install|remove`
- `get_daemon_status` (read) → `trail daemon`
- `get_remote_access` (read) → `trail remote`
- `enable_remote_access` (changes) → `trail remote enable`
- `pair_remote_client` (changes) → `trail remote pair|allow|resume`
- `disable_remote_access` (changes) → `trail remote`
- `remove_remote_client` (changes) → `trail remote`
- `get_web` (read) → `trail web status`
- `set_web` (changes) → `trail web start|stop`
- `run_doctor` (read) → `trail doctor`
- `export_diagnostics` (changes) → `trail diagnostics export`
- `get_quit_settings` (read) → `trail quit-settings`
- `set_quit_settings` (changes) → `trail quit-settings`
- `get_platform_setup` (read) → `trail setup status|catalog|license <platform> <id>|detect`
- `start_platform_setup` (changes) → `trail setup start <platform> --confirm [--accept-license <id>…] [--component platform-tools|app-instance]`
- `cancel_platform_setup` (changes) → `trail setup cancel <platform> [--component <id>]`
- `remove_platform_component` (changes) → `trail setup remove <platform> --component app-instance --confirm`
- `get_simulator_services` (read) → `trail simulator`
- `set_simulator_services` (changes) → `trail simulator`
- `restore_simulator_services` (changes) → `trail simulator`
