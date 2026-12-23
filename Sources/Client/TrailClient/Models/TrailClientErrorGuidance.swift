/// Trail-owned "what to do next" for a failure a person or an agent can act on, chosen by the
/// error's code, causes and safe `reason` detail (the daemon's own message is never reused).
///
/// One table for every surface: the MCP server and the CLI render the same guidance, each in
/// the vocabulary of its own surface (a tool name for MCP, a command for the CLI).
public struct TrailClientErrorGuidance: Sendable {
    /// How a surface names the things guidance points at.
    public struct Surface: Sendable {
        let listDevices: String
        let startDevice: String
        let capabilities: String
        /// How the surface brings an app to the front and reads which app is there.
        let activateApplication: String
        let applicationContext: String
        let snapshot: String
        let input: String
        let deviceSelection: String
        let recoveryReference: String
        /// What the failed call is called when guidance says to retry it.
        let call: String
        /// How the same call is repeated once the person confirmed it.
        let confirmation: String
        /// The surface's way to connect a paired device at its `IP address & Port`.
        let connectDevice: String
        /// The surface's way to turn the device's wireless connection on through the cable.
        let useOverWifi: String
        /// The surface's way to turn the screen reader on or off.
        let setScreenReader: String
        /// The surface's way to search places by text (before a trip).
        let searchPlaces: String
        /// The surface's way to release another agent's exclusive device control.
        let releaseDeviceControl: String
        let readCapture: String

        public static let mcp = Surface(
            listDevices: "list_devices",
            startDevice: "start_device",
            capabilities: "list_capabilities",
            activateApplication: "launch_app (operation activate)",
            applicationContext: "get_app (operation context)",
            snapshot: "snapshot",
            input: "tap or type_text",
            deviceSelection: "its deviceId",
            recoveryReference: "skill://trail/references/recovery.md",
            call: "this tool",
            confirmation: "confirm: true",
            connectDevice: "connect_device (operation address; toolset device, which set_toolsets turns on)",
            useOverWifi: "connect_device, operation wifi_on_device; toolset device, which set_toolsets turns on",
            setScreenReader: "set_screen_reader (toolset screen-reader, which set_toolsets turns on)",
            searchPlaces: "get_location (operation search)",
            releaseDeviceControl: "release_device_control (toolset device, with confirm: true)",
            readCapture: "get_capture"
        )

        public static let cli = Surface(
            listDevices: "trail devices list",
            startDevice: "trail devices start",
            capabilities: "trail tools",
            activateApplication: "trail app activate",
            applicationContext: "trail app context",
            snapshot: "trail snapshot",
            input: "trail tap or trail type",
            deviceSelection: "--device",
            recoveryReference: "trail guide recovery",
            call: "this command",
            confirmation: "--confirm",
            connectDevice: "trail devices connect <ip:port>",
            useOverWifi: "trail devices wifi",
            setScreenReader: "trail screen-reader",
            searchPlaces: "trail location search",
            releaseDeviceControl: "trail devices control release --confirm",
            readCapture: "trail capture show"
        )
    }

