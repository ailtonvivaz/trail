//! Generates the Emulator's gRPC types from the proto subset, with a protobuf compiler written in
//! Rust so no host needs `protoc`.

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let directory = "../../../Sources/Platforms/Android/TrailAndroidEmulatorControl/Proto";
    println!("cargo::rerun-if-changed={directory}");
    let descriptors = protox::compile(["emulator_controller_subset.proto"], [directory])?;
    tonic_prost_build::configure()
        // The server half is what the tests stand in for the Emulator with.
        .build_server(true)
        .bytes(".")
        .btree_map(".")
        .compile_fds(descriptors)?;
    Ok(())
}
