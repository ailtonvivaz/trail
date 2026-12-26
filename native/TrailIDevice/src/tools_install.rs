//! Install and details of an app over the generation's tunnel (T1-a1/T1-a3, ABI 9, design C): the vendor's
//! `install_package_rsd` (stages the `.ipa` or the `.app` folder in `PublicStaging` over AFC, then asks
//! `installation_proxy` to install it) and one `installation_proxy` lookup for an app's details.
//!
//! The app list also comes from `installation_proxy` (`Browse`), like pymobiledevice3 and go-ios: the appservice
//! `listapps` feature never answers on iOS 27.3 with removable apps included, and each unanswered invocation piles
//! up on the device until the whole appservice stops answering (even `devicectl`) until a reboot (seen on an
//! iPhone 15 Pro).
//!
//! All run in the tools actor (`ToolOp::Install` / `ToolOp::AppDetails` / `ToolOp::Apps`), so they never starve pings. Policy (the
//! host-side profile precheck, what may be installed, remembering the artifact for reset) lives in the daemon; this
//! file is mechanism. Nothing here unlocks the device or signs anything.

use std::ffi::c_char;

use idevice::IdeviceError;
use idevice::RsdService;
use idevice::rsd::RsdHandshake;
use idevice::services::installation_proxy::{InstallationProxyClient, InstallationProxyError};
use idevice::tcp::handle::AdapterHandle;
use idevice::utils::installation::install_package_rsd;
use serde_json::{Value as Json, json};

use crate::generation::{EventSink, Failure, TrailIDeviceGeneration};
use crate::tools::{ToolOp, failure, into_c, rejected, run_json, text};

/// Budget of connecting the installation proxy.
const CONNECT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);
/// Budget of one lookup.
const LOOKUP_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(15);
/// Budget of one install: the upload of a large `.ipa` over Wi-Fi plus the device's own install.
const INSTALL_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(300);

/// How an install error is told to the daemon. The installation proxy's own refusal (`ErrorDescription`: a signature,
/// a profile, a device not listed) is `refused`, so the daemon maps it to its diagnostics; the rest is classified like
/// every other tool error.
fn install_failure(error: &IdeviceError) -> Failure {
    match error {
        IdeviceError::InstallationProxy(InstallationProxyError::OperationFailed(message)) => {
            ("refused", message.clone())
        }
        // `installd` refusing the signature or profile, parsed by the library from the proxy's own answer.
        IdeviceError::ApplicationVerificationFailed(message) => {
            ("refused", format!("ApplicationVerificationFailed: {message}"))
        }
        other => failure(other),
    }
}

pub(crate) async fn install(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
    local_path: &str,
) -> Result<Json, Failure> {
    match tokio::time::timeout(INSTALL_TIMEOUT, install_package_rsd(adapter, rsd, local_path, None)).await {
        Ok(Ok(())) => Ok(json!({})),
        Ok(Err(error)) => {
            events.issue(format!("install failed: {error}"));
            Err(install_failure(&error))
        }
        Err(_) => {
            events.issue("install timed out".to_string());
            Err(("timeout", "the install did not finish in time; the device may still be installing".to_string()))
        }
    }
}

/// The attributes `Browse` returns per app: only what the list shows, so the answer stays small.
const LIST_ATTRIBUTES: [&str; 12] = [
    "CFBundleIdentifier",
    "CFBundleDisplayName",
    "CFBundleName",
    "CFBundleShortVersionString",
    "CFBundleVersion",
    "Path",
    "ApplicationType",
    "SBAppTags",
    "IsAppClip",
    "_LSSupportsRemoval",
    "Entitlements",
    "CFBundleURLTypes",
];