    /// Guidance for `error` on `surface`, or nil when the generic message is all there is.
    public static func text(for error: TrailClientError, surface: Surface) -> String? {
        // A batch refused before it ran: the message names the step, the tool and the argument, and
        // is written by the step decoder (never a value the caller sent).
        if error.code == .invalidArgument,
           error.details.contains(where: { $0.key == "step" }),
           error.details.contains(where: { $0.key == "tool" })
        {
            return error.message + " Nothing ran."
        }
        if error.code == .timeout,
           error.details.contains(where: { $0.key == "reason" && $0.value == "capture_export_timeout" })
        {
            return "The export may still be running. Use \(surface.readCapture) with the same capture ID or path "
                + "and check the export ID before starting another export."
        }
        if error.code == .timeout,
           error.details.contains(where: { $0.key == "reason" && $0.value == "action_not_dispatched" })
        {
            return "The screen could not be sampled in time and nothing was sent to the device, so "
                + "repeating \(surface.call) is safe. If it keeps failing, this device samples the screen "
                + "too slowly for a visual wait: use signal semantic."
        }
        if error.code == .deviceNotReady, error.causes.isEmpty,
           error.details.first(where: { $0.key == "reason" }) == nil
        {
            return "The device is not running or not ready yet. \(surface.listDevices) shows its state: "
                + "start a stopped one with \(surface.startDevice); if it is starting, retry in a few seconds."
        }
        if error.code == .inputUnsupported,
           error.details.first(where: { $0.key == "reason" })?.value == "screen_reader_active"
        {
            // A physical iPhone with VoiceOver on: a fill through the reader is not supported.
            return "VoiceOver is on, and a field cannot be filled through it on this device. Turn VoiceOver off with "
                + "\(surface.setScreenReader), then retry \(surface.call)."
        }
        if error.code == .inputUnsupported,
           error.details.first(where: { $0.key == "reason" })?.value == "ios_simulator_voiceover_touch_unsupported"
        {
            return "Touch gestures with VoiceOver require iOS 27 or later. Turn VoiceOver off on this simulator "
                + "with \(surface.setScreenReader), then retry \(surface.call)."
        }
        if error.code == .inputUnsupported, error.causes.isEmpty {
            return "This device does not take that input. iOS has no physical back: tap the app's own "
                + "back button (often accessibilityIdentifier BackButton) or swipe from the left edge. "
                + "\(surface.capabilities) lists what each device supports."
        }
        if error.code == .targetNotActionable, error.causes.isEmpty {
            return "The element is there but cannot take the action now: it may be disabled, off "
                + "screen, or covered (a tab bar, a keyboard, an overlay). Read the frame in "
                + "\(surface.snapshot), scroll it into view or dismiss what covers it, then retry."
        }
        if error.code == .applicationNotForeground, error.causes.isEmpty,
           error.details.first(where: { $0.key == "reason" }) == nil
        {
            // `foregroundApplicationId` is only there when the daemon observed another app in
            // front; without it, the message does not guess one.
            if let front = error.details.first(where: { $0.key == "foregroundApplicationId" })?.value {
                return "\(front) is in front, not the app this call targets. Bring the target forward with "
                    + "\(surface.activateApplication), or target \(front) instead, then retry."
            }
            return "The app this call targets is not in front. Bring it forward with "
                + "\(surface.activateApplication), then retry; \(surface.applicationContext) shows what is in front."
        }
        if error.code == .capabilityUnavailable,
           error.details.first(where: { $0.key == "reason" })?.value == "setup_already_running"
        {
            let platform = error.details.first(where: { $0.key == "platform" })?.value ?? "this platform"
            return "A setup for \(platform) is already running with a different request, and nothing new "
                + "started. Let it finish (read the platform setup status) or cancel it, then retry \(surface.call)."
        }
        if error.code == .screenReaderStateMismatch {
            let expected = error.details.first(where: { $0.key == "expected" })?.value
            return "Nothing ran: the screen reader is not in the state this call expects. "
                + "Turn it \(expected ?? "on or off") once with \(surface.setScreenReader) (Trail never does it by itself), "
                + "or drop the expectation. \(surface.listDevices) shows the reader state."
        }
        if error.code == .systemOverlayPresent {
            return "A system surface (a permission or system dialog) covers the app, so the app's own "
                + "elements cannot be reached. Its elements are in \(surface.snapshot) like any other: "
                + "decide with the user what to do (Trail never acts on it by itself), then act on one "
                + "of them with \(surface.input), by its identifier or its text."
        }
        if error.code == .scrollContainerNotFound {
            return "Nothing on this screen is known to scroll, so Trail did not swipe blind. Read "
                + "\(surface.snapshot): if a list is there, pass its id as `within`; if the screen does not "
                + "scroll, the element is not on it."
        }
        if error.code == .targetNotFound,
           let reason = error.details.first(where: { $0.key == "reason" })?.value
        {
            switch reason {
            case "end_of_list":
                return "The list ended without the element: it is not in this list. Check the query "
                    + "against \(surface.snapshot), or the screen you are on, before retrying."
            case "max_swipes":
                return "The element did not come into view within the swipe limit. Raise maxSwipes, "
                    + "or give the direction if you know where it is."
            default:
                break
            }
        }
        if error.code == .deviceControlConflict {
            let holder = error.details.first(where: { $0.key == "holderName" })?.value ?? "Another agent"
            return "\(holder) currently controls this device. Wait for it to finish, or ask the "
                + "user before releasing control with \(surface.releaseDeviceControl)."
        }
        if let runner = runnerGuidance(for: error, surface: surface) {
            return runner
        }
        if let loop = loopGuidance(for: error.code, surface: surface) {
            return loop
        }
        if error.code == .confirmationRequired {
            // Summaries are sentences; the line below adds its own period.
            let rawSummary = error.details.first(where: { $0.key == "summary" })?.value
            let summary = rawSummary.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
            let everyCall = error.details.first { $0.key == "scope" }?.value == "everyCall"
            return "Nothing ran, it needs the user's confirmation first: \(summary ?? "this changes the device"). "
                + "Do what does not need it, then ask the user to confirm it and repeat \(surface.call) with "
                + "\(surface.confirmation)."
                + (everyCall
                    ? " It asks every time."
                    : " The confirmation holds until the device Session ends.")
        }
        if error.code == .deviceAmbiguous {
            return "More than one device is running and this call named none. List them with "
                + "\(surface.listDevices), ask the user which one if it is not clear, and call again with "
                + "\(surface.deviceSelection)."
        }
        if let diagnostic = error.details.first(where: { $0.key == "diagnostic" })?.value,
           let wireless = wirelessGuidance(diagnostic: diagnostic, surface: surface)
        {
            return wireless
        }
        let reason = error.details.first { $0.key == "reason" }?.value
        switch reason {
        case "device_locked":
            return "The device is locked. Stop and ask the owner to unlock it privately. "
                + "Never request, enter or store the PIN. Check app focus and read a fresh snapshot before continuing. "
                + "More in \(surface.recoveryReference)."
        case "device_unlocking":
            return "The device was just unlocked and Trail is still preparing it. "
                + "Retry \(surface.call) in a few seconds."
        case "physical_unsupported":
            // Permanent for the device: without this case MCP said only "Trail could not
            // complete the tool call", while the CLI showed why.
            let capability = error.details.first { $0.key == "capability" }?.value
            if capability == "network" {
                return "Trail does not intercept network traffic on a physical Android device: Android's proxy "
                    + "setting applies to every app on the phone, so HTTPS would stop working in all of them. "
                    + "Capture traffic on an Android Emulator instead. Do not retry \(surface.call) on this device."
            }
            // The reader itself works on the device; only pointing its cursor at a spot does not (an element on
            // every physical iPhone, a point on iOS 26, B24). Sending the person to a simulator was wrong advice.
            let operation = error.details.first { $0.key == "operation" }?.value
            if capability == "screenReader", operation == "cursor.move" {
                return "The screen reader works on this device, but its cursor cannot be moved to that target from "
                    + "here. Move it with the reader's next, previous, first or last commands instead. Do not retry "
                    + "\(surface.call) on this device."
            }
            return "This is not available on a physical device"
                + (capability.map { " (\($0))" } ?? "")
                + ". Use a simulator or emulator for it. Do not retry \(surface.call) on this device."
        case "location_no_route":
            return "Trail found no road from the device's position to that place in this mode, so no trip "
                + "started. Pick another mode or another place: \(surface.searchPlaces) lists the "
                + "candidates near the device."
        case "location_place_not_found":
            return "No place matched that destination, so no trip started. Try a more specific text, "
                + "or choose from the results of \(surface.searchPlaces) and use its coordinates or id."
        case "location_origin_unknown":
            return "The device has no position to start from. Teleport it to a point first (set_location "
                + "or `trail location set`), then start the trip again."
        case "location_geo_unavailable":
            return "The map service is not reachable now, so places and roads cannot be resolved. "
                + "Retry \(surface.call) in a few seconds; a destination given as coordinates still needs it for the road."
        case "location_geo_throttled":
            return "The map service is limiting requests. Wait about a minute, then retry \(surface.call); "
                + "do not repeat it in a loop."
        default:
            return nil
        }
    }
}

