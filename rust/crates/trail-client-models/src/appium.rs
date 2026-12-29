//! The text of the saved Appium servers and devices, the same for the CLI and the MCP server.

use trail_api as api;

pub fn appium_servers_summary(list: &api::AppiumServersResponse) -> String {
    if list.servers.is_empty() {
        return "No Appium server is saved.".to_owned();
    }
    let lines: Vec<String> = list
        .servers
        .iter()
        .map(|server| match &server.username {
            Some(username) => format!("{} {} (user {username})", server.name, server.url),
            None => format!("{} {}", server.name, server.url),
        })
        .collect();
    lines.join("\n")
}

pub fn appium_server_check_summary(name: &str, check: &api::AppiumServerCheckResponse) -> String {
    match check.credentials {
        api::AppiumCredentials::Accepted => format!("{name} answers and accepts the access key."),
        api::AppiumCredentials::ProvedOnlyByASession => {
            format!("{name} answers. Only starting a device proves the access key.")
        }
    }
}

pub fn appium_devices_summary(list: &api::AppiumDevicesResponse) -> String {
    if list.devices.is_empty() {
        return "No Appium device is saved.".to_owned();
    }
    let lines: Vec<String> = list
        .devices
        .iter()
        .map(|device| {
            let state = match (&device.session, &device.end_reason) {
                (Some(session), _) => match session.closes_in_seconds {
                    Some(left) => format!("on for {} s, closes in {left} s without use", session.open_for_seconds),
                    None => format!("on for {} s, working", session.open_for_seconds),
                },
                (None, Some(reason)) => format!("off: {reason}"),
                (None, None) => "off".to_owned(),
            };
            format!("{} [{}] on {}: {state}", device.name, device.device_id, device.server)
        })
        .collect();
    lines.join("\n")
}
