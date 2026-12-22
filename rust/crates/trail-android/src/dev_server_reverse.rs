//! `adb reverse` of a React Native app's dev-server port. On the device `localhost` is the device
//! itself, not the computer where Metro/Expo run; without the rule a dev client pointed at
//! `localhost` stops on its "development servers" screen.
//!
//! One port only, the one the app in use names ([`application_dev_server`]), when Trail launches
//! it, opens its dev client by URL or looks for its inspector: each rule lets every app on the
//! device reach that port of the computer, so no fixed set of ports is opened at Session start.
//!
//! Best effort by design: a release build or an app without Metro needs none of it, so a rule that
//! fails is a debug line with its serial, port and cause, never a failed operation.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use futures_util::future::join_all;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

use crate::command::{AndroidCommand, CommandError, CommandResult, CommandRunner};
use crate::device_user::AndroidDeviceUser;
use crate::log::{DEV_SERVER as LOG, error_field, private};

/// Bounds one `adb reverse`; the rules run in parallel, so this bounds them all.
const COMMAND_TIMEOUT: Duration = Duration::from_secs(5);
const STATUS_TIMEOUT: Duration = Duration::from_millis(1_500);

/// The dev server one debuggable app points at, and whether it reaches it through the phone's
/// loopback (only then does it need an `adb reverse` rule).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ApplicationDevServer {
    pub host: String,
    pub port: u16,
}

impl ApplicationDevServer {
    pub fn new(host: impl Into<String>, port: u16) -> Self {
        Self { host: host.into(), port }
    }

    /// `localhost` / `127.0.0.1` on the phone: the computer is reached only through `adb reverse`.
    pub fn needs_reverse(&self) -> bool {
        ["localhost", "127.0.0.1", "::1", "[::1]"].contains(&self.host.to_lowercase().as_str())
    }
}

/// Where React Native looks for Metro when the app sets nothing.
pub fn default_application_dev_server() -> ApplicationDevServer {
    ApplicationDevServer::new("localhost", 8081)
}

/// What one app's preferences say about its dev server.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ApplicationDevServerSetting {
    /// `run-as` refused (a release build has no Metro) or adb failed.
    Unreadable,
    /// Debuggable, without `debug_http_host`: a React Native app would use `localhost:8081`, but so
    /// is every other debuggable app (the Runner included), so this alone names no dev server.
    Unset,
    /// `debug_http_host`, which React Native and Expo's dev launcher both write.
    Configured(ApplicationDevServer),
}

impl ApplicationDevServerSetting {
    /// The dev server the app uses: the one it names, else React Native's default, which on a
    /// phone is its own `localhost:8081` and on an emulator the computer through `10.0.2.2` (no
    /// rule needed, so `None`). `None` when unreadable.
    pub fn dev_server(&self, physical: bool) -> Option<ApplicationDevServer> {
        match self {
            Self::Unreadable => None,
            Self::Unset => physical.then(default_application_dev_server),
            Self::Configured(server) => Some(server.clone()),
        }
    }
}

/// The dev server a debuggable app names (React Native's "Debug server host & port for device",
/// `debug_http_host` in the app's default shared preferences). Each failure is a debug line.
pub async fn application_dev_server<R: CommandRunner>(
    application_id: &str,
    adb_path: &Path,
    serial: &str,
    runner: &R,
    user: AndroidDeviceUser,
) -> ApplicationDevServerSetting {
    if !is_package_name(application_id) {
        LOG.debug("android_dev_server_invalid_package", &[("serial", private(serial))]);
        return ApplicationDevServerSetting::Unreadable;
    }
    // `run-as <package> --user <id> <command>`: its user option follows the package. `cat` of a
    // missing file fails like a non-debuggable app does; `|| true` keeps the exit status for
    // `run-as` alone.
    let mut arguments: Vec<String> =
        ["-s", serial, "shell", "run-as", application_id].map(str::to_owned).to_vec();
    arguments.extend(user.arguments());
    arguments.extend([
        "sh".to_owned(),
        "-c".to_owned(),
        format!("'cat shared_prefs/{application_id}_preferences.xml 2>/dev/null || true'"),
    ]);
    let result = match run(runner, adb_path, arguments, 64 * 1_024).await {
        Ok(result) => result,
        Err(error) => {
            LOG.debug(
                "android_dev_server_unreadable",
                &[("serial", private(serial)), ("app", private(application_id)), error_field(&error)],
            );
            return ApplicationDevServerSetting::Unreadable;
        }
    };
    if !result.termination.succeeded() || result.standard_output.trim().starts_with("run-as:") {
        let cause = format!("{}{}", result.standard_output, result.standard_error);
        LOG.debug(
            "android_dev_server_unreadable",
            &[
                ("serial", private(serial)),
                ("app", private(application_id)),
                ("termination", private(format!("{:?}", result.termination))),
                ("cause", private(cause.trim().chars().take(200).collect::<String>())),
            ],
        );
        return ApplicationDevServerSetting::Unreadable;
    }
    dev_server_from_preferences(&result.standard_output)
        .map_or(ApplicationDevServerSetting::Unset, ApplicationDevServerSetting::Configured)
}

