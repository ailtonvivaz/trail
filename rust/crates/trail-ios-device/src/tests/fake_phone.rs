//! A session with an unlocked iPhone that shows Example App, over a scripted accessibility service.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use async_trait::async_trait;
use trail_base::{DeviceId, DeviceNamespace, RuntimeClock, SharedClock};
use trail_ios_device_accessibility::testing::{FakeDeviceServices, FakeRemoteAxElement, FakeRemoteAxService};
use trail_ios_device_contracts::{
    IosDeviceDisplayGeometry, IosDeviceForegroundProcess, IosDeviceInstalledApp, IosDeviceMediaMarker,
};
use trail_ios_device_stream::{IosDeviceScreenStreamHub, IosDeviceScreenStreamHubOptions};
use trail_ios_shared::{IosAutomationElementType, IosSignalBroadcast};

use super::fake_generation::FakeGeneration;
use super::fakes::PHONE;
use crate::{IosDeviceSessionConnection, IosDeviceSessionParts};

pub(super) const APP: &str = "com.example.app";
/// The application's own element.
pub(super) const ROOT: u64 = 1;
const PID: u32 = 4242;

/// A clock whose sleeps return at once, moving it by a second or more.
#[derive(Default)]
struct ImmediateClock(AtomicU64);

#[async_trait]
impl RuntimeClock for ImmediateClock {
    fn now(&self) -> u64 {
        self.0.load(Ordering::SeqCst)
    }

    async fn sleep_until(&self, deadline_nanoseconds: u64) {
        self.0.store(deadline_nanoseconds.max(self.now() + 1_000_000_000), Ordering::SeqCst);
    }
}

pub(super) struct FakePhone {
    pub connection: Arc<IosDeviceSessionConnection>,
    pub generation: Arc<FakeGeneration>,
    pub services: Arc<FakeDeviceServices>,
    pub ax: Arc<FakeRemoteAxService>,
}

fn device_id() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosDevice, PHONE).unwrap()
}

impl FakePhone {
    /// `children` are the elements the test adds under the application's.
    pub fn new(children: Vec<u64>) -> Self {
        Self::with_clock(children, Arc::new(ImmediateClock::default()))
    }

    pub fn with_clock(children: Vec<u64>, clock: SharedClock) -> Self {
        let bundle = "/private/var/containers/Bundle/Application/ABC/Example.app";
        let services = Arc::new(FakeDeviceServices::default());
        {
            let mut script = services.script.lock().unwrap();
            script.installed = vec![IosDeviceInstalledApp::new(APP, "Example App", bundle)];
            script.foreground = vec![IosDeviceForegroundProcess {
                real_app_name: format!("{bundle}/Example"),
                foreground_running: Some(true),
                ..IosDeviceForegroundProcess::new(PID)
            }];
        }
        let ax = Arc::new(FakeRemoteAxService::new(i64::from(PID)));
        ax.add(
            ROOT,
            FakeRemoteAxElement {
                frame: Some((0.0, 0.0, 402.0, 874.0)),
                children,
                automation_type: IosAutomationElementType::Application.raw_value(),
                ..FakeRemoteAxElement::default()
            },
        );
        ax.set_app_root(ROOT, None);
        let generation = FakeGeneration::with_tools(Some((services.clone(), ax.clone())));
        let geometry_source = generation.clone();
        let screen_stream = IosDeviceScreenStreamHub::new(
            generation.clone(),
            device_id(),
            Arc::new(IosDeviceMediaMarker::new(None, PHONE)),
            Arc::new(move || {
                let generation = geometry_source.clone();
                Box::pin(async move { IosDeviceDisplayGeometry::resolve(generation.as_ref(), &device_id()).await })
            }),
            IosDeviceScreenStreamHubOptions { clock: clock.clone(), ..Default::default() },
        );
        let mut parts = IosDeviceSessionParts::new(
            device_id(),
            PHONE.to_owned(),
            generation.clone(),
            Arc::new(IosSignalBroadcast::new()),
            screen_stream,
        );
        parts.clock = clock;
        parts.voice_over_reads_host_touch = false;
        Self { connection: IosDeviceSessionConnection::new(parts), generation, services, ax }
    }
}
