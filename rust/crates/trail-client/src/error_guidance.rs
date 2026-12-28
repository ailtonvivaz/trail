//! Trail-owned "what to do next" for a failure a person or an agent can act on, chosen by the error's
//! code, causes and safe `reason` detail (the daemon's own message is never reused).
//!
//! One table for every surface: the MCP server and the CLI render the same guidance, each in the
//! vocabulary of its own surface (a tool name for MCP, a command for the CLI).

use crate::{TrailClientError, TrailClientErrorCode as Code};
use trail_base::THIS_HOST;

/// How a surface names the things guidance points at.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Surface {
    pub list_devices: &'static str,
    pub start_device: &'static str,
    pub capabilities: &'static str,
    /// How the surface brings an app to the front and reads which app is there.
    pub activate_application: &'static str,
    pub application_context: &'static str,
    pub snapshot: &'static str,
    pub input: &'static str,
    pub device_selection: &'static str,
    pub recovery_reference: &'static str,
    /// What the failed call is called when guidance says to retry it.
    pub call: &'static str,
    /// How the same call is repeated once the person confirmed it.
    pub confirmation: &'static str,
    /// The surface's way to connect a paired device at its `IP address & Port`.
    pub connect_device: &'static str,
    /// The surface's way to turn the device's wireless connection on through the cable.
    pub use_over_wifi: &'static str,
    /// The surface's way to turn the screen reader on or off.
    pub set_screen_reader: &'static str,
    /// The surface's way to search places by text (before a trip).
    pub search_places: &'static str,
    /// The surface's way to release another agent's exclusive device control.
    pub release_device_control: &'static str,
    /// The surface's way to take a device over from another Trail on this computer.
    pub take_over_device: &'static str,
    /// The surface's way to stop using a device.
    pub release_device: &'static str,
    pub read_capture: &'static str,
    /// The surface's way to download an Android device's art.
    pub repair_frame: &'static str,
    /// How an export leaves the device's frame out.
    pub without_frame: &'static str,
}

impl Surface {
    pub const MCP: Self = Self {
        list_devices: "list_devices",
        start_device: "start_device",
        capabilities: "list_capabilities",
        activate_application: "launch_app (operation activate)",
        application_context: "get_app (operation context)",
        snapshot: "snapshot",
        input: "tap or type_text",
        device_selection: "its deviceId",
        recovery_reference: "skill://trail/references/recovery.md",
        call: "this tool",
        confirmation: "confirm: true",
        connect_device: "connect_device (operation address; toolset device, which set_toolsets turns on)",
        use_over_wifi: "connect_device, operation wifi_on_device; toolset device, which set_toolsets turns on",
        set_screen_reader: "set_screen_reader (toolset screen-reader, which set_toolsets turns on)",
        search_places: "get_location (operation search)",
        release_device_control: "release_device_control (toolset device, with confirm: true)",
        take_over_device: "take_over_device (toolset device, with confirm: true)",
        release_device: "release_device (toolset device, with confirm: true)",
        read_capture: "get_capture",
        repair_frame: "repair_device_frame (apply: true; toolset device, which set_toolsets turns on)",
        without_frame: "framed: false",
    };
    pub const CLI: Self = Self {
        list_devices: "trail devices list",
        start_device: "trail devices start",
        capabilities: "trail tools",
        activate_application: "trail app activate",
        application_context: "trail app context",
        snapshot: "trail snapshot",
        input: "trail tap or trail type",
        device_selection: "--device",
        recovery_reference: "trail guide recovery",
        call: "this command",
        confirmation: "--confirm",
        connect_device: "trail devices connect <ip:port>",
        use_over_wifi: "trail devices wifi <device>",
        set_screen_reader: "trail screen-reader",
        search_places: "trail location search",
        release_device_control: "trail devices control release --confirm",
        take_over_device: "trail devices take-over --confirm",
        release_device: "trail devices release --confirm",
        read_capture: "trail capture show",
        repair_frame: "trail devices frame repair --apply",
        without_frame: "--no-framed",
    };
}

pub struct TrailClientErrorGuidance;

