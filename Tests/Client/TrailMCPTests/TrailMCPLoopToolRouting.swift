import MCP

@testable import TrailMCP

/// The loop tools are one tool per verb (`tap`, `fill`, `wait_for_settled`, ...). Many tests drive
/// them with the shape of one input action (`action` with `scope` and `kind`) or one wait (`policy`
/// with `mode`); these helpers turn that shape into the verb's flat arguments and call the verb's
/// own tool, so the tests still go through the published tools and their schemas.

/// `kind` of an input action to the tool that publishes it.
private let inputToolByKind: [String: String] = [
    "tap": "tap", "doubleTap": "double_tap", "longPress": "long_press", "swipe": "swipe",
    "drag": "drag", "pinch": "pinch", "type": "type_text", "fill": "fill", "clear": "clear_text",
    "pressKey": "press_key", "pressButton": "press_button", "home": "go_home", "back": "go_back",
    "appSwitcher": "open_app_switcher", "shake": "shake",
]

private let physicalOnlyKinds: Set<String> = [
    "swipe", "drag", "pressKey", "pressButton", "home", "back", "appSwitcher", "shake",
]

/// One definition that routes `action: {scope, kind, ...}` to the verb's tool.
func legacyInputDefinitions(
    client: any TrailMCPClient,
    environmentDeviceID: String?,
    observations: TrailMCPObservationMemory = TrailMCPObservationMemory()
) -> [TrailMCPToolDefinition] {
    let tools = InputTool.definitions(
        client: client,
        environmentDeviceID: environmentDeviceID,
        observations: observations
    )
    return [
        TrailMCPToolDefinition(
            tool: tools[0].tool,
            handler: { arguments in
                guard case .object(var action)? = arguments["action"],
                    case .string(let kind)? = action["kind"],
                    case .string(let scope)? = action["scope"],
                    let name = inputToolByKind[kind],
                    let tool = tools.first(where: { $0.tool.name == name })
                else {
                    throw TrailMCPArgumentError(message: "Input action requires valid scope and kind discriminators.")
                }
                if (scope == "element" && physicalOnlyKinds.contains(kind))
                    || (scope == "physical" && (kind == "fill" || kind == "clear"))
                {
                    throw TrailMCPArgumentError(message: "Unsupported input scope and kind combination.")
                }
                action.removeValue(forKey: "scope")
                action.removeValue(forKey: "kind")
                var flat = arguments
                flat.removeValue(forKey: "action")
                flat.merge(action) { current, _ in current }
                return try await tool.handler(flat)
            }
        )
    ]
}

/// One definition that routes `policy: {mode, ...}` (and `element`) to the wait's tool.
func legacySynchronizationDefinitions(
    client: any TrailMCPClient,
    environmentDeviceID: String?,
    observations: TrailMCPObservationMemory = TrailMCPObservationMemory()
) -> [TrailMCPToolDefinition] {
    let tools = SynchronizationTool.definitions(
        client: client,
        environmentDeviceID: environmentDeviceID,
        observations: observations
    )
    let byMode = [
        "change": "wait_for_screen_change", "settled": "wait_for_settled", "element": "wait_for_element",
    ]
    return [
        TrailMCPToolDefinition(
            tool: tools[0].tool,
            handler: { arguments in
                guard case .object(var policy)? = arguments["policy"],
                    case .string(let mode)? = policy["mode"],
                    let name = byMode[mode],
                    let tool = tools.first(where: { $0.tool.name == name })
                else {
                    throw TrailMCPArgumentError(message: "policy.mode must be change, settled or element.")
                }
                policy.removeValue(forKey: "mode")
                // `wait_for_screen_change` takes no quiet window; send only what the verb takes.
                if mode != "settled" { policy.removeValue(forKey: "quietWindowMilliseconds") }
                var flat = arguments
                flat.removeValue(forKey: "policy")
                flat.merge(policy) { current, _ in current }
                if case .object(let element)? = flat.removeValue(forKey: "element") {
                    flat.merge(element) { current, _ in current }
                }
                return try await tool.handler(flat)
            }
        )
    ]
}
