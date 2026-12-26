//! The open screen stream of a generation and the device's sound beside it. Opening and closing take the
//! generation's turn.

use std::sync::Arc;

use async_trait::async_trait;
use trail_ios_device_contracts::{
    IosDeviceAudioEvent, IosDeviceAudioEventHandler, IosDeviceAudioFormat, IosDeviceAudioStream,
    IosDeviceGenerationJson, IosDeviceMediaFailure, IosDeviceStream, IosDeviceStreamEvent, IosDeviceStreamEventHandler,
};
use trail_logging::LogValue;

use crate::native::{AudioHandler, NativeAudio, NativeStream, StreamHandler};
use crate::serial::SerialQueue;

fn silent() -> IosDeviceMediaFailure {
    IosDeviceMediaFailure::Other("The physical device library returned nothing.".into())
}

pub(crate) struct IdeviceStream {
    native: Arc<NativeStream>,
    queue: SerialQueue,
}

impl IdeviceStream {
    pub(crate) fn new(native: NativeStream, queue: SerialQueue) -> Self {
        Self { native: Arc::new(native), queue }
    }

    pub(crate) fn handler(events: IosDeviceStreamEventHandler) -> StreamHandler {
        Box::new(move |kind, data, flags, timestamp| {
            let event = IosDeviceGenerationJson::stream_event(kind, &data, flags, timestamp)
                .unwrap_or_else(|| IosDeviceStreamEvent::Issue(format!("unreadable stream event of kind {kind}")));
            events(event);
        })
    }

    fn audio_handler(events: IosDeviceAudioEventHandler) -> AudioHandler {
        Box::new(move |kind, data, flags, rtp_timestamp, host_nanoseconds| {
            let event = IosDeviceGenerationJson::audio_event(kind, &data, flags, rtp_timestamp, host_nanoseconds)
                .unwrap_or_else(|| IosDeviceAudioEvent::Issue(format!("unreadable sound event of kind {kind}")));
            events(event);
        })
    }
}

#[async_trait]
impl IosDeviceStream for IdeviceStream {
    fn request_keyframe(&self) {
        // Cheap and non-blocking in the library (it wakes the receive task).
        self.native.request_keyframe();
    }

    async fn open_audio(
        &self,
        events: IosDeviceAudioEventHandler,
    ) -> Result<Arc<dyn IosDeviceAudioStream>, IosDeviceMediaFailure> {
        let handler = Self::audio_handler(events);
        let native = self.native.clone();
        // Blocks in the library (bounded to about 15 s), in the generation's turn.
        let opened = self.queue.run(move || native.open_audio(handler)).await;
        let (audio, json) = opened.ok_or_else(|| {
            IosDeviceMediaFailure::Other("The screen stream is closed, so no sound can join it.".into())
        })?;
        let audio = audio.map(Arc::new);
        let decoded = match json {
            Some(json) => IosDeviceGenerationJson::decode_audio_open(&json),
            None => Err(silent()),
        };
        let format = match decoded {
            Ok(format) => format,
            Err(failure) => {
                // Opened but unreadable: stop it rather than leave the sound holding the microphone.
                if let Some(audio) = audio
                    && let Err(error) = close_audio(audio, &self.queue).await
                {
                    crate::STREAM_LOG.debug(
                        "an unreadable sound stream open could not be stopped; it ends with the screen stream",
                        &[("error.type", LogValue::error_type(&error)), ("error", LogValue::error(&error))],
                    );
                }
                return Err(failure);
            }
        };
        let Some(native) = audio else {
            return Err(IosDeviceMediaFailure::Other("The sound stream opened without a handle.".into()));
        };
        crate::STREAM_LOG
            .debug("physical device sound stream opened", &[("named", LogValue::public(format.remote_ssrc.is_some()))]);
        Ok(Arc::new(IdeviceAudioStream { native, queue: self.queue.clone(), format }))
    }

    async fn close(&self) -> Result<(), IosDeviceMediaFailure> {
        let native = self.native.clone();
        match self.queue.run(move || native.close()).await {
            // Closed already: nothing left to stop.
            None => Ok(()),
            Some(None) => Err(silent()),
            Some(Some(json)) => IosDeviceGenerationJson::decode_media_ack(&json),
        }
    }
}

/// Closes the sound in the generation's turn (the library call blocks, bounded to about 5 s).
async fn close_audio(audio: Arc<NativeAudio>, queue: &SerialQueue) -> Result<(), IosDeviceMediaFailure> {
    match queue.run(move || audio.close()).await {
        None => Ok(()),
        Some(None) => Err(silent()),
        Some(Some(json)) => IosDeviceGenerationJson::decode_media_ack(&json),
    }
}

struct IdeviceAudioStream {
    native: Arc<NativeAudio>,
    queue: SerialQueue,
    format: IosDeviceAudioFormat,
}

#[async_trait]
impl IosDeviceAudioStream for IdeviceAudioStream {
    fn format(&self) -> &IosDeviceAudioFormat {
        &self.format
    }

    async fn close(&self) -> Result<(), IosDeviceMediaFailure> {
        close_audio(self.native.clone(), &self.queue).await
    }
}
