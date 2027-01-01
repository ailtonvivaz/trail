//! The icon an installed bundle carries: the files Info.plist declares, then the likely ones.

use std::collections::{BTreeSet, HashSet};
use std::fs;
use std::io;
use std::os::macos::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};
use std::time::UNIX_EPOCH;

use plist::Dictionary;
use sha2::{Digest, Sha256};
use trail_application::{
    ApplicationDetails, ApplicationIcon, ApplicationIconCache, ApplicationIconCacheKey, ApplicationIconLimits,
    ApplicationIconUnavailableReason, InstalledApplication,
};
use trail_base::{DeviceId, TrailResult};
use trail_host::paths::standardized;
use trail_logging::{Area, LogValue, Logger};

use crate::property_list::{dictionary, parse_dictionary, string, strings};

static LOG: Logger = Logger::new(Area::Ios, "applications");

const BUNDLE_PLIST_LIMIT_BYTES: usize = 2 * 1_024 * 1_024;
/// The `st_flags` bit the Finder hides a file by.
const HIDDEN_FLAG: u32 = 0x8000;

fn debug_log(event: &'static str, application_id: &str, error: &io::Error) {
    LOG.debug(event, &[("app", LogValue::hash(application_id)), ("error.type", LogValue::error_type(error))]);
}

/// Read an uninstalled simulator build without querying the simulator or opening the app.
/// Only the caller's directory is authoritative. A plist cannot redirect the lookup.
pub fn bundle_presentation(
    device_id: &DeviceId,
    bundle: &Path,
    application_id: &str,
) -> TrailResult<(ApplicationDetails, ApplicationIcon)> {
    let (plist, icon) = resolve_bundle(device_id, &Mutex::default(), application_id, bundle, &Dictionary::new())?;
    let plist = plist.unwrap_or_default();
    if string(&plist, "CFBundleIdentifier") != Some(application_id) {
        let app = InstalledApplication::new(application_id, application_id, false, None, None, None)?;
        let unavailable =
            ApplicationIcon::unavailable(application_id, ApplicationIconUnavailableReason::IconAssetUnreadable)?;
        return Ok((ApplicationDetails::new(app), unavailable));
    }
    let name = string(&plist, "CFBundleDisplayName")
        .filter(|name| !name.trim().is_empty())
        .or_else(|| string(&plist, "CFBundleName"))
        .unwrap_or(application_id);
    let app = InstalledApplication::new(
        application_id,
        name,
        false,
        None,
        string(&plist, "CFBundleShortVersionString").map(str::to_owned),
        string(&plist, "CFBundleVersion").map(str::to_owned),
    )?;
    let mut details = ApplicationDetails::new(app);
    crate::application_details::fill_build_metadata(&mut details, &plist);
    Ok((details.normalized(), icon))
}

pub(crate) fn resolve(
    device_id: &DeviceId,
    cache: &Mutex<ApplicationIconCache>,
    application_id: &str,
    info: &Dictionary,
) -> TrailResult<ApplicationIcon> {
    let unavailable = |reason| ApplicationIcon::unavailable(application_id, reason);
    let Some(bundle) = bundle_path(info) else {
        return unavailable(ApplicationIconUnavailableReason::ProviderUnavailable);
    };
    resolve_bundle(device_id, cache, application_id, &bundle, info).map(|(_, icon)| icon)
}

fn resolve_bundle(
    device_id: &DeviceId,
    cache: &Mutex<ApplicationIconCache>,
    application_id: &str,
    bundle: &Path,
    fallback: &Dictionary,
) -> TrailResult<(Option<Dictionary>, ApplicationIcon)> {
    let unavailable = || {
        ApplicationIcon::unavailable(application_id, ApplicationIconUnavailableReason::IconAssetUnreadable)
            .map(|icon| (None, icon))
    };
    let metadata = match fs::symlink_metadata(bundle) {
        Ok(metadata) => metadata,
        Err(error) => {
            debug_log("ios_application_icon_bundle_metadata_failed", application_id, &error);
            return unavailable();
        }
    };
    if !metadata.is_dir() {
        return unavailable();
    }

    let plist = read_bundle_plist(bundle, application_id);
    let info = plist.as_ref().unwrap_or(fallback);
    let icon = resolve_icon(device_id, cache, application_id, bundle, info)?;
    Ok((plist, icon))
}

