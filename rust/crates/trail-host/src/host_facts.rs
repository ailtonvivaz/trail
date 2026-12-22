//! Facts about the host the daemon reports at start and checks before it serves.

use std::path::Path;

/// Whether this host can run the daemon's loopback transport: its state files, locks and signals
/// exist only on Unix hosts.
pub fn daemon_transport_available() -> bool {
    cfg!(unix)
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
    let release = std::fs::read_to_string("/proc/sys/kernel/osrelease").ok()?;
    Some(format!("Linux {}", release.trim()))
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
