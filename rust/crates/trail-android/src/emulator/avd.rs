//! What an AVD's folder says: whether it is installed, its name, system, hardware profile and
//! whether its emulator runs.

use std::path::{Path, PathBuf};

use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind};

use crate::log::{DEVICE as LOG, error_field};

const PLATFORM_NAME: &str = "Android";
/// A larger `config.ini` is not a config file.
const MAXIMUM_CONFIG_BYTES: u64 = 1024 * 1024;

/// Where AVDs live: `ANDROID_AVD_HOME`, else `$ANDROID_SDK_HOME/.android/avd`, else
/// `~/.android/avd`.
pub fn default_avd_directory(environment: &dyn Fn(&str) -> Option<String>, home: &Path) -> PathBuf {
    let value = |name: &str| environment(name).filter(|value| !value.is_empty());
    if let Some(explicit) = value("ANDROID_AVD_HOME") {
        return PathBuf::from(explicit);
    }
    let base = value("ANDROID_SDK_HOME").map(PathBuf::from).unwrap_or_else(|| home.to_path_buf());
    base.join(".android").join("avd")
}

fn read_text(path: &Path) -> Option<String> {
    std::fs::read_to_string(path).inspect_err(|error| LOG.debug("AVD ini unreadable", &[error_field(&error)])).ok()
}

fn lines(text: &str) -> impl Iterator<Item = &str> {
    text.split(['\n', '\r']).filter(|line| !line.is_empty())
}

/// The trimmed value of the first line that sets `key`.
fn ini_value<'a>(text: &'a str, key: &str) -> Option<&'a str> {
    lines(text).filter_map(|line| line.split_once('=')).find(|(name, _)| name.trim() == key).map(|(_, v)| v.trim())
}

/// The folder of an AVD for the installation check: the `path=` of `<directory>/<name>.ini`, else
/// `<directory>/<name>.avd`.
pub fn installation_folder(name: &str, directory: &Path, read_ini: &dyn Fn(&Path) -> Option<String>) -> PathBuf {
    if let Some(contents) = read_ini(&directory.join(format!("{name}.ini")))
        && let Some(path) = lines(&contents)
            .filter_map(|line| line.split_once('='))
            .filter(|(key, _)| key.trim() == "path")
            .map(|(_, value)| value.trim())
            .find(|value| !value.is_empty())
    {
        return PathBuf::from(path);
    }
    directory.join(format!("{name}.avd"))
}

/// Whether an AVD listed by `emulator -list-avds` still has its folder, with a `config.ini` in it.
pub fn is_installed(name: &str, directory: &Path) -> bool {
    is_installed_with(name, directory, &|path| path.exists(), &read_text)
}

pub fn is_installed_with(
    name: &str,
    directory: &Path,
    file_exists: &dyn Fn(&Path) -> bool,
    read_ini: &dyn Fn(&Path) -> Option<String>,
) -> bool {
    file_exists(&installation_folder(name, directory, read_ini).join("config.ini"))
}

/// The name a person gave the AVD (`avd.ini.displayname`, as Android Studio shows it); the AVD
/// name when there is none.
pub fn display_name(name: &str, directory: &Path) -> String {
    let config = installation_folder(name, directory, &read_text).join("config.ini");
    read_text(&config)
        .as_deref()
        .and_then(|text| ini_value(text, "avd.ini.displayname"))
        .filter(|value| !value.is_empty())
        .unwrap_or(name)
        .to_owned()
}

/// `key=value` lines of an AVD ini, comments skipped and quotes removed; the last one wins.
fn config_value(text: &str, key: &str) -> Option<String> {
    lines(text)
        .map(str::trim)
        .filter(|line| !line.starts_with(['#', ';']))
        .filter_map(|line| line.split_once('='))
        .filter(|(name, _)| name.trim() == key)
        .map(|(_, value)| {
            let value = value.trim();
            ['"', '\'']
                .into_iter()
                .find_map(|quote| value.strip_prefix(quote)?.strip_suffix(quote))
                .unwrap_or(value)
                .to_owned()
        })
        .last()
}

/// The folder of an AVD as the Emulator picks it: `path=`, then `path.rel=` (relative to the
/// folder above the AVD directory), the first with a readable `config.ini`; else `<name>.avd`.
pub fn avd_folder(name: &str, directory: &Path) -> PathBuf {
    let fallback = directory.join(format!("{name}.avd"));
    // An AVD without its `.ini` beside it is usual (hand-made AVDs).
    let Some(ini) = read_text(&directory.join(format!("{name}.ini"))) else { return fallback };
    let absolute = config_value(&ini, "path").map(PathBuf::from).filter(|path| path.is_absolute());
    let relative = config_value(&ini, "path.rel")
        .filter(|path| !path.is_empty() && !Path::new(path).has_root())
        .and_then(|path| Some(directory.parent()?.join(path)));
    absolute.into_iter().chain(relative).find(|folder| has_readable_config(folder)).unwrap_or(fallback)
}

