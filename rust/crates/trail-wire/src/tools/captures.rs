//! Captures: references, export options and results, and a Capture as clients see it.

use std::ops::Range;
use std::path::PathBuf;

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{
    DaemonCaptureAspect, DaemonCaptureColor, DaemonCaptureExport, DaemonCaptureExportOptions, DaemonCaptureExportPhase,
    DaemonCaptureFrame, DaemonCaptureImage, DaemonCaptureInterruption, DaemonCaptureKind, DaemonCaptureManifest,
    DaemonCapturePhase, DaemonCaptureReference, DaemonCaptureStatus, DaemonCaptureVideo, DaemonVideoCodec,
};
use trail_runtime::{ScreenAudioGap, ScreenVideoSound, ScreenVideoSoundUnavailableReason, StillStretchHandling};

use crate::core::{error_code, exact_int, screen_geometry, screen_rect, wire_date};

same_names!(fn capture_phase(DaemonCapturePhase) -> api::CapturePhase { Recording, Ready, Interrupted });
same_names!(fn capture_kind(DaemonCaptureKind) -> api::CaptureKind { Image, Video });
same_names!(fn video_codec(DaemonVideoCodec) -> api::CaptureCodec { Hevc, H264 });
same_names!(fn export_phase(DaemonCaptureExportPhase) -> api::CaptureExportStatusPhase {
    Rendering, Completed, Failed, Interrupted, Unavailable,
});

pub fn capture_reference(capture_id: Option<&str>, path: Option<&str>) -> TrailResult<DaemonCaptureReference> {
    let invalid = |message: &str| TrailError::new(TrailErrorCode::InvalidArgument, message.to_owned());
    match (capture_id, path) {
        (Some(id), None) => Ok(DaemonCaptureReference::Id(id.to_owned())),
        (None, Some(path)) => {
            if !std::path::Path::new(path).is_absolute() {
                return Err(invalid("A Capture path must be absolute.").detail("path", path));
            }
            Ok(DaemonCaptureReference::Path(PathBuf::from(path)))
        }
        _ => Err(invalid("Give exactly one of captureId and path.")),
    }
}

pub fn capture_export_options(request: &api::CaptureExportRequest) -> TrailResult<DaemonCaptureExportOptions> {
    let mut options = DaemonCaptureExportOptions::default();
    if let Some(framed) = request.framed {
        options.framed = framed;
    }
    if let Some(background) = &request.background {
        options.background = if background == "none" { None } else { Some(color(background, "background")?) };
    }
    if let Some(aspect) = request.aspect {
        options.aspect = match aspect {
            api::CaptureAspect::Square => DaemonCaptureAspect::Square,
            api::CaptureAspect::Portrait => DaemonCaptureAspect::Portrait,
            api::CaptureAspect::FourByFive => DaemonCaptureAspect::FourByFive,
            api::CaptureAspect::Landscape => DaemonCaptureAspect::Landscape,
        };
    }
    if let Some(touches) = request.touches {
        options.touches = touches;
    }
    if let Some(touch_color) = &request.touch_color {
        options.touch_color = color(touch_color, "touchColor")?;
    }
    if let Some(codec) = request.codec {
        options.codec = Some(match codec {
            api::CaptureCodec::H264 => DaemonVideoCodec::H264,
            api::CaptureCodec::Hevc => DaemonVideoCodec::Hevc,
        });
    }
    if let Some(captions) = request.captions {
        options.captions = captions;
    }
    if let Some(pauses) = request.pauses {
        options.pauses = Some(match pauses {
            api::CapturePauses::Skip => StillStretchHandling::Skip,
            api::CapturePauses::Keep => StillStretchHandling::Keep,
        });
    }
    Ok(options)
}

