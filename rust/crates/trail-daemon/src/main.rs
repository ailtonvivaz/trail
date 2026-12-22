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
    runtime.block_on(TrailDaemonBootstrap::run_process(arguments, environment));
}
