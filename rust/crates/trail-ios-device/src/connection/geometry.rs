//! The screen as the interface draws it now, and screenshots of it.

use std::time::Duration;

use sha2::{Digest, Sha256};
use trail_base::{TrailError, TrailResult};
use trail_ios_device_accessibility::{IosDeviceAxCoordinates, IosDeviceAxFrame};
use trail_ios_device_contracts::{
    IosDeviceDisplayGeometry, IosDeviceFailureContainment, IosDeviceMediaCall, IosDeviceMediaFailure,
};
use trail_logging::LogValue;
use trail_runtime::{
    DevicePhysicalOrientation, NormalizedPoint, PlatformScreenshot, ScreenDisplay, ScreenGeometry, ScreenPixelSize,
    ScreenRect, png_pixel_size,
};

use super::{IosDeviceSessionConnection, LOG, locked};

/// The interface's point grid as a tree read found it: the app root's frame when it differs from
/// lockdown's viewport (iPad Display Zoom "More Space"). It holds while the device is held the same
/// way and lockdown reports the same viewport.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(super) struct IosDeviceUiGrid {
    pub lockdown_viewport: ScreenRect,
    pub held: Option<DevicePhysicalOrientation>,
    pub viewport: ScreenRect,
}

impl IosDeviceUiGrid {
    pub fn viewport_for(&self, geometry: &ScreenGeometry) -> Option<ScreenRect> {
        let same = geometry.viewport_in_screen_points == self.lockdown_viewport
            && geometry.device_physical_orientation == self.held;
        same.then_some(self.viewport)
    }
}

/// The interface's turn as last read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IosDeviceInterfaceTurn {
    pub held: DevicePhysicalOrientation,
    pub application_id: Option<String>,
    pub ui_is_landscape: bool,
    pub read_at: u64,
}

impl IosDeviceInterfaceTurn {
    /// How long a turn read from whatever app is on screen holds (any app may come to the front
    /// meanwhile); a selected app's holds until the device turns or another app is selected.
    pub const ON_SCREEN_LIFETIME: Duration = Duration::from_secs(1);

    pub fn is_current(&self, held: DevicePhysicalOrientation, application_id: Option<&str>, now: u64) -> bool {
        if self.held != held || self.application_id.as_deref() != application_id {
            return false;
        }
        application_id.is_some() || u128::from(now.wrapping_sub(self.read_at)) < Self::ON_SCREEN_LIFETIME.as_nanos()
    }
}

