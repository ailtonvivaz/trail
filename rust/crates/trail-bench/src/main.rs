//! Workloads that measure two implementations the same way.
//!
//! ```text
//! trail-bench start   <traild> <samples>                       process start until it answers, then a clean stop
//! trail-bench rest    <home> <samples> [path]                  one GET on a warm connection
//! trail-bench post    <home> <samples> <path> <body>           one operation on a warm connection
//! trail-bench ping    <home> <samples>                         one ping on a warm observation channel
//! trail-bench cli     <trail> <samples> <argument>...          one run of a command, daemon already up
//! trail-bench perception <fixtures> <seconds per measurement>  in process, over recorded screens
//! ```
//!
//! Each prints one JSON line per measurement with the count and the 50th, 95th and 99th percentile,
//! in microseconds.

mod daemon;
mod perception;
mod samples;

use std::path::Path;
use std::process::ExitCode;
use std::time::Duration;

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let arguments: Vec<&str> = arguments.iter().map(String::as_str).collect();
    match run(&arguments).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("trail-bench: {error}");
            ExitCode::FAILURE
        }
    }
}

async fn run(arguments: &[&str]) -> Result<(), String> {
    let count = |text: &str| text.parse::<usize>().map_err(|_| format!("{text} is not a number of samples"));
    match arguments {
        ["start", traild, samples] => daemon::start(Path::new(traild), count(samples)?).await,
        ["rest", home, samples] => daemon::rest(Path::new(home), count(samples)?, "/v0/health").await,
        ["rest", home, samples, path] => daemon::rest(Path::new(home), count(samples)?, path).await,
        ["post", home, samples, path, body] => daemon::post(Path::new(home), count(samples)?, path, body).await,
        ["ping", home, samples] => daemon::ping(Path::new(home), count(samples)?).await,
        ["cli", trail, samples, command @ ..] => daemon::cli(Path::new(trail), count(samples)?, command).await,
        ["perception", fixtures, seconds] => {
            let seconds = seconds.parse().map_err(|_| format!("{seconds} is not a number of seconds"))?;
            perception::run(Path::new(fixtures), Duration::from_secs_f64(seconds))
        }
        _ => Err("usage: trail-bench start|rest|post|ping|cli|perception ... (see the source for each)".into()),
    }
}