/// `<string name="debug_http_host">192.0.2.10:8082</string>` → that host and port. A host without a
/// port, or a blank value, is React Native's default port on that host.
pub fn dev_server_from_preferences(xml: &str) -> Option<ApplicationDevServer> {
    let (_, rest) = xml.split_once("name=\"debug_http_host\">")?;
    let value = rest.split_once("</string>")?.0.trim();
    if value.is_empty() {
        return None;
    }
    let default_port = default_application_dev_server().port;
    // An unbracketed IPv6 address (`::1`) is a host alone.
    if value.matches(':').count() > 1 && !value.starts_with('[') {
        return Some(ApplicationDevServer::new(value, default_port));
    }
    if !value.ends_with(']')
        && let Some((host, port)) = value.rsplit_once(':')
        && let Ok(port) = port.parse::<u16>()
        && port > 0
    {
        return Some(ApplicationDevServer::new(host, port));
    }
    Some(ApplicationDevServer::new(value, default_port))
}

/// The dev server a dev client was opened on by URL: Expo's
/// `<scheme>://expo-development-client/?url=http%3A%2F%2F127.0.0.1%3A8081`. `None` for any other
/// URL.
pub fn dev_server_from_opened_url(opened: &str) -> Option<ApplicationDevServer> {
    let opened = url::Url::parse(opened).ok()?;
    if opened.host_str() != Some("expo-development-client") {
        return None;
    }
    let value = opened.query()?.split('&').find_map(|item| item.strip_prefix("url="))?;
    let value = percent_encoding::percent_decode_str(value).decode_utf8().ok()?;
    let server = url::Url::parse(&value).ok()?;
    let host = server.host_str().filter(|host| !host.is_empty())?;
    let port = server.port().unwrap_or(if server.scheme() == "https" { 443 } else { 80 });
    (port > 0).then(|| ApplicationDevServer::new(host, port))
}

/// Android package names: letters, digits, `_` and `.`; nothing a shell could read otherwise.
pub fn is_package_name(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 255
        && value.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'.')
}

/// Whether a port of this computer answers as Metro.
pub type MetroProbe = Arc<dyn Fn(u16) -> futures_util::future::BoxFuture<'static, bool> + Send + Sync>;

pub fn metro_probe() -> MetroProbe {
    Arc::new(|port| Box::pin(answers_as_metro(port)))
}

/// Whether `127.0.0.1:port` is a Metro dev server, asked over HTTP with no proxy.
pub async fn answers_as_metro(port: u16) -> bool {
    match tokio::time::timeout(STATUS_TIMEOUT, ask_status(port)).await {
        Ok(Ok(answer)) => answer,
        Ok(Err(error)) => {
            LOG.debug("android_dev_server_status_unanswered", &[("port", private(port)), error_field(&error)]);
            false
        }
        Err(error) => {
            LOG.debug("android_dev_server_status_unanswered", &[("port", private(port)), error_field(&error)]);
            false
        }
    }
}

