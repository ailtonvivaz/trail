import Foundation
import MCP
import TrailClient

// Toolsets in the MCP server: which published tools belong to which `TrailToolset`, the one-line
// English summaries the model reads, and the live state of what a session publishes. The ids and
// the saved settings live in `TrailClient` (Desktop, CLI and daemon share them); the tool names and
// the MCP text live here.

/// Everything the model is told about toolsets, kept next to the mapping.
enum TrailMCPToolsets {
    /// What to do about a toolset that is off: the same sentence in the instructions, `list_toolsets`,
    /// `list_capabilities` and the error of a call to a tool whose toolset is off.
    static let howToEnable =
        "Ask the user, then call set_toolsets (enable: [ids]); or use the CLI (`trail <area> …`), which always has every command."

    /// What happens after `set_toolsets`.
    static let reloadNote =
        "The tool list reloads in clients that support list_changed (Claude Code); otherwise the change applies in the next session."

    /// What a session whose toolsets are fixed by `trail mcp --toolset` says instead of `howToEnable`.
    static let pinnedNote =
        "This session's toolsets are fixed by `trail mcp --toolset` and do not change; set_toolsets only changes the saved setting other sessions follow."

    /// The instructions line when the daemon did not answer at start: the session publishes `basic`
    /// and catches up when it answers, so nothing is claimed off.
    static let unknownLine =
        "Trail could not read the toolsets at start: this session publishes basic until it does, and the tool list reloads then. list_toolsets shows what is on now."

    /// The ids, for messages.
    static var ids: String { TrailToolset.allCases.map(\.rawValue).joined(separator: ", ") }

    /// The instructions line for the toolsets that are off in a session; nil when none is.
    static func offLine(enabled: Set<TrailToolset>) -> String? {
        let off = TrailToolset.allCases.filter { !enabled.contains($0) && $0 != .basic }
        guard !off.isEmpty else { return nil }
        let list = off.map { "\($0.rawValue) (\($0.summary))" }.joined(separator: "; ")
        return "Toolsets off in this session, their tools are not listed: \(list). \(howToEnable)"
    }

    /// The toolset a tool belongs to; every published tool is in exactly one.
    static func toolset(containing toolName: String) -> TrailToolset? {
        owners[toolName]
    }

    private static let owners: [String: TrailToolset] = {
        var result: [String: TrailToolset] = [:]
        for toolset in TrailToolset.allCases {
            for name in toolset.toolNames { result[name] = toolset }
        }
        return result
    }()
}

extension TrailToolset {
    /// One English line: what the toolset adds. Shown in the server instructions, `list_toolsets`
    /// and `list_capabilities`.
    var summary: String {
        switch self {
        case .basic:
            "the loop (snapshot, gestures, waits, batches, assertions, screenshot), devices and apps; always on"
        case .device:
            "device sessions and ownership, wireless, fold, rotation, permissions, biometrics, region, accessibility settings, erase/export app"
        case .inspector:
            "accessibility tree, app data, deep links, clipboard"
        case .screenReader:
            "screen reader: read and drive VoiceOver/TalkBack"
        case .locationCamera:
            "simulated location, place search, trips, saved places, camera and microphone sources, sound output"
        case .network:
            "proxy, traffic, flows, network conditions, network sharing, React Native"
        case .logs:
            "app logs, crashes, performance, waits for state changes"
        case .capture:
            "videos (with device sound) and the capture library and its settings, scenarios"
        case .advanced:
            "Trail itself: daemon, doctor, platform setup, diagnostics, quit settings, stream, remote access, command link, Simulator services"
        }
    }

    /// Android wireless pairing tools: published only while `TrailClientFeatures.androidWirelessPairing`
    /// is on, so the toolset never lists a tool the catalog does not have.
    private static let pairingToolNames: [String] =
        TrailClientFeatures.androidWirelessPairing ? ["get_pairing", "cancel_pairing"] : []

