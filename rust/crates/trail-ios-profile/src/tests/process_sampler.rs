use std::sync::Arc;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::IosSimulatorLaunchdProcessLocating;

use crate::LaunchdSimProcessSampler;

struct StubLocator(Vec<i32>);

impl IosSimulatorLaunchdProcessLocating for StubLocator {
    fn launchd_sim_pids(&self, udid: &str) -> TrailResult<Vec<i32>> {
        Ok(if udid == "SIM-A" { self.0.clone() } else { Vec::new() })
    }
}

struct FailingLocator;

impl IosSimulatorLaunchdProcessLocating for FailingLocator {
    fn launchd_sim_pids(&self, _: &str) -> TrailResult<Vec<i32>> {
        Err(TrailError::new(TrailErrorCode::DeviceNotReady, "The host process table could not be read."))
    }
}

fn sampler(pids: &[i32]) -> LaunchdSimProcessSampler {
    LaunchdSimProcessSampler::new(Arc::new(StubLocator(pids.to_vec())))
}

#[test]
fn a_device_that_is_not_booted_has_no_sample() {
    assert_eq!(sampler(&[]).sample("SIM-A", 0), None);
}

#[test]
fn two_launchd_sim_for_one_device_give_no_number() {
    assert_eq!(sampler(&[10, 11]).sample("SIM-A", 0), None);
}

#[test]
fn a_process_table_that_cannot_be_read_is_no_sample() {
    assert_eq!(LaunchdSimProcessSampler::new(Arc::new(FailingLocator)).sample("SIM-A", 0), None);
}

#[test]
fn host_load_and_swap_are_plausible() {
    let pressure = LaunchdSimProcessSampler::host_pressure();

    assert!(pressure.load_average_1m >= 0.0 && pressure.load_average_1m < 10_000.0);
}

#[test]
fn this_process_is_its_own_tree() {
    let sample = sampler(&[std::process::id().cast_signed()]).sample("SIM-A", 3).unwrap();

    assert!(sample.process_count >= 1);
    assert!(sample.physical_footprint_bytes > 0);
    assert!(!sample.heaviest.is_empty());
    assert_eq!(sample.udid, "SIM-A");
}
