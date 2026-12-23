import Foundation
import TrailLogging
import MCP
import TrailClient

/// Trail skills share their files across all surfaces:
/// the MCP server lists them as resources, `trail guide` prints one, and the skill installer
/// writes them to disk, so what an agent reads never depends on where it reads it.
public enum TrailSkill {
    public struct File: Equatable, Sendable {
        /// Path inside the skill directory, such as `SKILL.md` or `references/recovery.md`.
        public let path: String
        public let markdown: String

        let package: String

        init(path: String, markdown: String, package: String = TrailSkill.name) {
            self.path = path
            self.markdown = markdown
            self.package = package
        }

        public var uri: String {
            TrailSkill.uriPrefix + (topic.map { "references/\($0).md" } ?? "SKILL.md")
        }
    }

    public static let name = "trail"
    static let uriPrefix = "skill://trail/"

    /// Topics a person or an agent can ask for by name, in reading order.
    public static let topics = guides.compactMap(\.topic) + ["commands"]

    /// All guides and the command map generated from this build.
    public static func files() -> [File] {
        files(client: catalogClient())
    }

    static func files(client: any TrailMCPClient) -> [File] {
        guides + [File(path: "references/commands.md", markdown: commandsReference(client: client))]
    }

    /// Look up an embedded entry without constructing the tool catalog.
    public static func markdown(topic: String?) -> String? {
        if topic == "commands" { return commandsReference(client: catalogClient()) }
        return guides.first { $0.topic == topic }?.markdown
    }

    /// A client that only builds the catalog: listing tools never calls the daemon.
    private static func catalogClient() -> TrailClient {
        TrailClient(
            configuration: .developmentDefault(environment: [:]),
            clientKind: .mcp,
            clientInstanceID: "trail-skill"
        )
    }

    /// The `trail` CLI command group that does what each MCP tool does.
    static let cliCommands: [String: String] = [
        "list_devices": "trail devices list",
        "start_device": "trail devices start",
        "stop_device": "trail devices stop|restart",
        "get_device_model": "trail devices model",
        "show_device": "trail devices show",
        "get_device_frame": "trail devices frame diagnose",
        "repair_device_frame": "trail devices frame repair",
        "connect_device": "trail devices wifi|connect",
        "disconnect_device": "trail devices disconnect [--device]",
        "restart_adb_server": "trail doctor --fix adb-server --confirm",
        "list_sessions": "trail sessions",
        "probe_session": "trail session probe",
        "get_screen": "trail screen info|protected",
        "take_screenshot": "trail screen image",
        "snapshot": "trail snapshot",
        "tap": "trail tap",
        "double_tap": "trail double-tap",
        "long_press": "trail long-press",
        "swipe": "trail swipe",
        "drag": "trail drag",
        "pinch": "trail pinch",
        "type_text": "trail type",
        "fill": "trail fill",
        "clear_text": "trail clear-text",
        "press_key": "trail press-key <key> [--modifier shift|control|option|command]",
        "press_button": "trail press-button",
        "go_home": "trail home",
        "go_back": "trail back",
        "open_app_switcher": "trail app-switcher",
        "shake": "trail shake",
        "scroll": "trail scroll",
        "wait_for_screen_change": "trail wait screen-change",
        "wait_for_settled": "trail wait settled",
        "wait_for_element": "trail wait element",
        "run_batch": "trail batch run <file|-> [--env NAME=value] [--env-file <path>] [--confirm]",
        "get_batch": "trail batch show <batchId>",
        "assert_element": "trail assert element <until> <query>",
        "wait_for_state_change": "trail observe",
        "probe_stream": "trail stream",
        "get_fold": "trail fold",
        "set_fold": "trail fold",
        "rotate_device": "trail rotate",
        "get_rotation_lock": "trail rotation",
        "set_rotation_lock": "trail rotation",
        "forget_device": "trail devices forget <device>",
        "delete_device": "trail devices delete <device> [--confirm]",
        "use_device": "trail devices use <device>",
        "release_device": "trail devices release <device> [--confirm]",
        "take_over_device": "trail devices take-over <device> [--confirm]",
        "get_device_control": "trail devices control [--device <device>]",
        "release_device_control": "trail devices control release [--device <device>] [--confirm]",
        "get_device_preferences": "trail devices wifi-on-plug",
        "set_device_preferences": "trail devices wifi-on-plug on|off",
        "list_captures": "trail capture list",
        "get_capture": "trail capture show",
        "capture_screen": "trail capture image|video",
        "transfer_capture": "trail capture import|export",
        "delete_capture": "trail capture delete",
        "get_capture_settings": "trail capture settings",
        "set_capture_settings": "trail capture settings --device-sound on|off",
        "list_crashes": "trail crash list",
        "get_crash": "trail crash show",
        "list_apps": "trail app list",
        "get_app": "trail app context|icon|info",
        "launch_app": "trail app launch|activate",
        "terminate_app": "trail app terminate",
        "install_app": "trail app install [--launch]",
        "open_url": "trail app open-url",
        "select_app": "trail app select",
        "erase_app": "trail app uninstall|reset|clear-data [--confirm]",
        "export_app": "trail app export",
        "get_daemon_status": "trail daemon",
        "get_remote_access": "trail remote",
        "enable_remote_access": "trail remote enable",
        "pair_remote_client": "trail remote pair|allow|resume",
        "disable_remote_access": "trail remote",
        "remove_remote_client": "trail remote",
        "get_network_sharing": "trail network-sharing status",
        "set_network_sharing": "trail network-sharing enable|add-domain|remove-domain|remove-device",
        "invite_network_sharing_device": "trail network-sharing add-device",
        "disable_network_sharing": "trail network-sharing disable",
        "run_doctor": "trail doctor",
        "get_platform_setup": "trail setup status|catalog|license <platform> <id>|detect",
        "start_platform_setup": "trail setup start <platform> --confirm [--accept-license <id>…] [--component platform-tools]",
        "cancel_platform_setup": "trail setup cancel <platform>",
        "export_diagnostics": "trail diagnostics export",
        "get_quit_settings": "trail quit-settings",
        "set_quit_settings": "trail quit-settings",
        "list_capabilities": "trail tools",
        "list_toolsets": "trail integrations toolsets get",
        "set_toolsets": "trail integrations toolsets set",
        "get_logs": "trail logs",
        "export_logs": "trail logs export --archive <dir> [--lookback <s>]",
        "sample_performance": "trail performance",
        "get_app_data": "trail app-data",
        "list_deep_links": "trail app links",
        "save_deep_link": "trail app links",
        "delete_deep_link": "trail app links",
        "get_accessibility_tree": "trail accessibility tree|hit-test",
        "get_accessibility_settings": "trail accessibility settings",
        "set_accessibility_settings": "trail accessibility set|restore [--confirm]",
        "restart_accessibility_service": "trail accessibility restart-service [--confirm]",
        "get_location": "trail location get | search <query> | places | trip status",
        "set_location": "trail location set --latitude --longitude [--confirm] | clear",
        "save_location_place": "trail location place save | pin | unpin",
        "delete_location_place": "trail location place delete <id>",
        "control_location_trip": "trail location trip start <lat,lon | text> --mode <mode> [--place-id <id>] [--confirm] | pause | resume | stop | configure --mode <mode>",
        "list_permissions": "trail permissions",
        "set_permission": "trail permissions",
        "reset_permissions": "trail permissions",
        "get_simulator_services": "trail simulator",
        "set_simulator_services": "trail simulator",
        "restore_simulator_services": "trail simulator",
        "get_biometrics": "trail biometrics",
        "set_biometric_enrollment": "trail biometrics",
        "respond_biometric_prompt": "trail biometrics",
        "get_screen_reader": "trail screen-reader",
        "set_screen_reader": "trail screen-reader [--confirm]",
        "perform_screen_reader_action": "trail screen-reader [--confirm]",
        "get_clipboard": "trail clipboard",
        "set_clipboard": "trail clipboard [--confirm]",
        "get_scenario": "trail scenario validate|show|schema",
        "run_scenario": "trail scenario run [--confirm]",
        "cancel_scenario": "trail scenario cancel [<run-id>]",
        "get_command_link": "trail cli status",
        "set_command_link": "trail cli install|remove",
        "get_regional_settings": "trail regional",
        "set_regional_settings": "trail regional",
        "get_network_proxy": "trail network",
        "set_network_proxy": "trail network",
        "get_network_traffic": "trail network",
        "set_network_traffic": "trail network",
        "list_network_flows": "trail network",
        "get_network_condition": "trail network",
        "set_network_condition": "trail network",
        "export_network_flows": "trail network",
        "get_react_native": "trail rn",
        "connect_react_native": "trail rn",
        "get_microphone": "trail microphone get",
        "set_microphone": "trail microphone set <source>",
        "get_sound_output": "trail sound",
        "set_sound_output": "trail sound mute|unmute|output|agents",
        "list_microphone_presets": "trail microphone presets list --app <app>",
        "save_microphone_preset": "trail microphone presets save <source> --app <app> --name <name>",
        "delete_microphone_preset": "trail microphone presets delete <id> --app <app> --confirm",
        "get_camera": "trail camera",
        "set_camera_source": "trail camera",
        "reset_camera_runtime": "trail camera",
        "confirm_camera_active": "trail camera",
    ]

