//! Cargo reads build dependencies only of a package with a build script.

fn main() {
    // Without it cargo watches the whole folder, and a new checkout compiles every crate again.
    println!("cargo:rerun-if-changed=build.rs");
}