fn resolve_icon(
    device_id: &DeviceId,
    cache: &Mutex<ApplicationIconCache>,
    application_id: &str,
    bundle: &Path,
    info: &Dictionary,
) -> TrailResult<ApplicationIcon> {
    let unavailable = |reason| ApplicationIcon::unavailable(application_id, reason);
    let declared = declared_icon_names(info);
    let mut candidates = declared_icon_candidates(&declared, bundle);
    match fallback_icon_candidates(bundle) {
        Ok(fallback) => candidates.extend(fallback),
        Err(error) => {
            debug_log("ios_application_icon_directory_scan_failed", application_id, &error);
            if candidates.is_empty() {
                return unavailable(ApplicationIconUnavailableReason::IconAssetUnreadable);
            }
        }
    }
    let mut seen = HashSet::new();
    candidates.retain(|candidate| seen.insert(standardized(candidate)));

    let mut saw_oversized = false;
    let mut saw_unreadable = false;
    let mut saw_invalid = false;
    for candidate in &candidates {
        let metadata = match fs::symlink_metadata(candidate) {
            Ok(metadata) => metadata,
            Err(error) => {
                if candidate.exists() {
                    saw_unreadable = true;
                    debug_log("ios_application_icon_asset_metadata_failed", application_id, &error);
                }
                continue;
            }
        };
        if !metadata.is_file() {
            continue;
        }
        let size = usize::try_from(metadata.len()).unwrap_or(usize::MAX);
        if size == 0 {
            saw_unreadable = true;
            continue;
        }
        if size > ApplicationIconLimits::MAXIMUM_PAYLOAD_BYTES {
            saw_oversized = true;
            continue;
        }

        let modified = metadata
            .modified()
            .ok()
            .and_then(|modified| modified.duration_since(UNIX_EPOCH).ok())
            .map_or(0.0, |elapsed| elapsed.as_secs_f64());
        let cache_key = ApplicationIconCacheKey::new(
            device_id.clone(),
            application_id,
            source_revision(bundle, candidate, size, modified),
        )?;
        if let Some(cached) = cache.lock().unwrap_or_else(PoisonError::into_inner).value(&cache_key) {
            return Ok(cached.clone());
        }

        let data = match fs::read(candidate) {
            Ok(data) => data,
            Err(error) => {
                saw_unreadable = true;
                debug_log("ios_application_icon_asset_read_failed", application_id, &error);
                continue;
            }
        };
        if data.len() != size || data.len() > ApplicationIconLimits::MAXIMUM_PAYLOAD_BYTES {
            saw_unreadable = true;
            continue;
        }
        let Some(media_type) = ApplicationIcon::detected_media_type(&data) else {
            saw_invalid = true;
            continue;
        };
        let icon = ApplicationIcon::new(application_id, media_type, data)?;
        cache.lock().unwrap_or_else(PoisonError::into_inner).insert(icon.clone(), cache_key)?;
        return Ok(icon);
    }

    unavailable(if saw_oversized {
        ApplicationIconUnavailableReason::PayloadTooLarge
    } else if saw_unreadable {
        ApplicationIconUnavailableReason::IconAssetUnreadable
    } else if saw_invalid {
        ApplicationIconUnavailableReason::InvalidImage
    } else if declared.is_empty() {
        ApplicationIconUnavailableReason::IconNotDeclared
    } else {
        ApplicationIconUnavailableReason::IconAssetMissing
    })
}

fn bundle_path(info: &Dictionary) -> Option<PathBuf> {
    if let Some(path) = string(info, "Path").filter(|path| !path.is_empty()) {
        return Some(standardized(Path::new(path)));
    }
    file_url_path(string(info, "Bundle")?).map(|path| standardized(&path))
}

/// The path of a `file:` URL.
fn file_url_path(url: &str) -> Option<PathBuf> {
    let (scheme, rest) = url.split_once(':')?;
    if !scheme.eq_ignore_ascii_case("file") {
        return None;
    }
    let path = match rest.strip_prefix("//") {
        Some(authority) => &authority[authority.find('/')?..],
        None => rest,
    };
    let path = percent_encoding::percent_decode_str(path).decode_utf8().ok()?;
    path.starts_with('/').then(|| PathBuf::from(path.as_ref()))
}

