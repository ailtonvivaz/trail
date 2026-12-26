//! The Runner-hosted tools: accessibility, screen reader, clipboard, regional, location and
//! microphone.

use std::time::SystemTime;

use async_trait::async_trait;
use trail_android::{
    AndroidRunnerMicrophone, AndroidRunnerMicrophoneResult, AndroidRunnerMicrophoneState, AndroidRunnerSpeech,
    AndroidRunnerSpeechRequest,
};
use trail_base::{EventStream, TrailResult};
use trail_logging::LogValue;
use trail_runtime::NormalizedPoint;

use super::{AndroidRunnerConnection, AndroidRunnerPushConnection, LOG};
use crate::protocol::{AndroidRunnerPrivateProtocol as Protocol, *};

#[async_trait]
impl AndroidRunnerAccessibilityToolsConnection for AndroidRunnerConnection {
    async fn capture_accessibility_tree(
        &self,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> TrailResult<AndroidRunnerAccessibilitySnapshot> {
        self.require_open()?;
        self.perform_exchange("android-runner-accessibility-tree", true, move |inner, request_id| async move {
            let body = Protocol::accessibility_tree_body(&request_id, maximum_node_count, maximum_depth)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_TOOL_FRAME_SIZE).await?;
            Protocol::accessibility_tree_snapshot(
                &response,
                &request_id,
                &inner.runner_instance_id,
                maximum_node_count,
                maximum_depth,
            )
        })
        .await
    }

    async fn hit_test_accessibility(
        &self,
        point: NormalizedPoint,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> TrailResult<AndroidRunnerAccessibilityHitTest> {
        self.require_open()?;
        self.perform_exchange("android-runner-accessibility-hit-test", true, move |inner, request_id| async move {
            let body = Protocol::accessibility_hit_test_body(&request_id, point, maximum_node_count, maximum_depth)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_TOOL_FRAME_SIZE).await?;
            Protocol::accessibility_hit_test_result(
                &response,
                &request_id,
                &inner.runner_instance_id,
                maximum_node_count,
                maximum_depth,
            )
        })
        .await
    }
}

#[async_trait]
impl AndroidRunnerScreenReaderConnection for AndroidRunnerConnection {
    async fn screen_reader_events(&self, since: Option<u64>) -> TrailResult<AndroidRunnerScreenReaderEvents> {
        self.require_open()?;
        self.perform_exchange("android-runner-screen-reader-events", true, move |inner, request_id| async move {
            let sent = SystemTime::now();
            let body = Protocol::screen_reader_events_body(&request_id, since)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_PERCEPTION_FRAME_SIZE).await?;
            // The midpoint excludes time waiting for the request gate. A wall clock set backwards
            // during the exchange leaves the instant it was sent.
            let sample = sent + sent.elapsed().unwrap_or_default() / 2;
            let batch = Protocol::screen_reader_events(&response, &request_id, &inner.runner_instance_id)?;
            Ok(inner.state().journal_timebase.map(batch, sample)?)
        })
        .await
    }

    async fn focus_screen_reader(&self, point: NormalizedPoint) -> TrailResult<bool> {
        self.require_open()?;
        self.perform_exchange("android-runner-screen-reader-focus", true, move |inner, request_id| async move {
            let body = Protocol::screen_reader_focus_body(&request_id, point)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_TOOL_FRAME_SIZE).await?;
            Protocol::screen_reader_focused(&response, &request_id, &inner.runner_instance_id)
        })
        .await
    }
}

impl AndroidRunnerConnection {
    async fn clipboard_tools_support(&self) -> TrailResult<AndroidRunnerClipboardToolsSupport> {
        let cached = self.inner.state().cached_clipboard_tools_support;
        if let Some(support) = cached {
            return Ok(support);
        }
        self.require_open()?;
        let support = self
            .perform_exchange("android-runner-clipboard-support", true, |inner, request_id| async move {
                let body = Protocol::clipboard_support_body(&request_id)?;
                let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
                Protocol::clipboard_tools_support(&response, &request_id, &inner.runner_instance_id)
            })
            .await?;
        self.inner.state().cached_clipboard_tools_support = Some(support);
        Ok(support)
    }

    async fn send_microphone_set(
        &self,
        package_name: String,
        audio_bytes: i64,
        loop_audio: bool,
        live: bool,
    ) -> TrailResult<AndroidRunnerMicrophoneResult> {
        self.require_open()?;
        self.perform_exchange("android-runner-microphone-set", false, move |inner, request_id| async move {
            let body = Protocol::microphone_set_body(&request_id, &package_name, audio_bytes, loop_audio, live)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::microphone_result(
                &response,
                &request_id,
                &inner.runner_instance_id,
                message_type::MICROPHONE_SET_RESULT,
            )
        })
        .await
    }
}

