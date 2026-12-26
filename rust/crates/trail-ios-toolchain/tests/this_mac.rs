//! Reads this Mac's own Xcode and simulators. Nothing is started or changed.
//! Run with `cargo test -p trail-ios-toolchain --test this_mac -- --ignored`.
#![cfg(target_os = "macos")]

use std::time::Duration;

use trail_ios_toolchain::{
    IosSimulatorBootIdentityResolver, IosSimulatorBootIdentityResolving as _, IosSimulatorDiscoveryParser,
    IosSimulatorHostScreenGeometry, IosSimulatorHostScreenGeometryResolving as _, IosSimulatorPowerStateReader,
    IosSimulatorToolchainResolver, SimulatorCommand, SimulatorCommandExecuting as _, SubprocessCommandExecutor,
};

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