impl TrailClientErrorGuidance {
    /// Guidance for `error` on `surface`, or `None` when the generic message is all there is.
    pub fn text(error: &TrailClientError, surface: &Surface) -> Option<String> {
        let code = error.code;
        let detail = |key: &str| error.detail_value(key);
        let has = |key: &str, value: &str| error.details.iter().any(|d| d.key == key && d.value == value);
        let Surface {
            list_devices,
            start_device,
            capabilities,
            activate_application,
            application_context,
            snapshot,
            input,
            device_selection,
            recovery_reference,
            call,
            confirmation,
            connect_device,
            use_over_wifi,
            set_screen_reader,
            search_places,
            release_device_control,
            take_over_device: _,
            release_device: _,
            read_capture,
            repair_frame,
            without_frame,
        } = *surface;
        // A batch refused before it ran: the message names the step, the tool and the argument, and is
        // written by the step decoder (never a value the caller sent).
        if code == Code::InvalidArgument && detail("step").is_some() && detail("tool").is_some() {
            return Some(format!("{} Nothing ran.", error.message));
        }
        if code == Code::Timeout && has("reason", "capture_export_timeout") {
            return Some(format!(
                "The export may still be running. Use {read_capture} with the same capture ID or path \
                 and check the export ID before starting another export."
            ));
        }
        if code == Code::Timeout && has("reason", "action_not_dispatched") {
            return Some(format!(
                "The screen could not be sampled in time and nothing was sent to the device, so \
                 repeating {call} is safe. If it keeps failing, this device samples the screen \
                 too slowly for a visual wait: use signal semantic."
            ));
        }
        if code == Code::DeviceNotReady && error.causes.is_empty() && detail("reason").is_none() {
            return Some(format!(
                "The device is not running or not ready yet. {list_devices} shows its state: \
                 start a stopped one with {start_device}; if it is starting, retry in a few seconds."
            ));
        }
        if code == Code::InputUnsupported && detail("reason") == Some("screen_reader_active") {
            // A physical iPhone with VoiceOver on: a fill through the reader is not supported.
            return Some(format!(
                "VoiceOver is on, and a field cannot be filled through it on this device. Turn VoiceOver off \
                 with {set_screen_reader}, then retry {call}."
            ));
        }
        if code == Code::InputUnsupported && detail("reason") == Some("ios_simulator_voiceover_touch_unsupported") {
            return Some(format!(
                "Touch gestures with VoiceOver require iOS 27 or later. Turn VoiceOver off on this simulator \
                 with {set_screen_reader}, then retry {call}."
            ));
        }
        if code == Code::InputUnsupported && error.causes.is_empty() {
            return Some(format!(
                "This device does not take that input. iOS has no physical back: tap the app's own \
                 back button (often accessibilityIdentifier BackButton) or swipe from the left edge. \
                 {capabilities} lists what each device supports."
            ));
        }
        if code == Code::TargetNotActionable && error.causes.is_empty() {
            return Some(format!(
                "The element is there but cannot take the action now: it may be disabled, off \
                 screen, or covered (a tab bar, a keyboard, an overlay). Read the frame in \
                 {snapshot}, scroll it into view or dismiss what covers it, then retry."
            ));
        }
        if code == Code::ApplicationNotForeground && error.causes.is_empty() && detail("reason").is_none() {
            // `foregroundApplicationId` is only there when the daemon observed another app in front;
            // without it, the message does not guess one.
            return Some(match detail("foregroundApplicationId") {
                Some(front) => format!(
                    "{front} is in front, not the app this call targets. Bring the target forward with \
                     {activate_application}, or target {front} instead, then retry."
                ),
                None => format!(
                    "The app this call targets is not in front. Bring it forward with \
                     {activate_application}, then retry; {application_context} shows what is in front."
                ),
            });
        }
        if code == Code::CapabilityUnavailable && detail("reason") == Some("setup_already_running") {
            let platform = detail("platform").unwrap_or("this platform");
            return Some(format!(
                "A setup for {platform} is already running with a different request, and nothing new \
                 started. Let it finish (read the platform setup status) or cancel it, then retry {call}."
            ));
        }
        if code == Code::CapabilityUnavailable
            && error.causes.is_empty()
            && matches!(detail("reason"), None | Some("device_not_foldable"))
        {
            return Some(format!(
                "This is not available on this device or this computer. {capabilities} lists what a device supports. \
                 Do not repeat {call} unchanged."
            ));
        }
        if code == Code::ScreenReaderStateMismatch {
            let expected = detail("expected").unwrap_or("on or off");
            return Some(format!(
                "Nothing ran: the screen reader is not in the state this call expects. \
                 Turn it {expected} once with {set_screen_reader} (Trail never does it by itself), \
                 or drop the expectation. {list_devices} shows the reader state."
            ));
        }
        if code == Code::SystemOverlayPresent {
            return Some(format!(
                "A system surface (a permission or system dialog) covers the app, so the app's own \
                 elements cannot be reached. Its elements are in {snapshot} like any other: \
                 decide with the user what to do (Trail never acts on it by itself), then act on one \
                 of them with {input}, by its identifier or its text."
            ));
        }
        if code == Code::ScrollContainerNotFound {
            return Some(format!(
                "Nothing on this screen is known to scroll, so Trail did not swipe blind. Read \
                 {snapshot}: if a list is there, pass its id as `within`; if the screen does not \
                 scroll, the element is not on it."
            ));
        }
        if code == Code::TargetNotFound {
            match detail("reason") {
                Some("end_of_list") => {
                    return Some(format!(
                        "The list ended without the element: it is not in this list. Check the query \
                         against {snapshot}, or the screen you are on, before retrying."
                    ));
                }
                Some("max_swipes") => {
                    return Some(
                        "The element did not come into view within the swipe limit. Raise maxSwipes, \
                         or give the direction if you know where it is."
                            .to_owned(),
                    );
                }
                // An entry of one of Trail's lists, not an element: reading the screen would not help.
                Some("not_listed") => {
                    return Some(format!(
                        "Trail has nothing with that name or ID: it may be mistyped or already gone. \
                         List again and repeat {call} with a name or ID from the list."
                    ));
                }
                _ => {}
            }
        }
        if code == Code::DeviceControlConflict {
            let holder = detail("holderName").unwrap_or("Another agent");
            return Some(format!(
                "{holder} currently controls this device. Wait for it to finish, or ask the \
                 user before releasing control with {release_device_control}."
            ));
        }
        if let Some(runner) = Self::runner_guidance(error, surface) {
            return Some(runner);
        }
        if let Some(guidance) = Self::loop_guidance(code, surface) {
            return Some(guidance);
        }
        if code == Code::ConfirmationRequired {
            // Summaries are sentences; the line below adds its own period.
            let summary = detail("summary").map(|s| s.strip_suffix('.').unwrap_or(s));
            let summary = summary.unwrap_or("this changes the device");
            let lasts = if detail("scope") == Some("everyCall") {
                " It asks every time."
            } else {
                " The confirmation holds until the device Session ends."
            };
            return Some(format!(
                "Nothing ran, it needs the user's confirmation first: {summary}. Do what does not need it, \
                 then ask the user to confirm it and repeat {call} with {confirmation}.{lasts}"
            ));
        }
        if code == Code::DeviceAmbiguous {
            return Some(format!(
                "More than one device is running and this call named none. List them with \
                 {list_devices}, ask the user which one if it is not clear, and call again with \
                 {device_selection}."
            ));
        }
        if code == Code::DeviceNotFound && detail("reason") == Some("not_in_use") {
            return Some(format!(
                "Only physical devices are connected, none is in use, and this call named none. List \
                 them with {list_devices}, ask the user which one if it is not clear, and call again with \
                 {device_selection}."
            ));
        }
        if let Some(wireless) = detail("diagnostic").and_then(|d| Self::wireless_guidance(d, surface)) {
            return Some(wireless);
        }
        match detail("reason")? {
            "device_locked" => Some(format!(
                "The device is locked. Stop and ask the owner to unlock it privately. \
                 Never request, enter or store the PIN. Check app focus and read a fresh snapshot before continuing. \
                 More in {recovery_reference}."
            )),
            "device_unlocking" => Some(format!(
                "The device was just unlocked and Trail is still preparing it. \
                 Retry {call} in a few seconds."
            )),
            "device_disconnected" => Some(format!(
                "The device is no longer connected. Plug it back in, or reconnect it over Wi-Fi if it was set up \
                 for that ({use_over_wifi}, once, with the cable in). An Android device that is already paired, with \
                 Wireless debugging on, reconnects without a cable: {connect_device}. Then retry {call}."
            )),
            "physical_unsupported" => {
                // Permanent for the device.
                let capability = detail("capability");
                if capability == Some("logArchiveExport") {
                    return Some(format!(
                        "Exporting a log archive requires a physical iPhone. Use {list_devices} to find one."
                    ));
                }
                if capability == Some("network") {
                    return Some(format!(
                        "Trail does not intercept network traffic on a physical Android device: Android's proxy \
                         setting applies to every app on the phone, so HTTPS would stop working in all of them. \
                         Capture traffic on an Android Emulator instead. Do not retry {call} on this device."
                    ));
                }
                // The reader itself works on the device; only pointing its cursor at a spot does not.
                if capability == Some("screenReader") && detail("operation") == Some("cursor.move") {
                    return Some(format!(
                        "The screen reader works on this device, but its cursor cannot be moved to that target from \
                         here. Move it with the reader's next, previous, first or last commands instead. Do not retry \
                         {call} on this device."
                    ));
                }
                let named = capability.map(|c| format!(" ({c})")).unwrap_or_default();
                Some(format!(
                    "This is not available on a physical device{named}. Use a simulator or emulator for it. \
                     Do not retry {call} on this device."
                ))
            }
            "emulator_exited" => Some(format!(
                "The Android Emulator closed before Android started. The reason is in trail-emulator.log, in \
                 the AVD's folder: a full disk or a missing system image, for example. Fix it, then \
                 repeat {call}."
            )),
            "model_unavailable" => Some(format!(
                "This computer does not have the 3D model of this foldable. For an Android one, {repair_frame} downloads \
                 its art and writes the emulator's configuration: ask the user first, then repeat {call}."
            )),
            "frame_missing" => Some(format!(
                "The device's frame is not available for this Capture. Repeat {call} with {without_frame} to export \
                 the screen alone; background, aspect and touches need the frame."
            )),
            "ios_simulator_only" => Some(format!(
                "Only iOS Simulators have this, and they run on a Mac. {capabilities} lists what a device supports. \
                 Do not retry {call} here."
            )),
            "physical_device_only" => Some(format!(
                "Only a physical device is put in use this way. A simulator or emulator is ready once it is on: \
                 {start_device} turns it on. Do not repeat {call} for it."
            )),
            "location_no_route" => Some(format!(
                "Trail found no road from the device's position to that place in this mode, so no trip \
                 started. Pick another mode or another place: {search_places} lists the \
                 candidates near the device."
            )),
            "location_place_not_found" => Some(format!(
                "No place matched that destination, so no trip started. Try a more specific text, \
                 or choose from the results of {search_places} and use its coordinates or id."
            )),
            "location_origin_unknown" => Some(
                "The device has no position to start from. Teleport it to a point first (set_location \
                 or `trail location set`), then start the trip again."
                    .to_owned(),
            ),
            "location_geo_unavailable" => Some(format!(
                "The map service is not reachable now, so places and roads cannot be resolved. \
                 Retry {call} in a few seconds; a destination given as coordinates still needs it for the road."
            )),
            "location_geo_throttled" => Some(format!(
                "The map service is limiting requests. Wait about a minute, then retry {call}; \
                 do not repeat it in a loop."
            )),
            _ => None,
        }
    }

