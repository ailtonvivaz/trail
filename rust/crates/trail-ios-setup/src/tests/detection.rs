use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_device::{
    PlatformComponentFact, PlatformDeviceFact, PlatformSetupBlock, PlatformSetupEntry, PlatformSetupProvider,
    PlatformSetupReason, PlatformSetupRunInput, PlatformSetupStatus, PlatformSetupStepKind, PlatformSystemFact,
};
use trail_ios_toolchain::IosSimulatorToolchainError;

use super::samples::*;
use super::support::{self, DEVELOPER_DIRECTORY};
use crate::catalog::{all_models, model_ids};
use crate::probe_models::{DeviceTypeList, DeviceTypeRef, default_device_type};
use crate::provider::{IosPlatformSetupProvider, ToolchainResolution};
use crate::tool_running::{XcodeToolInvocation, XcodeToolOutput, XcodeToolRunning};

struct FakeRunner(HashMap<&'static str, &'static str>);

#[async_trait]
impl XcodeToolRunning for FakeRunner {
    async fn run(&self, invocation: XcodeToolInvocation, _: Duration) -> TrailResult<XcodeToolOutput> {
        let key = invocation.arguments.join(" ");
        Ok(match self.0.get(key.as_str()) {
            Some(stdout) => XcodeToolOutput {
                exit_code: Some(0),
                standard_output: (*stdout).to_owned(),
                standard_error: String::new(),
            },
            None => XcodeToolOutput {
                exit_code: Some(1),
                standard_output: String::new(),
                standard_error: format!("no fake for {key}"),
            },
        })
    }
}

struct Subject {
    provider: IosPlatformSetupProvider,
    _cache: tempfile::TempDir,
}

fn provider_with(outputs: HashMap<&'static str, &'static str>, free: i64, resolution: ToolchainResolution) -> Subject {
    let (mut parts, cache) = support::parts(resolution, INDEX_PLIST, free);
    parts.runner = Arc::new(FakeRunner(outputs));
    Subject { provider: IosPlatformSetupProvider::new(parts), _cache: cache }
}

fn provider(outputs: HashMap<&'static str, &'static str>) -> Subject {
    provider_with(outputs, 100_000_000_000, Ok(support::toolchain()))
}

fn outputs(images: &'static str, runtimes: &'static str, devices: &'static str) -> HashMap<&'static str, &'static str> {
    HashMap::from([
        ("simctl runtime match list -j", MATCH_LIST),
        ("simctl runtime list -j", images),
        ("simctl list -j runtimes", runtimes),
        ("simctl list -j devices", devices),
        ("simctl list -j devicetypes", DEVICE_TYPES),
    ])
}

fn system(version: &str, build: &str, installed: bool) -> PlatformSystemFact {
    PlatformSystemFact { name: "iOS".to_owned(), version: version.to_owned(), build: Some(build.to_owned()), installed }
}

fn device(name: &str, model: &str, exists: bool) -> PlatformDeviceFact {
    PlatformDeviceFact {
        name: name.to_owned(),
        model_id: Some(format!("com.apple.CoreSimulator.SimDeviceType.{model}")),
        exists,
    }
}

fn components(runtime_version: &str) -> Vec<PlatformComponentFact> {
    vec![
        PlatformComponentFact {
            distribution: None,
            id: "xcode".to_owned(),
            installed: true,
            version: Some("27.2".to_owned()),
            path: Some(DEVELOPER_DIRECTORY.to_owned()),
        },
        PlatformComponentFact {
            distribution: None,
            id: "runtime".to_owned(),
            installed: true,
            version: Some(runtime_version.to_owned()),
            path: None,
        },
    ]
}

fn kinds(entry: &PlatformSetupEntry) -> Vec<PlatformSetupStepKind> {
    entry.plan.iter().map(|step| step.kind).collect()
}

#[tokio::test]
async fn runtime_and_simulator_present_is_ready() {
    let entry =
        provider(outputs(RUNTIME_LIST_READY, SIMCTL_RUNTIMES_INSTALLED, DEVICES_WITH_ONE)).provider.detect().await;
    assert_eq!(entry.status, PlatformSetupStatus::Ready);
    assert_eq!(entry.reason, None);
    assert!(entry.plan.is_empty());
    assert_eq!(entry.toolchain.as_ref().map(|xcode| xcode.version.as_str()), Some("27.2"));
    assert_eq!(entry.system, Some(system("27.2", "24B114", true)));
    assert_eq!(entry.device, Some(device("iPhone 18 Pro Example", "iPhone-18-Pro", true)));
    assert_eq!(entry.components, components("27.2"));
}

