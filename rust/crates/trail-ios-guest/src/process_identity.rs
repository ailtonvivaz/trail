//! Which application a Simulator guest process runs, from the host.
//!
//! Guest processes are host processes: `proc_pidpath` gives the executable inside the app bundle
//! (`…/SpringBoard.app/SpringBoard`, `…/Containers/Bundle/Application/<id>/X.app/X`). Reading the
//! bundle identifier from there is a file read, not the ~1 s `simctl spawn` round trip. With a
//! notification alert up, the frontmost accessibility application is SpringBoard, pid of the
//! host's SpringBoard of that runtime.

use std::collections::HashMap;
use std::path::Path;
use std::sync::{LazyLock, Mutex, PoisonError};

use trail_ios_toolchain::{LOG, PropertyList, read_property_list};
use trail_logging::LogValue;

use crate::native;

static CACHE: LazyLock<Mutex<HashMap<String, String>>> = LazyLock::new(Mutex::default);

pub struct IosSimulatorProcessIdentity;

impl IosSimulatorProcessIdentity {
    pub const SPRING_BOARD_BUNDLE_IDENTIFIER: &'static str = "com.apple.springboard";

    pub fn bundle_identifier(process_id: i32) -> Option<String> {
        let bundle_path = Self::application_bundle_path(process_id)?;
        if let Some(cached) = cache().get(&bundle_path) {
            return Some(cached.clone());
        }
        let identifier = info_dictionary(&bundle_path)
            .and_then(|info| info.get("CFBundleIdentifier").and_then(plist::Value::as_string).map(str::to_owned));
        let Some(identifier) = identifier else {
            LOG.debug(
                "No bundle identifier for a guest process",
                &[("path", LogValue::private(&bundle_path)), ("pid", LogValue::id(process_id))],
            );
            return None;
        };
        cache().insert(bundle_path, identifier.clone());
        Some(identifier)
    }

    /// Whether the process is one of the system's view services: an app bundle tagged as hidden,
    /// with no icon on the Home screen, that draws inside another app.
    pub fn is_view_service(process_id: i32) -> bool {
        Self::application_bundle_path(process_id)
            .and_then(|path| info_dictionary(&path))
            .is_some_and(|info| Self::is_view_service_info(&info))
    }

    pub fn is_view_service_info(info: &PropertyList) -> bool {
        info.get("SBAppTags")
            .and_then(plist::Value::as_array)
            .is_some_and(|tags| tags.iter().any(|tag| tag.as_string() == Some("hidden")))
    }

    fn application_bundle_path(process_id: i32) -> Option<String> {
        if process_id <= 0 {
            return None;
        }
        match native::executable_path(process_id) {
            Ok(executable) => Self::application_bundle_path_of_executable(&executable),
            Err(error) => {
                LOG.debug(
                    "proc_pidpath failed for a guest process",
                    &[("pid", LogValue::id(process_id)), ("cause", LogValue::error(&error))],
                );
                None
            }
        }
    }

    /// The `.app` an executable is the main binary of: an iOS app's executable sits directly in
    /// its bundle. A process that is no app's main binary runs no application (WebKit's
    /// WebContent service, an `.appex`), even when some folder above it ends in `.app` (a
    /// runtime installed inside `Xcode.app`).
    pub fn application_bundle_path_of_executable(executable: &str) -> Option<String> {
        let start = executable.rfind(".app/")?;
        let rest = &executable[start + ".app/".len()..];
        (!rest.is_empty() && !rest.contains('/')).then(|| format!("{}.app", &executable[..start]))
    }

    /// The application each process runs, one resolution per process: the owner of every node
    /// of an accessibility read, for the tree and for Perception alike.
    pub fn application_ids(
        process_ids: &[Option<i32>],
        mut resolve: impl FnMut(i32) -> Option<String>,
    ) -> Vec<Option<String>> {
        let mut known: HashMap<i32, Option<String>> = HashMap::new();
        process_ids
            .iter()
            .map(|process_id| {
                let process_id = (*process_id)?;
                known.entry(process_id).or_insert_with(|| resolve(process_id)).clone()
            })
            .collect()
    }
}

fn cache() -> std::sync::MutexGuard<'static, HashMap<String, String>> {
    CACHE.lock().unwrap_or_else(PoisonError::into_inner)
}

fn info_dictionary(bundle_path: &str) -> Option<PropertyList> {
    read_property_list(&Path::new(bundle_path).join("Info.plist"))
}
