//! What the setup asks of Windows.

use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::mpsc;
use trail_base::{Buffering, EventStream, event_stream};
use trail_ios_device_link::IosWindowsUsbSupport;
use trail_logging::{Area, LogValue, Logger};
use trail_windows::{
    AdministratorAccess, ServiceChange, ServiceWatch, UsbWatch, administrator_access, run_as_administrator,
    signing_organization,
};

static LOG: Logger = Logger::new(Area::Ios, "device.setup");

/// Unpacking takes seconds; a window nobody sees would hold it forever.
const UNPACK_TIMEOUT: Duration = Duration::from_secs(300);

#[async_trait]
pub trait AppleUsbHost: Send + Sync {
    fn support(&self) -> IosWindowsUsbSupport;
    fn administrator_access(&self) -> AdministratorAccess;
    /// Who signed the file, once its signature was checked.
    fn signing_organization(&self, path: &Path) -> io::Result<String>;
    /// Unpacks Apple's installer into `folder`, which exists, without installing anything.
    async fn unpack(&self, installer: &Path, folder: &Path) -> io::Result<()>;
    /// Installs a Windows package as an administrator and answers the installer's exit code. Blocks.
    fn install(&self, package: &Path) -> io::Result<u32>;
    /// Starts Apple's service as an administrator and answers the exit code. Blocks.
    fn start_service(&self) -> io::Result<u32>;
    /// Signals that `support` may answer differently.
    fn changes(&self) -> EventStream<()>;
}

pub struct WindowsAppleUsbHost;

/// A program that comes with Windows, by its full path: never one of the same name found elsewhere.
fn system_program(name: &str) -> PathBuf {
    let windows = std::env::var_os("SystemRoot").map_or_else(|| PathBuf::from("C:\\Windows"), PathBuf::from);
    windows.join("System32").join(name)
}

#[async_trait]
impl AppleUsbHost for WindowsAppleUsbHost {
    fn support(&self) -> IosWindowsUsbSupport {
        IosWindowsUsbSupport::read()
    }

    fn administrator_access(&self) -> AdministratorAccess {
        administrator_access().unwrap_or_else(|error| {
            LOG.debug("Windows did not say who administers it", &[("error", LogValue::error(&error))]);
            AdministratorAccess::Asks
        })
    }

    fn signing_organization(&self, path: &Path) -> io::Result<String> {
        signing_organization(path)
    }

    async fn unpack(&self, installer: &Path, folder: &Path) -> io::Result<()> {
        let mut command = tokio::process::Command::new(installer);
        command.arg("/extract").arg(folder).kill_on_drop(true);
        let status = tokio::time::timeout(UNPACK_TIMEOUT, command.status()).await.map_err(io::Error::from)??;
        if status.success() { Ok(()) } else { Err(io::Error::other(format!("the installer ended with {status}"))) }
    }

    fn install(&self, package: &Path) -> io::Result<u32> {
        run_as_administrator(&system_program("msiexec.exe"), &format!("/i \"{}\" /qn /norestart", package.display()))
    }

    fn start_service(&self) -> io::Result<u32> {
        run_as_administrator(&system_program("sc.exe"), &format!("start \"{}\"", IosWindowsUsbSupport::SERVICE))
    }

    fn changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let producer = sender.clone();
        let task = tokio::spawn(follow(IosWindowsUsbSupport::SERVICE, move || {
            producer.send(());
        }))
        .abort_handle();
        sender.on_termination(move |_| task.abort());
        stream
    }
}

/// Signals at each change of `service` or of what is plugged in.
pub(crate) async fn follow(service: &str, changed: impl Fn()) {
    let (sender, mut told) = mpsc::unbounded_channel();
    let notice = || {
        let sender = sender.clone();
        move |change| {
            // Nobody listens once the watch is being dropped.
            let _ = sender.send(change);
        }
    };
    let unwatched = |what: &'static str, error: &io::Error| {
        LOG.debug("Not told of changes", &[("what", LogValue::public(what)), ("error", LogValue::error(error))]);
    };
    let plugged = notice();
    let _usb = UsbWatch::new(move || plugged(None)).inspect_err(|error| unwatched("usb", error)).ok();
    let installed = notice();
    let _installed = ServiceWatch::installed(move |change| installed(Some(change)))
        .inspect_err(|error| unwatched("services", error))
        .ok();
    let watch_state = || {
        let state = notice();
        // Not installed is a usual answer: its coming is told by the watch above.
        ServiceWatch::state(service, move |change| state(Some(change))).ok()
    };
    let mut state = watch_state();
    while let Some(change) = told.recv().await {
        match change {
            Some(ServiceChange::Removing) => state = None,
            Some(ServiceChange::Installed) if state.is_none() => state = watch_state(),
            _ => {}
        }
        changed();
    }
}
