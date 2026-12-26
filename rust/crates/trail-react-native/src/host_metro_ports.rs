use crate::log::LOG;
use crate::react_native_models::MetroEndpoint;
use std::collections::{BTreeSet, HashSet};
use std::sync::Arc;
use trail_logging::LogValue;

/// One TCP port a process of the host listens on.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ListeningProcess {
    pub pid: u32,
    /// The executable's name, without an extension.
    pub name: String,
    pub port: u16,
}

/// The listening TCP sockets of the processes this user can inspect.
pub trait ListeningSockets: Send + Sync {
    fn listening(&self) -> Vec<ListeningProcess>;
}

/// The operating system's own socket table: no subprocess, no port scan.
#[derive(Debug, Clone, Copy, Default)]
pub struct SystemListeningSockets;

fn process_name(process: listeners::Process) -> String {
    // Linux reports the thread name in /proc/<pid>/stat. Node can set it to
    // MainThread, so identify the runtime by the executable when available.
    #[cfg(target_os = "linux")]
    if let Some(executable) = std::path::Path::new(&process.path).file_name().and_then(|s| s.to_str())
        && HostMetroPorts::SERVER_PROCESS_NAMES.contains(&executable)
    {
        return executable.to_owned();
    }
    let name = process.name;
    name.strip_suffix(".exe").map(str::to_owned).unwrap_or(name)
}

impl ListeningSockets for SystemListeningSockets {
    fn listening(&self) -> Vec<ListeningProcess> {
        let sockets = match listeners::get_all() {
            Ok(sockets) => sockets,
            Err(error) => {
                // Metro is then looked for on its default port only.
                LOG.debug("The host's listening sockets are unreadable", &[("cause", LogValue::private(&error))]);
                return Vec::new();
            }
        };
        sockets
            .into_iter()
            .filter(|socket| {
                socket.protocol == listeners::Protocol::TCP && socket.state == listeners::SocketState::Listen
            })
            .map(|socket| {
                let pid = socket.process.pid;
                let name = process_name(socket.process);
                ListeningProcess { pid, name, port: socket.socket.port() }
            })
            .collect()
    }
}

/// The TCP ports this host's JavaScript dev servers listen on.
///
/// Metro is not always on 8081: a second app, a worktree or `--port` puts it elsewhere, and an iOS
/// Simulator (or an Android emulator through `10.0.2.2`) reaches any host port. Trail reads the
/// listening sockets of the user's `node`/`bun` processes, and the target matcher (application id
/// and device) picks the right one.
#[derive(Clone)]
pub struct HostMetroPorts {
    sockets: Arc<dyn ListeningSockets>,
}

impl Default for HostMetroPorts {
    fn default() -> Self {
        Self::new(Arc::new(SystemListeningSockets))
    }
}

impl HostMetroPorts {
    /// The processes Metro and the Expo CLI run as.
    pub const SERVER_PROCESS_NAMES: [&'static str; 2] = ["node", "bun"];

    pub fn new(sockets: Arc<dyn ListeningSockets>) -> Self {
        Self { sockets }
    }

    /// Candidate Metro endpoints: the default port first, then every listening port of a JavaScript
    /// server process, ascending.
    pub fn candidates(&self) -> Vec<MetroEndpoint> {
        let default = crate::ReactNativeDefaults::metro().port;
        let mut ports = vec![default];
        ports.extend(self.listening_ports(&Self::SERVER_PROCESS_NAMES).into_iter().filter(|port| *port != default));
        ports.into_iter().map(MetroEndpoint::new).collect()
    }

    /// The `node`/`bun` processes listening on `port` right now: what a Metro found on that port
    /// runs as. A process watcher on these tells at once when the dev server stops.
    pub fn listening_process_ids(&self, port: u16) -> HashSet<u32> {
        self.sockets
            .listening()
            .into_iter()
            .filter(|socket| socket.port == port && Self::SERVER_PROCESS_NAMES.contains(&socket.name.as_str()))
            .map(|socket| socket.pid)
            .collect()
    }

    /// Listening TCP ports of the processes named `process_names`, ascending.
    pub fn listening_ports(&self, process_names: &[&str]) -> BTreeSet<u16> {
        self.sockets
            .listening()
            .into_iter()
            .filter(|socket| socket.port > 0 && process_names.contains(&socket.name.as_str()))
            .map(|socket| socket.port)
            .collect()
    }
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;

    #[test]
    fn metro_uses_the_executable_when_node_renames_its_main_thread() {
        let name =
            |path: &str| process_name(listeners::Process { pid: 1, name: "MainThread".into(), path: path.into() });
        assert_eq!(name("/usr/bin/node"), "node");
        assert_eq!(name("/usr/bin/bun"), "bun");
        assert_eq!(name("/usr/bin/python"), "MainThread");
        assert_eq!(name(""), "MainThread");
    }
}