impl IosDeviceSessionConnection {
    pub(super) async fn current_screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.require_open()?;
        let screen = IosDeviceDisplayGeometry::resolve(self.generation.as_ref(), &self.device_id).await?;
        let Some(held) = self.orientation_watch.current().await else {
            *locked(&self.interface_turn) = None;
            return Ok(screen);
        };
        let panel = ScreenGeometry::new(
            screen.viewport_in_screen_points,
            screen.pixel_size,
            screen.scale,
            Some(held),
            screen.display,
            screen.corner_radii,
        )?;
        // The phone reports how it is held, never the interface's rotation: held sideways, the
        // selected app's root frame says whether the interface turned. Turned, the geometry is the
        // simulator's: landscape viewport over the portrait panel's native buffer with its
        // content rotation.
        use DevicePhysicalOrientation as Held;
        if !matches!(held, Held::LandscapeLeft | Held::LandscapeRight) {
            *locked(&self.interface_turn) = Some(IosDeviceInterfaceTurn {
                held,
                application_id: None,
                ui_is_landscape: false,
                read_at: self.clock.now(),
            });
            return Ok(panel);
        }
        let application_id = self.session_binding.selected_application_id().await;
        let known = locked(&self.interface_turn).clone();
        let now = self.clock.now();
        let turn = |ui_is_landscape| {
            Some(IosDeviceInterfaceTurn { held, application_id: application_id.clone(), ui_is_landscape, read_at: now })
        };
        let visible = self.screen_stream.current_visible_pixels().filter(|_| self.screen_stream.frames_are_upright());
        let ui_is_landscape = if let Some(visible) = visible {
            // An upright USB stream already reflects the live interface orientation (including
            // SpringBoard and the App Switcher, whose root frame stays portrait on iPad).
            let landscape = visible.width > visible.height;
            *locked(&self.interface_turn) = turn(landscape);
            landscape
        } else if let Some(known) = known.filter(|known| known.is_current(held, application_id.as_deref(), now)) {
            known.ui_is_landscape
        } else if let Some(root) =
            self.interface_root_frame(application_id.as_deref(), panel.viewport_in_screen_points).await
        {
            let landscape = root.width > root.height;
            *locked(&self.interface_turn) = turn(landscape);
            landscape
        } else {
            // Unreadable now (no app selected, locked, service busy): the panel, read again next time.
            *locked(&self.interface_turn) = None;
            return Ok(panel);
        };
        if ui_is_landscape { Self::turned(panel) } else { Ok(panel) }
    }

    /// The root frame that tells the interface's turn: the selected app's; with none selected (a
    /// CLI call opens its own Session), the app that draws on screen, found by one hit test at a
    /// point inside both the portrait and the landscape interface. `None` when nothing can be read.
    async fn interface_root_frame(&self, application_id: Option<&str>, panel: ScreenRect) -> Option<IosDeviceAxFrame> {
        let read = async {
            if let Some(application_id) = application_id {
                return self.application_root_frame(application_id).await;
            }
            let (remote_ax, _) = self.require_readable_accessibility().await?;
            let side = panel.width.min(panel.height) / 2.0;
            let frame = remote_ax
                .with_reader(|reader| async move {
                    let Some(hit) = reader.hit_test(side, side).await? else { return Ok(None) };
                    let root = reader.application_root(hit.object.pid).await?;
                    Ok(reader.node(root, None, 0).await?.and_then(|element| element.node.frame))
                })
                .await
                .map_err(|error| self.accessibility_error(error))?;
            Ok::<_, TrailError>(frame)
        };
        match read.await {
            Ok(frame) => frame,
            Err(error) => {
                LOG.debug(
                    "interface turn unreadable; geometry stays the panel",
                    &[
                        ("device", LogValue::id(&self.udid)),
                        ("error.type", LogValue::error_type(&error)),
                        ("error", LogValue::error(&error)),
                    ],
                );
                None
            }
        }
    }

    /// `panel` turned for a sideways interface: the viewport and pixels swap, the native buffer is
    /// kept as the display's with the quarter turns that bring it upright (landscape-right 1,
    /// landscape-left 3).
    pub(crate) fn turned(panel: ScreenGeometry) -> TrailResult<ScreenGeometry> {
        let turns =
            if panel.device_physical_orientation == Some(DevicePhysicalOrientation::LandscapeRight) { 1 } else { 3 };
        let Some(native) = panel.pixel_size else { return Ok(panel) };
        let viewport = panel.viewport_in_screen_points;
        ScreenGeometry::new(
            ScreenRect::new(0.0, 0.0, viewport.height, viewport.width)?,
            Some(ScreenPixelSize::new(native.height, native.width)?),
            panel.scale,
            panel.device_physical_orientation,
            Some(ScreenDisplay::new(1, 1, None, native, turns)?),
            panel.corner_radii,
        )
    }

    /// A point normalized in the screen geometry's space (the interface's, turned when it draws
    /// sideways) to the portrait panel the HID digitizer wants.
    pub(super) fn panel_point(&self, point: NormalizedPoint) -> NormalizedPoint {
        let turn = locked(&self.interface_turn).clone();
        let Some(turn) = turn.filter(|turn| turn.ui_is_landscape) else { return point };
        let (x, y) = IosDeviceAxCoordinates::panel_point(point.x, point.y, turn.held, true);
        NormalizedPoint::new(x, y).unwrap_or(point)
    }

    pub(super) async fn take_screenshot(&self) -> TrailResult<PlatformScreenshot> {
        // The geometry read (cached in portrait, a hit test when sideways) runs beside the capture.
        let (geometry, png) = tokio::join!(self.current_screen_geometry(), self.generation.capture_screenshot_png());
        let png = png.map_err(|failure: IosDeviceMediaFailure| {
            LOG.debug(
                "physical device screenshot failed",
                &[
                    ("device", LogValue::id(&self.udid)),
                    ("error.type", LogValue::error_type(&failure)),
                    ("error", LogValue::error(&failure)),
                ],
            );
            // Only a lost tunnel retires the Session; any other failure leaves it fine.
            IosDeviceFailureContainment::media_error(
                &failure,
                IosDeviceMediaCall::Screenshot,
                &self.device_id,
                true,
                None,
            )
        })?;
        let geometry = geometry?;
        let digest: String = Sha256::digest(&png).iter().map(|byte| format!("{byte:02x}")).collect();
        let geometry = reconciled_screenshot_geometry(geometry, &png)?;
        PlatformScreenshot::new(png, geometry, digest)
    }
}

/// `geometry` with the actual PNG dimensions of the device's screen-capture service (iPad Display
/// Zoom "More Space" renders larger than the native panel, or the orientation changed between the
/// geometry read and the capture).
fn reconciled_screenshot_geometry(geometry: ScreenGeometry, png: &[u8]) -> TrailResult<ScreenGeometry> {
    let parsed = png_pixel_size(png)?;
    if geometry.pixel_size == Some(parsed) {
        return Ok(geometry);
    }
    let scale = geometry.scale;
    let display = geometry
        .display
        .map(|existing| {
            let native =
                if parsed.width > parsed.height { ScreenPixelSize::new(parsed.height, parsed.width)? } else { parsed };
            ScreenDisplay::new(
                existing.identifier,
                existing.panel_count,
                existing.posture,
                native,
                existing.content_rotation,
            )
        })
        .transpose()?;
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, parsed.width as f64 / scale, parsed.height as f64 / scale)?,
        Some(parsed),
        scale,
        geometry.device_physical_orientation,
        display,
        geometry.corner_radii,
    )
}