    /// What to do when the Android Runner still fails after Trail installed it again, by the failure's
    /// `reason`; a device use that settled as failed carries it as `failureReason`. Ahead of the
    /// loop's generic "not answering": retrying alone does not fix these.
    pub fn runner_guidance(error: &TrailClientError, surface: &Surface) -> Option<String> {
        let reason = error.detail_value("reason");
        let named = if reason == Some("use_failed") { error.detail_value("failureReason") } else { reason };
        let call = surface.call;
        match named? {
            "runner_not_starting" => Some(format!(
                "Trail Helper (app.vivaz.trail.runner) still does not start after Trail installed it again. \
                 Another Trail or a person may be replacing it: close the other Trail using this device, or \
                 uninstall Trail Helper from it, then retry {call}."
            )),
            "runner_still_incompatible" => Some(format!(
                "Trail Helper (app.vivaz.trail.runner) on this device is still another Trail's build after \
                 Trail installed its own. Close the other Trail using this device, or uninstall Trail Helper \
                 from it, then retry {call}."
            )),
            "runner_install_refused" => Some(format!(
                "The device refused to install Trail Helper (app.vivaz.trail.runner). Allow installs over USB \
                 or adb, free some storage, or uninstall Trail Helper from it, then retry {call}."
            )),
            _ => None,
        }
    }

