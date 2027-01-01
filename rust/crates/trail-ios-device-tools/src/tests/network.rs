use super::{FakeIosDeviceState, Script};
use crate::network::{Archives, start};
use async_trait::async_trait;
use std::sync::{Arc, Mutex};
use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode};
use trail_ios_device_contracts::*;

const APP: &str = "com.example.app";

#[test]
fn a_device_without_http_recording_never_advertises_inspection_or_proxy_support() {
    use trail_tools::ToolCapabilityStatus;
    let availability = crate::network::capability(false);
    assert_eq!(availability.status, ToolCapabilityStatus::Unavailable);
    assert_eq!(availability.diagnostic.unwrap().code, "ios_http_unavailable");
    assert_eq!(availability.operations.len(), 1);
    assert_eq!(availability.operations[0].id, "inspect");
    assert_eq!(availability.operations[0].status, ToolCapabilityStatus::Unavailable);
}

/// The recording of a device: what it was asked, and where its entries go.
#[derive(Default)]
struct Service {
    calls: Arc<Mutex<Vec<&'static str>>>,
    events: Mutex<Option<IosDeviceChannelEventHandler>>,
    fail_open: Option<IosDeviceServiceFailure>,
    fail_close: bool,
    fail_clear: bool,
}

struct Recording {
    calls: Arc<Mutex<Vec<&'static str>>>,
    fail: bool,
}

fn outcome(fail: bool) -> Result<(), IosDeviceServiceFailure> {
    if fail { Err(IosDeviceServiceFailure::Unavailable("private".into())) } else { Ok(()) }
}

#[async_trait]
impl IosDeviceChannel for Recording {
    async fn close(&self) -> Result<(), IosDeviceServiceFailure> {
        self.calls.lock().unwrap().push("close");
        outcome(self.fail)
    }
}

#[async_trait]
impl IosHttpArchiveService for Service {
    async fn open_http_archive(
        &self,
        pid: u32,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        assert_eq!(pid, 42);
        self.calls.lock().unwrap().push("open");
        if let Some(failure) = &self.fail_open {
            return Err(failure.clone());
        }
        *self.events.lock().unwrap() = Some(events);
        Ok(Arc::new(Recording { calls: self.calls.clone(), fail: self.fail_close }))
    }

    async fn clear_http_archive(&self) -> Result<(), IosDeviceServiceFailure> {
        self.calls.lock().unwrap().push("clear");
        outcome(self.fail_clear)
    }
}

impl Service {
    fn calls(&self) -> Vec<&'static str> {
        self.calls.lock().unwrap().clone()
    }

    fn send(&self, event: IosDeviceChannelEvent) {
        let events = self.events.lock().unwrap().clone().expect("no recording is open");
        events(event);
    }

    fn entry(&self, url: &str) {
        let entry = serde_json::json!({
            "startedDateTime": "2026-01-01T12:00:00Z",
            "request": {"method": "GET", "url": url},
            "response": {"status": 200},
        });
        self.send(IosDeviceChannelEvent::Element(serde_json::to_vec(&entry).unwrap()));
    }
}

fn app() -> IosDeviceAppDetails {
    IosDeviceAppDetails {
        bundle_identifier: APP.into(),
        application_type: Some("User".into()),
        path: Some("/private/var/Example.app".into()),
        get_task_allow: Some(true),
        ..Default::default()
    }
}

fn process(pid: u32) -> IosDeviceProcess {
    IosDeviceProcess { pid, executable: Some("file:///var/Example.app/Example".into()) }
}

fn phone(
    service: Option<Arc<Service>>,
    app: IosDeviceAppDetails,
    processes: Vec<IosDeviceProcess>,
) -> FakeIosDeviceState {
    FakeIosDeviceState::new(Script {
        archive: service.map(|s| s as Arc<dyn IosHttpArchiveService>),
        app: Some(app),
        processes,
        ..Default::default()
    })
}

fn device(
    service: Option<Arc<Service>>,
    app: IosDeviceAppDetails,
    processes: Vec<IosDeviceProcess>,
) -> Arc<dyn IosDeviceServices> {
    phone(service, app, processes).device_services().unwrap()
}

fn markers(dir: &tempfile::TempDir) -> usize {
    std::fs::read_dir(dir.path().join("cleanup")).unwrap().count()
}

fn archives(dir: &tempfile::TempDir) -> Archives {
    let mut store = Archives::default();
    store.directory = Some(dir.path().join("cleanup"));
    store
}

