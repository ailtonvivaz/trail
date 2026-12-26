use std::collections::HashMap;
use std::sync::Arc;

use trail_base::{DeviceId, DeviceNamespace, SharedClock};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_runtime::{
    DevicePhysicalOrientation, InputAction, InputActionRequest, InputCompletionPolicy, NormalizedPoint, PerceptionRole,
    PhysicalInputAction, PlatformActionResult, PlatformPerceptionNode, PlatformPerceptionObservation,
    PlatformScreenshot, ScreenGeometry, ScreenPixelSize, ScreenRect, SessionClientKind, SessionOwnerRequest,
};
use trail_session::testing::{
    FakeIdGenerator, FakeInputFixture, FakeOutputFixture, FakeRuntimeClock, FakeSessionAdapter,
};
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, SessionAdapter};

/// A started Android Emulator of a fake adapter whose screen shows a button, behind a Runtime
/// on a fake clock with counting ids.
pub struct AndroidHardeningFixture {
    pub device: DeviceDescriptor,
    pub geometry: ScreenGeometry,
    pub adapter: Arc<FakeSessionAdapter>,
    pub runtime: Arc<RuntimeCoordinator>,
}

impl AndroidHardeningFixture {
    pub const APPLICATION_ID: &str = "com.example.app";

    pub fn new() -> Self {
        let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "hardening-emulator").unwrap();
        let mut init = DeviceDescriptorInit::new(
            device_id,
            "Android Hardening Emulator",
            "Android Fake",
            DeviceObservedState::Started,
            1,
        );
        init.boot_identity = Some("android-hardening-boot".to_owned());
        let device = DeviceDescriptor::new(init).unwrap();
        let geometry = ScreenGeometry::new(
            ScreenRect::new(0.0, 0.0, 50.0, 100.0).unwrap(),
            Some(ScreenPixelSize::new(100, 200).unwrap()),
            2.0,
            Some(DevicePhysicalOrientation::Portrait),
            None,
            None,
        )
        .unwrap();
        let screenshot = PlatformScreenshot::new(png_header(100, 200), geometry, "a".repeat(64)).unwrap();
        let root = PlatformPerceptionNode::new(
            0,
            None,
            PerceptionRole::Application,
            "android.view.View",
            geometry.viewport_in_screen_points,
            true,
        );
        let mut button = PlatformPerceptionNode::new(
            1,
            Some(0),
            PerceptionRole::Button,
            "android.widget.Button",
            ScreenRect::new(5.0, 10.0, 40.0, 20.0).unwrap(),
            true,
        );
        button.accessibility_identifier = Some("continue".to_owned());
        button.label = Some("Continue".to_owned());
        let perception = PlatformPerceptionObservation::new(Self::APPLICATION_ID, geometry, vec![root, button]);
        let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
            "fake-android-hardening",
            DeviceNamespace::AndroidEmulator,
            vec![device.clone()],
            Some(FakeOutputFixture::new(
                geometry,
                screenshot,
                HashMap::from([(Self::APPLICATION_ID.to_owned(), perception)]),
            )),
            Some(FakeInputFixture::with_result(PlatformActionResult {
                resolution: None,
                resolution_nanoseconds: 10,
                dispatch_nanoseconds: 20,
                touches: Vec::new(),
            })),
            None,
        ));
        let mut configuration = RuntimeCoordinatorConfiguration::new(
            "android-hardening-daemon",
            vec![adapter.clone() as Arc<dyn SessionAdapter>],
        );
        configuration.clock = Arc::new(FakeRuntimeClock::new(100)) as SharedClock;
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        let runtime = RuntimeCoordinator::new(configuration).unwrap();
        Self { device, geometry, adapter, runtime }
    }

    pub fn owner(suffix: &str) -> SessionOwnerRequest {
        let name = format!("android-hardening-{suffix}");
        SessionOwnerRequest::new(SessionClientKind::Test, &name, "hardening.android-runtime", &name, None).unwrap()
    }

    pub fn input_requests() -> Vec<InputActionRequest> {
        let request = |action_id: &str, action: PhysicalInputAction| {
            InputActionRequest::new(
                action_id,
                InputAction::Physical(action),
                InputCompletionPolicy::dispatch(),
                false,
                None,
                false,
            )
            .unwrap()
        };
        vec![
            request(
                "10000000-0000-4000-8000-000000000001",
                PhysicalInputAction::Tap { point: NormalizedPoint::new(0.5, 0.5).unwrap() },
            ),
            request("10000000-0000-4000-8000-000000000002", PhysicalInputAction::Back { best_effort: false }),
        ]
    }

    /// Shuts the Runtime down and checks that nothing is left: no cleanup failure, no Session, no
    /// adapter resource.
    pub async fn assert_drained(&self) {
        let shutdown = self.runtime.shutdown().await;
        let ledger = self.adapter.resource_ledger();

        assert!(shutdown.cleanup_failures.is_empty());
        assert!(self.runtime.session_snapshots().is_empty());
        assert_eq!(self.adapter.active_session_count(), 0);
        assert_eq!(self.adapter.active_setup_resource_count(None), 0);
        assert!(ledger.is_empty());
    }
}

/// The PNG signature and the start of an IHDR chunk for `width` by `height`.
fn png_header(width: u32, height: u32) -> Vec<u8> {
    let mut bytes = vec![137, 80, 78, 71, 13, 10, 26, 10];
    bytes.extend([0, 0, 0, 13]);
    bytes.extend(*b"IHDR");
    bytes.extend(width.to_be_bytes());
    bytes.extend(height.to_be_bytes());
    bytes
}
