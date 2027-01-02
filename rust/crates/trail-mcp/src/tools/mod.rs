//! The catalog: one module per group of tools.

pub(crate) mod accessibility_tool;
pub(crate) mod adb_server_restart_tool;
pub(crate) mod app_data_tool;
pub(crate) mod app_tool;
pub(crate) mod batch_tool;
pub(crate) mod biometrics_tool;
pub(crate) mod camera_tool;
pub(crate) mod capture_settings_tool;
pub(crate) mod capture_tool;
pub(crate) mod clipboard_tool;
pub(crate) mod command_link_tool;
pub(crate) mod crashes_tool;
pub(crate) mod daemon_tool;
pub(crate) mod deep_links_tool;
pub(crate) mod device_control_tool;
pub(crate) mod device_delete_tool;
pub(crate) mod device_forget_tool;
pub(crate) mod device_frame_tool;
pub(crate) mod device_pairing_tool;
pub(crate) mod device_preferences_tool;
pub(crate) mod device_presentation_tool;
pub(crate) mod device_session_tools;
pub(crate) mod device_use_tool;
pub(crate) mod diagnostics_tool;
pub(crate) mod doctor_tool;
pub(crate) mod fold_tool;
pub(crate) mod input_tool;
pub(crate) mod instance_tools;
pub(crate) mod location_tool;
pub(crate) mod logs_tool;
pub(crate) mod microphone_tool;
pub(crate) mod network_data_tools;
pub(crate) mod network_flows_tool;
pub(crate) mod network_proxy_tool;
pub(crate) mod network_sharing_tool;
pub(crate) mod network_traffic_tool;
pub(crate) mod notification_tool;
pub(crate) mod output_perception_tools;
pub(crate) mod performance_tool;
pub(crate) mod permissions_tool;
pub(crate) mod quit_settings_tool;
pub(crate) mod react_native_tool;
pub(crate) mod regional_tool;
pub(crate) mod remote_access_tool;
pub(crate) mod rotate_tool;
pub(crate) mod rotation_lock_tool;
pub(crate) mod scenario_tool;
pub(crate) mod screen_reader_tool;
pub(crate) mod scroll_tool;
pub(crate) mod setup_tool;
pub(crate) mod simulator_services_tool;
pub(crate) mod sound_output_tool;
pub(crate) mod stream_tool;
pub(crate) mod synchronization_tool;
pub(crate) mod tool_capabilities_tool;
pub(crate) mod toolsets_tool;
pub(crate) mod wait_for_change_tool;
pub(crate) mod web_tool;

use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolContext};