/// The installed apps the user can open (system and user apps; never App Clips or internal builds), plus the hidden
/// system ones when `include_hidden`.
pub(crate) async fn list(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
    include_hidden: bool,
) -> Result<Json, Failure> {
    let mut client = connect(adapter, rsd, events).await?;
    let attributes = LIST_ATTRIBUTES.iter().map(|name| plist::Value::String((*name).to_string())).collect();
    let mut options = plist::Dictionary::new();
    options.insert("ApplicationType".into(), plist::Value::String("Any".into()));
    options.insert("ReturnAttributes".into(), plist::Value::Array(attributes));
    let browse = client.browse(Some(plist::Value::Dictionary(options)));
    let entries = match tokio::time::timeout(LOOKUP_TIMEOUT, browse).await {
        Ok(Ok(entries)) => entries,
        Ok(Err(error)) => {
            events.issue(format!("app list failed: {error}"));
            return Err(failure(&error));
        }
        Err(_) => return Err(("timeout", "list apps timed out".to_string())),
    };
    let apps: Vec<Json> = entries
        .iter()
        .filter_map(plist::Value::as_dictionary)
        .filter_map(|info| list_entry_json(info, include_hidden))
        .collect();
    Ok(json!({"apps": apps}))
}

async fn connect(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
) -> Result<InstallationProxyClient, Failure> {
    let connect = InstallationProxyClient::connect_rsd(adapter, rsd);
    match tokio::time::timeout(CONNECT_TIMEOUT, connect).await {
        Ok(Ok(client)) => Ok(client),
        Ok(Err(error)) => {
            events.issue(format!("connecting the installation proxy failed: {error}"));
            Err(failure(&error))
        }
        Err(_) => Err(("timeout", "connecting the installation proxy timed out".to_string())),
    }
}

/// One `Browse` entry as the app list's JSON (the same fields the appservice list had), or `None` when it is not
/// listed: an App Clip, an internal build, or a hidden system app (`SBAppTags` has `hidden`) unless `include_hidden`.
fn list_entry_json(info: &plist::Dictionary, include_hidden: bool) -> Option<Json> {
    let identifier = info.get("CFBundleIdentifier").and_then(plist::Value::as_string)?;
    let kind = info.get("ApplicationType").and_then(plist::Value::as_string).unwrap_or("");
    let hidden = kind == "Hidden"
        || info
            .get("SBAppTags")
            .and_then(plist::Value::as_array)
            .is_some_and(|tags| tags.iter().any(|tag| tag.as_string() == Some("hidden")));
    let app_clip = info.get("IsAppClip").and_then(plist::Value::as_boolean).unwrap_or(false);
    let internal = kind == "Internal";
    if app_clip || internal || (hidden && !include_hidden) {
        return None;
    }
    let user = kind == "User";
    let removable = user || info.get("_LSSupportsRemoval").and_then(plist::Value::as_boolean).unwrap_or(false);
    let developer = info
        .get("Entitlements")
        .and_then(plist::Value::as_dictionary)
        .and_then(|entitlements| entitlements.get("get-task-allow"))
        .and_then(plist::Value::as_boolean)
        .unwrap_or(false);
    let name = info
        .get("CFBundleDisplayName")
        .or_else(|| info.get("CFBundleName"))
        .and_then(plist::Value::as_string)
        .unwrap_or(identifier);
    Some(json!({
        "bundleIdentifier": identifier,
        "name": name,
        "path": info.get("Path").and_then(plist::Value::as_string).unwrap_or(""),
        "version": string(info, "CFBundleShortVersionString"),
        "bundleVersion": string(info, "CFBundleVersion"),
        "isRemovable": removable,
        "isFirstParty": kind == "System",
        "isDeveloperApp": developer,
        "isInternal": internal,
        "isHidden": hidden,
        "isAppClip": app_clip,
        "urlSchemes": url_schemes(info),
    }))
}

pub(crate) async fn details(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
    bundle: &str,
) -> Result<Json, Failure> {
    let mut client = connect(adapter, rsd, events).await?;
    let lookup = client.get_apps(Some("Any"), Some(vec![bundle.to_string()]));
    let apps = match tokio::time::timeout(LOOKUP_TIMEOUT, lookup).await {
        Ok(Ok(apps)) => apps,
        Ok(Err(error)) => {
            events.issue(format!("app lookup failed: {error}"));
            return Err(failure(&error));
        }
        Err(_) => return Err(("timeout", "the app lookup timed out".to_string())),
    };
    let Some(info) = apps.get(bundle).and_then(plist::Value::as_dictionary) else {
        return Err(("refused", format!("{bundle} is not installed")));
    };
    Ok(json!({"details": details_json(info)}))
}