#[async_trait]
impl AndroidRunnerClipboardToolsConnection for AndroidRunnerConnection {
    async fn supports_clipboard_tools(&self) -> TrailResult<bool> {
        Ok(self.clipboard_tools_support().await?.read)
    }

    async fn supports_clipboard_write(&self) -> TrailResult<bool> {
        Ok(self.clipboard_tools_support().await?.write)
    }

    async fn read_clipboard(&self) -> TrailResult<String> {
        self.require_open()?;
        self.perform_exchange("android-runner-clipboard-read", true, |inner, request_id| async move {
            let body = Protocol::clipboard_read_body(&request_id)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_PERCEPTION_FRAME_SIZE).await?;
            Protocol::clipboard_read_text(&response, &request_id, &inner.runner_instance_id)
        })
        .await
    }

    async fn write_clipboard(&self, text: String) -> TrailResult<usize> {
        self.require_open()?;
        self.perform_exchange("android-runner-clipboard-write", false, move |inner, request_id| async move {
            let body = Protocol::clipboard_write_body(&request_id, &text)?;
            inner.transport.send_body(&body, Protocol::MAXIMUM_TOOL_FRAME_SIZE).await?;
            let response = inner.transport.receive_body(Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::clipboard_write_byte_count(&response, &request_id, &inner.runner_instance_id, text.len())
        })
        .await
    }
}

#[async_trait]
impl AndroidRunnerRegionalToolsConnection for AndroidRunnerConnection {
    /// One locale read per connection proves the Runner has the regional bridge.
    async fn supports_regional_tools(&self) -> TrailResult<bool> {
        let cached = self.inner.state().cached_regional_tools_support;
        if let Some(supported) = cached {
            return Ok(supported);
        }
        let supported = match self.read_locales().await {
            Ok(_) => true,
            Err(error) => {
                LOG.debug("android_runner_regional_probe_failed", &[("error", LogValue::private(&error))]);
                false
            }
        };
        self.inner.state().cached_regional_tools_support = Some(supported);
        Ok(supported)
    }

    async fn read_locales(&self) -> TrailResult<Vec<String>> {
        self.require_open()?;
        self.perform_exchange("android-runner-regional-locales-read", false, |inner, request_id| async move {
            let body = Protocol::regional_locales_read_body(&request_id)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::regional_locales(
                &response,
                &request_id,
                &inner.runner_instance_id,
                message_type::REGIONAL_LOCALES_READ_RESULT,
            )
        })
        .await
    }

    async fn write_locales(&self, languages: Vec<String>) -> TrailResult<Vec<String>> {
        self.require_open()?;
        self.perform_exchange("android-runner-regional-locales-write", false, move |inner, request_id| async move {
            let body = Protocol::regional_locales_write_body(&request_id, &languages)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::regional_locales(
                &response,
                &request_id,
                &inner.runner_instance_id,
                message_type::REGIONAL_LOCALES_WRITE_RESULT,
            )
        })
        .await
    }

    async fn read_supported_regional(&self) -> TrailResult<AndroidRunnerRegionalSupported> {
        let cached = self.inner.state().cached_regional_supported.clone();
        if let Some(supported) = cached {
            return Ok(supported);
        }
        self.require_open()?;
        let supported = self
            .perform_exchange("android-runner-regional-supported-read", false, |inner, request_id| async move {
                let body = Protocol::regional_supported_read_body(&request_id)?;
                let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
                Protocol::regional_supported(&response, &request_id, &inner.runner_instance_id)
            })
            .await?;
        self.inner.state().cached_regional_supported = Some(supported.clone());
        Ok(supported)
    }
}

#[async_trait]
impl AndroidRunnerFusedMockLocationConnection for AndroidRunnerConnection {
    async fn set_fused_mock_location(
        &self,
        latitude: f64,
        longitude: f64,
    ) -> TrailResult<AndroidRunnerFusedMockResult> {
        self.require_open()?;
        self.perform_exchange("android-runner-location-fused-mock-set", false, move |inner, request_id| async move {
            let body = Protocol::location_fused_mock_set_body(&request_id, latitude, longitude)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::fused_mock_result(
                &response,
                &request_id,
                &inner.runner_instance_id,
                message_type::LOCATION_FUSED_MOCK_SET_RESULT,
            )
        })
        .await
    }