#[tokio::test]
async fn no_runtime_is_runtime_missing_with_the_matched_builds_size() {
    let entry = provider(outputs(RUNTIME_LIST_EMPTY, SIMCTL_RUNTIMES_EMPTY, DEVICES_NONE)).provider.detect().await;
    assert_eq!(entry.status, PlatformSetupStatus::NeedsAction);
    assert_eq!(entry.reason, Some(PlatformSetupReason::RuntimeMissing));
    assert_eq!(entry.system.as_ref().and_then(|system| system.build.as_deref()), Some("24B114"));
    assert_eq!(entry.system.as_ref().map(|system| system.installed), Some(false));
    let ids: Vec<_> = entry.components.iter().map(|component| component.id.as_str()).collect();
    assert_eq!(ids, ["xcode", "runtime"]);
    assert_eq!(entry.components.last().map(|component| component.installed), Some(false));
    use PlatformSetupStepKind as Step;
    assert_eq!(kinds(&entry), [Step::Download, Step::Install, Step::CreateDevice]);
    assert_eq!(entry.plan[0].download_bytes, Some(8_321_588_736));
    assert_eq!(entry.plan[0].blocked_by, None);
    assert_eq!(entry.device, Some(device("iPhone 18 Pro", "iPhone-18-Pro", false)));
}

#[tokio::test]
async fn a_runtime_without_a_simulator_is_device_missing() {
    let entry = provider(outputs(RUNTIME_LIST_READY, SIMCTL_RUNTIMES_INSTALLED, DEVICES_NONE)).provider.detect().await;
    assert_eq!(entry.status, PlatformSetupStatus::NeedsAction);
    assert_eq!(entry.reason, Some(PlatformSetupReason::DeviceMissing));
    assert_eq!(kinds(&entry), [PlatformSetupStepKind::CreateDevice]);
    assert_eq!(entry.device, Some(device("iPhone 18 Pro", "iPhone-18-Pro", false)));
}

#[tokio::test]
async fn a_simulator_on_another_runtime_is_ready_without_the_matched_runtime() {
    let entry =
        provider(outputs(RUNTIME_LIST_OTHER_IOS, SIMCTL_RUNTIMES_OTHER_IOS, DEVICES_OTHER_IOS)).provider.detect().await;
    assert_eq!(entry.status, PlatformSetupStatus::Ready);
    assert_eq!(entry.reason, None);
    assert!(entry.plan.is_empty());
    assert_eq!(entry.system, Some(system("26.4", "23E246", true)));
    assert_eq!(entry.device, Some(device("iPhone 17 Pro", "iPhone-17-Pro", true)));
    assert_eq!(entry.components, components("26.4"));
    let catalog = entry.catalog.unwrap();
    assert!(catalog.systems.iter().any(|system| system.version == "26.4" && system.installed));
}

#[tokio::test]
async fn a_simulator_on_another_runtime_is_ready_when_the_matched_one_has_none() {
    let entry = provider(outputs(RUNTIME_LIST_READY, COMBINED_RUNTIMES, DEVICES_OTHER_IOS)).provider.detect().await;
    assert_eq!(entry.status, PlatformSetupStatus::Ready);
    assert_eq!(entry.reason, None);
    assert!(entry.plan.is_empty());
    assert_eq!(entry.system, Some(system("26.4", "23E246", true)));
    assert_eq!(entry.device.map(|device| device.name), Some("iPhone 17 Pro".to_owned()));
}

#[tokio::test]
async fn unavailable_and_non_ios_simulators_do_not_count_as_ready() {
    let entry = provider(outputs(RUNTIME_LIST_EMPTY, SIMCTL_RUNTIMES_EMPTY, DEVICES_UNAVAILABLE_AND_NON_IOS))
        .provider
        .detect()
        .await;
    assert_eq!(entry.status, PlatformSetupStatus::NeedsAction);
    assert_eq!(entry.reason, Some(PlatformSetupReason::RuntimeMissing));
}

#[tokio::test]
async fn an_explicit_build_or_version_plans_for_that_runtime() {
    let subject = provider(outputs(RUNTIME_LIST_OTHER_IOS, SIMCTL_RUNTIMES_OTHER_IOS, DEVICES_OTHER_IOS));
    let by_build = PlatformSetupRunInput { build: Some("24B114".to_owned()), ..Default::default() };
    let by_version = PlatformSetupRunInput { system_version: Some("27.2".to_owned()), ..Default::default() };
    for requested in [by_build, by_version] {
        let entry = subject.provider.detect_requested(&requested).await.unwrap();
        assert_eq!(entry.status, PlatformSetupStatus::NeedsAction);
        assert_eq!(entry.reason, Some(PlatformSetupReason::RuntimeMissing));
        assert_eq!(entry.system.and_then(|system| system.build), Some("24B114".to_owned()));
    }
}

