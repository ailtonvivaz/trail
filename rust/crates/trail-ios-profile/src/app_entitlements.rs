use std::path::Path;

use plist::{Dictionary, Value};
use trail_ios_toolchain::{LOG, read_property_list};
use trail_logging::LogValue;

use crate::MachOReader;
use crate::override_store::boolean;

/// What a Simulator app's executable says about its build: Debug or Release, and the link domains
/// it declares. The Simulator does not keep entitlements in the code signature (an ad-hoc
/// signature carries none); Xcode embeds them in the executable's `__TEXT,__entitlements` section.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SimulatorAppEntitlements {
    /// A Debug build. Xcode never puts `get-task-allow` in a Simulator app's entitlements, so the
    /// executable tells: an Xcode 16+ Debug build (`ENABLE_DEBUG_DYLIB`, on by default) is a stub
    /// that links `@rpath/<Executable>.debug.dylib`. The link is read, never the file: installing
    /// over an app merges the bundles, so a Release build installed over a Debug one keeps the old
    /// `.debug.dylib` on disk. Debug when linked or `get-task-allow`; Release otherwise (a Debug
    /// build made with `ENABLE_DEBUG_DYLIB=NO` reads as Release); `None` when unreadable.
    pub debuggable: Option<bool>,
    /// The hosts of `com.apple.developer.associated-domains` declared as `applinks:`.
    pub link_domains: Vec<String>,
}

impl SimulatorAppEntitlements {
    pub fn unknown() -> Self {
        Self { debuggable: None, link_domains: Vec::new() }
    }

    pub fn from_property_list(list: &Dictionary) -> Self {
        let domains: Option<Vec<&str>> = list
            .get("com.apple.developer.associated-domains")
            .and_then(Value::as_array)
            .and_then(|domains| domains.iter().map(Value::as_string).collect());
        let mut link_domains: Vec<String> = Vec::new();
        for entry in domains.unwrap_or_default() {
            // "applinks:example.com?mode=developer": the host only, each one once.
            let host = entry
                .strip_prefix("applinks:")
                .and_then(|rest| rest.split('?').find(|part| !part.is_empty()));
            if let Some(host) = host
                && !link_domains.iter().any(|known| known == host)
            {
                link_domains.push(host.to_owned());
            }
        }
        Self {
            debuggable: Some(list.get("get-task-allow").and_then(boolean).unwrap_or(false)),
            link_domains,
        }
    }

    /// Reads the bundle's executable; unknown when it cannot be read (logged). Blocks.
    pub fn read(bundle: &Path) -> Self {
        let info = read_property_list(&bundle.join("Info.plist"));
        let executable = info.as_ref().and_then(|info| info.get("CFBundleExecutable")?.as_string());
        let Some(executable) = executable else {
            LOG.debug("Entitlements skipped: no executable", &[("path", LogValue::private(bundle.display()))]);
            return Self::unknown();
        };
        let path = bundle.join(executable);
        let data = match std::fs::read(&path) {
            Ok(data) => data,
            Err(error) => {
                LOG.debug(
                    "Entitlements unreadable",
                    &[("path", LogValue::private(path.display())), ("cause", LogValue::error(&error))],
                );
                return Self::unknown();
            }
        };
        if !MachOReader::is_mach_o(&data) {
            LOG.debug("Executable is not a 64-bit Mach-O", &[("path", LogValue::private(path.display()))]);
            return Self::unknown();
        }
        let debug_dylib = format!("/{executable}.debug.dylib");
        let links_debug_dylib =
            MachOReader::linked_libraries(&data).iter().any(|library| library.ends_with(&debug_dylib));
        let mut declared = Self { debuggable: Some(false), link_domains: Vec::new() };
        if let Some(section) = MachOReader::section("__TEXT", "__entitlements", &data) {
            match plist::from_bytes::<Value>(section) {
                Ok(Value::Dictionary(list)) => declared = Self::from_property_list(&list),
                Ok(_) => LOG.debug(
                    "Entitlements section is not a dictionary",
                    &[("path", LogValue::private(path.display()))],
                ),
                Err(error) => {
                    LOG.debug(
                        "Entitlements unreadable",
                        &[("path", LogValue::private(path.display())), ("cause", LogValue::error(&error))],
                    );
                    return Self::unknown();
                }
            }
        }
        Self {
            debuggable: Some(links_debug_dylib || declared.debuggable == Some(true)),
            link_domains: declared.link_domains,
        }
    }
}
