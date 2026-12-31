use super::{FakeIosDeviceState, Script};
use crate::network::{Archives, start};
use async_trait::async_trait;
use std::sync::{Arc, Mutex};
use trail_base::{DeviceId, DeviceNamespace};
use trail_ios_device_contracts::*;

const APP: &str = "com.example.app";

#[test]
fn a_device_without_scoped_recording_never_advertises_inspection_or_proxy_support() {
    use trail_tools::ToolCapabilityStatus;
    let availability = crate::network::capability(false);
    assert_eq!(availability.status, ToolCapabilityStatus::Unavailable);
    assert_eq!(availability.diagnostic.unwrap().code, "ios_http_unavailable");
    assert_eq!(availability.operations.len(), 1);
    assert_eq!(availability.operations[0].id, "inspect");
    assert_eq!(availability.operations[0].status, ToolCapabilityStatus::Unavailable);
}

#[derive(Default)]
struct Service {
    calls: Mutex<Vec<(String, String)>>,
    denied: bool,
    fail_start: bool,
    fail_stop: bool,
}

#[async_trait]
impl IosHttpArchiveService for Service {
    async fn authorize(&self, _: &IosHttpTarget) -> Result<(), IosDeviceServiceFailure> {
        if self.denied {
            return Err(IosDeviceServiceFailure::Refused("private".into()));
        }
        Ok(())
    }

    async fn start(&self, id: &str, target: &IosHttpTarget) -> Result<(), IosDeviceServiceFailure> {
        assert_eq!((&*target.application_id, target.pid), (APP, 42));
        self.calls.lock().unwrap().push(("start".into(), id.into()));
        if self.fail_start {
            return Err(IosDeviceServiceFailure::Timeout("private".into()));
        }
        Ok(())
    }
    async fn next(&self, _: &str) -> Result<(IosHttpTarget, Vec<u8>), IosDeviceServiceFailure> {
        Ok((
            IosHttpTarget { application_id: APP.into(), executable: "/var/Example.app/Example".into(), pid: 43 },
            b"private".to_vec(),
        ))
    }
    async fn stop(&self, id: &str) -> Result<(), IosDeviceServiceFailure> {
        self.calls.lock().unwrap().push(("stop".into(), id.into()));
        if self.fail_stop {
            return Err(IosDeviceServiceFailure::Unavailable("private".into()));
        }
        Ok(())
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

fn device(
    service: Option<Arc<Service>>,
    app: IosDeviceAppDetails,
    processes: Vec<IosDeviceProcess>,
) -> Arc<dyn IosDeviceServices> {
    FakeIosDeviceState::new(Script {
        archive: service.map(|s| s as Arc<dyn IosHttpArchiveService>),
        app: Some(app),
        processes,
        ..Default::default()
    })
    .device_services()
    .unwrap()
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
    let denied = Arc::new(Service { denied: true, ..Default::default() });
    let services = device(Some(denied.clone()), app(), vec![process(42)]);
    assert!(start(services, APP, ("session".into(), 1), record.clone()).await.is_err());
    assert!(denied.calls.lock().unwrap().is_empty());
    let services = device(None, app(), vec![process(42)]);
    assert!(start(services, APP, ("session".into(), 1), record).await.is_err());
    assert!(service.calls.lock().unwrap().is_empty());
    assert!(!dir.path().join("cleanup").exists());
}

#[tokio::test]
async fn changed_process_is_rejected_and_stop_is_idempotent() {
    let dir = tempfile::tempdir().unwrap();
    let record = archives(&dir).record(&device_id()).await.unwrap();
    let service = Arc::new(Service::default());
    let services = device(Some(service.clone()), app(), vec![process(42)]);
    let reader = start(services, APP, ("session".into(), 1), record).await.unwrap();
    let error = reader.next().await.unwrap_err();
    assert!(!error.message.contains("private"));
    reader.stop().await.unwrap();
    reader.stop().await.unwrap();
    let calls = service.calls.lock().unwrap().clone();
    let id = &calls[0].1;
    assert_eq!(calls, [("start".into(), id.clone()), ("stop".into(), id.clone())]);
    assert_eq!(std::fs::read_dir(dir.path().join("cleanup")).unwrap().count(), 0);
}

#[tokio::test]
async fn lost_start_and_stop_recover_only_the_owned_recording_after_restart() {
    let dir = tempfile::tempdir().unwrap();
    let record = archives(&dir).record(&device_id()).await.unwrap();
    let service = Arc::new(Service { fail_start: true, fail_stop: true, ..Default::default() });
    let services = device(Some(service.clone()), app(), vec![process(42)]);
    let Err(error) = start(services, APP, ("session".into(), 1), record).await else { panic!() };
    assert!(!error.message.contains("private"));
    let calls = service.calls.lock().unwrap().clone();
    let id = &calls[0].1;
    assert_eq!(calls, [("start".into(), id.clone()), ("stop".into(), id.clone())]);
    let record = archives(&dir).record(&device_id()).await.unwrap();
    let reconnected = Service::default();
    record.lock().await.recover(&reconnected).await.unwrap();
    record.lock().await.recover(&reconnected).await.unwrap();
    assert_eq!(*reconnected.calls.lock().unwrap(), [("stop".into(), id.clone())]);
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
    let calls = service.calls.lock().unwrap();
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[1], ("stop".into(), calls[0].1.clone()));
    assert!(!marker.path().exists());
}
