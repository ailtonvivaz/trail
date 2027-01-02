//! Reads this Mac's own Xcode and simulators. None is booted or changed.
//! Run with `cargo test -p trail-ios-toolchain --test suite this_mac:: -- --ignored`, and the UDID of a
//! booted simulator in `TRAIL_TEST_SIMULATOR`.
#![cfg(target_os = "macos")]

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_ios_toolchain::native::{all_process_ids, process_arguments};
use trail_ios_toolchain::{
    CoreSimulatorGuestPrograms, IosSimulatorBootIdentityResolver, IosSimulatorBootIdentityResolving as _,
    IosSimulatorDiscoveryParser, IosSimulatorHostScreenGeometry, IosSimulatorHostScreenGeometryResolving as _,
    IosSimulatorPowerStateReader, IosSimulatorToolchainResolver, SimulatorCommand, SimulatorCommandExecuting,
    SimulatorCommandResult, SimulatorGuestProgram, SimulatorGuestProgramExecutor, SimulatorRunningCommand,
    SubprocessCommandExecutor,
};

fn program(name: &str, arguments: &[&str]) -> SimulatorCommand {
    SimulatorCommand::in_guest(
        "/usr/bin/xcrun",
        SimulatorGuestProgram {
            udid: std::env::var("TRAIL_TEST_SIMULATOR").expect("TRAIL_TEST_SIMULATOR names a booted simulator"),
            name: name.to_owned(),
            arguments: arguments.iter().copied().map(str::to_owned).collect(),
        },
    )
}

/// Without `simctl` in reserve: a program it does not start is a failure here.
fn core_simulator() -> SimulatorGuestProgramExecutor {
    let guest = CoreSimulatorGuestPrograms::new(IosSimulatorToolchainResolver::default());
    SimulatorGuestProgramExecutor::new(Arc::new(guest), Arc::new(NoSubprocesses))
}

struct NoSubprocesses;

#[async_trait]
impl SimulatorCommandExecuting for NoSubprocesses {
    async fn run(&self, command: SimulatorCommand, _: Duration) -> TrailResult<SimulatorCommandResult> {
        panic!("CoreSimulator did not run {:?}", command.arguments)
    }

    fn start(&self, command: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        panic!("CoreSimulator did not start {:?}", command.arguments)
    }
}

#[tokio::test]
#[ignore = "needs a booted simulator"]
async fn core_simulator_answers_like_simctl() {
    let executor = core_simulator();
    let lines: [&[&str]; 5] = [
        &["print-disabled", "system"],
        &["getenv", "TRAIL_TEST_UNSET"],
        &["enable", "system/"],
        &["print", "system/com.example.missing"],
        &["nonsense"],
    ];
    for arguments in lines {
        let direct = executor.run(program("launchctl", arguments), Duration::from_secs(30)).await.unwrap();
        let simctl =
            SubprocessCommandExecutor.run(program("launchctl", arguments), Duration::from_secs(30)).await.unwrap();

        assert_eq!(direct, simctl, "{arguments:?}");
        println!("{arguments:?}: {}, {} bytes", direct.termination, direct.standard_output.len());
    }
}

#[tokio::test]
#[ignore = "needs a booted simulator"]
async fn a_program_nobody_waits_for_any_more_is_ended() {
    let marker = format!("subsystem == \"trail-test-{}\"", std::process::id());
    let stream = program("log", &["stream", "--predicate", &marker]);
    let running = async |expected: bool| {
        let is_running = || {
            let pids = all_process_ids().unwrap();
            pids.into_iter().filter_map(process_arguments).any(|line| line.contains(&marker))
        };
        let reached = async {
            while is_running() != expected {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        };
        tokio::time::timeout(Duration::from_secs(30), reached).await.expect("the program starts and ends in time");
    };

    let waiting = tokio::spawn(async move { core_simulator().run(stream, Duration::from_secs(60)).await });
    running(true).await;
    waiting.abort();

    running(false).await;
}

#[tokio::test]
#[ignore = "needs an Xcode with simulators"]
async fn core_simulator_agrees_with_simctl() {
    let toolchain = IosSimulatorToolchainResolver::default().resolve().unwrap();
    println!("Xcode {} by {}", toolchain.xcode_version, toolchain.selection.as_str());
    let command = SimulatorCommand::new("/usr/bin/xcrun", ["simctl", "list", "devices", "--json"]);
    let listed = SubprocessCommandExecutor.run(command, Duration::from_secs(30)).await.unwrap();
    let devices = IosSimulatorDiscoveryParser::parse(listed.standard_output.as_bytes(), 1).unwrap();
    assert!(!devices.is_empty());
    let power = IosSimulatorPowerStateReader::new(IosSimulatorToolchainResolver::default());
    for device in &devices {
        let udid = device.device_id.native_identifier();
        assert_eq!(power.state(udid).await, Some(device.observed_state), "{}", device.name);
        if device.boot_identity.is_some() {
            println!("booted: {}", IosSimulatorBootIdentityResolver::default().resolve_boot_identity(device).unwrap());
        }
    }
    let geometry = IosSimulatorHostScreenGeometry::of_device_type(devices[0].device_id.native_identifier());
    println!("{} devices; the first: {:?}", devices.len(), geometry.resolve().await.unwrap().pixel_size);
    println!("panels {}, {:?}", geometry.integrated_panel_count().await.unwrap(), geometry.biometric_hardware().await);
}