fn has_readable_config(folder: &Path) -> bool {
    let config = folder.join("config.ini");
    std::fs::File::open(&config)
        .and_then(|file| file.metadata())
        .inspect_err(|error| LOG.debug("declared AVD folder has no config.ini", &[error_field(&error)]))
        .is_ok_and(|metadata| metadata.is_file() && metadata.len() <= MAXIMUM_CONFIG_BYTES)
}

fn config(name: &str, directory: &Path) -> Option<String> {
    read_text(&avd_folder(name, directory).join("config.ini"))
}

/// The system an AVD runs, named like an iOS runtime so every surface shows its version:
/// "Android 16 (API 36)". An AVD whose config cannot be read is just "Android".
pub fn runtime_label(name: &str, directory: &Path) -> String {
    config(name, directory).as_deref().and_then(api_level).map_or_else(|| PLATFORM_NAME.to_owned(), api_label)
}

/// The AVD's hardware profile (`hw.device.name=pixel_9_pro_fold`), `None` without one.
pub fn hardware_model(name: &str, directory: &Path) -> Option<String> {
    config(name, directory).as_deref().and_then(hardware_model_in_config)
}

pub fn hardware_model_in_config(text: &str) -> Option<String> {
    ini_value(text, "hw.device.name").filter(|value| !value.is_empty()).map(str::to_owned)
}

pub fn api_label(api_level: u32) -> String {
    let version = match api_level {
        36 => "16",
        35 => "15",
        34 => "14",
        33 => "13",
        32 => "12L",
        31 => "12",
        30 => "11",
        29 => "10",
        28 => "9",
        27 => "8.1",
        26 => "8.0",
        25 => "7.1",
        24 => "7.0",
        23 => "6.0",
        _ => return format!("{PLATFORM_NAME} (API {api_level})"),
    };
    format!("{PLATFORM_NAME} {version} (API {api_level})")
}

/// `target=android-36`, else the system image directory (`system-images/android-36/...`).
pub fn api_level(config: &str) -> Option<u32> {
    let last = |prefix: &str| lines(config).filter_map(|line| line.trim().strip_prefix(prefix)).last();
    [last("target="), last("image.sysdir.1=")].into_iter().flatten().find_map(|candidate| {
        candidate.match_indices("android-").find_map(|(start, marker)| {
            let rest = &candidate[start + marker.len()..];
            rest[..rest.find(|c: char| !c.is_ascii_digit()).unwrap_or(rest.len())].parse().ok()
        })
    })
}

/// Whether an AVD's emulator is running, from the lock the emulator holds in the AVD folder while
/// it runs. No process is spawned: a lock a crashed emulator left behind names a dead process (or a
/// process that is not qemu).
pub fn is_running(name: &str, directory: &Path) -> bool {
    lock_holder(name, directory).is_some_and(is_qemu)
}

/// The process id `hardware-qemu.ini.lock` names, as text: the lock is a file, and on Windows a
/// folder with the file `pid` in it.
pub fn lock_holder(name: &str, directory: &Path) -> Option<u32> {
    let lock = avd_folder(name, directory).join("hardware-qemu.ini.lock");
    let file = if cfg!(windows) { lock.join("pid") } else { lock };
    match std::fs::read(file) {
        Ok(data) => lock_process_id(&data),
        Err(error) => {
            LOG.debug("no readable emulator lock", &[error_field(&error)]);
            None
        }
    }
}

/// The decimal process id at the start of the lock (it may end with a NUL or a newline).
pub fn lock_process_id(data: &[u8]) -> Option<u32> {
    let digits: String = data.iter().take_while(|byte| byte.is_ascii_digit()).map(|&byte| char::from(byte)).collect();
    digits.parse::<i32>().ok().filter(|&pid| pid > 0).and_then(|pid| u32::try_from(pid).ok())
}

fn is_qemu(pid: u32) -> bool {
    let pid = Pid::from_u32(pid);
    let mut system = System::new();
    system.refresh_processes_specifics(
        ProcessesToUpdate::Some(&[pid]),
        true,
        ProcessRefreshKind::nothing().with_exe(UpdateKind::Always),
    );
    system
        .process(pid)
        .and_then(|process| process.exe())
        .and_then(Path::file_name)
        .is_some_and(|name| name.to_string_lossy().starts_with("qemu-system"))
}
