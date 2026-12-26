//! Video of the screen: the Session's device stream recorded as it arrives, with the phone's
//! sound when the stream carries it.

use std::sync::Arc;

use async_trait::async_trait;
use futures_util::FutureExt as _;
use trail_base::{Buffering, EventStream, OwnedTask, TrailResult, event_stream};
use trail_ios_device_stream::IosDeviceAudioSource;
use trail_logging::LogValue;
use trail_runtime::{
    PlatformScreenVideoRecording, ScreenGeometry, ScreenVideoConnection, ScreenVideoRequest,
    ScreenVideoSoundUnavailableReason,
};
use trail_screen_recording::{EncodedScreenVideoRecorder, EncodedScreenVideoStart, ScreenVideoDetach};

use super::{IosDeviceSessionConnection, LOG};

const VIDEO_MAILBOX_CHUNKS: usize = 64;
const VIDEO_MAILBOX_BYTES: usize = 8 * 1024 * 1024;

impl IosDeviceSessionConnection {
    /// The geometry after each turn, for the video's timeline.
    fn orientation_geometry_stream(&self) -> EventStream<ScreenGeometry> {
        let mut orientation = self.orientation_watch.changes();
        let (sender, stream) = event_stream(Buffering::Newest(4));
        let connection = self.this.clone();
        let geometries = sender.clone();
        let task = OwnedTask::spawn(async move {
            while orientation.next().await.is_some() {
                let Some(connection) = connection.upgrade() else { break };
                match connection.current_screen_geometry().await {
                    Ok(geometry) => {
                        geometries.send(geometry);
                    }
                    Err(error) => LOG.debug(
                        "physical device orientation read for video timeline failed",
                        &[
                            ("device", LogValue::id(&connection.udid)),
                            ("error.type", LogValue::error_type(&error)),
                            ("error", LogValue::error(&error)),
                        ],
                    ),
                }
            }
            geometries.finish();
        });
        sender.on_termination(move |_| drop(task));
        stream
    }
}

#[async_trait]
impl ScreenVideoConnection for IosDeviceSessionConnection {
    async fn start_screen_video(
        &self,
        request: ScreenVideoRequest,
    ) -> TrailResult<Arc<dyn PlatformScreenVideoRecording>> {
        self.require_open()?;
        let initial_geometry = self.current_screen_geometry().await?;
        let subscription =
            self.screen_stream.open_screen_stream_bounded(VIDEO_MAILBOX_CHUNKS, VIDEO_MAILBOX_BYTES).await?;
        let frames_are_upright = self.screen_stream.frames_are_upright();
        // Sound comes only with the DisplayService stream (iOS 27 and later); it joins the device
        // stream the subscription above opened or shares, so the video is not restarted. Opened
        // now, so the sound's setup overlaps the video's wait for its first keyframe.
        let source = (request.sound && self.screen_stream.carries_device_audio())
            .then(|| IosDeviceAudioSource::new(self.screen_stream.clone(), self.udid.clone()));
        if let Some(source) = &source {
            source.begin();
        }
        let detach: ScreenVideoDetach = {
            let source = source.clone();
            let screen_stream = self.screen_stream.clone();
            Box::new(move || {
                async move {
                    // The sound first (the microphone is held only while recording); then the
                    // device stream stops at once when no mirror subscriber remains, without
                    // waiting for the hub's idle linger.
                    if let Some(source) = source {
                        source.stop().await;
                    }
                    screen_stream.close_stream_if_idle_now().await;
                }
                .boxed()
            })
        };
        let sound_requested = request.sound;
        let mut start = EncodedScreenVideoStart::new(request, subscription, self.clock.clone());
        start.sounds = self.sounds.clone();
        start.initial_geometry = Some(initial_geometry);
        start.geometry_updates = Some(self.orientation_geometry_stream());
        // DisplayService streams the portrait panel's native buffer; with the interface drawn
        // sideways the geometry carries the quarter turns that bring it upright. CMIO (iOS 26)
        // delivers upright frames.
        start.upright_quarter_turns = Arc::new(move |geometry: &ScreenGeometry| match geometry.display {
            Some(display) if !frames_are_upright => display.content_rotation,
            _ => 0,
        });
        // The phone sends pictures all the time, of a screen that stands still too.
        start.pictures_are_changes = false;
        start.on_detach = Some(detach);
        let recorder = EncodedScreenVideoRecorder::start(start).await?;
        if let Some(sound) = recorder.sound() {
            match &source {
                Some(source) => source.attach(sound),
                None if sound_requested => sound.abandon(ScreenVideoSoundUnavailableReason::Ios26OrEarlier),
                None => {}
            }
        }
        Ok(recorder)
    }
}