#[tokio::test]
async fn short_disk_blocks_the_download() {
    let subject = provider_with(
        outputs(RUNTIME_LIST_EMPTY, SIMCTL_RUNTIMES_EMPTY, DEVICES_NONE),
        9_000_000_000,
        Ok(support::toolchain()),
    );
    let entry = subject.provider.detect().await;
    let peak: i64 = 8_321_588_736 * 11 / 10 + 2_000_000_000;
    assert_eq!(entry.plan[0].peak_disk_bytes, Some(peak));
    assert_eq!(
        entry.plan[0].blocked_by,
        Some(PlatformSetupBlock::InsufficientDisk { need_bytes: peak, free_bytes: 9_000_000_000 })
    );
}

#[tokio::test]
async fn no_xcode_is_xcode_not_installed_without_running_any_tool() {
    let subject =
        provider_with(HashMap::new(), 100_000_000_000, Err(IosSimulatorToolchainError::DeveloperDirectoryUnavailable));
    let entry = subject.provider.detect().await;
    assert_eq!(entry.status, PlatformSetupStatus::NeedsAction);
    assert_eq!(entry.reason, Some(PlatformSetupReason::XcodeNotInstalled));
    assert!(entry.plan.is_empty());
    assert_eq!(
        entry.components,
        [PlatformComponentFact {
            distribution: None,
            id: "xcode".to_owned(),
            installed: false,
            version: None,
            path: None
        }]
    );
}

#[tokio::test]
async fn an_old_xcode_and_an_old_macos_are_unsupported() {
    let failing = |error| provider_with(HashMap::new(), 100_000_000_000, Err(error));
    let old = failing(IosSimulatorToolchainError::XcodeTooOld {
        version: "26.1".to_owned(),
        developer_directory: PathBuf::from("/x/Contents/Developer"),
    })
    .provider
    .detect()
    .await;
    assert_eq!(old.reason, Some(PlatformSetupReason::XcodeUnsupported));
    assert_eq!(old.toolchain.map(|xcode| xcode.version), Some("26.1".to_owned()));
    let host =
        failing(IosSimulatorToolchainError::MacOsTooOld { version: "15.0.0".to_owned() }).provider.detect().await;
    assert_eq!(host.reason, Some(PlatformSetupReason::MacOsUnsupported));
    assert_eq!(host.status, PlatformSetupStatus::Unsupported);
}

#[test]
fn the_default_model_is_the_newest_pro_never_max() {
    let kind = |name: &str, family: &str| DeviceTypeRef {
        name: Some(name.to_owned()),
        identifier: Some(format!("id.{name}")),
        product_family: Some(family.to_owned()),
    };
    let shuffled = [
        kind("iPhone 17 Pro", "iPhone"),
        kind("iPhone 18 Pro Max", "iPhone"),
        kind("iPhone 18 Pro", "iPhone"),
        kind("iPhone Air", "iPhone"),
        kind("iPad Pro", "iPad"),
    ];
    let name = |candidates: &[DeviceTypeRef]| default_device_type(candidates).map(|found| found.0);
    assert_eq!(name(&shuffled), Some("iPhone 18 Pro".to_owned()));
    assert_eq!(name(&[kind("iPhone Duo", "iPhone")]), Some("iPhone Duo".to_owned()));
    assert_eq!(name(&[kind("iPad Pro", "iPad")]), None);
}

#[tokio::test]
async fn the_index_is_cached_and_reused_within_its_refresh_interval() {
    let folder = tempfile::tempdir().unwrap();
    let cache = folder.path().join("cache").join("simulator-index.plist");
    let first = support::index(cache.clone(), INDEX_PLIST);
    assert_eq!(first.downloadable("24B114").await.map(|found| found.file_size), Some(8_321_588_736));
    // A fetcher that returns garbage proves the second read came from the fresh cache.
    let second = support::index(cache, "garbage");
    assert_eq!(second.downloadable("24B114").await.map(|found| found.file_size), Some(8_321_588_736));
    assert_eq!(second.downloadable("nope").await, None);
}

#[test]
fn a_system_lists_only_the_models_its_version_runs() {
    let types: DeviceTypeList = serde_json::from_str(DEVICE_TYPES).unwrap();
    let ids = |names: &[&str]| {
        names.iter().map(|name| format!("com.apple.CoreSimulator.SimDeviceType.{name}")).collect::<Vec<_>>()
    };
    assert_eq!(all_models(Some(&types), &[]).len(), 4);
    let mut newest = model_ids("27.2", None, Some(&types)).unwrap();
    newest.sort();
    assert_eq!(newest, ids(&["iPad-Pro", "iPhone-17-Pro", "iPhone-18-Pro", "iPhone-18-Pro-Max"]));
    assert_eq!(model_ids("26.4", None, Some(&types)), Some(ids(&["iPhone-17-Pro"])));
    assert_eq!(model_ids("26.4", None, None), None);
}
