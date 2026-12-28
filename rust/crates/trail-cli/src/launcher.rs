//! Stable Windows entry point for terminals and MCP clients. The actual CLI runs in
//! the selected package alongside its daemon and resources. Keep stdout for the child.

#![forbid(unsafe_code)]

use std::io;
use std::process::{self, Command, ExitStatus};

use trail_client::installation::NativeInstallation;

fn launch() -> io::Result<ExitStatus> {
    let executable = std::env::current_exe()?;
    let root = executable.parent().ok_or_else(|| io::Error::other("Cannot locate the Trail installation."))?;
    let installation = NativeInstallation::at(root)?;
    Command::new(installation.command()).args(std::env::args_os().skip(1)).status()
}

fn main() {
    match launch() {
        Ok(status) => process::exit(status.code().unwrap_or(1)),
        Err(error) => {
            eprintln!("Could not start Trail. {error} Run the installer again to repair this installation.");
            process::exit(1);
        }
    }
}