extension TrailClientErrorGuidance {
    /// What to do when the Android Runner still fails after Trail installed it again, by the
    /// failure's `reason`; a device use that settled as failed carries it as `failureReason`.
    /// Ahead of the loop's generic "not answering": retrying alone does not fix these.
    static func runnerGuidance(for error: TrailClientError, surface: Surface) -> String? {
        let reason = error.details.first { $0.key == "reason" }?.value
        let named = reason == "use_failed" ? error.details.first { $0.key == "failureReason" }?.value : reason
        switch named {
        case "runner_not_starting":
            return "Trail Helper (app.vivaz.trail.runner) still does not start after Trail installed it again. "
                + "Another Trail or a person may be replacing it: close the other Trail using this device, or "
                + "uninstall Trail Helper from it, then retry \(surface.call)."
        case "runner_still_incompatible":
            return "Trail Helper (app.vivaz.trail.runner) on this device is still another Trail's build after "
                + "Trail installed its own. Close the other Trail using this device, or uninstall Trail Helper "
                + "from it, then retry \(surface.call)."
        case "runner_install_refused":
            return "The device refused to install Trail Helper (app.vivaz.trail.runner). Allow installs over USB "
                + "or adb, free some storage, or uninstall Trail Helper from it, then retry \(surface.call)."
        default:
            return nil
        }
    }

