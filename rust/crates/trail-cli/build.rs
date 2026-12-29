//! Gives `trail.exe` and `trail-launcher.exe` their own file details on Windows.

use trail_version_info::{Program, link};

fn main() {
    link(&Program { target: "trail", description: "Trail command line", original_filename: "trail.exe" });
    // The launcher is built only with its feature.
    if std::env::var_os("CARGO_FEATURE_NATIVE_LAUNCHER").is_some() {
        link(&Program {
            target: "trail-launcher",
            description: "Trail command launcher",
            original_filename: "trail-launcher.exe",
        });
    }
}
