//! The engine exposes one logical Android display. The hinge selects its inner or cover
//! panel. Check the selected panel against the app's own viewport before publishing it.
use std::sync::atomic::{AtomicU8, Ordering};
use std::time::Duration;
use tokio::sync::watch;
use trail_base::{TrailResult, monotonic_deadline};
use trail_device::{DeviceFoldChangeRequest, DeviceFoldDrive, DeviceFoldState, DeviceFoldTarget, DevicePose};
use trail_instance::{disconnected, invalid_reply, unavailable, uncertain};
use trail_runtime::{
    DevicePhysicalOrientation as Orientation, DevicePosture, ScreenDisplay, ScreenGeometry, ScreenPixelSize,
};

use crate::{Channel, Control};

// Both surfaces of this book-style profile encode without cropping an odd row or column.
pub(super) const PROFILE: &str = "galaxy-z-fold7";
const POSES: &[DevicePose] = &[DevicePose::Closed, DevicePose::Laptop, DevicePose::Book, DevicePose::Open];
const ORIENTATIONS: [Orientation; 4] =
    [Orientation::Portrait, Orientation::LandscapeLeft, Orientation::PortraitUpsideDown, Orientation::LandscapeRight];

pub(super) struct Profile {
    // The headless window starts unturned. Only a rotate receipt supplies a new Surface rotation.
    rotation: AtomicU8,
    clock: trail_base::SharedClock,
    geometry: watch::Sender<Option<ScreenGeometry>>,
}

impl Profile {
    pub fn new(clock: trail_base::SharedClock) -> Self {
        Self { clock, rotation: AtomicU8::new(0), geometry: watch::channel(None).0 }
    }

    pub fn changes(&self) -> watch::Receiver<Option<ScreenGeometry>> {
        self.geometry.subscribe()
    }

    pub async fn measure(&self, channel: &mut Channel) -> TrailResult<(u64, crate::surface::Display)> {
        let reading = Reading::parse(&channel.command("fold").await?)?;
        // A panel switch can precede the first layout on that panel. Wait only for the
        // accessibility viewport, without sending the fold or rotation command twice.
        let deadline = monotonic_deadline(Duration::from_secs(2), self.clock.now());
        let (revision, mut display) = loop {
            let snapshot = crate::surface::display(&channel.command("ui tree").await?)?;
            if snapshot.1.geometry.pixel_size == Some(reading.size) {
                break snapshot;
            }
            if self.clock.now() >= deadline {
                return Err(uncertain().detail("phase", "fold_layout"));
            }
            self.clock.sleep_for(Duration::from_millis(24)).await;
        };
        let measured = reading.geometry(display.geometry, self.rotation.load(Ordering::Acquire))?;
        self.geometry.send_if_modified(|previous| {
            if *previous == Some(measured) {
                return false;
            }
            *previous = Some(measured);
            true
        });
        display.geometry = measured;
        Ok((revision, display))
    }

    async fn turn(&self, channel: &mut Channel, orientation: Orientation) -> TrailResult<()> {
        let desired = ORIENTATIONS
            .iter()
            .position(|value| *value == orientation)
            .ok_or_else(|| unavailable("instance_rotation_axis"))? as u8;
        for _ in 0..=2 {
            let current = self.rotation.load(Ordering::Acquire);
            if current == desired {
                return Ok(());
            }
            let direction = if current < 4 && (current + 3) % 4 == desired { "left" } else { "right" };
            channel.invalidate_screen();
            // If the reply is lost we cannot infer which side is up from width and height.
            self.rotation.store(u8::MAX, Ordering::Release);
            let reply = channel.command(&format!("rotate {direction}")).await?;
            let rotation = rotation_receipt(&reply)?;
            self.rotation.store(rotation, Ordering::Release);
            channel.screen().await?;
        }
        if self.rotation.load(Ordering::Acquire) == desired { Ok(()) } else { Err(uncertain()) }
    }
}

fn rotation_receipt(reply: &str) -> TrailResult<u8> {
    match reply.rsplit_once(", rotation ").map(|(_, degrees)| degrees) {
        Some("0)") => Ok(0),
        Some("90)") => Ok(1),
        Some("180)") => Ok(2),
        Some("270)") => Ok(3),
        _ => Err(uncertain()),
    }
}

struct Reading {
    angle: f64,
    posture: DevicePosture,
    size: ScreenPixelSize,
}

