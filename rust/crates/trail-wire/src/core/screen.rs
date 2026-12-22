//! The screen: geometry, information, screenshot headers, frames, models, fold, orientation,
//! rotation lock and protected screen.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use trail_api as api;
use trail_base::{DeviceEnvironment, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{
    DaemonDeviceFrameAsset, DaemonDeviceFrameButton, DaemonDeviceFrameLayer,
    DaemonDeviceFrameResolution, DaemonDeviceModelChunk, DaemonDeviceModelFormat,
    DaemonDeviceModelKind, DaemonDeviceModelResolution,
};
use trail_device::{
    DeviceFoldChangeRequest, DeviceFoldObservation, DeviceFoldReceipt, DeviceFoldState,
    DeviceFoldTarget, DevicePose, DeviceRotationLockObservation, HeldOrientation,
    ProtectedScreen, ProtectedScreenCredential, ProtectedScreenKind, ProtectedScreenObservation,
};
use trail_runtime::{
    DeviceFrameButtonArtwork, DeviceFrameInlineImage, DeviceFrameLayerRole,
    DeviceFrameMaskPolarity, DevicePhysicalOrientation, DevicePosture, ScreenCapture,
    ScreenDisplay, ScreenGeometry, ScreenInfo, ScreenOrientation, ScreenRect,
};

use crate::core::input::hardware_button_wire;
use crate::core::inputs::DeviceOrientationChange;
use crate::core::mapping::{clamped, exact_int, same_variants};
use crate::core::metadata::metadata;

/// The headers of a binary response, in the order the contract lists them.
pub type ResponseHeaders = Vec<(&'static str, String)>;

same_variants!(pub(crate) fn device_environment(DeviceEnvironment) -> api::DeviceEnvironment {
    Simulator, Emulator, Physical,
});

same_variants!(pub(crate) fn screen_orientation(ScreenOrientation) -> api::ScreenOrientation {
    Portrait, Landscape, Unknown,
});

same_variants!(
    pub(crate) fn physical_orientation(DevicePhysicalOrientation) -> api::DevicePhysicalOrientation {
        Portrait, PortraitUpsideDown, LandscapeLeft, LandscapeRight, FaceUp, FaceDown, Unknown,
    }
);

same_variants!(
    fn runtime_physical_orientation(api::DevicePhysicalOrientation) -> DevicePhysicalOrientation {
        Portrait, PortraitUpsideDown, LandscapeLeft, LandscapeRight, FaceUp, FaceDown, Unknown,
    }
);

same_variants!(fn posture_wire(DevicePosture) -> api::DevicePosture { Folded, Unfolded });

same_variants!(fn posture(api::DevicePosture) -> DevicePosture { Folded, Unfolded });

same_variants!(fn pose_wire(DevicePose) -> api::DevicePose { Closed, Tent, Laptop, Book, Open });

same_variants!(fn pose(api::DevicePose) -> DevicePose { Closed, Tent, Laptop, Book, Open });


pub(crate) fn screen_rect(source: ScreenRect) -> api::ScreenRect {
    api::ScreenRect {
        x: source.x,
        y: source.y,
        width: source.width,
        height: source.height,
    }
}

fn pixel_size(width: i64, height: i64) -> api::ScreenPixelSize {
    api::ScreenPixelSize { width, height }
}

pub(crate) fn screen_geometry(source: &ScreenGeometry) -> api::ScreenGeometry {
    api::ScreenGeometry {
        viewport_in_screen_points: screen_rect(source.viewport_in_screen_points),
        pixel_size: source
            .pixel_size
            .map(|size| pixel_size(size.width, size.height)),
        scale: source.scale,
        orientation: screen_orientation(source.orientation),
        device_physical_orientation: source.device_physical_orientation.map(physical_orientation),
        display: source.display.as_ref().map(screen_display),
        corner_radii: source.corner_radii.map(|radii| api::ScreenCornerRadii {
            top_left: radii.top_left,
            top_right: radii.top_right,
            bottom_right: radii.bottom_right,
            bottom_left: radii.bottom_left,
        }),
    }
}

fn screen_display(source: &ScreenDisplay) -> api::ScreenDisplay {
    api::ScreenDisplay {
        identifier: source.identifier,
        panel_count: source.panel_count,
        posture: source.posture.map(posture_wire),
        native_pixel_size: pixel_size(
            source.native_pixel_size.width,
            source.native_pixel_size.height,
        ),
        content_rotation: source.content_rotation,
    }
}

pub fn screen_info(
    source: &ScreenInfo,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ScreenInfoResponse> {
    Ok(api::ScreenInfoResponse {
        device_id: source.device_id.as_str().to_owned(),
        geometry: screen_geometry(&source.geometry),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        captured_at_monotonic_nanoseconds: exact_int(
            source.captured_at_monotonic_nanoseconds,
            "capturedAtMonotonicNanoseconds",
        )?,
        metadata: metadata(correlation_id, version),
    })
}

/// The text of a header holding a number: an integral value keeps its fraction (`390.0`).
fn number(value: f64) -> String {
    format!("{value:?}")
}

fn orientation_text<T: serde::Serialize>(value: T) -> TrailResult<String> {
    match serde_json::to_value(value) {
        Ok(serde_json::Value::String(text)) => Ok(text),
        _ => Err(TrailError::new(
            TrailErrorCode::Internal,
            "An orientation has no wire text.",
        )),
    }
}

pub fn screenshot_headers(
    source: &ScreenCapture,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<ResponseHeaders> {
    let Some(size) = source.geometry.pixel_size else {
        return Err(TrailError::new(
            TrailErrorCode::Internal,
            "A validated screenshot omitted its pixel dimensions.",
        ));
    };
    let viewport = source.geometry.viewport_in_screen_points;
    let mut headers: ResponseHeaders = vec![
        ("X-Trail-Protocol-Version", version.to_string()),
        ("X-Trail-Correlation-ID", correlation_id.to_owned()),
        ("X-Trail-Device-ID", source.device_id.as_str().to_owned()),
        ("X-Trail-Session-ID", source.session_id.clone()),
        (
            "X-Trail-Session-Generation",
            exact_int(source.generation, "generation")?.to_string(),
        ),
        (
            "X-Trail-Captured-At-Nanoseconds",
            exact_int(
                source.captured_at_monotonic_nanoseconds,
                "capturedAtMonotonicNanoseconds",
            )?
            .to_string(),
        ),
        ("X-Trail-Viewport-X", number(viewport.x)),
        ("X-Trail-Viewport-Y", number(viewport.y)),
        ("X-Trail-Viewport-Width", number(viewport.width)),
        ("X-Trail-Viewport-Height", number(viewport.height)),
        ("X-Trail-Pixel-Width", size.width.to_string()),
        ("X-Trail-Pixel-Height", size.height.to_string()),
        ("X-Trail-Screen-Scale", number(source.geometry.scale)),
        (
            "X-Trail-Screen-Orientation",
            orientation_text(screen_orientation(source.geometry.orientation))?,
        ),
    ];
    if let Some(orientation) = source.geometry.device_physical_orientation {
        headers.push((
            "X-Trail-Device-Physical-Orientation",
            orientation_text(physical_orientation(orientation))?,
        ));
    }
    headers.push(("X-Trail-Content-SHA256", source.sha256.clone()));
    Ok(headers)
}

pub fn device_frame(
    source: &DaemonDeviceFrameResolution,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::DeviceFrameDescriptor> {
    let manifest = &source.manifest;
    Ok(api::DeviceFrameDescriptor {
        device_id: manifest.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: source
            .generation
            .map(|generation| exact_int(generation, "generation"))
            .transpose()?,
        resolved_at_monotonic_nanoseconds: exact_int(
            source.resolved_at_monotonic_nanoseconds,
            "resolvedAtMonotonicNanoseconds",
        )?,
        source_revision: manifest.source_revision.clone(),
        revision: manifest.revision.clone(),
        screen_geometry: screen_geometry(&manifest.screen_geometry),
        frame_size: pixel_size(manifest.frame_size.width, manifest.frame_size.height),
        display_rect: screen_rect(manifest.display_rect),
        corner_radii: api::DeviceFrameCornerRadii {
            top_left: manifest.corner_radii.top_left,
            top_right: manifest.corner_radii.top_right,
            bottom_right: manifest.corner_radii.bottom_right,
            bottom_left: manifest.corner_radii.bottom_left,
        },
        layers: manifest
            .layers
            .iter()
            .map(device_frame_layer)
            .collect::<TrailResult<_>>()?,
        buttons: Some(manifest.buttons.iter().map(device_frame_button).collect()),
        metadata: metadata(correlation_id, version),
    })
}

same_variants!(fn model_kind(DaemonDeviceModelKind) -> api::DeviceModelKind { Foldable3d });

same_variants!(fn model_format(DaemonDeviceModelFormat) -> api::DeviceModelFormat {
    Usdz, AndroidFoldArt,
});

pub fn device_model(
    source: &DaemonDeviceModelResolution,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::DeviceModelDescriptor {
    api::DeviceModelDescriptor {
        device_id: source.device_id.as_str().to_owned(),
        kind: model_kind(source.kind),
        format: model_format(source.format),
        sha256: source.sha256.clone(),
        byte_count: clamped(source.byte_count),
        source_revision: source.source_revision.clone(),
        variants: source.variants.clone(),
        metadata: metadata(correlation_id, version),
    }
}

pub fn device_model_chunk_headers(
    source: &DaemonDeviceModelChunk,
    version: api::ProtocolVersion,
) -> ResponseHeaders {
    // Signed: an empty chunk at offset zero ends at -1.
    let last = clamped(source.offset + source.data.len() as u64) - 1;
    vec![
        ("X-Trail-Protocol-Version", version.to_string()),
        ("X-Trail-Device-ID", source.device_id.as_str().to_owned()),
        ("X-Trail-Asset-SHA256", source.sha256.clone()),
        ("X-Trail-Asset-Byte-Count", source.byte_count.to_string()),
        (
            "Content-Range",
            format!("bytes {}-{last}/{}", source.offset, source.byte_count),
        ),
        ("Content-Length", source.data.len().to_string()),
    ]
}

fn inline_image(source: &DeviceFrameInlineImage) -> api::DeviceFrameInlineImage {
    api::DeviceFrameInlineImage {
        pixel_size: pixel_size(source.pixel_size.width, source.pixel_size.height),
        png: BASE64.encode(&source.data),
    }
}

pub fn device_frame_button(source: &DaemonDeviceFrameButton) -> api::DeviceFrameButton {
    api::DeviceFrameButton {
        button: hardware_button_wire(source.button),
        rect: screen_rect(source.rect),
        artwork: source.artwork.as_ref().map(button_artwork),
    }
}

fn button_artwork(source: &DeviceFrameButtonArtwork) -> api::DeviceFrameButtonArtwork {
    api::DeviceFrameButtonArtwork {
        rest_rect: screen_rect(source.rest_rect),
        revealed_rect: screen_rect(source.revealed_rect),
        image: inline_image(&source.image),
        pressed_image: source.pressed_image.as_ref().map(inline_image),
        well: source.well.as_ref().map(|well| api::DeviceFrameButtonWell {
            rect: screen_rect(well.rect),
            image: inline_image(&well.image),
        }),
    }
}

pub fn device_frame_asset_headers(
    source: &DaemonDeviceFrameAsset,
    version: api::ProtocolVersion,
) -> TrailResult<ResponseHeaders> {
    if !matches!(
        source.content_type.as_str(),
        "image/png" | "image/jpeg" | "image/webp" | "image/svg+xml" | "image/avif"
    ) {
        return Err(TrailError::new(
            TrailErrorCode::ProtocolMismatch,
            "The cached device frame asset has an unsupported content type.",
        ));
    }
    Ok(vec![
        ("X-Trail-Protocol-Version", version.to_string()),
        ("X-Trail-Device-ID", source.device_id.as_str().to_owned()),
        ("X-Trail-Frame-Revision", source.revision.clone()),
        ("X-Trail-Asset-SHA256", source.sha256.clone()),
        ("X-Trail-Asset-Content-Type", source.content_type.clone()),
        ("Content-Length", source.data.len().to_string()),
    ])
}

same_variants!(fn layer_role(DeviceFrameLayerRole) -> api::DeviceFrameLayerRole {
    ShellUnderlay, ShellOverlay, DisplayMask,
});

same_variants!(fn mask_polarity(DeviceFrameMaskPolarity) -> api::DeviceFrameMaskPolarity {
    VisibleAlpha, OccludedAlpha,
});

fn device_frame_layer(
    source: &DaemonDeviceFrameLayer,
) -> TrailResult<api::DeviceFrameLayerDescriptor> {
    use api::DeviceFrameLayerDescriptorContentType as ContentType;
    let content_type = match source.content_type.as_str() {
        "image/png" => ContentType::ImagePng,
        "image/jpeg" => ContentType::ImageJpeg,
        "image/webp" => ContentType::ImageWebp,
        "image/svg+xml" => ContentType::ImageSvgXml,
        "image/avif" => ContentType::ImageAvif,
        _ => {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The Runtime returned an unsupported device frame layer content type.",
            ));
        }
    };
    Ok(api::DeviceFrameLayerDescriptor {
        role: layer_role(source.role),
        mask_polarity: source.mask_polarity.map(mask_polarity),
        pixel_size: pixel_size(source.pixel_size.width, source.pixel_size.height),
        source_rect: screen_rect(source.source_rect),
        destination_rect: screen_rect(source.destination_rect),
        content_type,
        sha256: source.sha256.clone(),
        byte_count: clamped(source.byte_count),
    })
}

fn device_fold_state(source: &DeviceFoldState) -> api::DeviceFoldState {
    api::DeviceFoldState {
        posture: posture_wire(source.posture),
        hinge_angle_degrees: source.hinge_angle_degrees,
        display_identifier: source.display_identifier,
        panel_count: source.panel_count,
        orientation: source.orientation.map(physical_orientation),
        pose: source.pose().map(pose_wire),
        supported_poses: source
            .supported_poses
            .iter()
            .copied()
            .map(pose_wire)
            .collect(),
    }
}

pub fn device_fold(
    source: &DeviceFoldObservation,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::DeviceFoldResponse> {
    Ok(api::DeviceFoldResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        state: device_fold_state(&source.state),
        metadata: metadata(correlation_id, version),
    })
}

pub fn device_rotation_lock(
    source: &DeviceRotationLockObservation,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::DeviceRotationLockResponse> {
    Ok(api::DeviceRotationLockResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        state: api::DeviceRotationLockState {
            automatic: source.state.automatic,
            changed_by_trail: source.state.changed_by_trail,
            locked_turns: source.state.locked_turns,
        },
        metadata: metadata(correlation_id, version),
    })
}

pub fn protected_screen_response(
    source: &ProtectedScreenObservation,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ProtectedScreenResponse> {
    Ok(api::ProtectedScreenResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        protected_screen: source.protected_screen.as_ref().map(protected_screen),
        capture_shows_protected_screens: Some(source.capture_shows_protected_screens),
        metadata: metadata(correlation_id, version),
    })
}

same_variants!(fn protected_kind(ProtectedScreenKind) -> api::ProtectedScreenKind {
    LockScreen, CredentialConfirmation, BiometricPrompt, Application,
});

same_variants!(fn protected_credential(ProtectedScreenCredential) -> api::ProtectedScreenCredential {
    Pin, Password, Pattern, Swipe,
});

pub fn protected_screen(source: &ProtectedScreen) -> api::ProtectedScreen {
    api::ProtectedScreen {
        kind: protected_kind(source.kind),
        credential: source.credential.map(protected_credential),
        package_name: source.package_name.clone(),
        keyboard_shown: source.keyboard_shown.then_some(true),
    }
}

/// The orientation a client asks the device to hold.
pub fn held_orientation(
    source: api::DevicePhysicalOrientation,
) -> TrailResult<DevicePhysicalOrientation> {
    runtime_physical_orientation(source).validated_held()
}

pub fn device_orientation_change(
    source: &DeviceOrientationChange,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::DeviceOrientationChangeResponse> {
    Ok(api::DeviceOrientationChangeResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.receipt.session_id.clone(),
        generation: exact_int(source.receipt.generation, "generation")?,
        sequence: exact_int(source.receipt.sequence, "sequence")?,
        orientation: physical_orientation(source.orientation),
        duration_milliseconds: exact_int(
            source.duration_nanoseconds / 1_000_000,
            "durationMilliseconds",
        )?,
        metadata: metadata(correlation_id, version),
    })
}

/// Exactly one of `posture`, `pose` and `angleDegrees`, with the optional orientation and sweep.
pub fn device_fold_change_request(
    source: &api::DeviceFoldChangeRequest,
) -> TrailResult<DeviceFoldChangeRequest> {
    let target = match (source.posture, source.pose, source.angle_degrees) {
        (Some(value), None, None) => DeviceFoldTarget::Posture(posture(value)),
        (None, Some(value), None) => DeviceFoldTarget::Pose(pose(value)),
        (None, None, Some(angle)) => DeviceFoldTarget::Angle(angle),
        _ => {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A fold change names exactly one of posture, pose or angleDegrees.",
            )
            .detail("field", "posture|pose|angleDegrees"));
        }
    };
    let orientation = source.orientation.map(runtime_physical_orientation);
    let Some(sweep) = source.sweep_milliseconds else {
        return DeviceFoldChangeRequest::new(
            target,
            orientation,
            DeviceFoldChangeRequest::DEFAULT_SWEEP_MILLISECONDS,
        );
    };
    let Ok(sweep) = u64::try_from(sweep) else {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "The hinge sweep duration must not be negative.",
        )
        .detail("field", "sweepMilliseconds"));
    };
    DeviceFoldChangeRequest::new(target, orientation, sweep)
}

pub fn device_fold_change(
    source: &DeviceFoldReceipt,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::DeviceFoldChangeResponse> {
    Ok(api::DeviceFoldChangeResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        sequence: exact_int(source.sequence, "sequence")?,
        before: device_fold_state(&source.before),
        after: device_fold_state(&source.after),
        duration_milliseconds: exact_int(
            source.duration_nanoseconds / 1_000_000,
            "durationMilliseconds",
        )?,
        metadata: metadata(correlation_id, version),
    })
}