fn read_bundle_plist(bundle: &Path, application_id: &str) -> Option<Dictionary> {
    let path = bundle.join("Info.plist");
    match fs::symlink_metadata(&path) {
        Ok(meta) if meta.is_file() && meta.len() <= BUNDLE_PLIST_LIMIT_BYTES as u64 => {}
        Ok(_) => return None,
        Err(error) => {
            debug_log("ios_application_icon_plist_metadata_failed", application_id, &error);
            return None;
        }
    }
    match fs::read(path) {
        Ok(data) if data.len() > BUNDLE_PLIST_LIMIT_BYTES => None,
        Ok(data) => parse_dictionary(&data),
        Err(error) => {
            debug_log("ios_application_icon_plist_read_failed", application_id, &error);
            None
        }
    }
}

fn declared_icon_names(plist: &Dictionary) -> Vec<String> {
    let mut names: Vec<&str> = Vec::new();
    for root_key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
        let Some(primary) = dictionary(plist, root_key).and_then(|root| dictionary(root, "CFBundlePrimaryIcon")) else {
            continue;
        };
        names.extend(string(primary, "CFBundleIconName"));
        names.extend(strings(primary, "CFBundleIconFiles").unwrap_or_default());
    }
    names.extend(strings(plist, "CFBundleIconFiles").unwrap_or_default());
    let safe: BTreeSet<&str> = names.into_iter().filter(|name| is_safe_icon_base_name(name)).collect();
    safe.into_iter().map(str::to_owned).collect()
}

fn is_safe_icon_base_name(name: &str) -> bool {
    !name.is_empty() && name.len() <= 255 && !name.contains(['/', '\\']) && name != "." && name != ".."
}

fn declared_icon_candidates(names: &[String], bundle: &Path) -> Vec<PathBuf> {
    names
        .iter()
        .flat_map(|name| {
            let path = Path::new(name);
            let is_png = path.extension().is_some_and(|extension| extension.eq_ignore_ascii_case("png"));
            let base = if is_png { &name[..name.len() - ".png".len()] } else { name.as_str() };
            ["@3x.png", "@2x.png", ".png", "@3x~iphone.png", "@2x~iphone.png", "@3x~ipad.png", "@2x~ipad.png"]
                .map(|suffix| bundle.join(format!("{base}{suffix}")))
        })
        .collect()
}

fn fallback_icon_candidates(bundle: &Path) -> io::Result<Vec<PathBuf>> {
    let mut candidates: Vec<(i32, String, PathBuf)> = Vec::new();
    for entry in fs::read_dir(bundle)? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') || entry.metadata()?.st_flags() & HIDDEN_FLAG != 0 {
            continue;
        }
        let path = entry.path();
        let extension = path.extension().map(|extension| extension.to_string_lossy().to_lowercase());
        let is_image = matches!(extension.as_deref(), Some("png" | "jpg" | "jpeg" | "webp"));
        let lower = name.to_lowercase();
        if is_image && (lower.contains("appicon") || lower.contains("icon")) {
            candidates.push((icon_score(&name), name, path));
        }
    }
    candidates.sort_by(|left, right| right.0.cmp(&left.0).then_with(|| left.1.cmp(&right.1)));
    Ok(candidates.into_iter().map(|(_, _, path)| path).collect())
}

fn icon_score(file_name: &str) -> i32 {
    let lower = file_name.to_lowercase();
    let mut score = if lower.contains("appicon") || lower.contains("icon") { 10 } else { 0 };
    for (mark, points) in [("@3x", 30), ("@2x", 20), ("1024", 15), ("76x76", 8), ("60x60", 6)] {
        if lower.contains(mark) {
            score += points;
        }
    }
    if ["40x40", "29x29", "20x20"].iter().any(|mark| lower.contains(mark)) {
        score -= 8;
    }
    score
}

fn source_revision(bundle: &Path, candidate: &Path, size: usize, modified: f64) -> String {
    let name = candidate.file_name().unwrap_or_default().to_string_lossy();
    let source = format!("{}\0{name}\0{size}\0{modified}", bundle.display());
    Sha256::digest(source.as_bytes()).iter().map(|byte| format!("{byte:02x}")).collect()
}