    /// What to do after a Wi‑Fi connection or pairing failed, by its stable diagnostic code.
    pub fn wireless_guidance(diagnostic: &str, surface: &Surface) -> Option<String> {
        let Surface { call, use_over_wifi, connect_device, .. } = *surface;
        match diagnostic {
            "adb_local_network_denied" => Some(format!(
                "macOS did not let the adb server reach the local network (\"No route to host\"), or the \
                 device is not on {THIS_HOST}'s network. Allow Local Network for Trail in System Settings > \
                 Privacy & Security > Local Network, run `adb kill-server` once so the server restarts with \
                 that permission (Trail never stops it), check that the device is on the same Wi-Fi network, \
                 then retry {call}."
            )),
            "wireless_needs_cable" => Some(format!(
                "Use over Wi-Fi turns the device's wireless connection on through the USB cable (wireless \
                 debugging on Android, the Wi-Fi switches on an iPhone), and this device has no usable cable \
                 route now. Plug it in and retry {call} ({use_over_wifi})."
            )),
            "wireless_enable_failed" => Some(format!(
                "The device did not take wireless debugging from the cable. Check it is on the same Wi-Fi \
                 network as {THIS_HOST}, or turn Wireless debugging on in Developer options yourself and use \
                 {connect_device} with the IP address & port its screen shows."
            )),
            "wireless_route_timeout" => Some(format!(
                "Wireless debugging is on, but the device announced no network route in time. Check it is \
                 on the same Wi-Fi network, then use {connect_device} with the IP address & port its \
                 Wireless debugging screen shows."
            )),
            "wireless_invalid_address" | "wireless_connection_address_needed" => Some(format!(
                "Give the device's address as IPv4:port or [IPv6]:port: the \"IP address & Port\" its \
                 Wireless debugging screen shows ({connect_device})."
            )),
            _ => None,
        }
    }

