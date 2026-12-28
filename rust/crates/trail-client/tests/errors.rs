//! What a surface says about a failure: guidance, the copyable report and the wire's codes.

use std::collections::HashSet;

use trail_client::{Line, Surface, TrailClientError, TrailClientErrorCode as Code, TrailErrorReport};

fn error(code: Code, details: &[(&str, &str)]) -> TrailClientError {
    details.iter().fold(TrailClientError::new(code, "Daemon text."), |error, (key, value)| error.detail(*key, *value))
}

fn cli(error: &TrailClientError) -> Option<String> {
    error.guidance(&Surface::CLI)
}

fn mcp(error: &TrailClientError) -> Option<String> {
    error.guidance(&Surface::MCP)
}

#[test]
fn each_surface_names_the_next_step_in_its_own_vocabulary() {
    for (code, tool, command) in [
        (Code::InputUnsupported, "list_capabilities", "trail tools"),
        (Code::TargetNotActionable, "snapshot", "trail snapshot"),
        (Code::DeviceNotReady, "start_device", "trail devices start"),
        (Code::DeviceAmbiguous, "its deviceId", "--device"),
    ] {
        let raw = TrailClientError::new(code, "raw");
        assert!(mcp(&raw).unwrap().contains(tool), "{code:?}");
        let text = cli(&raw).unwrap();
        assert!(text.contains(command), "{code:?}");
        assert!(!text.contains("trail_"));
    }
}

#[test]
fn when_only_idle_phones_are_on_the_next_step_is_to_name_one() {
    let idle = error(Code::DeviceNotFound, &[("reason", "not_in_use")]);
    assert_eq!(
        cli(&idle).as_deref(),
        Some(
            "Only physical devices are connected, none is in use, and this call named none. List them with trail \
             devices list, ask the user which one if it is not clear, and call again with --device."
        )
    );
    let text = mcp(&idle).unwrap();
    assert!(text.contains("list_devices") && text.contains("its deviceId"), "{text}");
    // Nothing on at all, or a name that matches nothing, is another matter.
    assert_eq!(cli(&error(Code::DeviceNotFound, &[])), None);
}

#[test]
fn the_reason_detail_picks_the_guidance_and_the_daemon_text_never_leaks() {
    let locked = error(Code::DeviceNotReady, &[("reason", "device_locked")]);
    let text = cli(&locked).unwrap();
    assert!(text.contains("trail guide recovery"));
    assert!(mcp(&locked).unwrap().contains("skill://trail/references/recovery.md"));
    assert!(!text.contains("Daemon text"));
    assert!(text.contains("Never request, enter or store the PIN"));

    let unlocking = error(Code::DeviceNotReady, &[("reason", "device_unlocking")]);
    assert_eq!(
        cli(&unlocking).unwrap(),
        "The device was just unlocked and Trail is still preparing it. Retry this command in a few seconds."
    );
    assert!(mcp(&unlocking).unwrap().contains("Retry this tool"));
}

#[test]
fn what_only_a_simulator_has_says_so_instead_of_the_generic_message() {
    let failure = error(Code::CapabilityUnavailable, &[("reason", "ios_simulator_only")]);
    assert_eq!(
        cli(&failure).unwrap(),
        "Only iOS Simulators have this, and they run on a Mac. trail tools lists what a device supports. \
         Do not retry this command here."
    );
    assert!(mcp(&failure).unwrap().ends_with("Do not retry this tool here."));
}

#[test]
fn a_virtual_device_asked_to_be_used_points_to_turning_it_on() {
    let failure = error(Code::InvalidArgument, &[("reason", "physical_device_only")]);
    assert_eq!(
        cli(&failure).unwrap(),
        "Only a physical device is put in use this way. A simulator or emulator is ready once it is on: \
         trail devices start turns it on. Do not repeat this command for it."
    );
    assert!(mcp(&failure).unwrap().contains("start_device turns it on. Do not repeat this tool for it."));
}

#[test]
fn a_foldable_without_its_model_names_the_repair_that_downloads_it() {
    let missing = error(Code::CapabilityUnavailable, &[("reason", "model_unavailable")]);
    assert_eq!(
        cli(&missing).unwrap(),
        "This computer does not have the 3D model of this foldable. For an Android one, trail devices frame repair \
         --apply downloads its art and writes the emulator's configuration: ask the user first, then repeat this command."
    );
    assert!(mcp(&missing).unwrap().contains("repair_device_frame (apply: true"));
}

#[test]
fn a_capture_without_its_frame_points_to_an_export_without_it() {
    let missing = error(Code::CapabilityUnavailable, &[("reason", "frame_missing")]);
    assert_eq!(
        cli(&missing).as_deref(),
        Some(
            "The device's frame is not available for this Capture. Repeat this command with --no-framed to export the \
             screen alone; background, aspect and touches need the frame."
        )
    );
    assert!(mcp(&missing).unwrap().contains("Repeat this tool with framed: false"));
}

