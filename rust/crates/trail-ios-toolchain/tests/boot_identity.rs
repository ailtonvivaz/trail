#![cfg(target_os = "macos")]

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_ios_toolchain::native::parse_process_arguments;
use trail_ios_toolchain::{
    DarwinLaunchdSimProcessLocator, HostProcessIdentity, HostProcessIdentityProviding, IosSimulatorBootIdentityResolver,
    IosSimulatorBootIdentityResolving, IosSimulatorLaunchdProcessLocating, bootstrap_arguments_belong,
    compose_boot_identity, is_launchd_sim,
};

struct StubProcessLocator(HashMap<String, Vec<i32>>);

impl IosSimulatorLaunchdProcessLocating for StubProcessLocator {
    fn launchd_sim_pids(&self, udid: &str) -> TrailResult<Vec<i32>> {
        Ok(self.0.get(udid).cloned().unwrap_or_default())
    }
}

struct SequencedProcessLocator(Mutex<Vec<Vec<i32>>>);

impl IosSimulatorLaunchdProcessLocating for SequencedProcessLocator {
    fn launchd_sim_pids(&self, _: &str) -> TrailResult<Vec<i32>> {
        let mut results = self.0.lock().unwrap();
        if results.is_empty() {
            return Err(TrailError::new(TrailErrorCode::Internal, "The test locator queue is empty."));
        }
        Ok(results.remove(0))
    }
}

struct StubProcessIdentityProvider(Vec<HostProcessIdentity>);

impl HostProcessIdentityProviding for StubProcessIdentityProvider {
    fn identity(&self, pid: i32) -> Option<HostProcessIdentity> {
        self.0.iter().find(|identity| identity.pid == pid).copied()
    }
}

fn process(pid: i32, start_seconds: u64, start_microseconds: u64) -> HostProcessIdentity {
    HostProcessIdentity { pid, start_seconds, start_microseconds }
}

fn resolver(
    locator: impl IosSimulatorLaunchdProcessLocating + 'static,
    identities: Vec<HostProcessIdentity>,
) -> IosSimulatorBootIdentityResolver {
    IosSimulatorBootIdentityResolver {
        process_locator: Arc::new(locator),
        process_identity_provider: Arc::new(StubProcessIdentityProvider(identities)),
    }
}

fn pids(values: &[i32]) -> StubProcessLocator {
    StubProcessLocator(HashMap::from([("SIM-A".to_owned(), values.to_vec())]))
}

fn device(state: DeviceObservedState) -> DeviceDescriptor {
    DeviceDescriptor::new(DeviceDescriptorInit::new(
        DeviceId::new(DeviceNamespace::IosSimulator, "SIM-A").unwrap(),
        "iPhone",
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
        state,
        1,
    ))
    .unwrap()
}

#[test]
fn a_booted_simulator_uses_its_host_launchd_sim_generation_as_boot_identity() {
    let resolver = resolver(pids(&[43_783]), vec![process(43_783, 1_785_617_536, 302_564)]);

    assert_eq!(
        resolver.resolve_boot_identity(&device(DeviceObservedState::Started)).unwrap(),
        "launchd-sim:19:ios-simulator:SIM-A:43:com.apple.CoreSimulator.SimRuntime.iOS-27-2:23:43783:1785617536:302564"
    );
}

#[test]
fn pid_reuse_cannot_preserve_the_same_boot_identity() {
    let device = DeviceId::new(DeviceNamespace::IosSimulator, "SIM-A").unwrap();
    let first = compose_boot_identity(&device, "iOS-27-2", process(91, 1_000, 10));
    let reused = compose_boot_identity(&device, "iOS-27-2", process(91, 1_001, 11));

    assert_ne!(first, reused);
}

#[test]
fn a_missing_ambiguous_or_vanished_launchd_sim_fails_closed() {
    let cases: [(&[i32], &str); 3] = [
        (&[], "launchd_sim_not_found"),
        (&[100, 101], "launchd_sim_ambiguous"),
        (&[999], "process_not_found"),
    ];
    for (found, cause) in cases {
        let resolver = resolver(pids(found), vec![process(100, 1, 1), process(101, 2, 2)]);
        let error = resolver.resolve_boot_identity(&device(DeviceObservedState::Started)).unwrap_err();
        assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
        assert!(error.retryable);
        assert!(error.details.contains(&TrailErrorDetail::new("cause", cause)), "{cause}");
    }
}

#[test]
fn a_reboot_during_the_probe_fails_closed() {
    let locator = SequencedProcessLocator(Mutex::new(vec![vec![100], vec![101]]));
    let resolver = resolver(locator, vec![process(100, 1_000, 1), process(101, 1_010, 1)]);

    let error = resolver.resolve_boot_identity(&device(DeviceObservedState::Started)).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(error.details.contains(&TrailErrorDetail::new("cause", "launchd_sim_changed")));
}

#[test]
fn a_stopped_simulator_has_no_boot_identity() {
    let resolver = resolver(StubProcessLocator(HashMap::new()), Vec::new());
    let error = resolver.resolve_boot_identity(&device(DeviceObservedState::Stopped)).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
}

fn arguments(values: &[&str]) -> Vec<String> {
    values.iter().map(|value| (*value).to_owned()).collect()
}

#[test]
fn only_the_launchd_sim_of_the_devices_own_data_directory_belongs_to_it() {
    let set = "/Users/dev/Library/Developer/CoreSimulator/Devices";
    let own = arguments(&["launchd_sim", &format!("{set}/SIM-A/data/var/run/launchd_bootstrap.plist")]);
    let prefixed = arguments(&["launchd_sim", &format!("{set}/XSIM-A/data/var/run/launchd_bootstrap.plist")]);
    let executable_only = arguments(&["/SIM-A/data/launchd_sim"]);

    assert!(bootstrap_arguments_belong(&own, "SIM-A"));
    assert!(!bootstrap_arguments_belong(&prefixed, "SIM-A"));
    assert!(!bootstrap_arguments_belong(&executable_only, "SIM-A"));
}

#[test]
fn launchd_sim_is_recognized_from_its_first_argument() {
    assert!(is_launchd_sim(&arguments(&["launchd_sim", "/x/data/plist"])));
    assert!(is_launchd_sim(&arguments(&["/usr/libexec/launchd_sim", "/x"])));
    assert!(!is_launchd_sim(&arguments(&["launchd", "/x/data/plist"])));
    assert!(!is_launchd_sim(&[]));
}

#[test]
fn process_arguments_parsing_skips_the_executable_path_and_its_padding() {
    let mut buffer = 2_i32.to_ne_bytes().to_vec();
    buffer.extend_from_slice(b"/usr/bin/launchd_sim\0\0\0");
    buffer.extend_from_slice(b"launchd_sim\0");
    buffer.extend_from_slice(b"/D/SIM-A/data/x.plist\0");
    buffer.extend_from_slice(b"PATH=/usr/bin\0");

    assert_eq!(parse_process_arguments(&buffer), Some(arguments(&["launchd_sim", "/D/SIM-A/data/x.plist"])));
    assert_eq!(parse_process_arguments(&buffer[..30]), None);
}

#[test]
fn the_process_table_has_no_launchd_sim_for_an_unknown_udid() {
    let pids = DarwinLaunchdSimProcessLocator.launchd_sim_pids("00000000-0000-0000-0000-000000000000").unwrap();
    assert!(pids.is_empty());
}