fn device_id() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosDevice, "sample").unwrap()
}

#[tokio::test]
async fn only_one_matching_development_process_can_start() {
    let dir = tempfile::tempdir().unwrap();
    let record = archives(&dir).record(&device_id()).await.unwrap();
    let service = Arc::new(Service::default());
    for details in [
        IosDeviceAppDetails { get_task_allow: None, ..app() },
        IosDeviceAppDetails { get_task_allow: Some(false), ..app() },
        IosDeviceAppDetails { beta_reports_active: Some(true), ..app() },
        IosDeviceAppDetails { application_type: Some("System".into()), ..app() },
        IosDeviceAppDetails { bundle_identifier: "com.example.other".into(), ..app() },
        IosDeviceAppDetails { signer_identity: Some("Apple iPhone OS Application Signing".into()), ..app() },
    ] {
        let services = device(Some(service.clone()), details, vec![process(42)]);
        assert!(start(services, APP, ("session".into(), 1), record.clone()).await.is_err());
    }
    for processes in [
        vec![],
        vec![process(42), process(43)],
        vec![process(0)],
        vec![IosDeviceProcess { pid: 42, executable: Some("/var/Example.app/PlugIns/Other".into()) }],
    ] {
        let services = device(Some(service.clone()), app(), processes);
        assert!(start(services, APP, ("session".into(), 1), record.clone()).await.is_err());
    }
    let services = device(None, app(), vec![process(42)]);
    assert!(start(services, APP, ("session".into(), 1), record).await.is_err());
    assert!(service.calls().is_empty());
    assert!(!dir.path().join("cleanup").exists());
}

#[tokio::test]
async fn an_app_without_a_development_signature_is_refused_with_what_to_do() {
    let dir = tempfile::tempdir().unwrap();
    let record = archives(&dir).record(&device_id()).await.unwrap();
    let store = IosDeviceAppDetails { get_task_allow: Some(false), ..app() };
    let services = device(Some(Arc::new(Service::default())), store, vec![process(42)]);
    let Err(error) = start(services, APP, ("session".into(), 1), record).await else { panic!() };
    assert_eq!(error.details[0].value, "ios_app_not_debuggable");
    assert!(error.message.contains("App Store and TestFlight") && error.message.contains("development build"));
}

#[tokio::test]
async fn an_app_the_device_does_not_have_is_said_to_be_missing() {
    let dir = tempfile::tempdir().unwrap();
    let record = archives(&dir).record(&device_id()).await.unwrap();
    let services = FakeIosDeviceState::new(Script { processes: vec![process(42)], ..Default::default() })
        .device_services()
        .unwrap();
    let Err(error) = start(services, APP, ("session".into(), 1), record).await else { panic!() };
    assert_eq!(error.code, TrailErrorCode::ApplicationNotInstalled);
    assert!(!dir.path().join("cleanup").exists());
}

#[tokio::test]
async fn entries_reach_the_reader_and_the_stop_of_the_recording_clears_the_record() {
    let dir = tempfile::tempdir().unwrap();
    let record = archives(&dir).record(&device_id()).await.unwrap();
    let service = Arc::new(Service::default());
    let phone = phone(Some(service.clone()), app(), vec![process(42)]);
    let reader = start(phone.device_services().unwrap(), APP, ("session".into(), 1), record).await.unwrap();
    assert_eq!(markers(&dir), 1);
    // What is not an HTTP exchange is left out, and the next one still comes.
    service.entry("wss://example.com/socket");
    service.send(IosDeviceChannelEvent::Element(b"[]".to_vec()));
    service.entry("https://example.com/path");
    let rows = reader.next().await.unwrap();
    assert_eq!(rows[0].event.url.as_deref(), Some("https://example.com/path"));
    reader.stop().await.unwrap();
    reader.stop().await.unwrap();
    assert_eq!(service.calls(), ["open", "close"]);
    assert_eq!(phone.channels()[0].close_count(), 1);
    assert_eq!(markers(&dir), 0);
}