async fn ask_status(port: u16) -> std::io::Result<bool> {
    const LIMIT: u64 = 8 * 1_024;
    let mut socket = TcpStream::connect(("127.0.0.1", port)).await?;
    let request = format!("GET /status HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n");
    socket.write_all(request.as_bytes()).await?;
    let mut response = Vec::new();
    let mut limited = socket.take(LIMIT);
    let mut chunk = [0u8; 1_024];
    // A server that keeps the connection open has answered once the status text is there.
    loop {
        let count = limited.read(&mut chunk).await?;
        response.extend_from_slice(&chunk[..count]);
        let text = String::from_utf8_lossy(&response);
        let ok = text.lines().next().is_some_and(|line| line.split(' ').nth(1) == Some("200"));
        let running = text
            .split_once("\r\n\r\n")
            .is_some_and(|(_, body)| body.contains("packager-status:running"));
        if count == 0 || (ok && running) {
            return Ok(ok && running);
        }
    }
}

/// Reverses the app's dev-server port, only when it is the device's loopback and only when that
/// port of this computer answers as Metro (`/status` → `packager-status:running`). The port comes
/// from the app (its preferences, a URL it was opened with), so without the check a debuggable app
/// could have Trail open any service listening on the computer's loopback to every app on the
/// device. A Metro started later is reversed the next time Trail looks for the inspector.
pub async fn reverse_if_metro<R: CommandRunner>(
    server: &ApplicationDevServer,
    adb_path: &Path,
    serial: &str,
    runner: &R,
    ledger: &AndroidDevServerReverseLedger,
    is_metro: &MetroProbe,
) {
    if !server.needs_reverse() {
        return;
    }
    if !is_metro(server.port).await {
        LOG.debug(
            "android_adb_reverse_skipped_not_metro",
            &[("serial", private(serial)), ("port", private(server.port))],
        );
        return;
    }
    apply(&[server.port], adb_path, serial, runner, ledger).await;
}

/// Applies one `adb reverse tcp:P tcp:P` per port, in parallel. Never fails.
///
/// `adb reverse --list` comes first: a port the device already reverses (the user's own rule, or
/// one a Session of this daemon made) is left alone and is not recorded, so the Session's end never
/// removes a rule Trail did not create. Each rule Trail creates is recorded in `ledger`, and
/// [`release`] removes exactly those.
pub async fn apply<R: CommandRunner>(
    ports: &[u16],
    adb_path: &Path,
    serial: &str,
    runner: &R,
    ledger: &AndroidDevServerReverseLedger,
) {
    if ports.is_empty() {
        return;
    }
    let existing = listed_ports(adb_path, serial, runner).await;
    let missing = ports.iter().copied().filter(|port| {
        let preexisting = existing.as_ref().is_some_and(|existing| existing.contains(port));
        if preexisting {
            LOG.debug("android_adb_reverse_preexisting", &[("serial", private(serial)), ("port", private(port))]);
        }
        !preexisting
    });
    join_all(missing.map(|port| async move {
        if reverse(port, adb_path, serial, runner).await {
            ledger.record(port, serial);
        }
    }))
    .await;
}

/// Removes the rules Trail created on `serial` (the ledger's ports), at the Session's end. Best
/// effort: a port that could not be removed is a debug line and is dropped from the ledger either
/// way (the device may be gone; a later Session lists before it creates).
pub async fn release<R: CommandRunner>(
    adb_path: &Path,
    serial: &str,
    runner: &R,
    ledger: &AndroidDevServerReverseLedger,
) {
    let ports = ledger.take(serial);
    join_all(ports.into_iter().map(|port| remove(port, adb_path, serial, runner))).await;
}

/// The device-side ports `adb reverse --list` shows; `None` when the list could not be read.
pub async fn listed_ports<R: CommandRunner>(adb_path: &Path, serial: &str, runner: &R) -> Option<HashSet<u16>> {
    let arguments = ["-s", serial, "reverse", "--list"].map(str::to_owned).to_vec();
    match run(runner, adb_path, arguments, 16 * 1_024).await {
        Ok(result) if result.termination.succeeded() => Some(parse_reverse_list(&result.standard_output)),
        Ok(result) => {
            LOG.debug(
                "android_adb_reverse_list_failed",
                &[("serial", private(serial)), ("termination", private(format!("{:?}", result.termination)))],
            );
            None
        }
        Err(error) => {
            LOG.debug("android_adb_reverse_list_failed", &[("serial", private(serial)), error_field(&error)]);
            None
        }
    }
}

