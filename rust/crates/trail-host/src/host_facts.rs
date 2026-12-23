//! Facts about the host the daemon reports at start and checks before it serves.

use std::path::Path;

#[cfg(windows)]
static LOG: trail_logging::Logger = trail_logging::Logger::new(trail_logging::Area::Daemon, "host-facts");

/// Whether this host can run the daemon's loopback transport: this crate has its state files, locks
/// and signals.
pub fn daemon_transport_available() -> bool {
    cfg!(any(unix, windows))
}

/// The operating system's own description of its version, such as `Version 26.3 (Build 25D125)`;
/// `None` when the host does not say.
pub fn operating_system_version_string() -> Option<String> {
    if cfg!(target_os = "macos") {
        let text = std::fs::read_to_string(Path::new("/System/Library/CoreServices/SystemVersion.plist")).ok()?;
        let version = plist_string(&text, "ProductVersion")?;
        let build = plist_string(&text, "ProductBuildVersion")?;
        return Some(format!("Version {version} (Build {build})"));
    }
    other_system_version()
}

#[cfg(windows)]
fn other_system_version() -> Option<String> {
    trail_windows::system_version().map(|version| format!("Windows {version}"))
}

#[cfg(not(windows))]
fn other_system_version() -> Option<String> {
    let release = std::fs::read_to_string("/proc/sys/kernel/osrelease").ok()?;
    Some(format!("Linux {}", release.trim()))
}

/// Whether this computer has a GPU to draw with. True where the host is not asked: only Windows runs
/// on computers without one and names a stand-in instead.
pub fn has_gpu() -> bool {
    #[cfg(windows)]
    return trail_windows::has_gpu().unwrap_or_else(|error| {
        LOG.debug("Could not read the graphics adapters", &[("error", trail_logging::LogValue::error(&error))]);
        true
    });
    #[cfg(not(windows))]
    true
}

/// The name the person gave this computer, such as `Ada's MacBook Pro`: what the host shows other
/// devices on the network. `None` when the host does not say.
pub fn computer_name() -> Option<String> {
    let name = host_computer_name()?;
    let name = name.trim();
    (!name.is_empty()).then(|| name.to_owned())
}

#[cfg(target_os = "macos")]
fn host_computer_name() -> Option<String> {
    let preferences = plist::Value::from_file("/Library/Preferences/SystemConfiguration/preferences.plist").ok()?;
    let system = preferences.as_dictionary()?.get("System")?.as_dictionary()?.get("System")?.as_dictionary()?;
    system.get("ComputerName")?.as_string().map(str::to_owned)
}

#[cfg(windows)]
fn host_computer_name() -> Option<String> {
    std::env::var("COMPUTERNAME").ok()
}

#[cfg(all(unix, not(target_os = "macos")))]
fn host_computer_name() -> Option<String> {
    std::fs::read_to_string("/proc/sys/kernel/hostname").ok()
}

/// This computer's name on the local network, such as `ada-mac.local`: it stays when the address
/// changes. `None` when the host does not say.
pub fn local_host_name() -> Option<String> {
    let name = host_local_host_name()?;
    let name = name.trim();
    (!name.is_empty()).then(|| format!("{name}.local").to_lowercase())
}

#[cfg(target_os = "macos")]
fn host_local_host_name() -> Option<String> {
    let preferences = plist::Value::from_file("/Library/Preferences/SystemConfiguration/preferences.plist").ok()?;
    let network = preferences.as_dictionary()?.get("System")?.as_dictionary()?.get("Network")?.as_dictionary()?;
    network.get("HostNames")?.as_dictionary()?.get("LocalHostName")?.as_string().map(str::to_owned)
}

/// The `.local` name exists only while something answers for it: on Linux, Avahi.
#[cfg(target_os = "linux")]
fn host_local_host_name() -> Option<String> {
    if !Path::new("/run/avahi-daemon/pid").exists() {
        return None;
    }
    let name = host_computer_name()?;
    // Avahi announces the first label of a full name.
    name.trim().split('.').next().map(str::to_owned)
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn host_local_host_name() -> Option<String> {
    None
}

/// The text of `<key>key</key><string>…</string>` in an XML property list.
fn plist_string(text: &str, key: &str) -> Option<String> {
    let marker = format!("<key>{key}</key>");
    let after = &text[text.find(&marker)? + marker.len()..];
    let start = after.find("<string>")? + "<string>".len();
    let end = after[start..].find("</string>")? + start;
    Some(after[start..end].trim().to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_property_list_string_is_read_by_its_key() {
        let text = "<dict>\n\t<key>ProductBuildVersion</key>\n\t<string>25D125</string>\n\t<key>ProductVersion</key>\n\t<string>26.3</string>\n</dict>";
        assert_eq!(plist_string(text, "ProductVersion").as_deref(), Some("26.3"));
        assert_eq!(plist_string(text, "ProductBuildVersion").as_deref(), Some("25D125"));
        assert_eq!(plist_string(text, "Missing"), None);
    }
}
