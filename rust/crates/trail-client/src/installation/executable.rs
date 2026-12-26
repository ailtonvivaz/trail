use std::path::{Path, PathBuf};

use trail_host::process::executable_name;

use super::TrailProduct;
use super::channel::resolve_links;

/// The running executable, links resolved.
pub fn current_executable() -> Option<PathBuf> {
    std::env::current_exe().ok().map(|path| resolve_links(&path))
}

/// The `traild` a client starts: the one next to the client's own executable, unless the client was
/// told another.
pub fn resolve_daemon_executable(configured: Option<&Path>, client_executable: Option<&Path>) -> Option<PathBuf> {
    if let Some(configured) = configured {
        return Some(std::path::absolute(configured).unwrap_or_else(|_| configured.to_path_buf()));
    }
    let client = resolve_links(client_executable?);
    Some(client.parent()?.join(executable_name(TrailProduct::DAEMON_NAME)))
}

/// The `trail` command of this installation: the one next to the running executable. `None` when it
/// is not on disk, so a process that ships no CLI never points the command link at itself.
pub fn resolve_command_executable(client_executable: Option<&Path>, exists: &dyn Fn(&Path) -> bool) -> Option<PathBuf> {
    let client = resolve_links(client_executable?);
    let command = client.parent()?.join(executable_name(TrailProduct::COMMAND_NAME));
    exists(&command).then_some(command)
}