fn string(info: &plist::Dictionary, key: &str) -> Json {
    info.get(key).and_then(plist::Value::as_string).map_or(Json::Null, |value| json!(value))
}

fn flag(info: &plist::Dictionary, key: &str) -> Json {
    info.get(key).and_then(plist::Value::as_boolean).map_or(Json::Null, |value| json!(value))
}

fn number(info: &plist::Dictionary, key: &str) -> Json {
    info.get(key).and_then(plist::Value::as_unsigned_integer).map_or(Json::Null, |value| json!(value))
}

/// The URL schemes the app declares (`CFBundleURLTypes` › `CFBundleURLSchemes`), deduplicated, in order.
fn url_schemes(info: &plist::Dictionary) -> Vec<String> {
    let mut schemes: Vec<String> = Vec::new();
    if let Some(types) = info.get("CFBundleURLTypes").and_then(plist::Value::as_array) {
        for entry in types.iter().filter_map(plist::Value::as_dictionary) {
            let listed = entry.get("CFBundleURLSchemes").and_then(plist::Value::as_array);
            for scheme in listed.into_iter().flatten().filter_map(plist::Value::as_string) {
                if !schemes.iter().any(|known| known == scheme) {
                    schemes.push(scheme.to_string());
                }
            }
        }
    }
    schemes
}

/// The fields Trail reads of one `Lookup` entry. Everything the device did not say is `null`.
fn details_json(info: &plist::Dictionary) -> Json {
    let entitlements = info.get("Entitlements").and_then(plist::Value::as_dictionary);

    let schemes = url_schemes(info);

    // `applinks:example.com?mode=developer` -> `example.com`.
    let mut domains: Vec<String> = Vec::new();
    let associated = entitlements
        .and_then(|entitlements| entitlements.get("com.apple.developer.associated-domains"))
        .and_then(plist::Value::as_array);
    for entry in associated.into_iter().flatten().filter_map(plist::Value::as_string) {
        if let Some(rest) = entry.strip_prefix("applinks:") {
            let domain = rest.split('?').next().unwrap_or(rest);
            if !domain.is_empty() && !domains.iter().any(|known| known == domain) {
                domains.push(domain.to_string());
            }
        }
    }

    json!({
        "bundleIdentifier": string(info, "CFBundleIdentifier"),
        "name": info.get("CFBundleDisplayName").or_else(|| info.get("CFBundleName"))
            .and_then(plist::Value::as_string).map_or(Json::Null, |value| json!(value)),
        "path": string(info, "Path"),
        "version": string(info, "CFBundleShortVersionString"),
        "bundleVersion": string(info, "CFBundleVersion"),
        "minimumOSVersion": string(info, "MinimumOSVersion"),
        "platformVersion": string(info, "DTPlatformVersion"),
        "xcodeVersion": string(info, "DTXcode"),
        "xcodeBuild": string(info, "DTXcodeBuild"),
        "applicationType": string(info, "ApplicationType"),
        "signerIdentity": string(info, "SignerIdentity"),
        "getTaskAllow": entitlements.map_or(Json::Null, |entitlements| flag(entitlements, "get-task-allow")),
        "betaReportsActive": entitlements.map_or(Json::Null, |entitlements| flag(entitlements, "beta-reports-active")),
        "fileSharingEnabled": flag(info, "UIFileSharingEnabled"),
        "supportsOpeningDocumentsInPlace": flag(info, "LSSupportsOpeningDocumentsInPlace"),
        "urlSchemes": schemes,
        "linkDomains": domains,
        "staticDiskUsage": number(info, "StaticDiskUsage"),
        "dynamicDiskUsage": number(info, "DynamicDiskUsage"),
    })
}

// ---------------------------------------------------------------------------------------------
// C ABI