#[tokio::test]
async fn the_end_of_the_recording_or_of_its_process_ends_the_inspection_after_what_was_read() {
    for process_ended in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let record = archives(&dir).record(&device_id()).await.unwrap();
        let service = Arc::new(Service::default());
        let phone = phone(Some(service.clone()), app(), vec![process(42)]);
        let reader = start(phone.device_services().unwrap(), APP, ("session".into(), 1), record).await.unwrap();
        service.entry("https://example.com/last");
        if process_ended {
            phone.end_process();
        } else {
            let failure = IosDeviceServiceFailure::Unavailable("private".into());
            service.send(IosDeviceChannelEvent::Ended(Some(failure)));
        }
        assert!(!reader.next().await.unwrap().is_empty());
        let error = reader.next().await.unwrap_err();
        assert_eq!(error.details[0].value, "ios_http_disconnected");
        assert!(!error.message.contains("private"));
    }
}

#[tokio::test]
async fn entries_nobody_reads_end_the_inspection_instead_of_growing() {
    let dir = tempfile::tempdir().unwrap();
    let record = archives(&dir).record(&device_id()).await.unwrap();
    let service = Arc::new(Service::default());
    let services = device(Some(service.clone()), app(), vec![process(42)]);
    let reader = start(services, APP, ("session".into(), 1), record).await.unwrap();
    for _ in 0..3 {
        service.send(IosDeviceChannelEvent::Element(vec![b' '; 24 * 1024 * 1024]));
    }
    assert!(reader.next().await.is_err());
}

#[tokio::test]
async fn a_replaced_process_stops_the_recording_that_had_started() {
    let dir = tempfile::tempdir().unwrap();
    let record = archives(&dir).record(&device_id()).await.unwrap();
    // The process that comes after the recording opened is another one.
    struct Replacing(Arc<Service>, Mutex<Option<FakeIosDeviceState>>);
    #[async_trait]
    impl IosHttpArchiveService for Replacing {
        async fn open_http_archive(
            &self,
            pid: u32,
            events: IosDeviceChannelEventHandler,
        ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
            self.1.lock().unwrap().as_ref().unwrap().set_processes(vec![process(43)]);
            self.0.open_http_archive(pid, events).await
        }
        async fn clear_http_archive(&self) -> Result<(), IosDeviceServiceFailure> {
            self.0.clear_http_archive().await
        }
    }
    let service = Arc::new(Service::default());
    let replacing = Arc::new(Replacing(service.clone(), Mutex::new(None)));
    let phone = FakeIosDeviceState::new(Script {
        archive: Some(replacing.clone()),
        app: Some(app()),
        processes: vec![process(42)],
        ..Default::default()
    });
    *replacing.1.lock().unwrap() = Some(phone.clone());
    assert!(start(phone.device_services().unwrap(), APP, ("session".into(), 1), record).await.is_err());
    assert_eq!(service.calls(), ["open", "close"]);
    assert_eq!(markers(&dir), 0);
}

#[tokio::test]
async fn a_device_that_could_not_record_leaves_nothing_to_recover() {
    let dir = tempfile::tempdir().unwrap();
    let record = archives(&dir).record(&device_id()).await.unwrap();
    let fail_open = Some(IosDeviceServiceFailure::Unsupported("private".into()));
    let service = Arc::new(Service { fail_open, fail_clear: true, ..Default::default() });
    let services = device(Some(service.clone()), app(), vec![process(42)]);
    let Err(error) = start(services, APP, ("session".into(), 1), record).await else { panic!() };
    assert_eq!(error.details[0].value, "ios_http_unavailable");
    assert!(!error.message.contains("private"));
    assert_eq!(service.calls(), ["open"]);
    assert_eq!(markers(&dir), 0);
}

#[tokio::test]
async fn a_recording_cut_midway_is_turned_off_once_the_device_is_back() {
    let dir = tempfile::tempdir().unwrap();
    let record = archives(&dir).record(&device_id()).await.unwrap();
    let service = Arc::new(Service { fail_close: true, fail_clear: true, ..Default::default() });
    let services = device(Some(service.clone()), app(), vec![process(42)]);
    let reader = start(services, APP, ("session".into(), 1), record).await.unwrap();
    for _ in 0..2 {
        let error = reader.stop().await.unwrap_err();
        assert_eq!(error.details[0].value, "ios_http_cleanup_pending");
    }
    // The recording closes once; a close of what is closed would not prove a stop.
    assert_eq!(service.calls(), ["open", "close", "clear", "clear"]);
    assert_eq!(markers(&dir), 1);

    // Another run of the daemon finds the record, turns recording off once and forgets it.
    let record = archives(&dir).record(&device_id()).await.unwrap();
    let reconnected = Service::default();
    record.lock().await.recover(&reconnected).await.unwrap();
    record.lock().await.recover(&reconnected).await.unwrap();
    assert_eq!(reconnected.calls(), ["clear"]);
    assert_eq!(markers(&dir), 0);
}