#[test]
fn a_disconnected_device_says_how_to_bring_it_back() {
    let gone = error(Code::DeviceNotReady, &[("reason", "device_disconnected")]);
    assert_eq!(
        cli(&gone).as_deref(),
        Some(
            "The device is no longer connected. Plug it back in, or reconnect it over Wi-Fi if it was set up for that \
             (trail devices wifi <device>, once, with the cable in). An Android device that is already paired, with \
             Wireless debugging on, reconnects without a cable: trail devices connect <ip:port>. Then retry this \
             command."
        )
    );
    let text = mcp(&gone).unwrap();
    assert!(text.contains("wifi_on_device") && text.contains("operation address"), "{text}");
    assert!(text.ends_with("Then retry this tool."), "{text}");
    // An action that may have reached the device is never told to be retried.
    let unknown = error(Code::ActionOutcomeUnknown, &[("reason", "device_disconnected")]);
    assert!(cli(&unknown).unwrap().contains("Do not repeat an action with an uncertain outcome"));
}

#[test]
fn an_emulator_that_closed_on_its_own_points_to_its_log() {
    let closed = error(Code::HostTransportUnavailable, &[("reason", "emulator_exited")]);
    let text = cli(&closed).unwrap();
    assert!(text.contains("trail-emulator.log") && text.ends_with("then repeat this command."), "{text}");
    assert!(mcp(&closed).unwrap().ends_with("then repeat this tool."));
}

#[test]
fn a_device_someone_else_uses_says_how_to_ask_for_it() {
    let other = error(Code::DeviceInUse, &[]);
    assert!(mcp(&other).unwrap().contains("take_over_device (toolset device, with confirm: true)"));
    assert!(cli(&other).unwrap().contains("trail devices take-over --confirm"));
    let own = error(Code::DeviceInUseByThisTrail, &[]);
    assert!(mcp(&own).unwrap().contains("release_device (toolset device, with confirm: true)"));
    assert!(cli(&own).unwrap().contains("trail devices release --confirm"));
}

#[test]
fn what_a_device_does_not_have_is_said_even_without_a_reason() {
    let unnamed = error(Code::CapabilityUnavailable, &[("capability", "rotationLock")]);
    let no_hinge = error(Code::CapabilityUnavailable, &[("reason", "device_not_foldable")]);
    for failure in [unnamed, no_hinge] {
        assert_eq!(
            cli(&failure).unwrap(),
            "This is not available on this device or this computer. trail tools lists what a device supports. \
             Do not repeat this command unchanged."
        );
        assert!(mcp(&failure).unwrap().ends_with("Do not repeat this tool unchanged."));
    }
    // A reason nobody wrote a text for may be temporary: it keeps the generic message.
    assert_eq!(cli(&error(Code::CapabilityUnavailable, &[("reason", "remote_access_disabled")])), None);
}

#[test]
fn a_runner_that_still_fails_after_its_reinstall_says_what_to_do() {
    for (code, reason, says) in [
        (Code::RunnerUnavailable, "runner_not_starting", "still does not start"),
        (Code::RunnerIncompatible, "runner_still_incompatible", "another Trail's build"),
        (Code::RunnerInstallFailed, "runner_install_refused", "refused to install Trail Helper"),
    ] {
        let direct = error(code, &[("reason", reason)]);
        let in_use = error(code, &[("reason", "use_failed"), ("failureReason", reason)]);
        for failure in [direct, in_use] {
            let text = cli(&failure).unwrap();
            assert!(text.contains(says), "{text}");
            assert!(text.contains("app.vivaz.trail.runner"));
            assert!(text.ends_with("retry this command."));
            assert!(mcp(&failure).unwrap().ends_with("retry this tool."));
            assert!(text.len() < 300);
        }
    }
}

#[test]
fn a_wifi_diagnostic_picks_the_guidance_in_each_surfaces_vocabulary() {
    let wireless = |diagnostic: &str| error(Code::HostTransportUnavailable, &[("diagnostic", diagnostic)]);
    let denied = cli(&wireless("adb_local_network_denied")).unwrap();
    assert!(denied.contains("Local Network"));
    assert!(denied.contains("adb kill-server"));
    assert!(!denied.contains("Daemon text"));

    let cable = wireless("wireless_needs_cable");
    assert!(mcp(&cable).unwrap().contains("wifi_on_device"));
    assert!(cli(&cable).unwrap().contains("trail devices wifi"));

    for diagnostic in ["wireless_route_timeout", "wireless_enable_failed", "wireless_invalid_address"] {
        assert!(mcp(&wireless(diagnostic)).unwrap().contains("connect_device"), "{diagnostic}");
        let text = cli(&wireless(diagnostic)).unwrap();
        assert!(text.contains("trail devices connect <ip:port>"));
        assert!(!text.contains("trail_"));
    }
    assert_eq!(cli(&wireless("pairing_rejected")), None);
}

