use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::FutureExt;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode, TrailResult};
use trail_ios_device_contracts::*;
use trail_runtime::ConfirmableEffect;

use crate::testing::{FakeByteTransport, FakeDeviceServices, FakeRemoteAxService, handshake_script};
use crate::*;

/// Opens a channel that answers the handshake only once `answers` is true (the daemon was killed).
struct GatedOpener {
    answers: Box<dyn Fn() -> bool + Send + Sync>,
    opens: AtomicUsize,
}

impl GatedOpener {
    fn new(answers: impl Fn() -> bool + Send + Sync + 'static) -> Arc<Self> {
        Arc::new(Self { answers: Box::new(answers), opens: AtomicUsize::new(0) })
    }
}

#[async_trait]
impl IosDeviceRemoteAxOpening for GatedOpener {
    async fn open_remote_ax(
        &self,
        _: Duration,
    ) -> Result<Arc<dyn IosDeviceByteTransport>, IosDeviceByteTransportFailure> {
        self.opens.fetch_add(1, Ordering::SeqCst);
        let open = (self.answers)();
        Ok(FakeByteTransport::new(
            move |message| {
                if open { handshake_script(message).unwrap_or_default() } else { Vec::new() }
            },
        ))
    }
}

fn device_id() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosDevice, "00008150-001A2B3C4D5E6F70").unwrap()
}

fn process(pid: u32, executable: Option<&str>) -> IosDeviceProcess {
    IosDeviceProcess { pid, executable: executable.map(str::to_owned) }
}

fn daemon() -> IosDeviceProcess {
    process(77, Some("file:///usr/libexec/axauditd"))
}

fn others() -> Vec<IosDeviceProcess> {
    vec![
        process(1, Some("file:///sbin/launchd")),
        process(78, Some("file:///usr/libexec/axauditd-helper")),
        process(79, None),
    ]
}

struct Rig {
    services: Arc<FakeDeviceServices>,
    clock: Arc<FakeRuntimeClock>,
    confirmed: Arc<Mutex<Vec<ConfirmableEffect>>>,
    restart: IosDeviceAccessibilityServiceRestart,
}

impl Rig {
    fn new(processes: Vec<IosDeviceProcess>, recovers_after_kill: bool, refuse_confirmation: bool) -> Self {
        let services = Arc::new(FakeDeviceServices::with_processes(processes));
        let killed = services.clone();
        let session = IosDeviceRemoteAxSession::new(
            GatedOpener::new(move || recovers_after_kill && !killed.signals.lock().unwrap().is_empty()),
            device_id(),
            Arc::new(|| true),
            IosDeviceRemoteAxSession::DEFAULT_REQUEST_TIMEOUT,
            Duration::from_millis(30),
        );
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let confirmed = Arc::new(Mutex::new(Vec::new()));
        let asked = confirmed.clone();
        let restart = IosDeviceAccessibilityServiceRestart {
            services: services.clone(),
            remote_ax: Arc::new(session),
            clock: clock.clone(),
            device_id: device_id(),
            confirm: Arc::new(move |request| {
                asked.lock().unwrap().push(request.effect.clone());
                let outcome = if refuse_confirmation { Err(request.required_error()) } else { Ok(()) };
                async move { outcome }.boxed()
            }),
            generation_alive: Arc::new(|| true),
        };
        Self { services, clock, confirmed, restart }
    }

    /// Runs the restart while a pump moves the fake clock past each poll sleep.
    async fn run(&self) -> TrailResult<IosDeviceAccessibilityRestartResult> {
        let clock = self.clock.clone();
        let pump = trail_base::OwnedTask::spawn(async move {
            loop {
                if clock.pending_sleeps() > 0 {
                    clock.advance_by(250_000_000);
                }
                tokio::time::sleep(Duration::from_millis(2)).await;
            }
        });
        let outcome = self.restart.restart().await;
        drop(pump);
        outcome
    }

    fn signals(&self) -> Vec<(u32, IosDeviceSignal)> {
        self.services.signals.lock().unwrap().clone()
    }
}

