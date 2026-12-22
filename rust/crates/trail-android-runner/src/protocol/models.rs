//! What the Runner's answers mean to the host, and the tool surfaces the connection offers.

use trail_android::{AndroidRunnerMicrophone, AndroidRunnerMicrophoneResult, AndroidRunnerMicrophoneState};
use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::TrailResult;
use trail_runtime::{NormalizedPoint, ScreenGeometry, ScreenRect};

#[derive(Debug, Clone, PartialEq)]
pub struct AndroidRunnerAccessibilityNode {
    pub index: i64,
    pub parent_index: Option<i64>,
    pub depth: i64,
    pub role: Option<String>,
    pub subrole: Option<String>,
    pub label: Option<String>,
    pub identifier: Option<String>,
    pub value: Option<String>,
    pub help: Option<String>,
    pub placeholder: Option<String>,
    pub role_description: Option<String>,
    pub frame_in_screen_points: Option<ScreenRect>,
    pub enabled: Option<bool>,
    pub focused: Option<bool>,
    pub selected: Option<bool>,
    pub traits_raw: Option<u64>,
    pub secure: bool,
    pub heading: Option<bool>,
    pub checkable: Option<bool>,
    pub checked: Option<bool>,
    pub class_name: Option<String>,
    pub package_name: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct AndroidRunnerAccessibilitySnapshot {
    pub geometry: ScreenGeometry,
    pub nodes: Vec<AndroidRunnerAccessibilityNode>,
    pub application_id: Option<String>,
    pub truncation_reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct AndroidRunnerAccessibilityHitTest {
    pub geometry: ScreenGeometry,
    pub node: Option<AndroidRunnerAccessibilityNode>,
}

/// The languages and time zones the device itself offers, so a picker lists nothing the device
/// refuses.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidRunnerRegionalSupported {
    /// BCP 47 tags the system is translated to, without extensions or pseudo-locales.
    pub languages: Vec<String>,
    /// IANA ids of the ICU canonical-location zones.
    pub time_zones: Vec<String>,
}

/// What the Play Services fused provider did with a simulated place.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidRunnerFusedMockResult {
    /// True while the fused provider reports only the simulated place.
    pub active: bool,
    /// `play_services_unavailable` or `mock_mode_refused` when not active after a set.
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidRunnerClipboardToolsSupport {
    pub read: bool,
    pub write: bool,
}

/// The screen reader's journal after the connection has mapped entry times to host epoch
/// milliseconds.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AndroidRunnerScreenReaderEvents {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub entries: Vec<AndroidRunnerScreenReaderEntry>,
    pub next: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub focus: Option<AndroidRunnerScreenReaderFocus>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AndroidRunnerScreenReaderEntry {
    pub mark: u64,
    /// `utterance`, or an announcement kind (announcement, liveRegion, paneTitle, screenChanged).
    pub kind: String,
    pub text: String,
    pub time_ms: i64,
    /// TalkBack's id for one piece of feedback (`talkback_<n>`); utterances only.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub priority: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub package_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub interrupted: Option<bool>,
    /// When the forwarded voice began playback, if the engine reported it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub start_time_ms: Option<i64>,
    /// When the voice stopped saying an utterance, at its end or cut short; `None` while it is said.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub end_time_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AndroidRunnerScreenReaderFocus {
    pub left: i64,
    pub top: i64,
    pub right: i64,
    pub bottom: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(rename = "viewID", skip_serializing_if = "Option::is_none")]
    pub view_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub package_name: Option<String>,
}

#[async_trait]
pub trait AndroidRunnerAccessibilityToolsConnection: Send + Sync {
    async fn supports_accessibility_tools(&self) -> TrailResult<bool> {
        Ok(true)
    }

    async fn capture_accessibility_tree(
        &self,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> TrailResult<AndroidRunnerAccessibilitySnapshot>;

    async fn hit_test_accessibility(
        &self,
        point: NormalizedPoint,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> TrailResult<AndroidRunnerAccessibilityHitTest>;
}

#[async_trait]
pub trait AndroidRunnerClipboardToolsConnection: Send + Sync {
    async fn supports_clipboard_tools(&self) -> TrailResult<bool> {
        Ok(true)
    }

    async fn supports_clipboard_write(&self) -> TrailResult<bool> {
        Ok(true)
    }

    async fn read_clipboard(&self) -> TrailResult<String>;

    async fn write_clipboard(&self, text: String) -> TrailResult<usize>;
}

#[async_trait]
pub trait AndroidRunnerRegionalToolsConnection: Send + Sync {
    /// Whether the Runner answers the regional bridge (older Runners have no shell bridge).
    async fn supports_regional_tools(&self) -> TrailResult<bool> {
        Ok(true)
    }

    /// The device's system locales, BCP 47, in preference order.
    async fn read_locales(&self) -> TrailResult<Vec<String>>;
    /// Sets the system locales; returns them as the device reads them back.
    async fn write_locales(&self, languages: Vec<String>) -> TrailResult<Vec<String>>;
    /// The languages and time zones the device offers; they do not change while it is up.
    async fn read_supported_regional(&self) -> TrailResult<AndroidRunnerRegionalSupported>;
}

/// The Runner's screen reader journal, through the Session.
#[async_trait]
pub trait AndroidRunnerScreenReaderConnection: Send + Sync {
    async fn screen_reader_events(&self, since: Option<u64>) -> TrailResult<AndroidRunnerScreenReaderEvents>;
    /// Accessibility focus on what TalkBack would focus under `point`; false when nothing is.
    async fn focus_screen_reader(&self, point: NormalizedPoint) -> TrailResult<bool>;
}

/// The Runner's mock mode for the Play Services fused provider, which Google Maps and most apps read
/// instead of the framework providers the host's test providers replace.
#[async_trait]
pub trait AndroidRunnerFusedMockLocationConnection: Send + Sync {
    /// First call turns mock mode on; later calls move the place. The Runner feeds it every second.
    async fn set_fused_mock_location(&self, latitude: f64, longitude: f64)
    -> TrailResult<AndroidRunnerFusedMockResult>;
    /// Idempotent; mock mode off.
    async fn clear_fused_mock_location(&self) -> TrailResult<AndroidRunnerFusedMockResult>;
}

/// The Runner's virtual microphone: a loop-back audio policy over the device's capture sources,
/// playing silence until something records and then the host's audio from its start.
pub trait AndroidRunnerMicrophoneConnection: AndroidRunnerMicrophone {}