impl Reading {
    fn parse(reply: &str) -> TrailResult<Self> {
        let bad = || invalid_reply("android_fold_state");
        let (state, details) = reply.strip_suffix(')').and_then(|s| s.split_once(" (")).ok_or_else(bad)?;
        let (posture, degrees) = state.split_once(", hinge ").ok_or_else(bad)?;
        let angle = degrees.parse::<f64>().map_err(|_| bad())?;
        let (device, rest) = details.split_once(", ").ok_or_else(bad)?;
        if device.split_whitespace().next() != Some(PROFILE) || !(0.0..=180.0).contains(&angle) {
            return Err(bad());
        }
        let (size, panel) = rest.split_once(" px, ").ok_or_else(bad)?;
        let (w, h) = size.split_once('x').ok_or_else(bad)?;
        let size = ScreenPixelSize::new(w.parse().map_err(|_| bad())?, h.parse().map_err(|_| bad())?)?;
        let posture = match (posture, panel) {
            ("closed", "cover display") if angle < 30.0 => DevicePosture::Folded,
            ("half", fold) if (30.0..150.0).contains(&angle) && fold.starts_with("fold ") => DevicePosture::Unfolded,
            ("open", fold) if angle >= 150.0 && fold.starts_with("fold ") => DevicePosture::Unfolded,
            _ => return Err(bad()),
        };
        Ok(Self { angle, posture, size })
    }

    fn geometry(&self, raw: ScreenGeometry, rotation: u8) -> TrailResult<ScreenGeometry> {
        if raw.pixel_size != Some(self.size) || (self.size.width > self.size.height) != (rotation % 2 == 1) {
            return Err(uncertain().detail("phase", "fold_orientation"));
        }
        let orientation = *ORIENTATIONS.get(usize::from(rotation)).ok_or_else(uncertain)?;
        let panel = trail_android::single_display::display(self.size, i64::from(rotation), None)?;
        let display = ScreenDisplay::new(
            panel.identifier,
            2,
            Some(self.posture),
            panel.native_pixel_size,
            panel.content_rotation,
        )?;
        ScreenGeometry::new(
            raw.viewport_in_screen_points,
            raw.pixel_size,
            raw.scale,
            Some(orientation),
            Some(display),
            raw.corner_radii,
        )
    }
}

async fn state(channel: &mut Channel) -> TrailResult<DeviceFoldState> {
    let geometry = channel.screen().await?.1.geometry;
    let reading = Reading::parse(&channel.command("fold").await?)?;
    let display = geometry.display.ok_or_else(uncertain)?;
    if display.posture != Some(reading.posture) || geometry.pixel_size != Some(reading.size) {
        return Err(uncertain());
    }
    DeviceFoldState::new(
        reading.posture,
        Some(reading.angle),
        display.identifier,
        display.panel_count,
        geometry.device_physical_orientation,
        POSES,
    )
}

async fn hinge(channel: &mut Channel, degrees: f64) -> TrailResult<()> {
    let degrees = degrees as f32;
    let command = format!("fold angle {degrees}");
    let reply = channel.command(&command).await?;
    let description = reply.rsplit("; ").next().ok_or_else(uncertain)?;
    let measured = Reading::parse(description.strip_prefix("unchanged: ").unwrap_or(description))?;
    if (measured.angle - f64::from(degrees)).abs() > 0.001 {
        return Err(uncertain().detail("phase", "hinge_angle"));
    }
    // Changing the angle within one panel must not invalidate every frame of a live stream.
    if channel.last_panel() != Some(measured.posture) {
        channel.invalidate_screen();
        let geometry = channel.screen().await?.1.geometry;
        if geometry.posture() != Some(measured.posture) || geometry.pixel_size != Some(measured.size) {
            return Err(uncertain().detail("phase", "fold_panel"));
        }
    }
    Ok(())
}

impl Control {
    fn profile(&self) -> TrailResult<&Profile> {
        self.fold.as_deref().ok_or_else(|| unavailable("instance_foldable_profile"))
    }

    pub(super) async fn read_fold(&self) -> TrailResult<DeviceFoldState> {
        self.profile()?;
        self.exchange(async |channel| state(channel).await).await
    }

    pub(super) async fn turn_panel(&self, orientation: Orientation) -> TrailResult<()> {
        let profile = self.profile()?;
        let contact = self.contact.lock().await;
        if contact.is_some() {
            return Err(unavailable("instance_pointer_busy"));
        }
        self.exchange(async |channel| profile.turn(channel, orientation).await).await
    }

    pub(super) async fn drive_panel(&self, drive: DeviceFoldDrive) -> TrailResult<()> {
        self.profile()?;
        let DeviceFoldDrive::Hinge { degrees } = drive.validated()?;
        let contact = self.contact.lock().await;
        if contact.is_some() {
            return Err(unavailable("instance_pointer_busy"));
        }
        self.exchange(async |channel| hinge(channel, degrees).await).await
    }