#[tokio::test]
async fn kills_only_axauditd_and_observes_the_service_answer_again() {
    let mut processes = others();
    processes.push(daemon());
    let rig = Rig::new(processes, true, false);
    let result = rig.run().await.unwrap();
    assert!(result.recovered);
    assert!(result.elapsed_milliseconds >= 250);
    assert_eq!(rig.signals(), [(77, IosDeviceSignal::Kill)]);
    assert_eq!(*rig.confirmed.lock().unwrap(), [ConfirmableEffect::ACCESSIBILITY_SERVICE_RESTART]);
}

#[tokio::test]
async fn no_daemon_in_the_process_list_kills_nothing() {
    let rig = Rig::new(others(), true, false);
    let error = rig.run().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("reason"), Some("accessibility_daemon_not_found"));
    assert!(rig.signals().is_empty());
}

#[tokio::test]
async fn more_than_one_daemon_kills_nothing() {
    let twin = process(99, Some("file:///usr/libexec/axauditd"));
    let rig = Rig::new(vec![daemon(), twin], true, false);
    let error = rig.run().await.unwrap_err();
    assert_eq!(error.detail_value("reason"), Some("accessibility_daemon_ambiguous"));
    assert!(rig.signals().is_empty());
}

#[tokio::test]
async fn a_service_that_never_answers_within_the_clock_is_not_recovered() {
    let rig = Rig::new(vec![daemon()], false, false);
    let result = rig.run().await.unwrap();
    assert!(!result.recovered);
    assert!(result.elapsed_milliseconds >= 5000);
    assert!(result.elapsed_milliseconds <= 5000, "the recovery deadline includes the final handshake probe");
    assert_eq!(rig.signals(), [(77, IosDeviceSignal::Kill)]);
}

#[tokio::test]
async fn a_refused_confirmation_lists_and_kills_nothing() {
    let rig = Rig::new(vec![daemon()], true, true);
    let error = rig.run().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ConfirmationRequired);
    assert_eq!(error.detail_value("effect"), Some("accessibility.service.restart"));
    assert_eq!(*rig.services.calls.lock().unwrap(), 0);
}

#[test]
fn only_an_executable_whose_last_component_is_axauditd_counts() {
    let is_daemon = IosDeviceAccessibilityServiceRestart::is_daemon;
    assert!(is_daemon(Some("file:///usr/libexec/axauditd")));
    assert!(is_daemon(Some("/usr/libexec/axauditd")));
    assert!(!is_daemon(Some("/usr/libexec/axauditd-helper")));
    assert!(!is_daemon(Some("/usr/libexec/axauditd/other")));
    assert!(!is_daemon(None));
}

#[tokio::test]
async fn an_expired_recovery_budget_opens_no_probe_connection() {
    let opener = GatedOpener::new(|| true);
    let session = IosDeviceRemoteAxSession::new(
        opener.clone(),
        device_id(),
        Arc::new(|| true),
        IosDeviceRemoteAxSession::DEFAULT_REQUEST_TIMEOUT,
        IosDeviceRemoteAxSession::DEFAULT_PROBE_TIMEOUT,
    );
    assert!(!session.service_responds(Some(Duration::ZERO)).await);
    assert_eq!(opener.opens.load(Ordering::SeqCst), 0);
    session.shutdown().await;
}

#[tokio::test]
async fn a_missing_application_after_link_recovery_keeps_the_responding_channel() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/138
    let service = Arc::new(FakeRemoteAxService::default());
    let session = IosDeviceRemoteAxSession::new(
        service.clone(),
        device_id(),
        Arc::new(|| true),
        IosDeviceRemoteAxSession::DEFAULT_REQUEST_TIMEOUT,
        IosDeviceRemoteAxSession::DEFAULT_PROBE_TIMEOUT,
    );
    let pid = service.pid;
    let result = session
        .with_reader(|reader| {
            if let [first] = service.transports().as_slice() {
                first.end_from_peer();
            }
            async move { reader.application_root(pid).await }
        })
        .await;
    assert_eq!(result, Err(IosDeviceAxReadError::NoApplicationObject { pid: service.pid }.into()));
    assert_eq!(service.transports().iter().map(|one| one.is_closed()).collect::<Vec<_>>(), [true, false]);
    session.shutdown().await;
}