/// `#RRGGBB`.
fn color(text: &str, field: &str) -> TrailResult<DaemonCaptureColor> {
    let value = text
        .strip_prefix('#')
        .filter(|_| text.chars().count() == 7)
        .and_then(|digits| u32::from_str_radix(digits, 16).ok());
    let Some(value) = value else {
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, "A color is #RRGGBB.").detail(field, text));
    };
    let channel = |shift: u32| f64::from((value >> shift) & 0xFF) / 255.0;
    Ok(DaemonCaptureColor { red: channel(16), green: channel(8), blue: channel(0) })
}

fn milliseconds(nanoseconds: u64, field: &str) -> TrailResult<i64> {
    exact_int(nanoseconds / 1_000_000, field)
}

pub fn capture_export(source: &DaemonCaptureExport) -> TrailResult<api::CaptureExport> {
    Ok(api::CaptureExport {
        capture_id: source.capture_id.clone(),
        kind: capture_kind(source.kind),
        path: source.file.to_string_lossy().into_owned(),
        width: source.width.max(1),
        height: source.height.max(1),
        byte_count: exact_int(source.byte_count, "byteCount")?,
        codec: source.codec.map(video_codec),
        duration_milliseconds: source
            .duration_nanoseconds
            .map(|value| milliseconds(value, "durationMilliseconds"))
            .transpose()?,
        frames: source.frames.map(|value| exact_int(value, "frames")).transpose()?,
        captions: (source.kind == DaemonCaptureKind::Video).then_some(source.captions),
        export_id: source.export_id.clone(),
    })
}

/// Absent on the wire when nothing was lost.
fn capture_interruptions(
    source: Option<&[DaemonCaptureInterruption]>,
) -> TrailResult<Option<Vec<api::CaptureInterruption>>> {
    let Some(source) = source.filter(|source| !source.is_empty()) else {
        return Ok(None);
    };
    source
        .iter()
        .map(|interruption| {
            Ok(api::CaptureInterruption {
                start_milliseconds: milliseconds(interruption.start_nanoseconds, "interruptions.startMilliseconds")?,
                duration_milliseconds: interruption
                    .duration_nanoseconds
                    .map(|value| milliseconds(value, "interruptions.durationMilliseconds"))
                    .transpose()?,
                // A package written by a newer Trail may name a code this one does not know.
                code: TrailErrorCode::from_raw(&interruption.code).map_or(api::ErrorCode::Internal, error_code),
            })
        })
        .collect::<TrailResult<_>>()
        .map(Some)
}

pub fn capture(source: &DaemonCaptureStatus) -> TrailResult<api::Capture> {
    let manifest = &source.manifest;
    let app = manifest.app.as_ref();
    let preview = manifest.preview.as_ref();
    let exports = source
        .exports
        .as_ref()
        .map(|exports| {
            exports
                .iter()
                .map(|receipt| {
                    Ok(api::CaptureExportStatus {
                        export_id: receipt.export_id.clone(),
                        phase: export_phase(receipt.phase),
                        started_at: wire_date(receipt.started_at.into()),
                        progress: receipt.progress,
                        result: receipt.result.as_ref().map(capture_export).transpose()?,
                    })
                })
                .collect::<TrailResult<Vec<_>>>()
        })
        .transpose()?;
    Ok(api::Capture {
        capture_id: manifest.id.clone(),
        kind: capture_kind(manifest.kind),
        name: manifest.display_name(),
        title: manifest.title.clone(),
        format_version: manifest.format_version,
        writer_version: Some(manifest.writer.version.clone()),
        device_id: manifest.device.id.clone(),
        device_name: manifest.device.name.clone(),
        device_os: manifest.device.os.clone(),
        application_id: app.map(|app| app.id.clone()),
        application_name: app.and_then(|app| app.name.clone()),
        application_version: app.and_then(|app| app.version.clone()),
        phase: capture_phase(source.phase),
        created_at: wire_date(manifest.created_at.into()),
        path: source.directory.to_string_lossy().into_owned(),
        foldable: manifest.device.foldable,
        hardware_model: manifest.device.hardware_model.clone(),
        preview: preview.map(|preview| preview.file.clone()),
        thumbnail: preview.and_then(|preview| preview.thumbnail.clone()),
        preview_look: preview.map(|preview| preview.look.clone()),
        frame: manifest.frame.as_ref().map(capture_frame),
        image: manifest.image.as_ref().and_then(|image| capture_image(manifest, image)),
        video: manifest.video.as_ref().map(capture_video).transpose()?,
        exports,
    })
}

