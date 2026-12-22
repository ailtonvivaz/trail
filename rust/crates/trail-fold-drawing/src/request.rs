//! What the library is asked, as it reads it (`FoldRequest.swift`).

use serde::Serialize;
use trail_daemon_services::{
    CaptureFoldPanel, CaptureImageScene, CaptureStyle, CaptureVideoSource, DaemonCaptureColor, DaemonVideoCodec,
};

/// The model of a device by its hardware model (the iOS Simulator device type, the AVD's
/// `hw.device.name`), under the library's name for it; `None` for a device without its own model.
/// Never an approximate model.
pub(crate) fn model_name(hardware_model: Option<&str>) -> Option<&'static str> {
    match hardware_model? {
        "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo" => Some("iPhoneDuo"),
        "pixel_9_pro_fold" => Some("pixel9ProFold"),
        "pixel_fold" => Some("pixelFold"),
        "pixel_10_pro_fold" => Some("pixel10ProFold"),
        _ => None,
    }
}

#[derive(Serialize)]
#[serde(tag = "operation", rename_all = "camelCase")]
pub(crate) enum Request<'a> {
    CanDraw { model: &'static str },
    Image { image: Image<'a> },
    Preview { video: Video<'a> },
    Export { video: Video<'a>, style: Style, codec: &'static str, file: String },
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Image<'a> {
    content_rotation: i64,
    holding: Option<&'a str>,
    fold_panel: Option<&'static str>,
    hinge_angle: Option<f64>,
    view: Option<Pose>,
    model: &'static str,
    style: Style,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Pose {
    hinge_angle: f64,
    rotation: [f32; 4],
    fold_turn_share: f64,
}

impl<'a> Image<'a> {
    pub(crate) fn new(scene: &'a CaptureImageScene, model: &'static str, style: CaptureStyle) -> Self {
        Self {
            content_rotation: scene.content_rotation,
            holding: scene.holding.as_deref(),
            fold_panel: scene.fold_panel.map(|panel| match panel {
                CaptureFoldPanel::Cover => "cover",
                CaptureFoldPanel::Inner => "inner",
            }),
            hinge_angle: scene.hinge_angle,
            view: scene.view.map(|view| Pose {
                hinge_angle: view.hinge_angle,
                rotation: view.rotation,
                fold_turn_share: view.fold_turn_share,
            }),
            model,
            style: style.into(),
        }
    }
}

#[derive(Serialize)]
struct Color {
    red: f64,
    green: f64,
    blue: f64,
}

impl From<DaemonCaptureColor> for Color {
    fn from(color: DaemonCaptureColor) -> Self {
        Self { red: color.red, green: color.green, blue: color.blue }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Style {
    background: Option<Color>,
    aspect: Option<&'static str>,
    padding: Option<f64>,
    shows_touches: bool,
    touch_color: Option<Color>,
}

impl From<CaptureStyle> for Style {
    fn from(style: CaptureStyle) -> Self {
        Self {
            background: style.background.map(Color::from),
            aspect: style.aspect.map(|aspect| aspect.as_str()),
            padding: style.padding,
            shows_touches: style.shows_touches,
            touch_color: style.touch_color.map(Color::from),
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Video<'a> {
    folder: String,
    segments: Vec<Segment<'a>>,
    timeline_file: &'a str,
    duration_milliseconds: Option<u64>,
    model: &'static str,
    audio: Option<Audio<'a>>,
    captions: Vec<Caption<'a>>,
    time_map: Option<TimeMap>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Segment<'a> {
    file: &'a str,
    panel: &'a str,
    start_milliseconds: u64,
    width: i64,
    height: i64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Audio<'a> {
    file: &'a str,
    start_milliseconds: u64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Caption<'a> {
    text: &'a str,
    start: u64,
    end: u64,
    whole_end: Option<u64>,
}

/// The still stretches, from which the library makes the same map.
#[derive(Serialize)]
struct TimeMap {
    duration: u64,
    sections: Vec<Section>,
    accelerated: bool,
}

#[derive(Serialize)]
struct Section {
    start: u64,
    end: u64,
}

impl<'a> Video<'a> {
    pub(crate) fn new(video: &'a CaptureVideoSource, model: &'static str) -> Self {
        Self {
            folder: video.folder.to_string_lossy().into_owned(),
            segments: video
                .segments
                .iter()
                .map(|segment| Segment {
                    file: &segment.file,
                    panel: &segment.panel,
                    start_milliseconds: segment.start_milliseconds,
                    width: segment.width,
                    height: segment.height,
                })
                .collect(),
            timeline_file: &video.timeline_file,
            duration_milliseconds: video.duration_milliseconds,
            model,
            audio: video
                .audio
                .as_ref()
                .map(|audio| Audio { file: &audio.file, start_milliseconds: audio.start_milliseconds }),
            captions: video
                .captions
                .iter()
                .map(|caption| Caption {
                    text: &caption.text,
                    start: caption.start,
                    end: caption.end,
                    whole_end: caption.whole_end,
                })
                .collect(),
            time_map: video.time_map.as_ref().map(|map| TimeMap {
                duration: map.duration,
                sections: map
                    .edits
                    .iter()
                    .map(|edit| Section { start: edit.source.start, end: edit.source.end })
                    .collect(),
                // A cut keeps nothing of its stretch.
                accelerated: map.edits.iter().any(|edit| !edit.output.is_empty()),
            }),
        }
    }
}

pub(crate) fn codec_name(codec: DaemonVideoCodec) -> &'static str {
    codec.as_str()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_device_without_its_own_model_has_none() {
        assert_eq!(model_name(Some("pixel_9_pro_fold")), Some("pixel9ProFold"));
        assert_eq!(model_name(Some("pixel_9")), None);
        assert_eq!(model_name(None), None);
    }

    #[test]
    fn a_request_names_its_operation_and_the_model() {
        let request = serde_json::to_value(Request::CanDraw { model: "pixelFold" }).unwrap();
        assert_eq!(request, serde_json::json!({ "operation": "canDraw", "model": "pixelFold" }));
    }
}