    /// The published tools of this toolset, in listing order.
    var toolNames: [String] {
        switch self {
        case .basic:
            [
                "snapshot",
                "tap", "double_tap", "long_press", "swipe", "drag", "pinch",
                "type_text", "fill", "clear_text",
                "press_key", "press_button", "go_home", "go_back", "open_app_switcher", "shake",
                "scroll",
                "wait_for_screen_change", "wait_for_settled", "wait_for_element",
                "run_batch", "get_batch", "assert_element",
                "take_screenshot",
                "list_devices", "start_device", "stop_device", "use_device", "get_screen",
                "list_apps", "get_app", "launch_app", "terminate_app", "install_app", "open_url", "select_app",
                "list_capabilities", "list_toolsets", "set_toolsets",
            ]
        case .device:
            [
                "list_sessions", "probe_session",
                "release_device", "take_over_device", "get_device_control", "release_device_control",
                "forget_device", "delete_device",
                "get_device_preferences", "set_device_preferences",
                "get_device_model", "get_device_frame", "repair_device_frame", "show_device",
                "get_fold", "set_fold",
                "rotate_device", "get_rotation_lock", "set_rotation_lock",
                "connect_device",
            ] + Self.pairingToolNames + [
                "disconnect_device", "restart_adb_server",
                "erase_app", "export_app",
                "list_permissions", "set_permission", "reset_permissions",
                "get_biometrics", "set_biometric_enrollment", "respond_biometric_prompt",
                "get_regional_settings", "set_regional_settings",
                "get_accessibility_settings", "set_accessibility_settings", "restart_accessibility_service",
            ]
        case .inspector:
            [
                "get_accessibility_tree", "get_app_data",
                "list_deep_links", "save_deep_link", "delete_deep_link",
                "get_clipboard", "set_clipboard",
            ]
        case .screenReader:
            ["get_screen_reader", "set_screen_reader", "perform_screen_reader_action"]
        case .locationCamera:
            [
                "get_location", "set_location", "save_location_place", "delete_location_place",
                "control_location_trip",
                "get_camera", "set_camera_source", "reset_camera_runtime", "confirm_camera_active",
                "get_microphone", "set_microphone",
                "get_sound_output", "set_sound_output",
                "list_microphone_presets", "save_microphone_preset", "delete_microphone_preset",
            ]
        case .network:
            [
                "get_network_proxy", "set_network_proxy", "get_network_traffic", "set_network_traffic",
                "list_network_flows", "export_network_flows",
                "get_network_condition", "set_network_condition",
                "get_network_sharing", "set_network_sharing", "invite_network_sharing_device",
                "disable_network_sharing",
                "get_react_native", "connect_react_native",
            ]
        case .logs:
            [
                "get_logs", "export_logs", "list_crashes", "get_crash", "sample_performance",
                "wait_for_state_change",
            ]
        case .capture:
            [
                "list_captures", "get_capture", "capture_screen", "transfer_capture", "delete_capture",
                "get_capture_settings", "set_capture_settings",
                "get_scenario", "run_scenario", "cancel_scenario",
            ]
        case .advanced:
            [
                "get_daemon_status", "run_doctor", "get_platform_setup", "start_platform_setup",
                "cancel_platform_setup", "export_diagnostics",
                "get_quit_settings", "set_quit_settings", "probe_stream",
                "get_remote_access", "enable_remote_access", "pair_remote_client", "disable_remote_access",
                "remove_remote_client",
                "get_command_link", "set_command_link",
                "get_simulator_services", "set_simulator_services", "restore_simulator_services",
            ]
        }
    }
}

/// What the current MCP session publishes, set by the server around every tool call so the toolset
/// tools report the session rather than the saved setting (they differ in a pinned session, and
/// for a moment after the setting changes). Nil outside a server (CLI catalog, direct handler tests):
/// the tools then read the daemon's saved setting.
struct TrailMCPSessionToolsets: Equatable, Sendable {
    let enabled: Set<TrailToolset>
    /// Fixed by `trail mcp --toolset`: the session never follows the saved setting.
    let pinned: Bool

    @TaskLocal static var current: TrailMCPSessionToolsets?
}

/// The tools a server publishes right now: the catalog filtered by the enabled toolsets, plus the
/// selection's explicit tools. `tools/list` and `tools/call` read it, so a change of toolsets takes
/// effect without restarting the server.
actor TrailMCPToolPublication {
    private let catalog: [TrailMCPToolDefinition]
    private let selection: TrailMCPToolSelection
    private var enabled: Set<TrailToolset>
    private var published: [TrailMCPToolDefinition]
    private var publishedByName: [String: TrailMCPToolDefinition]
    private let catalogNames: Set<String>
    private var clientInitialized = false

    init(
        catalog: [TrailMCPToolDefinition],
        selection: TrailMCPToolSelection,
        enabled: Set<TrailToolset>
    ) {
        self.catalog = catalog
        self.selection = selection
        let enabled = enabled.union([.basic])
        self.enabled = enabled
        self.catalogNames = Set(catalog.map(\.tool.name))
        let published = TrailMCPToolCatalog.published(catalog, selection: selection, enabled: enabled)
        self.published = published
        self.publishedByName = Dictionary(uniqueKeysWithValues: published.map { ($0.tool.name, $0) })
    }

    /// Publishes exactly `definitions`, whatever the toolsets say (a server built around fixed tools).
    init(fixed definitions: [TrailMCPToolDefinition]) {
        self.init(
            catalog: definitions,
            selection: TrailMCPToolSelection(includesAll: true),
            enabled: Set(TrailToolset.allCases)
        )
    }

    var tools: [Tool] { published.map(\.tool) }

    var enabledToolsets: Set<TrailToolset> { enabled }

    var session: TrailMCPSessionToolsets {
        TrailMCPSessionToolsets(enabled: enabled, pinned: selection.isPinned)
    }

    func definition(named name: String) -> TrailMCPToolDefinition? {
        publishedByName[name]
    }

    /// The off toolset of a tool that exists but is not published, to tell the caller how to get it.
    func disabledToolset(containing name: String) -> TrailToolset? {
        guard catalogNames.contains(name), publishedByName[name] == nil else { return nil }
        return TrailMCPToolsets.toolset(containing: name)
    }

    /// Whether `enabled` changed what is published.
    func update(enabled newValue: Set<TrailToolset>) -> Bool {
        let value = newValue.union([.basic])
        guard value != enabled else { return false }
        enabled = value
        recompute()
        return true
    }

    /// A `list_changed` notification is only sent once the client has initialized.
    var isClientInitialized: Bool { clientInitialized }

    func markClientInitialized() {
        clientInitialized = true
    }

    private func recompute() {
        published = TrailMCPToolCatalog.published(catalog, selection: selection, enabled: enabled)
        publishedByName = Dictionary(uniqueKeysWithValues: published.map { ($0.tool.name, $0) })
    }
}