#[test]
fn a_timeout_before_the_action_was_sent_says_repeating_it_is_safe() {
    let not_sent = error(Code::Timeout, &[("reason", "action_not_dispatched")]);
    let text = cli(&not_sent).unwrap();
    assert!(text.contains("nothing was sent"));
    assert!(!text.contains("Do not repeat"));
    assert!(mcp(&not_sent).unwrap().contains("repeating this tool is safe"));
    assert!(cli(&error(Code::Timeout, &[])).unwrap().contains("Do not repeat an action with an uncertain outcome"));
}

#[test]
fn a_capability_a_physical_device_lacks_says_why_and_not_to_retry() {
    let unsupported = |capability: &str| {
        error(Code::CapabilityUnavailable, &[("reason", "physical_unsupported"), ("capability", capability)])
    };
    let network = mcp(&unsupported("network")).unwrap();
    assert!(network.contains("HTTPS"));
    assert!(network.contains("Emulator"));
    assert!(network.contains("Do not retry this tool"));
    assert!(cli(&unsupported("camera")).unwrap().contains("(camera)"));
}

#[test]
fn log_archive_export_points_to_a_physical_iphone_on_both_surfaces() {
    let refused =
        error(Code::CapabilityUnavailable, &[("reason", "physical_unsupported"), ("capability", "logArchiveExport")]);
    for (surface, list) in [(Surface::CLI, "trail devices list"), (Surface::MCP, "list_devices")] {
        let expected = format!("Exporting a log archive requires a physical iPhone. Use {list} to find one.");
        assert_eq!(refused.guidance(&surface), Some(expected));
    }
}

#[test]
fn a_refused_screen_reader_cursor_move_points_at_next_and_previous() {
    let refused = error(
        Code::CapabilityUnavailable,
        &[("reason", "physical_unsupported"), ("capability", "screenReader"), ("operation", "cursor.move")],
    );
    let text = cli(&refused).unwrap();
    assert!(text.contains("next, previous, first or last"));
    assert!(!text.contains("simulator"));
}

#[test]
fn a_scroll_that_ran_out_says_why_and_what_to_do() {
    assert!(mcp(&error(Code::ScrollContainerNotFound, &[])).unwrap().contains("within"));
    let end = error(Code::TargetNotFound, &[("reason", "end_of_list")]);
    assert!(cli(&end).unwrap().contains("not in this list"));
    let limit = error(Code::TargetNotFound, &[("reason", "max_swipes")]);
    assert!(mcp(&limit).unwrap().contains("maxSwipes"));
    assert!(mcp(&error(Code::TargetNotFound, &[])).unwrap().contains("matches"));
}

#[test]
fn a_missing_entry_of_a_list_does_not_send_the_caller_to_the_screen() {
    let missing = error(Code::TargetNotFound, &[("reason", "not_listed")]);
    for surface in [Surface::MCP, Surface::CLI] {
        let text = missing.guidance(&surface).unwrap();
        assert!(text.contains("List again and repeat"), "{text}");
        assert!(!text.contains("snapshot") && !text.contains("screen"), "{text}");
        assert!(text.len() <= 300);
    }
}

#[test]
fn an_unconfirmed_export_points_to_a_read_on_each_surface() {
    let timeout = error(Code::Timeout, &[("reason", "capture_export_timeout")]);
    assert!(cli(&timeout).unwrap().contains("trail capture show"));
    let text = mcp(&timeout).unwrap();
    assert!(text.contains("get_capture"));
    assert!(text.contains("export ID"));
}

const LOOP_CODES: [Code; 8] = [
    Code::TargetNotFound,
    Code::TargetAmbiguous,
    Code::RunnerUnavailable,
    Code::Timeout,
    Code::ActionOutcomeUnknown,
    Code::DaemonUnavailable,
    Code::DeviceInUse,
    Code::DeviceInUseByThisTrail,
];

#[test]
fn the_loops_errors_each_have_their_own_short_guidance_on_both_surfaces() {
    for code in LOOP_CODES {
        let failure = error(code, &[]);
        for surface in [Surface::MCP, Surface::CLI] {
            let text = failure.guidance(&surface).unwrap();
            assert!(text.len() <= 300, "{code:?} {text}");
            assert!(!text.contains("Daemon text"));
            assert!(!text.contains("could not complete"));
        }
        assert!(!cli(&failure).unwrap().contains("trail_"));
    }
    let texts: HashSet<String> = LOOP_CODES.iter().filter_map(|code| mcp(&error(*code, &[]))).collect();
    assert_eq!(texts.len(), LOOP_CODES.len());
}

