use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use rusqlite::{Connection, OpenFlags};
use trail_ios_toolchain::native::process_arguments;
use trail_ios_toolchain::{LOG, read_property_list};
use trail_logging::LogValue;

use crate::native;
use crate::runtime_inventory::directory_names;
use crate::{LaunchdSimGuestProcess, LaunchdSimProcessSampler};

pub(crate) type DeviceDataDirectory = Arc<dyn Fn(&str) -> PathBuf + Send + Sync>;
pub(crate) type GuestProcesses = Arc<dyn Fn(&str) -> Option<Vec<LaunchdSimGuestProcess>> + Send + Sync>;
pub(crate) type Terminate = Arc<dyn Fn(&LaunchdSimGuestProcess) -> bool + Send + Sync>;

/// The data directory CoreSimulator keeps for a device.
pub fn core_simulator_data_directory(udid: &str) -> PathBuf {
    std::env::home_dir()
        .unwrap_or_default()
        .join("Library/Developer/CoreSimulator/Devices")
        .join(udid)
        .join("data")
}

/// Wallpaper extensions that run only to fill the wallpaper picker's gallery.
///
/// PosterBoard starts every poster provider it knows so the gallery has a preview of each (on iOS
/// 27.2 a warm Simulator carries 17 of them, about 1.4 GB) while the lock screen shows one.
/// Terminating the ones the lock screen does not use writes nothing to the device, the home screen
/// stays drawn, and they do not come back until someone opens the gallery (measured: 1.36 GB down
/// to 277 MB).
///
/// PosterBoard's own database says which poster is on the lock screen. When it cannot be read,
/// nothing is touched: without it, any termination could be the poster on screen.
#[derive(Clone)]
pub struct PosterGalleryReaper {
    device_data_directory: DeviceDataDirectory,
    processes: GuestProcesses,
    terminate: Terminate,
}

impl Default for PosterGalleryReaper {
    fn default() -> Self {
        Self::new(
            Arc::new(core_simulator_data_directory),
            Arc::new(|udid| LaunchdSimProcessSampler::default().guest_processes(udid)),
            Arc::new(terminate_if_still_the_same),
        )
    }
}

pub(crate) struct PosterVictim<'a> {
    pub process: &'a LaunchdSimGuestProcess,
    pub bundle_id: String,
}

pub(crate) struct ExtensionIdentity {
    pub point: String,
    pub bundle_id: String,
}

impl PosterGalleryReaper {
    pub const EXTENSION_POINT: &'static str = "com.apple.posterkit.provider";
    pub const LOCK_SCREEN_ROLE: &'static str = "PRPosterRoleLockScreen";

    pub fn new(
        device_data_directory: DeviceDataDirectory,
        processes: GuestProcesses,
        terminate: Terminate,
    ) -> Self {
        Self { device_data_directory, processes, terminate }
    }

    /// Terminates the gallery-only providers of one booted Simulator; returns their bundle IDs.
    /// Blocks.
    pub fn reap(&self, udid: &str) -> Vec<String> {
        let data_directory = (self.device_data_directory)(udid);
        let Some(keep) = Self::lock_screen_providers(&data_directory).filter(|keep| !keep.is_empty()) else {
            LOG.debug(
                "No lock screen poster could be read; leaving every wallpaper extension running",
                &[("udid", LogValue::id(udid))],
            );
            return Vec::new();
        };
        let Some(running) = (self.processes)(udid) else { return Vec::new() };
        Self::victims(&running, &keep, Self::poster_provider)
            .into_iter()
            .filter(|victim| (self.terminate)(victim.process))
            .map(|victim| victim.bundle_id)
            .collect()
    }