    /// The errors an agent meets while driving a screen. Each has its own text and next step, never the
    /// generic message; every text stays under 300 bytes.
    pub fn loop_guidance(code: Code, surface: &Surface) -> Option<String> {
        let Surface { snapshot, list_devices, release_device_control, take_over_device, release_device, .. } = *surface;
        match code {
            Code::TargetNotFound => Some(format!(
                "Nothing on this screen matches that target. Read {snapshot} and use the \
                 id, role or text it shows; the app may also be on another screen."
            )),
            Code::TargetAmbiguous => Some(format!(
                "More than one element matches that target. Add a role or an index, or use the id \
                 of the one you mean from {snapshot}."
            )),
            Code::RunnerUnavailable => Some(format!(
                "The helper that drives the app is not answering. Check the device with {list_devices}. \
                 Read the screen again before continuing. Do not repeat an action with an uncertain outcome."
            )),
            Code::Timeout => Some(format!(
                "The device did not respond in time. Check the current screen with {snapshot}. \
                 Do not repeat an action with an uncertain outcome."
            )),
            Code::ActionOutcomeUnknown => Some(format!(
                "The action may have happened. Check the result with {snapshot}. \
                 Do not repeat an action with an uncertain outcome."
            )),
            Code::DaemonUnavailable => Some(format!(
                "Trail's background service is not reachable. Open the Trail app or retry in a \
                 few seconds; {list_devices} works again once it is back."
            )),
            Code::DeviceControlConflict => Some(format!(
                "Another agent currently controls this device. Wait for it to finish, or ask the \
                 user before releasing control with {release_device_control}."
            )),
            Code::DeviceInUse => Some(format!(
                "Another Trail on this computer is using this device. Use another one from {list_devices}, \
                 or ask the user before taking it over with {take_over_device}."
            )),
            Code::DeviceInUseByThisTrail => Some(format!(
                "An agent, a command or an app of this Trail is using this device. Wait for it to finish, \
                 or ask the user before stopping it with {release_device}."
            )),
            _ => None,
        }
    }
}

impl TrailClientError {
    /// The shared "what to do next" for this failure on `surface`, when Trail has one.
    pub fn guidance(&self, surface: &Surface) -> Option<String> {
        TrailClientErrorGuidance::text(self, surface)
    }
}