#[test]
fn an_app_in_front_is_named_and_with_none_known_no_id_is() {
    let known = error(Code::ApplicationNotForeground, &[("foregroundApplicationId", "com.other.app")]);
    let unknown = error(Code::ApplicationNotForeground, &[]);
    for surface in [Surface::MCP, Surface::CLI] {
        let named = known.guidance(&surface).unwrap();
        assert!(named.contains("com.other.app is in front"));
        assert!(named.len() <= 300);
        let blind = unknown.guidance(&surface).unwrap();
        assert!(!blind.contains("com."));
        assert!(blind.len() <= 300);
        assert!(!blind.contains("Daemon text"));
    }
    assert!(mcp(&known).unwrap().contains("launch_app (operation activate)"));
    let text = cli(&known).unwrap();
    assert!(text.contains("trail app activate"));
    assert!(!text.contains("trail_"));
}

#[test]
fn a_known_cause_or_an_unknown_reason_keeps_the_generic_answer() {
    let caused = TrailClientError::new(Code::TargetNotActionable, "x").cause(Code::RunnerUnavailable);
    assert_eq!(cli(&caused), None);
    assert_eq!(mcp(&error(Code::DeviceNotReady, &[("reason", "other")])), None);
}

#[test]
fn daemon_error_codes_cross_the_wire_boundary_unchanged() {
    let codes = [
        Code::DeviceNotFound,
        Code::DeviceNotReady,
        Code::ApplicationNotRunning,
        Code::ApplicationNotInstalled,
        Code::TargetNotFound,
        Code::TargetAmbiguous,
        Code::TargetNotActionable,
        Code::InputUnsupported,
        Code::ActionOutcomeUnknown,
        Code::RunnerIncompatible,
        Code::ClaimConflict,
        Code::DeviceControlConflict,
        Code::Cancelled,
        Code::Timeout,
        Code::SessionStale,
        Code::ObservationStale,
    ];
    for code in codes {
        let wire: trail_api::TrailError = serde_json::from_value(serde_json::json!({
            "code": code.as_str(),
            "message": "Safe matrix message.",
            "retryable": true,
            "correlationId": "corr-client-error-matrix",
            "details": [{ "key": "deviceId", "value": "ios-simulator:matrix" }],
            "causes": [code.as_str()],
        }))
        .unwrap();
        let mapped = TrailClientError::from(wire);
        assert_eq!(mapped.code, code);
        assert_eq!(mapped.correlation_id, "corr-client-error-matrix");
        assert_eq!(mapped.detail_value("deviceId"), Some("ios-simulator:matrix"));
        assert_eq!(mapped.details.len(), 1);
        assert_eq!(mapped.causes, [code]);
    }
}

#[test]
fn a_report_reads_code_message_safe_details_causes_and_correlation_id() {
    let failure =
        TrailClientError::new(Code::InvalidArgument, "The application does not register\n  the route of this URL.")
            .correlation_id("01KB7Q2M9X4T8VZ3N6HCRWAE5D")
            .detail("reason", "route_not_registered")
            .detail("selector", "SECRET")
            .detail("typedText", "SECRET")
            .detail("operation", "applications.open_url")
            .cause(Code::ApplicationNotRunning);
    let report = TrailErrorReport::new(&failure);
    assert_eq!(
        report.text(),
        "code: invalid_argument\n\
         message: The application does not register the route of this URL.\n\
         reason: route_not_registered\n\
         operation: applications.open_url\n\
         causes: application_not_running\n\
         correlationId: 01KB7Q2M9X4T8VZ3N6HCRWAE5D"
    );
    assert!(!report.text().contains("SECRET"));
}

#[test]
fn lines_appended_by_who_copies_the_report_come_after_its_own() {
    let report = TrailErrorReport { lines: vec![Line::new("code", "device_not_ready")] }
        .appending([Line::new("trail", "0.9.0 (412)")]);
    assert_eq!(report.text(), "code: device_not_ready\ntrail: 0.9.0 (412)");
}

#[test]
fn sensitive_keys_are_refused_by_name_and_by_fragment() {
    for key in ["pin", "value", "stderr", "authToken", "searchQuery", "userPassword"] {
        assert!(!TrailErrorReport::is_printable(key), "{key}");
    }
    for key in ["reason", "cause", "remediation", "candidateCount"] {
        assert!(TrailErrorReport::is_printable(key), "{key}");
    }
}

#[test]
fn the_report_keeps_long_values_whole_and_drops_the_placeholder_correlation_id() {
    let long = "x".repeat(500);
    let report = TrailErrorReport::new(&TrailClientError::new(Code::Internal, long.clone()));
    assert_eq!(report.text(), format!("code: internal\nmessage: {long}"));
}