/// Every tool, in the order `tools/list` publishes them.
pub(crate) fn definitions() -> Vec<Tool> {
    vec![
        device_session_tools::list_devices(),
        device_session_tools::start_device(),
        device_session_tools::stop_device(),
        device_session_tools::get_device_model(),
        device_session_tools::list_sessions(),
        device_session_tools::probe_session(),
        output_perception_tools::get_screen(),
        output_perception_tools::take_screenshot(),
        output_perception_tools::snapshot(),
        input_tool::tap(),
        input_tool::double_tap(),
        input_tool::long_press(),
        input_tool::swipe(),
        input_tool::drag(),
        input_tool::pinch(),
        input_tool::type_text(),
        input_tool::fill(),
        input_tool::clear_text(),
        input_tool::press_key(),
        input_tool::press_button(),
        input_tool::go_home(),
        input_tool::go_back(),
        input_tool::open_app_switcher(),
        input_tool::shake(),
        synchronization_tool::wait_for_screen_change(),
        synchronization_tool::wait_for_settled(),
        synchronization_tool::wait_for_element(),
        batch_tool::run_batch(),
        batch_tool::get_batch(),
        batch_tool::assert_element(),
        stream_tool::probe_stream(),
        fold_tool::get_fold(),
        fold_tool::set_fold(),
        rotate_tool::rotate_device(),
        rotation_lock_tool::get_rotation_lock(),
        rotation_lock_tool::set_rotation_lock(),
        scroll_tool::scroll(),
        command_link_tool::get_command_link(),
        command_link_tool::set_command_link(),
        device_presentation_tool::show_device(),
        device_frame_tool::get_device_frame(),
        device_frame_tool::repair_device_frame(),
        device_pairing_tool::connect_device(),
        device_pairing_tool::disconnect_device(),
        adb_server_restart_tool::restart_adb_server(),
        device_forget_tool::forget_device(),
        device_delete_tool::delete_device(),
        instance_tools::open_instance(),
        instance_tools::list_instances(),
        instance_tools::get_instance(),
        instance_tools::discard_instance(),
        device_use_tool::use_device(),
        device_use_tool::prepare_device(),
        device_use_tool::release_device(),
        device_use_tool::take_over_device(),
        device_control_tool::get_device_control(),
        device_control_tool::release_device_control(),
        device_preferences_tool::get_device_preferences(),
        device_preferences_tool::set_device_preferences(),
        capture_tool::list_captures(),
        capture_tool::get_capture(),
        capture_tool::capture_screen(),
        scroll_tool::take_full_page_screenshot(),
        capture_tool::transfer_capture(),
        capture_tool::delete_capture(),
        crashes_tool::list_crashes(),
        crashes_tool::get_crash(),
        app_tool::list_apps(),
        app_tool::get_app(),
        app_tool::launch_app(),
        app_tool::terminate_app(),
        app_tool::install_app(),
        app_tool::open_url(),
        notification_tool::send_push(),
        notification_tool::open_notifications(),
        app_tool::select_app(),
        app_tool::erase_app(),
        app_tool::export_app(),
        daemon_tool::get_daemon_status(),
        remote_access_tool::get_remote_access(),
        remote_access_tool::enable_remote_access(),
        remote_access_tool::pair_remote_client(),
        remote_access_tool::disable_remote_access(),
        remote_access_tool::remove_remote_client(),
        network_sharing_tool::get_network_sharing(),
        network_sharing_tool::set_network_sharing(),
        network_sharing_tool::invite_network_sharing_device(),
        network_sharing_tool::disable_network_sharing(),
        web_tool::get_web(),
        web_tool::set_web(),
        doctor_tool::run_doctor(),
        diagnostics_tool::export_diagnostics(),
        quit_settings_tool::get_quit_settings(),
        quit_settings_tool::set_quit_settings(),
        capture_settings_tool::get_capture_settings(),
        capture_settings_tool::set_capture_settings(),
        setup_tool::get_platform_setup(),
        setup_tool::start_platform_setup(),
        setup_tool::cancel_platform_setup(),
        setup_tool::remove_platform_component(),
        tool_capabilities_tool::list_capabilities(),
        toolsets_tool::list_toolsets(),
        toolsets_tool::set_toolsets(),
        logs_tool::get_logs(),
        logs_tool::export_logs(),
        performance_tool::sample_performance(),
        app_data_tool::get_app_data(),
        deep_links_tool::list_deep_links(),
        deep_links_tool::save_deep_link(),
        deep_links_tool::delete_deep_link(),
        accessibility_tool::get_accessibility_tree(),
        accessibility_tool::get_accessibility_settings(),
        accessibility_tool::set_accessibility_settings(),
        accessibility_tool::restart_accessibility_service(),
        location_tool::get_location(),
        location_tool::set_location(),
        location_tool::save_location_place(),
        location_tool::delete_location_place(),
        location_tool::control_location_trip(),
        permissions_tool::list_permissions(),
        permissions_tool::set_permission(),
        permissions_tool::reset_permissions(),
        simulator_services_tool::get_simulator_services(),
        simulator_services_tool::set_simulator_services(),
        simulator_services_tool::restore_simulator_services(),
        biometrics_tool::get_biometrics(),
        biometrics_tool::set_biometric_enrollment(),
        biometrics_tool::respond_biometric_prompt(),
        screen_reader_tool::get_screen_reader(),
        screen_reader_tool::set_screen_reader(),
        screen_reader_tool::perform_screen_reader_action(),
        clipboard_tool::get_clipboard(),
        clipboard_tool::set_clipboard(),
        scenario_tool::get_scenario(),
        scenario_tool::run_scenario(),
        scenario_tool::cancel_scenario(),
        regional_tool::get_regional_settings(),
        regional_tool::set_regional_settings(),
        network_proxy_tool::get_network_proxy(),
        network_proxy_tool::set_network_proxy(),
        network_traffic_tool::get_network_traffic(),
        network_traffic_tool::set_network_traffic(),
        network_flows_tool::list_network_flows(),
        network_data_tools::get_network_condition(),
        network_data_tools::set_network_condition(),
        network_data_tools::export_network_flows(),
        react_native_tool::get_react_native(),
        react_native_tool::connect_react_native(),
        camera_tool::get_camera(),
        camera_tool::set_camera_source(),
        camera_tool::reset_camera_runtime(),
        camera_tool::confirm_camera_active(),
        microphone_tool::get_microphone(),
        microphone_tool::set_microphone(),
        sound_output_tool::get_sound_output(),
        sound_output_tool::set_sound_output(),
        microphone_tool::list_microphone_presets(),
        microphone_tool::save_microphone_preset(),
        microphone_tool::delete_microphone_preset(),
        wait_for_change_tool::wait_for_state_change(),
    ]
}

/// The body of every tool, by name.
pub(crate) fn handlers(context: ToolContext) -> Handlers {
    let mut handlers = Handlers::new(context);
    let bodies: &[fn(&mut Handlers)] = &[
        accessibility_tool::bind,
        adb_server_restart_tool::bind,
        app_data_tool::bind,
        app_tool::bind,
        notification_tool::bind,
        batch_tool::bind,
        biometrics_tool::bind,
        camera_tool::bind,
        capture_settings_tool::bind,
        capture_tool::bind,
        clipboard_tool::bind,
        command_link_tool::bind,
        crashes_tool::bind,
        daemon_tool::bind,
        deep_links_tool::bind,
        device_control_tool::bind,
        device_delete_tool::bind,
        instance_tools::bind,
        device_forget_tool::bind,
        device_frame_tool::bind,
        device_pairing_tool::bind,
        device_preferences_tool::bind,
        device_presentation_tool::bind,
        device_session_tools::bind,
        device_use_tool::bind,
        diagnostics_tool::bind,
        doctor_tool::bind,
        fold_tool::bind,
        input_tool::bind,
        location_tool::bind,
        logs_tool::bind,
        microphone_tool::bind,
        network_data_tools::bind,
        network_flows_tool::bind,
        network_proxy_tool::bind,
        network_sharing_tool::bind,
        web_tool::bind,
        network_traffic_tool::bind,
        output_perception_tools::bind,
        performance_tool::bind,
        permissions_tool::bind,
        quit_settings_tool::bind,
        react_native_tool::bind,
        regional_tool::bind,
        remote_access_tool::bind,
        rotate_tool::bind,
        rotation_lock_tool::bind,
        scenario_tool::bind,
        screen_reader_tool::bind,
        scroll_tool::bind,
        setup_tool::bind,
        simulator_services_tool::bind,
        sound_output_tool::bind,
        stream_tool::bind,
        synchronization_tool::bind,
        tool_capabilities_tool::bind,
        toolsets_tool::bind,
        wait_for_change_tool::bind,
    ];
    for bind in bodies {
        bind(&mut handlers);
    }
    handlers
}