fn capture_frame(frame: &DaemonCaptureFrame) -> api::CaptureFrame {
    api::CaptureFrame {
        size: api::ScreenPixelSize { width: frame.size.width, height: frame.size.height },
        screen_rect: screen_rect(frame.screen_rect),
        corner_radii: api::DeviceFrameCornerRadii {
            top_left: frame.corner_radii.top_left,
            top_right: frame.corner_radii.top_right,
            bottom_right: frame.corner_radii.bottom_right,
            bottom_left: frame.corner_radii.bottom_left,
        },
        content_rotation: frame.content_rotation,
        layers: frame
            .layers
            .iter()
            .map(|layer| api::CaptureFrameLayer {
                role: layer.role.clone(),
                mask_polarity: layer.mask_polarity.clone(),
                file: layer.file.clone(),
                source: screen_rect(layer.source),
                destination: screen_rect(layer.destination),
            })
            .collect(),
    }
}

/// Absent for an image whose screen geometry was not kept.
fn capture_image(manifest: &DaemonCaptureManifest, image: &DaemonCaptureImage) -> Option<api::CaptureImage> {
    let geometry = manifest.screen.as_ref()?;
    let size = geometry.pixel_size;
    Some(api::CaptureImage {
        page_count: image.page_count.map(i64::from),
        page_stop: image.page_stop.clone(),
        viewport_height: image.viewport_height.map(i64::from),
        fixed_top_height: image.fixed_top_height.map(i64::from),
        fixed_bottom_height: image.fixed_bottom_height.map(i64::from),
        file: image.file.clone(),
        width: size.map_or(1, |size| size.width).max(1),
        height: size.map_or(1, |size| size.height).max(1),
        geometry: screen_geometry(geometry),
        hinge_angle_degrees: manifest.fold.as_ref().and_then(|fold| fold.hinge_angle_degrees),
        view: manifest.view.as_ref().map(|view| api::CaptureView {
            age_milliseconds: None,
            hinge_angle_degrees: view.hinge_angle_degrees,
            rotation: view.rotation.clone(),
            fold_turn_share: view.fold_turn_share,
        }),
    })
}

fn capture_video(video: &DaemonCaptureVideo) -> TrailResult<api::CaptureVideo> {
    let segments = video
        .segments
        .iter()
        .map(|segment| {
            Ok(api::CaptureSegment {
                panel: segment.panel.clone(),
                file: segment.file.clone(),
                width: segment.pixel_size.width,
                height: segment.pixel_size.height,
                codec: segment.codec.clone(),
                start_milliseconds: milliseconds(segment.start_nanoseconds, "startMilliseconds")?,
                frames: exact_int(segment.frames, "frames")?,
                skipped_frames: exact_int(segment.skipped_frames, "skippedFrames")?,
                byte_count: exact_int(segment.byte_count, "byteCount")?,
            })
        })
        .collect::<TrailResult<_>>()?;
    let sound = capture_video_sound(&video.sound)?;
    let captions = video
        .captions
        .as_ref()
        .map(|captions| {
            captions
                .iter()
                .map(|caption| {
                    Ok(api::CaptureCaption {
                        text: caption.text.clone(),
                        start_milliseconds: milliseconds(caption.start, "startMilliseconds")?,
                        end_milliseconds: milliseconds(caption.end, "endMilliseconds")?,
                        whole_end_milliseconds: caption
                            .whole_end
                            .map(|value| milliseconds(value, "wholeEndMilliseconds"))
                            .transpose()?,
                    })
                })
                .collect::<TrailResult<Vec<_>>>()
        })
        .transpose()?;
    let still_stretches = video
        .still_stretches
        .as_ref()
        .map(|stretches| {
            stretches
                .iter()
                .map(|stretch| {
                    Ok(api::CaptureStillStretch {
                        start_milliseconds: milliseconds(
                            stretch.start_nanoseconds,
                            "stillStretches.startMilliseconds",
                        )?,
                        duration_milliseconds: milliseconds(
                            stretch.duration_nanoseconds,
                            "stillStretches.durationMilliseconds",
                        )?,
                    })
                })
                .collect::<TrailResult<Vec<_>>>()
        })
        .transpose()?;
    Ok(api::CaptureVideo {
        ended_at: video.ended_at.map(|date| wire_date(date.into())),
        duration_milliseconds: video
            .duration_nanoseconds
            .map(|value| milliseconds(value, "durationMilliseconds"))
            .transpose()?,
        timeline: video.timeline.clone(),
        segments,
        sound,
        captions,
        interruptions: capture_interruptions(video.interruptions.as_deref())?,
        still_stretches,
    })
}