    /// The poster processes whose provider the lock screen does not use. Anything that is not a
    /// poster provider (widgets, apps, daemons) is never a victim.
    pub(crate) fn victims<'a>(
        processes: &'a [LaunchdSimGuestProcess],
        keep: &BTreeSet<String>,
        provider: impl Fn(&str) -> Option<String>,
    ) -> Vec<PosterVictim<'a>> {
        processes
            .iter()
            .filter_map(|process| {
                let bundle_id = provider(&process.executable_path).filter(|id| !keep.contains(id))?;
                Some(PosterVictim { process, bundle_id })
            })
            .collect()
    }

    /// The bundle ID of the poster provider an executable belongs to, read from its `.appex`
    /// Info.plist; `None` for anything that is not a poster provider.
    pub(crate) fn poster_provider(executable_path: &str) -> Option<String> {
        Self::extension_identity(executable_path)
            .filter(|identity| identity.point == Self::EXTENSION_POINT)
            .map(|identity| identity.bundle_id)
    }

    /// The extension point and bundle ID of the `.appex` an executable belongs to; `None` for
    /// anything that is not an extension. Reads both the ExtensionKit and the older key.
    pub(crate) fn extension_identity(executable_path: &str) -> Option<ExtensionIdentity> {
        let index = executable_path.rfind(".appex/")?;
        let appex = &executable_path[..index + ".appex".len()];
        let info = read_property_list(&Path::new(appex).join("Info.plist"))?;
        let point_of = |container: &str, key: &str| {
            info.get(container)?.as_dictionary()?.get(key)?.as_string()
        };
        let point = point_of("EXAppExtensionAttributes", "EXExtensionPointIdentifier")
            .or_else(|| point_of("NSExtension", "NSExtensionPointIdentifier"))?;
        let bundle_id = info.get("CFBundleIdentifier")?.as_string()?;
        Some(ExtensionIdentity { point: point.to_owned(), bundle_id: bundle_id.to_owned() })
    }

    /// The providers of every poster PosterBoard has on the lock screen, or `None` when its
    /// database cannot be read.
    pub(crate) fn lock_screen_providers(data_directory: &Path) -> Option<BTreeSet<String>> {
        let store = data_directory.join("Library/Application Support/PRBPosterExtensionDataStore");
        let versions = match directory_names(&store) {
            Ok(versions) => versions,
            Err(error) => {
                LOG.debug(
                    "Could not list PosterBoard's data store",
                    &[("cause", LogValue::error(&error))],
                );
                return None;
            }
        };
        let mut providers = BTreeSet::new();
        let mut read_any = false;
        for version in versions {
            let database = store.join(version).join("PBFPosterExtensionDataStoreSQLiteDatabase.sqlite3");
            if !database.exists() {
                continue;
            }
            match read_lock_screen_providers(&database) {
                Ok(found) => {
                    read_any = true;
                    providers.extend(found);
                }
                Err(error) => LOG.debug(
                    "Could not read PosterBoard's database",
                    &[("cause", LogValue::private(error))],
                ),
            }
        }
        read_any.then_some(providers)
    }
}

fn read_lock_screen_providers(database: &Path) -> rusqlite::Result<BTreeSet<String>> {
    let connection = Connection::open_with_flags(database, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    connection.busy_timeout(Duration::from_secs(1))?;
    let mut statement = connection.prepare(
        "SELECT p.providerId FROM poster p
         JOIN posterRoleMembership m ON m.posterUUID = p.UUID
         WHERE m.roleId = ?",
    )?;
    let mut rows = statement.query([PosterGalleryReaper::LOCK_SCREEN_ROLE])?;
    let mut providers = BTreeSet::new();
    while let Some(row) = rows.next()? {
        if let Some(provider) = row.get::<_, Option<String>>(0)? {
            providers.insert(provider);
        }
    }
    Ok(providers)
}

/// A pid can be reused between the walk and the signal; the executable is read again first.
fn terminate_if_still_the_same(process: &LaunchdSimGuestProcess) -> bool {
    let current = process_arguments(process.pid);
    if current.as_ref().and_then(|arguments| arguments.first()) != Some(&process.executable_path) {
        return false;
    }
    match native::terminate(process.pid) {
        Ok(()) => true,
        Err(error) => {
            LOG.debug(
                "Could not terminate a wallpaper extension",
                &[("pid", LogValue::public(process.pid)), ("cause", LogValue::error(&error))],
            );
            false
        }
    }
}