/// A line is `<serial> <device socket> <host socket>`, e.g. `host-19 tcp:8081 tcp:8081`.
pub fn parse_reverse_list(output: &str) -> HashSet<u16> {
    output
        .split(['\n', '\r'])
        .filter_map(|line| {
            let tokens: Vec<&str> = line.split_whitespace().collect();
            let device_socket = tokens.get(tokens.len().checked_sub(2)?)?;
            device_socket.strip_prefix("tcp:")?.parse().ok()
        })
        .collect()
}

/// Whether the rule was created.
async fn reverse<R: CommandRunner>(port: u16, adb_path: &Path, serial: &str, runner: &R) -> bool {
    let socket = format!("tcp:{port}");
    let arguments = ["-s", serial, "reverse", &socket, &socket].map(str::to_owned).to_vec();
    rule_command(runner, adb_path, arguments, "android_adb_reverse_failed", serial, port).await
}

async fn remove<R: CommandRunner>(port: u16, adb_path: &Path, serial: &str, runner: &R) {
    let socket = format!("tcp:{port}");
    let arguments = ["-s", serial, "reverse", "--remove", &socket].map(str::to_owned).to_vec();
    if rule_command(runner, adb_path, arguments, "android_adb_reverse_remove_failed", serial, port).await {
        LOG.debug("android_adb_reverse_removed", &[("serial", private(serial)), ("port", private(port))]);
    }
}

async fn rule_command<R: CommandRunner>(
    runner: &R,
    adb_path: &Path,
    arguments: Vec<String>,
    failure: &'static str,
    serial: &str,
    port: u16,
) -> bool {
    match run(runner, adb_path, arguments, 4 * 1_024).await {
        Ok(result) if result.termination.succeeded() => true,
        Ok(result) => {
            LOG.debug(
                failure,
                &[
                    ("serial", private(serial)),
                    ("port", private(port)),
                    ("termination", private(format!("{:?}", result.termination))),
                    ("stderr", private(result.standard_error.trim().chars().take(200).collect::<String>())),
                ],
            );
            false
        }
        Err(error) => {
            LOG.debug(failure, &[("serial", private(serial)), ("port", private(port)), error_field(&error)]);
            false
        }
    }
}

async fn run<R: CommandRunner>(
    runner: &R,
    adb_path: &Path,
    arguments: Vec<String>,
    output_limit_bytes: usize,
) -> Result<CommandResult, CommandError> {
    let mut command = AndroidCommand::new(PathBuf::from(adb_path), arguments);
    command.output_limit_bytes = output_limit_bytes;
    runner.run(command, COMMAND_TIMEOUT).await
}

/// The `adb reverse` rules Trail created, per device serial, so the Session's end removes those and
/// only those. Process-wide: the application provider and the React Native Tool provider both
/// create rules for the same device and share one record.
#[derive(Debug, Default)]
pub struct AndroidDevServerReverseLedger {
    ports_by_serial: Mutex<HashMap<String, HashSet<u16>>>,
}

impl AndroidDevServerReverseLedger {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn shared() -> Arc<Self> {
        static SHARED: LazyLock<Arc<AndroidDevServerReverseLedger>> = LazyLock::new(Arc::default);
        Arc::clone(&SHARED)
    }

    fn lock(&self) -> MutexGuard<'_, HashMap<String, HashSet<u16>>> {
        self.ports_by_serial.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn record(&self, port: u16, serial: &str) {
        self.lock().entry(serial.to_owned()).or_default().insert(port);
    }

    /// The ports recorded for `serial`, forgotten at once.
    pub fn take(&self, serial: &str) -> HashSet<u16> {
        self.lock().remove(serial).unwrap_or_default()
    }

    pub fn ports(&self, serial: &str) -> HashSet<u16> {
        self.lock().get(serial).cloned().unwrap_or_default()
    }
}