    async fn clear_fused_mock_location(&self) -> TrailResult<AndroidRunnerFusedMockResult> {
        self.require_open()?;
        self.perform_exchange("android-runner-location-fused-mock-clear", false, |inner, request_id| async move {
            let body = Protocol::location_fused_mock_clear_body(&request_id)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::fused_mock_result(
                &response,
                &request_id,
                &inner.runner_instance_id,
                message_type::LOCATION_FUSED_MOCK_CLEAR_RESULT,
            )
        })
        .await
    }
}

#[async_trait]
impl AndroidRunnerMicrophone for AndroidRunnerConnection {
    async fn set_microphone(
        &self,
        package_name: &str,
        audio_bytes: usize,
        repeats: bool,
    ) -> TrailResult<AndroidRunnerMicrophoneResult> {
        // A length past the protocol's integer is past the audio limit too, which refuses it.
        let audio_bytes = i64::try_from(audio_bytes).unwrap_or(i64::MAX);
        self.send_microphone_set(package_name.to_owned(), audio_bytes, repeats, false).await
    }

    async fn set_live_microphone(&self, package_name: &str) -> TrailResult<AndroidRunnerMicrophoneResult> {
        self.send_microphone_set(package_name.to_owned(), 0, false, true).await
    }

    async fn stream_microphone_audio(&self, chunk: &[u8]) -> TrailResult<bool> {
        let chunk = chunk.to_vec();
        self.require_open()?;
        self.perform_exchange("android-runner-microphone-stream", false, move |inner, request_id| async move {
            let body = Protocol::microphone_stream_body(&request_id, &chunk)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::microphone_audio_accepted(
                &response,
                &request_id,
                &inner.runner_instance_id,
                message_type::MICROPHONE_STREAM_RESULT,
            )
        })
        .await
    }

    async fn append_microphone_audio(&self, offset: usize, chunk: &[u8]) -> TrailResult<bool> {
        let offset = i64::try_from(offset).unwrap_or(i64::MAX);
        let chunk = chunk.to_vec();
        self.require_open()?;
        self.perform_exchange("android-runner-microphone-audio", false, move |inner, request_id| async move {
            let body = Protocol::microphone_audio_body(&request_id, offset, &chunk)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::microphone_audio_accepted(
                &response,
                &request_id,
                &inner.runner_instance_id,
                message_type::MICROPHONE_AUDIO_RESULT,
            )
        })
        .await
    }

    async fn start_speech(&self, speech: &AndroidRunnerSpeechRequest) -> TrailResult<i64> {
        let speech = speech.clone();
        self.require_open()?;
        self.perform_exchange("android-runner-speech-start", false, move |inner, request_id| async move {
            let body = Protocol::speech_start_body(&request_id, &speech)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::speech_started(&response, &request_id, &inner.runner_instance_id)
        })
        .await
    }

    async fn read_speech(&self, id: i64) -> TrailResult<AndroidRunnerSpeech> {
        self.require_open()?;
        self.perform_exchange("android-runner-speech-read", false, move |inner, request_id| async move {
            let body = Protocol::speech_read_body(&request_id, id)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_TOOL_FRAME_SIZE).await?;
            Protocol::speech(&response, &request_id, &inner.runner_instance_id)
        })
        .await
    }

    async fn clear_microphone(&self) -> TrailResult<AndroidRunnerMicrophoneResult> {
        self.require_open()?;
        self.perform_exchange("android-runner-microphone-clear", false, |inner, request_id| async move {
            let body = Protocol::microphone_clear_body(&request_id)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::microphone_result(
                &response,
                &request_id,
                &inner.runner_instance_id,
                message_type::MICROPHONE_CLEAR_RESULT,
            )
        })
        .await
    }

    async fn microphone_state(&self) -> TrailResult<AndroidRunnerMicrophoneState> {
        self.require_open()?;
        self.perform_exchange("android-runner-microphone-state", false, |inner, request_id| async move {
            let body = Protocol::microphone_state_body(&request_id)?;
            let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::microphone_state(&response, &request_id, &inner.runner_instance_id)
        })
        .await
    }

    async fn microphone_changes(&self) -> TrailResult<EventStream<()>> {
        self.pushes(AndroidRunnerPush::MicrophoneChanged).await
    }
}

impl AndroidRunnerMicrophoneConnection for AndroidRunnerConnection {}