/// Installs the `.ipa` file or the `.app` folder at `local_path` on the device (upload to `PublicStaging`, then
/// install; an `.app` folder goes as a developer package). The bytes are the user's already signed artifact: nothing
/// is signed or changed. Returns `{"ok":true,"error":null}` or an error like `trail_idevice_generation_apps_json`
/// (the installation proxy's own refusal is `refused`, with its text). Blocks (bounded to 300 s). NULL only for a
/// NULL handle.
///
/// # Safety
/// `generation` null or live; `local_path` a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_app_install_json(
    generation: *const TrailIDeviceGeneration,
    local_path: *const c_char,
) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let Some(path) = (unsafe { text(local_path) }).filter(|path| !path.is_empty()) else {
        return into_c(rejected("the package path is missing"));
    };
    if std::fs::metadata(path).is_err() {
        return into_c(rejected("the package does not exist"));
    }
    run_json(generation, ToolOp::Install { local_path: path.to_string() })
}

/// Reads one installed app's details. Fields: `"details":{"bundleIdentifier","name","path","version",
/// "bundleVersion","minimumOSVersion","platformVersion","xcodeVersion","xcodeBuild","applicationType":"User|System",
/// "signerIdentity","getTaskAllow":bool|null,"betaReportsActive":bool|null,"fileSharingEnabled":bool|null,
/// "supportsOpeningDocumentsInPlace":bool|null,"urlSchemes":[s],"linkDomains":[s],"staticDiskUsage":n|null,
/// "dynamicDiskUsage":n|null}` (every unsaid field `null`); an app that is not installed is `refused`. Blocks
/// (bounded to 15 s). NULL only for a NULL handle.
///
/// # Safety
/// `generation` null or live; `bundle` a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_app_details_json(
    generation: *const TrailIDeviceGeneration,
    bundle: *const c_char,
) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let Some(bundle) = (unsafe { text(bundle) }).filter(|bundle| !bundle.is_empty()) else {
        return into_c(rejected("the bundle identifier is missing"));
    };
    run_json(generation, ToolOp::AppDetails { bundle: bundle.to_string() })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn listed(pairs: &[(&str, plist::Value)]) -> plist::Dictionary {
        pairs.iter().map(|(key, value)| ((*key).to_string(), value.clone())).collect()
    }

    fn text(value: &str) -> plist::Value {
        plist::Value::String(value.into())
    }

    #[test]
    fn a_developer_user_app_is_listed_with_the_appservice_fields() {
        let mut entitlements = plist::Dictionary::new();
        entitlements.insert("get-task-allow".into(), plist::Value::Boolean(true));
        let info = listed(&[
            ("CFBundleIdentifier", text("com.trail.sample")),
            ("CFBundleDisplayName", text("Sample")),
            ("CFBundleName", text("SampleName")),
            ("CFBundleShortVersionString", text("1.0.0")),
            ("Path", text("/private/var/containers/Bundle/Application/X/Sample.app")),
            ("ApplicationType", text("User")),
            ("IsAppClip", plist::Value::Boolean(false)),
            ("Entitlements", plist::Value::Dictionary(entitlements)),
        ]);
        let json = list_entry_json(&info, false).unwrap();
        assert_eq!(json["bundleIdentifier"], "com.trail.sample");
        assert_eq!(json["name"], "Sample");
        assert_eq!(json["version"], "1.0.0");
        assert_eq!(json["bundleVersion"], Json::Null);
        assert_eq!(json["isRemovable"], true);
        assert_eq!(json["isFirstParty"], false);
        assert_eq!(json["isDeveloperApp"], true);
        assert_eq!(json["isHidden"], false);
    }

    #[test]
    fn system_apps_are_removable_only_when_the_device_says_so() {
        let stocks = listed(&[
            ("CFBundleIdentifier", text("com.apple.stocks")),
            ("CFBundleName", text("Stocks")),
            ("ApplicationType", text("System")),
            ("_LSSupportsRemoval", plist::Value::Boolean(true)),
        ]);
        let json = list_entry_json(&stocks, false).unwrap();
        assert_eq!(json["name"], "Stocks");
        assert_eq!(json["isRemovable"], true);
        assert_eq!(json["isFirstParty"], true);
        assert_eq!(json["isDeveloperApp"], false);
        let settings = listed(&[("CFBundleIdentifier", text("com.apple.Preferences")), ("ApplicationType", text("System"))]);
        assert_eq!(list_entry_json(&settings, false).unwrap()["isRemovable"], false);
    }

    #[test]
    fn hidden_system_apps_only_with_include_hidden_and_never_app_clips() {
        let hidden = listed(&[
            ("CFBundleIdentifier", text("com.apple.springboard.service")),
            ("ApplicationType", text("System")),
            ("SBAppTags", plist::Value::Array(vec![text("hidden")])),
        ]);
        assert!(list_entry_json(&hidden, false).is_none());
        assert_eq!(list_entry_json(&hidden, true).unwrap()["isHidden"], true);
        let clip = listed(&[
            ("CFBundleIdentifier", text("com.example.clip")),
            ("ApplicationType", text("User")),
            ("IsAppClip", plist::Value::Boolean(true)),
        ]);
        assert!(list_entry_json(&clip, true).is_none());
        let internal = listed(&[("CFBundleIdentifier", text("com.apple.internal")), ("ApplicationType", text("Internal"))]);
        assert!(list_entry_json(&internal, true).is_none());
        assert!(list_entry_json(&listed(&[("ApplicationType", text("User"))]), true).is_none());
    }

    fn info() -> plist::Dictionary {
        let mut types = plist::Dictionary::new();
        types.insert(
            "CFBundleURLSchemes".into(),
            plist::Value::Array(vec![plist::Value::String("exampleapp".into()), plist::Value::String("exampleapp".into())]),
        );
        let mut entitlements = plist::Dictionary::new();
        entitlements.insert("get-task-allow".into(), plist::Value::Boolean(true));
        entitlements.insert(
            "com.apple.developer.associated-domains".into(),
            plist::Value::Array(vec![
                plist::Value::String("applinks:www.app.example.com?mode=developer".into()),
                plist::Value::String("webcredentials:www.app.example.com".into()),
            ]),
        );
        let mut info = plist::Dictionary::new();
        info.insert("CFBundleIdentifier".into(), plist::Value::String("com.example.app".into()));
        info.insert("CFBundleName".into(), plist::Value::String("Example App".into()));
        info.insert("CFBundleURLTypes".into(), plist::Value::Array(vec![plist::Value::Dictionary(types)]));
        info.insert("Entitlements".into(), plist::Value::Dictionary(entitlements));
        info.insert("StaticDiskUsage".into(), plist::Value::Integer(1234u64.into()));
        info
    }

    #[test]
    fn details_read_schemes_domains_and_entitlements() {
        let details = details_json(&info());
        assert_eq!(details["bundleIdentifier"], json!("com.example.app"));
        assert_eq!(details["name"], json!("Example App"));
        assert_eq!(details["urlSchemes"], json!(["exampleapp"]));
        assert_eq!(details["linkDomains"], json!(["www.app.example.com"]));
        assert_eq!(details["getTaskAllow"], json!(true));
        assert_eq!(details["betaReportsActive"], Json::Null);
        assert_eq!(details["staticDiskUsage"], json!(1234));
        assert_eq!(details["dynamicDiskUsage"], Json::Null);
    }

    #[test]
    fn the_installation_proxys_refusal_is_a_device_answer() {
        let refused: IdeviceError = InstallationProxyError::OperationFailed("ApplicationVerificationFailed".into()).into();
        assert_eq!(install_failure(&refused), ("refused", "ApplicationVerificationFailed".to_string()));
        let verification = IdeviceError::ApplicationVerificationFailed("0xe8008015".into());
        assert_eq!(install_failure(&verification), ("refused", "ApplicationVerificationFailed: 0xe8008015".to_string()));
        assert_eq!(install_failure(&IdeviceError::DeviceNotFound).0, "unavailable");
    }
}
