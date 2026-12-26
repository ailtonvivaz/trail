use std::io;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::StreamExt;
use reqwest::Url;
use trail_base::{Buffering, EventSender, EventStream, TrailErrorCode, event_stream};
use trail_device::{
    PlatformSetupBlock, PlatformSetupEntry, PlatformSetupFailureClass, PlatformSetupProvider, PlatformSetupReason,
    PlatformSetupRunFailure, PlatformSetupRunInput, PlatformSetupStatus, PlatformSetupStepKind,
};
use trail_ios_device_link::{IosUsbService, IosWindowsUsbSupport};
use trail_setup_download::{PackageDownloadError, PackageHttpTransport, PackageRequest, PackageResponse};
use trail_windows::AdministratorAccess;

use crate::installer_source::is_apple;
use crate::provider::{DRIVER, LICENSE, SERVICE};
use crate::*;

const INSTALLER: &[u8] = b"Apple's installer";

struct Windows {
    service: Option<IosUsbService>,
    driver: Option<bool>,
    access: AdministratorAccess,
    signer: &'static str,
    /// What the administrator's step answers.
    answer: Result<u32, io::ErrorKind>,
    /// Whether the service runs once that step ended well.
    starts: bool,
    calls: Vec<&'static str>,
    listeners: Vec<EventSender<()>>,
}

struct Host(Mutex<Windows>);

impl Host {
    fn new(service: IosUsbService) -> Self {
        Self(Mutex::new(Windows {
            service: Some(service),
            driver: None,
            access: AdministratorAccess::Asks,
            signer: "Apple Inc.",
            answer: Ok(0),
            starts: true,
            calls: Vec::new(),
            listeners: Vec::new(),
        }))
    }

    fn set(self, change: impl FnOnce(&mut Windows)) -> Arc<Self> {
        change(&mut self.0.lock().unwrap());
        Arc::new(self)
    }

    fn calls(&self) -> Vec<&'static str> {
        self.0.lock().unwrap().calls.clone()
    }

    fn administer(&self, call: &'static str) -> io::Result<u32> {
        let mut windows = self.0.lock().unwrap();
        windows.calls.push(call);
        let answer = windows.answer.map_err(io::Error::from)?;
        if windows.starts {
            windows.service = Some(IosUsbService::Running);
            windows.listeners.iter().for_each(|listener| {
                listener.send(());
            });
        }
        Ok(answer)
    }
}

#[async_trait]
impl AppleUsbHost for Host {
    fn support(&self) -> IosWindowsUsbSupport {
        let windows = self.0.lock().unwrap();
        IosWindowsUsbSupport { service: windows.service, device_driver: windows.driver }
    }

    fn administrator_access(&self) -> AdministratorAccess {
        self.0.lock().unwrap().access
    }

    fn signing_organization(&self, path: &Path) -> io::Result<String> {
        // Held while it is checked: nobody can swap it before it runs.
        std::fs::write(path, b"another file").unwrap_err();
        Ok(self.0.lock().unwrap().signer.to_owned())
    }

    async fn unpack(&self, installer: &Path, folder: &Path) -> io::Result<()> {
        assert_eq!(std::fs::read(installer)?, INSTALLER);
        assert!(folder.is_dir());
        std::fs::write(folder.join("AppleMobileDeviceSupport64.msi"), b"service")?;
        self.0.lock().unwrap().calls.push("unpack");
        Ok(())
    }

    fn install(&self, package: &Path) -> io::Result<u32> {
        assert_eq!(std::fs::read(package)?, b"service");
        self.administer("install")
    }

    fn start_service(&self) -> io::Result<u32> {
        self.administer("start")
    }

    fn changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        self.0.lock().unwrap().listeners.push(sender);
        stream
    }
}

struct Apple(i64);

#[async_trait]
impl AppleInstallerSource for Apple {
    async fn current(&self) -> Result<AppleInstaller, PackageDownloadError> {
        let url = Url::parse("https://secure-appldnld.apple.com/itunes12/1-2-3/iTunes64Setup.exe").unwrap();
        Ok(AppleInstaller { url, size_bytes: self.0 })
    }
}