    /// What to do after a Wi‑Fi connection or pairing failed, by its stable diagnostic code.
    static func wirelessGuidance(diagnostic: String, surface: Surface) -> String? {
        switch diagnostic {
        case "adb_local_network_denied":
            return "macOS did not let the adb server reach the local network (\"No route to host\"), or the "
                + "device is not on this Mac's network. Allow Local Network for Trail in System Settings > "
                + "Privacy & Security > Local Network, run `adb kill-server` once so the server restarts with "
                + "that permission (Trail never stops it), check that the device is on the same Wi-Fi network, "
                + "then retry \(surface.call)."
        case "wireless_needs_cable":
            return "Use over Wi-Fi turns the device's wireless connection on through the USB cable (wireless "
                + "debugging on Android, the Wi-Fi switches on an iPhone), and this device has no usable cable "
                + "route now. Plug it in and retry \(surface.call) (\(surface.useOverWifi))."
        case "wireless_enable_failed":
            return "The device did not take wireless debugging from the cable. Check it is on the same Wi-Fi "
                + "network as this Mac, or turn Wireless debugging on in Developer options yourself and use "
                + "\(surface.connectDevice) with the IP address & port its screen shows."
        case "wireless_route_timeout":
            return "Wireless debugging is on, but the device announced no network route in time. Check it is "
                + "on the same Wi-Fi network, then use \(surface.connectDevice) with the IP address & port its "
                + "Wireless debugging screen shows."
        case "wireless_invalid_address", "wireless_connection_address_needed":
            return "Give the device's address as IPv4:port or [IPv6]:port: the \"IP address & Port\" its "
                + "Wireless debugging screen shows (\(surface.connectDevice))."
        default:
            return nil
        }
    }
}

extension TrailClientErrorGuidance {
    /// The errors an agent meets while driving a screen. Each has its own text and next step,
    /// never the generic message; every text stays under 300 bytes.
    static func loopGuidance(for code: TrailClientErrorCode, surface: Surface) -> String? {
        switch code {
        case .targetNotFound:
            return "Nothing on this screen matches that target. Read \(surface.snapshot) and use the "
                + "id, role or text it shows; the app may also be on another screen."
        case .targetAmbiguous:
            return "More than one element matches that target. Add a role or an index, or use the id "
                + "of the one you mean from \(surface.snapshot)."
        case .runnerUnavailable:
            return "The helper that drives the app is not answering. Check the device with \(surface.listDevices). "
                + "Read the screen again before continuing. Do not repeat an action with an uncertain outcome."
        case .timeout:
            return "The device did not respond in time. Check the current screen with \(surface.snapshot). "
                + "Do not repeat an action with an uncertain outcome."
        case .actionOutcomeUnknown:
            return "The action may have happened. Check the result with \(surface.snapshot). "
                + "Do not repeat an action with an uncertain outcome."
        case .daemonUnavailable:
            return "Trail's background service is not reachable. Open the Trail app or retry in a "
                + "few seconds; \(surface.listDevices) works again once it is back."
        case .deviceControlConflict:
            return "Another agent currently controls this device. Wait for it to finish, or ask the "
                + "user before releasing control with \(surface.releaseDeviceControl)."
        default:
            return nil
        }
    }
}

extension TrailClientError {
    /// The shared "what to do next" for this failure on `surface`, when Trail has one.
    public func guidance(for surface: TrailClientErrorGuidance.Surface) -> String? {
        TrailClientErrorGuidance.text(for: self, surface: surface)
    }
}
