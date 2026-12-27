//! A video whose Session ends: the reason reaches the video, and where the device stays the video is
//! held open for the next Session to go on with.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;

use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode};
use trail_runtime::{
    DevicePhysicalOrientation, PlatformScreenshot, ScreenGeometry, ScreenPixelSize, SessionClientKind,
};
use trail_session::testing::{
    FakeOutputFixture, FakeScreenVideoDevice, FakeSessionAdapter, FakeSessionStage, FakeStageFault,
};
use trail_session::{RuntimeCoordinator, SessionHandle};
use trail_stream::RuntimeLifecycleTerminalReason;

use crate::output::helpers::{png_header, rect};
use crate::output::support::{device_id, owner, runtime_with, started_device};

struct Fixture {
    screen: Arc<FakeScreenVideoDevice>,
    runtime: Arc<RuntimeCoordinator>,
    directory: PathBuf,
    adapter: Arc<FakeSessionAdapter>,
    device_id: DeviceId,
}

impl Fixture {
    fn new(continuable: bool) -> Self {
        let screen = Arc::new(FakeScreenVideoDevice::new(continuable));
        let directory = std::env::temp_dir().join(format!("screen-video-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&directory).unwrap();
        let device_id = device_id("video-device");
        let geometry = ScreenGeometry::new(
            rect(0.0, 0.0, 100.0, 200.0),
            Some(ScreenPixelSize::new(200, 400).unwrap()),
            2.0,
            Some(DevicePhysicalOrientation::Portrait),
            None,
            None,
        )
        .unwrap();
        let screenshot = PlatformScreenshot::new(png_header(200, 400), geometry, "a".repeat(64)).unwrap();
        let mut output = FakeOutputFixture::new(geometry, screenshot, HashMap::new());
        output.screen_video = Some(screen.clone());
        let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
            "fake-ios-simulator",
            DeviceNamespace::IosSimulator,
            vec![started_device(&device_id, "boot-video")],
            Some(output),
            None,
            None,
        ));
        let runtime = runtime_with(vec![adapter.clone()], 0).unwrap().runtime;
        Self { screen, runtime, directory, adapter, device_id }
    }

    async fn open(&self) -> SessionHandle {
        self.runtime
            .open_session(&self.device_id, &owner(SessionClientKind::Test, "video", "video.test", "video"))
            .await
            .unwrap()
    }

    /// A read finds the Runner gone, which retires the Session.
    async fn lose_runner(&self, handle: &SessionHandle) {
        self.adapter.set_fault(
            Some(FakeStageFault::new(TrailError::new(TrailErrorCode::RunnerUnavailable, "The Runner is gone."))),
            FakeSessionStage::Screenshot,
        );
        assert!(handle.access().capture_screenshot().await.is_err());
        self.adapter.set_fault(None, FakeSessionStage::Screenshot);
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        if let Err(error) = std::fs::remove_dir_all(&self.directory) {
            // A folder already gone is what the test wanted.
            assert_eq!(error.kind(), std::io::ErrorKind::NotFound, "{error}");
        }
    }
}

#[tokio::test]
async fn retiring_the_session_ends_the_video_with_the_reason_and_holds_it_open_for_the_next_session() {
    let fixture = Fixture::new(true);
    let first = fixture.open().await;
    let video = first.access().start_screen_video(&fixture.directory, false, None).await.unwrap();

    fixture.lose_runner(&first).await;

    let termination = video.termination().await.expect("The video ended with its Session.");
    assert_eq!(termination.error.code, TrailErrorCode::RunnerUnavailable);
    let continuation = termination.continuation.expect("The device stays, so the video is held open.");
    assert!(!continuation.timeline().is_closed());

    first.close();
    let second = fixture.open().await;
    let next = second.access().start_screen_video(&fixture.directory, false, Some(continuation)).await.unwrap();
    assert!(Arc::ptr_eq(&next.timeline, &video.timeline));
    assert_eq!(
        next.start_nanoseconds,
        FakeScreenVideoDevice::PART_NANOSECONDS + FakeScreenVideoDevice::GAP_NANOSECONDS
    );
    let media = next.stop().await;
    assert_eq!(media.segments.len(), 2);
    assert!(next.termination().await.is_none());
    second.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_video_that_cannot_continue_still_ends_with_the_reason_and_its_files_closed() {
    let fixture = Fixture::new(false);
    let handle = fixture.open().await;
    let video = handle.access().start_screen_video(&fixture.directory, false, None).await.unwrap();

    fixture.lose_runner(&handle).await;

    let termination = video.termination().await.expect("The video ended with its Session.");
    assert_eq!(termination.error.code, TrailErrorCode::RunnerUnavailable);
    assert!(termination.continuation.is_none());
    assert!(video.timeline.is_closed());
    handle.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_stream_that_ends_under_a_live_session_holds_the_video_and_releasing_the_lease_does_not_close_it() {
    let fixture = Fixture::new(true);
    let handle = fixture.open().await;
    let video = handle.access().start_screen_video(&fixture.directory, false, None).await.unwrap();

    fixture.screen.recordings()[0].fail(TrailError::new(TrailErrorCode::HostTransportUnavailable, "The stream ended."));

    let termination = video.termination().await.expect("The video ended with its stream.");
    assert_eq!(termination.error.code, TrailErrorCode::HostTransportUnavailable);
    handle.close();
    let continuation = termination.continuation.expect("The device stays, so the video is held open.");
    assert!(!continuation.timeline().is_closed());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_video_stopped_by_its_owner_did_not_end_early() {
    let fixture = Fixture::new(true);
    let handle = fixture.open().await;
    let video = handle.access().start_screen_video(&fixture.directory, false, None).await.unwrap();
    video.stop().await;
    assert!(video.termination().await.is_none());
    handle.close();
    fixture.runtime.shutdown().await;
}

#[test]
fn only_a_session_retired_with_its_device_still_there_leaves_a_video_to_continue() {
    let continuing: Vec<RuntimeLifecycleTerminalReason> =
        RuntimeLifecycleTerminalReason::ALL.into_iter().filter(|reason| reason.leaves_device_to_continue()).collect();
    assert_eq!(
        continuing,
        [
            RuntimeLifecycleTerminalReason::Invalidated,
            RuntimeLifecycleTerminalReason::DeviceChanged,
            RuntimeLifecycleTerminalReason::RunnerUnavailable,
        ]
    );
}