#[async_trait]
impl PackageHttpTransport for Apple {
    async fn open(&self, _: PackageRequest) -> Result<PackageResponse, PackageDownloadError> {
        let body = futures_util::stream::iter([Ok(INSTALLER.to_vec())]).boxed();
        Ok(PackageResponse { status_code: 200, body })
    }
}

struct Setup {
    provider: IosDevicePlatformSetupProvider,
    host: Arc<Host>,
    root: tempfile::TempDir,
}

fn setup(host: Arc<Host>) -> Setup {
    let root = tempfile::tempdir().unwrap();
    let mut parts = IosDeviceSetupParts::new(root.path().join("apple-usb-service"));
    parts.host = host.clone();
    parts.source = Arc::new(Apple(INSTALLER.len() as i64));
    parts.transport = Arc::new(Apple(0));
    parts.start_timeout = Duration::from_millis(50);
    Setup { provider: IosDevicePlatformSetupProvider::new(parts), host, root }
}

impl Setup {
    /// Every step of the plan, as the daemon runs it.
    async fn run(&self) -> Result<(), PlatformSetupRunFailure> {
        for step in self.provider.detect().await.plan {
            let input = PlatformSetupRunInput {
                accepted_licenses: vec![LICENSE.to_owned()],
                ..PlatformSetupRunInput::default()
            };
            self.provider.run(step.kind, input, Arc::new(|_| {})).await?;
        }
        Ok(())
    }

    fn files(&self) -> Vec<String> {
        let Ok(entries) = std::fs::read_dir(self.root.path().join("apple-usb-service")) else { return Vec::new() };
        let mut names: Vec<_> = entries.map(|entry| entry.unwrap().file_name().into_string().unwrap()).collect();
        names.sort();
        names
    }
}

fn kinds(entry: &PlatformSetupEntry) -> Vec<PlatformSetupStepKind> {
    entry.plan.iter().map(|step| step.kind).collect()
}

fn class(failure: PlatformSetupRunFailure) -> Option<PlatformSetupFailureClass> {
    match failure {
        PlatformSetupRunFailure::Step(error) => Some(error.failure_class()),
        PlatformSetupRunFailure::Trail(_) => None,
    }
}

#[tokio::test]
async fn each_state_of_the_service_has_its_own_plan() {
    use PlatformSetupStepKind::{Download, Install};
    let missing = setup(Arc::new(Host::new(IosUsbService::Missing))).provider.detect().await;
    assert_eq!(missing.status, PlatformSetupStatus::NeedsAction);
    assert_eq!(missing.reason, Some(PlatformSetupReason::AppleUsbServiceMissing));
    assert_eq!(kinds(&missing), [Download, Install]);
    assert_eq!(missing.licenses.iter().map(|license| license.id.as_str()).collect::<Vec<_>>(), [LICENSE]);
    assert!(!missing.components[0].installed);

    let stopped = setup(Arc::new(Host::new(IosUsbService::Stopped))).provider.detect().await;
    assert_eq!(stopped.reason, Some(PlatformSetupReason::AppleUsbServiceStopped));
    assert_eq!(kinds(&stopped), [Install]);
    assert!(stopped.licenses.is_empty() && stopped.components[0].installed);

    let ready = setup(Arc::new(Host::new(IosUsbService::Running))).provider.detect().await;
    assert_eq!((ready.status, ready.reason), (PlatformSetupStatus::Ready, None));
    assert!(ready.plan.is_empty());
}

#[tokio::test]
async fn the_driver_is_named_only_while_a_device_is_plugged_in() {
    for driver in [None, Some(true), Some(false)] {
        let host = Host::new(IosUsbService::Running).set(|windows| windows.driver = driver);
        let entry = setup(host).provider.detect().await;
        let named: Vec<_> = entry.components.iter().map(|part| (part.id.as_str(), part.installed)).collect();
        let expected: Vec<_> = [(SERVICE, true)].into_iter().chain(driver.map(|has| (DRIVER, has))).collect();
        assert_eq!(named, expected);
    }
}

