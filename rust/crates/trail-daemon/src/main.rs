//! `traild`.

#![forbid(unsafe_code)]

use std::collections::HashMap;

use trail_daemon::boot::TrailDaemonBootstrap;

fn main() {
    let arguments: Vec<String> =
        std::env::args_os().skip(1).map(|argument| argument.to_string_lossy().into_owned()).collect();
    let environment: HashMap<String, String> = std::env::vars_os()
        .map(|(key, value)| (key.to_string_lossy().into_owned(), value.to_string_lossy().into_owned()))
        .collect();
    let runtime = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
        Ok(runtime) => runtime,
        Err(error) => {
            use std::io::Write as _;
            // Logging needs the runtime too; the terminal is the only place left to say why.
            let _ = writeln!(std::io::stderr(), "traild: internal: The daemon could not start its runtime: {error}");
            std::process::exit(1);
        }
    };
    let daemon = move || runtime.block_on(TrailDaemonBootstrap::run_process(arguments, environment));
    #[cfg(target_os = "macos")]
    serve_main_queue_beside(daemon);
    #[cfg(not(target_os = "macos"))]
    daemon();
}

/// The system's frameworks answer on the main queue (maps, cameras, 3D drawing), so the main thread
/// serves it and the daemon runs on another one, whose end is the process's.
#[cfg(target_os = "macos")]
fn serve_main_queue_beside(daemon: impl FnOnce() + Send + 'static) {
    let started = std::thread::Builder::new().name("traild".to_owned()).spawn(move || {
        // A panic has already been reported; without this the main thread would go on serving nothing.
        let finished = std::panic::catch_unwind(std::panic::AssertUnwindSafe(daemon));
        std::process::exit(i32::from(finished.is_err()));
    });
    if let Err(error) = started {
        use std::io::Write as _;
        // Nothing else runs yet; the terminal is the only place to say why.
        let _ = writeln!(std::io::stderr(), "traild: internal: The daemon could not start its thread: {error}");
        std::process::exit(1);
    }
    loop {
        objc2_core_foundation::CFRunLoop::run();
    }
}