#[tokio::test]
async fn an_inspection_hears_that_its_recording_was_turned_off_by_the_recovery() {
    let dir = tempfile::tempdir().unwrap();
    let record = archives(&dir).record(&device_id()).await.unwrap();
    let service = Arc::new(Service { fail_close: true, fail_clear: true, ..Default::default() });
    let services = device(Some(service), app(), vec![process(42)]);
    let reader = start(services, APP, ("session".into(), 1), record.clone()).await.unwrap();
    reader.stop().await.unwrap_err();
    tokio::select! {
        biased;
        () = reader.turned_off() => panic!("it is still on"),
        () = std::future::ready(()) => {}
    }
    let back = Service::default();
    let recovery = async { record.lock().await.recover(&back).await.unwrap() };
    tokio::join!(reader.turned_off(), recovery);
    reader.stop().await.unwrap();
}

#[tokio::test]
async fn the_end_of_a_lost_recording_does_not_end_the_next_one_but_the_person_does() {
    let turned_off = || IosDeviceChannelEvent::Ended(Some(IosDeviceServiceFailure::Refused("private".into())));
    let dir = tempfile::tempdir().unwrap();
    let record = archives(&dir).record(&device_id()).await.unwrap();
    let lost = Arc::new(Service { fail_close: true, fail_clear: true, ..Default::default() });
    let services = device(Some(lost), app(), vec![process(42)]);
    let reader = start(services, APP, ("session".into(), 1), record.clone()).await.unwrap();
    reader.stop().await.unwrap_err();
    record.lock().await.recover(&Service::default()).await.unwrap();

    let service = Arc::new(Service::default());
    let services = device(Some(service.clone()), app(), vec![process(42)]);
    let reader = start(services, APP, ("session".into(), 2), record).await.unwrap();
    service.send(turned_off());
    let request = async {
        while service.calls() != ["open", "close", "open"] {
            tokio::task::yield_now().await;
        }
        service.entry("https://example.com/after");
    };
    let (heard, ()) = tokio::join!(reader.next(), request);
    assert!(!heard.unwrap().is_empty());
    assert_eq!(markers(&dir), 1);

    service.send(turned_off());
    assert_eq!(reader.next().await.unwrap_err().details[0].value, "ios_http_disconnected");
    reader.stop().await.unwrap();
    assert_eq!(service.calls(), ["open", "close", "open", "close"]);
    assert_eq!(markers(&dir), 0);
}

#[tokio::test]
async fn a_start_recovers_first_and_does_not_record_while_it_cannot() {
    let dir = tempfile::tempdir().unwrap();
    let store = archives(&dir);
    let record = store.record(&device_id()).await.unwrap();
    let fail_open = Some(IosDeviceServiceFailure::Timeout("private".into()));
    let lost = Arc::new(Service { fail_open, fail_clear: true, ..Default::default() });
    for _ in 0..2 {
        let services = device(Some(lost.clone()), app(), vec![process(42)]);
        let Err(error) = start(services, APP, ("session".into(), 1), record.clone()).await else { panic!() };
        assert_eq!(error.details[0].value, "ios_http_cleanup_pending");
    }
    assert_eq!(lost.calls(), ["open", "clear", "clear"]);
    let service = Arc::new(Service::default());
    let services = device(Some(service.clone()), app(), vec![process(42)]);
    start(services, APP, ("session".into(), 2), record).await.unwrap();
    assert_eq!(service.calls(), ["clear", "open"]);
}

#[tokio::test]
async fn a_damaged_recovery_file_does_not_suppress_a_live_stop() {
    let dir = tempfile::tempdir().unwrap();
    let record = archives(&dir).record(&device_id()).await.unwrap();
    let service = Arc::new(Service::default());
    let services = device(Some(service.clone()), app(), vec![process(42)]);
    let reader = start(services, APP, ("session".into(), 1), record).await.unwrap();
    let marker = std::fs::read_dir(dir.path().join("cleanup")).unwrap().next().unwrap().unwrap();
    std::fs::write(marker.path(), []).unwrap();
    reader.stop().await.unwrap();
    assert_eq!(service.calls(), ["open", "close"]);
    assert!(!marker.path().exists());
}
