use serde::{Deserialize, Serialize};

use crate::basics::{
    ApplicationPresence, PerceptionCompactRenderer, PerceptionElement, PerceptionFormat,
    PerceptionReadiness, PerceptionSnapshot, ScreenReaderKind,
};

/// The brief form of an agent snapshot: the app, the state that departs from the default and the
/// screen as lines. One type serves the snapshot, an action's wait, a synchronization wait and a
/// scroll, so every surface hands the agent the same screen.
///
/// A key at its default value is not encoded: `presence` only when it is not `foreground`,
/// `screenReader` only when on, `keyboard` and `truncated` only when true, `readiness` only when the
/// screen is not ready, `omitted` only when elements were left out. Text in the lines is already cut
/// by the agent projection (80 characters ending in `…`); a query matches the whole text or exactly
/// that cut form.
///
/// With [`PerceptionFormat::Full`] the screen is `elements` (the snapshot tree) instead of `lines`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScreenBrief {
    pub app: String,
    /// The application's presence when it is not `foreground`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub presence: Option<ApplicationPresence>,
    /// The device's screen reader, only when it is on. With it on, a tap focuses and a double tap
    /// activates.
    #[serde(rename = "screenReader", skip_serializing_if = "Option::is_none")]
    pub screen_reader: Option<ScreenReaderKind>,
    /// The keyboard is up. Its keys are never lines.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub keyboard: bool,
    /// The screen still arriving (`loading`, `blank`, `transitioning`); absent when ready.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub readiness: Option<PerceptionReadiness>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub truncated: bool,
    /// Useful elements a budget left out; absent when none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub omitted: Option<i64>,
    /// The screen, one line per element (`format: compact`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lines: Option<Vec<String>>,
    /// The screen as the snapshot tree (`format: full`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub elements: Option<Vec<PerceptionElement>>,
}

impl ScreenBrief {
    pub fn new(snapshot: &PerceptionSnapshot, format: PerceptionFormat) -> Self {
        Self {
            app: snapshot.application_id.clone(),
            presence: snapshot
                .presence
                .filter(|presence| *presence != ApplicationPresence::Foreground),
            screen_reader: snapshot
                .screen_reader
                .as_ref()
                .filter(|reader| reader.enabled)
                .map(|reader| reader.reader),
            keyboard: snapshot.keyboard_visible == Some(true),
            readiness: snapshot
                .readiness
                .filter(|readiness| *readiness != PerceptionReadiness::Ready),
            truncated: snapshot.truncated,
            omitted: (snapshot.omitted_element_count > 0).then_some(snapshot.omitted_element_count),
            lines: (format == PerceptionFormat::Compact)
                .then(|| PerceptionCompactRenderer::lines(snapshot)),
            elements: (format == PerceptionFormat::Full).then(|| snapshot.elements.clone()),
        }
    }
}