    /// Every tool of the catalog with whether it only reads and its CLI command, grouped by toolset:
    /// built from the catalog, so it lists exactly what this Trail has. One line per tool.
    static func commandsReference(client: any TrailMCPClient) -> String {
        let definitions = TrailMCPToolCatalog.current(
            client: client,
            environmentDeviceID: nil,
            logger: TrailLogger(.mcp, "skill")
        )
        var lines = [
            "# Commands",
            "",
            "MCP tools and related `trail` commands by toolset. Check the operation before acting. Erase data only when the task asks for it. Use `confirm: true` or `--confirm` only for an effect the person agreed to.",
            "MCP lists the toolsets that are on in this session. Check `list_toolsets` and turn on what the task needs with `set_toolsets`, without asking. CLI commands are independent of MCP selection.",
        ]
        var listed = Set<String>()
        for toolset in TrailToolset.allCases {
            let names = Set(toolset.toolNames)
            let tools = definitions.filter { names.contains($0.tool.name) }
            guard !tools.isEmpty else { continue }
            lines += ["", "## \(toolset.rawValue)", ""]
            lines += tools.map(line(for:))
            listed.formUnion(tools.map(\.tool.name))
        }
        let other = definitions.filter { !listed.contains($0.tool.name) }
        if !other.isEmpty {
            lines += ["", "## other", ""]
            lines += other.map(line(for:))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func line(for definition: TrailMCPToolDefinition) -> String {
        let tool = definition.tool
        let kind: String
        if tool.annotations.readOnlyHint == true {
            kind = "read"
        } else if irreversiblePrefixes.contains(where: tool.name.hasPrefix) {
            kind = "erases"
        } else {
            kind = "changes"
        }
        let cli = cliCommands[tool.name].map { " → `\($0)`" } ?? ""
        return "- `\(tool.name)` (\(kind))\(cli)"
    }

    /// Tools that only do what cannot be undone (D2 class 1) start with one of these verbs.
    private static let irreversiblePrefixes = ["erase_", "delete_", "forget_"]
}
