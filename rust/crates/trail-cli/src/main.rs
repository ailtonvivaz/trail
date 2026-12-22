//! The `trail` command.

#![forbid(unsafe_code)]

mod process_environment;

use std::process::ExitCode;

use process_environment::ProcessEnvironment;

#[tokio::main]
async fn main() -> ExitCode {
    let arguments = std::env::args_os().skip(1).map(|argument| argument.to_string_lossy().into_owned()).collect();
    let code = trail_cli::trail_cli_main(&ProcessEnvironment, arguments).await;
    ExitCode::from(u8::try_from(code).unwrap_or(1))
}
