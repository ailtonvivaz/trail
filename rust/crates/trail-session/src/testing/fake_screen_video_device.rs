//! Records a fake screen: no pictures, only what a recording leaves behind. Every recording lasts
//! `PART_NANOSECONDS`; one that continues another starts `GAP_NANOSECONDS` after that one's end.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio::sync::watch;
use tokio::task::JoinHandle;
use trail_base::{TrailError, TrailResult};
use trail_runtime::{
    PlatformScreenVideoRecording, ScreenPixelSize, ScreenVideoContinuation, ScreenVideoMedia, ScreenVideoRequest,
    ScreenVideoSegment, ScreenVideoSound, ScreenVideoTimeline, ScreenVideoUnexpectedTermination,
};

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every change to the fake's state completes before its lock is let go.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Default)]
struct DeviceState {
    recordings: Vec<Arc<FakeScreenVideoRecording>>,
    refusals: VecDeque<TrailError>,
    /// Every video this device recorded, so a request that continues one finds it.
    videos: Vec<Arc<FakeScreenVideoContinuation>>,
}

pub struct FakeScreenVideoDevice {
    continuable: bool,
    state: Mutex<DeviceState>,
}

impl FakeScreenVideoDevice {
    pub const PART_NANOSECONDS: u64 = 10_000_000_000;
    pub const GAP_NANOSECONDS: u64 = 3_000_000_000;

    /// `continuable`: whether a recording that loses its Session is held open for the next one.
    pub fn new(continuable: bool) -> Self {
        Self { continuable, state: Mutex::new(DeviceState::default()) }
    }

    /// Every recording started, in order.
    pub fn recordings(&self) -> Vec<Arc<FakeScreenVideoRecording>> {
        lock(&self.state).recordings.clone()
    }

    /// The next starts fail with these, in order, before one works again.
    pub fn refuse(&self, errors: impl IntoIterator<Item = TrailError>) {
        lock(&self.state).refusals.extend(errors);
    }

    pub fn start(&self, request: &ScreenVideoRequest) -> TrailResult<Arc<FakeScreenVideoRecording>> {
        let mut state = lock(&self.state);
        if let Some(refusal) = state.refusals.pop_front() {
            return Err(refusal);
        }
        // A continuation that is one of this device's videos goes on with it.
        let continued = request.continuing.as_ref().and_then(|continuing| {
            let address = Arc::as_ptr(continuing).cast::<()>();
            state.videos.iter().find(|video| Arc::as_ptr(video).cast::<()>() == address).cloned()
        });
        let (video, start_nanoseconds) = match continued {
            Some(video) => {
                let start = video.end_nanoseconds() + Self::GAP_NANOSECONDS;
                (video, start)
            }
            None => {
                let timeline =
                    ScreenVideoTimeline::new(request.directory.join(ScreenVideoRequest::TIMELINE_FILENAME), 0)?;
                let video = Arc::new(FakeScreenVideoContinuation::new(Arc::new(timeline)));
                state.videos.push(video.clone());
                (video, 0)
            }
        };
        let recording = Arc::new(FakeScreenVideoRecording::new(video, start_nanoseconds, self.continuable));
        state.recordings.push(recording.clone());
        Ok(recording)
    }
}

/// The video a recording writes and, once its Session is gone, what the next one goes on with.
pub struct FakeScreenVideoContinuation {
    timeline: Arc<ScreenVideoTimeline>,
    segments: Mutex<Vec<ScreenVideoSegment>>,
    end: Mutex<u64>,
}

impl FakeScreenVideoContinuation {
    fn new(timeline: Arc<ScreenVideoTimeline>) -> Self {
        Self { timeline, segments: Mutex::new(Vec::new()), end: Mutex::new(0) }
    }

    fn add(&self, start: u64) {
        let mut segments = lock(&self.segments);
        let Ok(pixel_size) = ScreenPixelSize::new(100, 200) else { return };
        let file = format!("panel-0/{}.mp4", segments.len() + 1);
        segments.push(ScreenVideoSegment {
            panel: "panel-0".to_owned(),
            file,
            pixel_size,
            codec: "h264".to_owned(),
            start_nanoseconds: start,
            frames: 1,
            skipped_frames: 0,
            byte_count: 1,
        });
        drop(segments);
        *lock(&self.end) = start + FakeScreenVideoDevice::PART_NANOSECONDS;
    }
}

#[async_trait]
impl ScreenVideoContinuation for FakeScreenVideoContinuation {
    fn timeline(&self) -> Arc<ScreenVideoTimeline> {
        self.timeline.clone()
    }

    fn end_nanoseconds(&self) -> u64 {
        *lock(&self.end)
    }

    async fn finish(&self) -> ScreenVideoMedia {
        self.timeline.close();
        ScreenVideoMedia {
            segments: lock(&self.segments).clone(),
            duration_nanoseconds: self.end_nanoseconds(),
            sound: ScreenVideoSound::Off,
            still_stretches: None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Closing {
    Open,
    Held,
    Stopped,
}

/// One recording of the fake screen.
pub struct FakeScreenVideoRecording {
    start_nanoseconds: u64,
    video: Arc<FakeScreenVideoContinuation>,
    continuable: bool,
    closing: Mutex<Closing>,
    /// `None` while recording; `Some(error)` once the stream ended by itself, `Some(None)` once
    /// the recording closed normally.
    failure: watch::Sender<Option<Option<TrailError>>>,
}

impl FakeScreenVideoRecording {
    fn new(video: Arc<FakeScreenVideoContinuation>, start_nanoseconds: u64, continuable: bool) -> Self {
        Self {
            start_nanoseconds,
            video,
            continuable,
            closing: Mutex::new(Closing::Open),
            failure: watch::Sender::new(None),
        }
    }

    /// The screen stream ends by itself.
    pub fn fail(&self, error: TrailError) {
        self.failure.send_if_modified(|failure| {
            let first = failure.is_none();
            if first {
                *failure = Some(Some(error));
            }
            first
        });
    }

    fn close(&self, next: Closing) {
        let was_open = {
            let mut closing = lock(&self.closing);
            let was_open = *closing == Closing::Open;
            *closing = next;
            was_open
        };
        if !was_open {
            return;
        }
        self.video.add(self.start_nanoseconds);
        self.failure.send_if_modified(|failure| {
            let first = failure.is_none();
            if first {
                *failure = Some(None);
            }
            first
        });
    }
}

#[async_trait]
impl PlatformScreenVideoRecording for FakeScreenVideoRecording {
    fn timeline(&self) -> Arc<ScreenVideoTimeline> {
        self.video.timeline.clone()
    }

    fn unexpected_termination(&self) -> Option<ScreenVideoUnexpectedTermination> {
        let mut failures = self.failure.subscribe();
        Some(Box::pin(async move {
            // The sender lives as long as the recording; a recording dropped unended ended normally.
            match failures.wait_for(Option::is_some).await {
                Ok(failure) => failure.clone().flatten(),
                Err(_) => None,
            }
        }))
    }

    fn start_nanoseconds(&self) -> u64 {
        self.start_nanoseconds
    }

    fn suspend(self: Arc<Self>) -> JoinHandle<Option<Arc<dyn ScreenVideoContinuation>>> {
        if !self.continuable {
            return tokio::spawn(async move {
                self.stop().await;
                None
            });
        }
        self.close(Closing::Held);
        let video: Arc<dyn ScreenVideoContinuation> = self.video.clone();
        tokio::spawn(async move { Some(video) })
    }

    async fn stop(&self) -> ScreenVideoMedia {
        self.close(Closing::Stopped);
        self.video.finish().await
    }
}
