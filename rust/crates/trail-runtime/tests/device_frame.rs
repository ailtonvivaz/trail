//! The physical shell contract.

mod support;

use support::*;
use trail_runtime::*;

fn size(width: i64, height: i64) -> ScreenPixelSize {
    ScreenPixelSize::new(width, height).unwrap()
}

fn layer(
    role: DeviceFrameLayerRole,
    polarity: Option<DeviceFrameMaskPolarity>,
    pixels: ScreenPixelSize,
    destination: ScreenRect,
    content_type: &str,
    data: &[u8],
) -> Result<DeviceFrameLayer, trail_base::TrailError> {
    DeviceFrameLayer::new(
        role,
        polarity,
        pixels,
        None,
        destination,
        content_type,
        data.to_vec(),
    )
}

fn frame(
    screen: (i64, i64),
    frame_size: ScreenPixelSize,
    display_rect: ScreenRect,
    radius: f64,
    revision: &str,
    layers: Vec<DeviceFrameLayer>,
) -> Result<PlatformDeviceFrame, trail_base::TrailError> {
    let screen_geometry = ScreenGeometry::new(
        rect(0.0, 0.0, screen.0 as f64, screen.1 as f64),
        Some(size(screen.0, screen.1)),
        1.0,
        None,
        None,
        None,
    )
    .unwrap();
    PlatformDeviceFrame::new(PlatformDeviceFrameFields {
        screen_geometry,
        frame_size,
        display_rect,
        corner_radii: DeviceFrameCornerRadii::new(radius, radius, radius, radius).unwrap(),
        source_revision: revision.to_owned(),
        layers,
        buttons: Vec::new(),
    })
}

#[test]
fn physical_frame_layers_are_provider_neutral_and_content_addressed() {
    let frame_size = size(872, 1_816);
    let display = rect(34.0, 34.0, 804.0, 1_748.0);
    let overlay = layer(
        DeviceFrameLayerRole::ShellOverlay,
        None,
        frame_size,
        rect(0.0, 0.0, 872.0, 1_816.0),
        "image/png",
        &[0x89, 0x50, 0x4E, 0x47],
    )
    .unwrap();
    let built = frame(
        (402, 874),
        frame_size,
        display,
        92.0,
        "devicekit-phone11-portrait",
        vec![overlay.clone()],
    )
    .unwrap();
    assert_eq!(built.layers.len(), 1);
    assert_eq!(built.layers[0].role, DeviceFrameLayerRole::ShellOverlay);
    assert_eq!(overlay.sha256.len(), 64);
    assert_eq!(built.display_rect, display);
}

#[test]
fn an_avd_mask_declares_that_alpha_represents_physical_occlusion() {
    let frame_size = size(1_527, 3_289);
    let display = rect(41.0, 72.0, 1_440.0, 3_120.0);
    let background = layer(
        DeviceFrameLayerRole::ShellUnderlay,
        None,
        frame_size,
        rect(0.0, 0.0, 1_527.0, 3_289.0),
        "image/webp",
        &[0x52, 0x49, 0x46, 0x46],
    )
    .unwrap();
    let mask = layer(
        DeviceFrameLayerRole::DisplayMask,
        Some(DeviceFrameMaskPolarity::OccludedAlpha),
        size(1_440, 3_120),
        display,
        "image/webp",
        &[0x52, 0x49, 0x46, 0x46, 0x01],
    )
    .unwrap();
    let built = frame(
        (1_440, 3_120),
        frame_size,
        display,
        96.0,
        "avd-pixel-6-pro-portrait",
        vec![background, mask],
    )
    .unwrap();
    let roles: Vec<_> = built.layers.iter().map(|l| l.role).collect();
    assert_eq!(
        roles,
        [DeviceFrameLayerRole::ShellUnderlay, DeviceFrameLayerRole::DisplayMask]
    );
    assert_eq!(
        built.layers[1].mask_polarity,
        Some(DeviceFrameMaskPolarity::OccludedAlpha)
    );
}

#[test]
fn a_frame_rejects_a_display_outside_the_artwork() {
    let frame_size = size(100, 200);
    let overlay = layer(
        DeviceFrameLayerRole::ShellOverlay,
        None,
        frame_size,
        rect(0.0, 0.0, 100.0, 200.0),
        "image/png",
        &[1],
    )
    .unwrap();
    let outside = rect(10.0, 10.0, 100.0, 180.0);
    assert!(frame((90, 180), frame_size, outside, 0.0, "invalid", vec![overlay]).is_err());
}

#[test]
fn only_mask_layers_may_declare_alpha_polarity() {
    let shell = layer(
        DeviceFrameLayerRole::ShellUnderlay,
        Some(DeviceFrameMaskPolarity::OccludedAlpha),
        size(10, 10),
        rect(0.0, 0.0, 10.0, 10.0),
        "image/png",
        &[1],
    );
    assert!(shell.is_err());
}