#[tokio::test]
async fn nothing_starts_where_windows_can_ask_nobody() {
    let host = Host::new(IosUsbService::Missing).set(|windows| windows.access = AdministratorAccess::Unreachable);
    let entry = setup(host).provider.detect().await;
    let block = PlatformSetupBlock::Toolchain { reason: PlatformSetupReason::AdministratorUnreachable };
    assert!(entry.plan.iter().all(|step| step.blocked_by.as_ref() == Some(&block)));
}

#[tokio::test]
async fn a_missing_service_is_downloaded_and_installed_and_leaves_no_file() {
    let setup = setup(Arc::new(Host::new(IosUsbService::Missing)));
    setup.run().await.unwrap();
    assert_eq!(setup.host.calls(), ["unpack", "install"]);
    assert_eq!(setup.provider.detect().await.status, PlatformSetupStatus::Ready);
    assert!(setup.files().is_empty());
}

#[tokio::test]
async fn a_stopped_service_is_only_started() {
    let setup = setup(Arc::new(Host::new(IosUsbService::Stopped)));
    setup.run().await.unwrap();
    assert_eq!(setup.host.calls(), ["start"]);
}

#[tokio::test]
async fn a_file_signed_by_anyone_else_never_runs() {
    let setup = setup(Host::new(IosUsbService::Missing).set(|windows| windows.signer = "Example Inc."));
    assert_eq!(class(setup.run().await.unwrap_err()), Some(PlatformSetupFailureClass::Integrity));
    assert!(setup.host.calls().is_empty() && setup.files().is_empty());
}

#[tokio::test]
async fn a_refused_administrator_cancels_and_keeps_the_download() {
    let host = Host::new(IosUsbService::Missing).set(|windows| windows.answer = Err(io::ErrorKind::PermissionDenied));
    let setup = setup(host);
    let PlatformSetupRunFailure::Trail(error) = setup.run().await.unwrap_err() else { panic!("not cancelled") };
    assert_eq!(error.code, TrailErrorCode::Cancelled);
    assert!(setup.files().contains(&"iTunes64Setup.exe".to_owned()));
    setup.provider.discard_partial_work().await;
    assert!(setup.files().is_empty());
}

#[tokio::test]
async fn an_installer_that_fails_or_a_service_that_never_starts_is_a_failure() {
    for (answer, starts) in [(1603, true), (0, false)] {
        let host = Host::new(IosUsbService::Missing).set(|windows| {
            windows.answer = Ok(answer);
            windows.starts = starts;
        });
        assert_eq!(class(setup(host).run().await.unwrap_err()), Some(PlatformSetupFailureClass::Tool), "{answer}");
    }
}

#[tokio::test]
async fn the_license_says_where_apple_publishes_it() {
    let setup = setup(Arc::new(Host::new(IosUsbService::Missing)));
    assert!(setup.provider.license_text(LICENSE).await.unwrap().contains("https://www.apple.com/legal/sla/"));
    assert_eq!(setup.provider.license_text("other").await.unwrap_err().code, TrailErrorCode::TargetNotFound);
}

#[test]
fn only_apples_servers_are_asked() {
    let asked = |url: &str| is_apple(&Url::parse(url).unwrap());
    assert!(asked("https://secure-appldnld.apple.com/itunes12/x/iTunes64Setup.exe"));
    for url in [
        "http://www.apple.com/x",
        "https://apple.com.example.com/x",
        "https://notapple.com/x",
        "https://www.apple.com:8443/x",
    ] {
        assert!(!asked(url), "{url}");
    }
    let mut with_a_user = Url::parse("https://www.apple.com/x").unwrap();
    with_a_user.set_username("user").unwrap();
    assert!(!is_apple(&with_a_user));
}

/// Windows answers a new watch with a first notice: following must not answer notices with watches.
#[tokio::test]
async fn following_a_service_that_does_not_change_goes_quiet() {
    for service in ["RpcSs", "Trail Service That Is Not There"] {
        let signals = Mutex::new(0);
        let following = crate::host::follow(service, || *signals.lock().unwrap() += 1);
        tokio::time::timeout(Duration::from_millis(300), following).await.unwrap_err();
        assert!(*signals.lock().unwrap() < 10, "{service}: {signals:?}");
    }
}