    pub(super) async fn move_fold(&self, request: DeviceFoldChangeRequest) -> TrailResult<DeviceFoldState> {
        let profile = self.profile()?;
        if let DeviceFoldTarget::Pose(pose) = request.target
            && !POSES.contains(&pose)
        {
            return Err(unavailable("pose_unreachable"));
        }
        let contact = self.contact.lock().await;
        if contact.is_some() {
            return Err(unavailable("instance_pointer_busy"));
        }
        if let Some(orientation) = request.orientation {
            self.exchange(async |channel| profile.turn(channel, orientation).await).await?;
        }
        let start = self.read_fold().await?.hinge_angle_degrees.ok_or_else(uncertain)?;
        let target = request.target.angle_degrees();
        let began = self.clock.now();
        let end = monotonic_deadline(Duration::from_millis(request.sweep_milliseconds), began);
        // Do not keep the control channel locked between samples. A mirror or a screen reader
        // may need the new viewport before the last hinge event has been delivered.
        if (target - start).abs() > 0.001 {
            while self.clock.now() < end {
                let tick = monotonic_deadline(Duration::from_millis(16), self.clock.now()).min(end);
                tokio::select! {
                    _ = self.running.ended.cancelled() => return Err(disconnected()),
                    _ = self.clock.sleep_until(tick) => {}
                }
                let now = self.clock.now();
                if now >= end {
                    break;
                }
                let progress = (now - began) as f64 / (end - began) as f64;
                let value = start + (target - start) * (1.0 - (1.0 - progress).powi(3));
                self.exchange(async |channel| hinge(channel, value).await).await?;
            }
        }
        self.exchange(async |channel| hinge(channel, target).await).await?;
        let result = self.read_fold().await?;
        if result.hinge_angle_degrees.is_none_or(|degrees| (degrees - target).abs() > 0.001)
            || request.orientation.is_some_and(|wanted| result.orientation != Some(wanted))
            || request.target.expected_posture().is_some_and(|wanted| result.posture != wanted)
        {
            return Err(uncertain().detail("phase", "fold_result"));
        }
        Ok(result)
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    const INNER: &str = "open, hinge 180 (galaxy-z-fold7 750x832 dp @2.625, 1968x2184 px, fold x=984)";
    const COVER: &str = "closed, hinge 0 (galaxy-z-fold7 411x960 dp @2.625, 1078x2520 px, cover display)";

    #[test]
    fn only_the_selected_profiles_lit_panel_and_measured_angle_are_accepted() {
        let inside = Reading::parse(INNER).unwrap();
        let outside = Reading::parse(COVER).unwrap();
        assert_eq!(inside.posture, DevicePosture::Unfolded);
        assert_eq!(outside.posture, DevicePosture::Folded);
        assert_eq!(Reading::parse(&INNER.replace("open, hinge 180", "half, hinge 57.5")).unwrap().angle, 57.5);
        for reply in [
            INNER.replace(PROFILE, "phone"),
            INNER.replace("fold x=984", "cover display"),
            COVER.replace("hinge 0", "hinge 30"),
            COVER.replace("hinge 0", "hinge NaN"),
            INNER.replace("hinge 180", "hinge 181"),
            INNER.replace("open", "closed"),
        ] {
            assert!(Reading::parse(&reply).is_err());
        }
        assert!(!POSES.contains(&DevicePose::Tent));
    }

    #[test]
    fn geometry_has_to_match_the_panel_and_the_engine_rotation() {
        let raw = crate::surface::display(r#"{"rev":9,"display":{"width":1968,"height":2184,"density":2.625}}"#)
            .unwrap()
            .1
            .geometry;
        let reading = Reading::parse(INNER).unwrap();
        let geometry = reading.geometry(raw, 2).unwrap();
        assert_eq!(geometry.posture(), Some(DevicePosture::Unfolded));
        assert_eq!(geometry.display.unwrap().content_rotation, 2);
        assert_eq!(geometry.device_physical_orientation, Some(Orientation::PortraitUpsideDown));
        assert!(reading.geometry(raw, 1).is_err());
        assert!(reading.geometry(raw, 4).is_err());
        assert!(Reading::parse(COVER).unwrap().geometry(raw, 0).is_err());
        assert_eq!(rotation_receipt("ok (landscape, rotation 270)").unwrap(), 3);
        assert!(rotation_receipt("(landscape, rotation 45)").is_err());
    }
}