/// Report every millisecond touched by a gap once, even for separate submillisecond losses.
pub fn audio_gaps(gaps: &[ScreenAudioGap]) -> TrailResult<Vec<api::CaptureAudioGap>> {
    const UNIT: u64 = 1_000_000;
    let mut sorted: Vec<&ScreenAudioGap> = gaps.iter().collect();
    sorted.sort_by_key(|gap| gap.start_nanoseconds);
    let mut ranges: Vec<Range<u64>> = Vec::new();
    for gap in sorted {
        let end = gap.start_nanoseconds.checked_add(gap.duration_nanoseconds).filter(|_| gap.duration_nanoseconds > 0);
        let Some(end) = end else {
            return Err(TrailError::new(TrailErrorCode::Internal, "Invalid audio gap in the recording."));
        };
        let lower = gap.start_nanoseconds / UNIT;
        let upper = (end - 1) / UNIT + 1;
        match ranges.last_mut() {
            Some(last) if lower < last.end => last.end = last.end.max(upper),
            _ => ranges.push(lower..upper),
        }
    }
    ranges
        .into_iter()
        .map(|range| {
            Ok(api::CaptureAudioGap {
                start_milliseconds: exact_int(range.start, "gap.startMilliseconds")?,
                duration_milliseconds: exact_int(range.end - range.start, "gap.durationMilliseconds")?,
            })
        })
        .collect()
}

fn capture_video_sound(sound: &ScreenVideoSound) -> TrailResult<api::CaptureVideoSound> {
    Ok(match sound {
        ScreenVideoSound::Recorded(track) => api::CaptureVideoSound {
            state: api::CaptureSoundState::Recorded,
            track: Some(api::CaptureAudioTrack {
                file: track.file.clone(),
                start_milliseconds: milliseconds(track.start_nanoseconds, "sound.startMilliseconds")?,
                codec: track.codec.as_str().to_owned(),
                sample_rate: track.sample_rate,
                channels: track.channels,
                byte_count: exact_int(track.byte_count, "sound.byteCount")?,
                duration_milliseconds: milliseconds(track.duration_nanoseconds, "sound.durationMilliseconds")?,
                gaps: track.gaps.as_deref().map(audio_gaps).transpose()?,
                gaps_truncated: track.gaps_truncated,
            }),
            reason: None,
        },
        ScreenVideoSound::Off => {
            api::CaptureVideoSound { state: api::CaptureSoundState::Off, track: None, reason: None }
        }
        ScreenVideoSound::Unavailable(reason) => api::CaptureVideoSound {
            state: api::CaptureSoundState::Unavailable,
            track: None,
            reason: Some(unavailable_reason(*reason)),
        },
    })
}

same_names!(fn unavailable_reason(ScreenVideoSoundUnavailableReason) -> api::CaptureSoundUnavailableReason {
    Ios26OrEarlier, PermissionDenied, SoundSettingOff, Android12OrEarlier, CaptureFailed,
});
