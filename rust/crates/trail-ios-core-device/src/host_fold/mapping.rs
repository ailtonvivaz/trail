//! From the controller's readings to what a client reads.

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceFoldState, DevicePose};
use trail_runtime::{DevicePhysicalOrientation, DevicePosture, ScreenGeometry};

use super::{IosHostFoldController, State};
use crate::display_report::IosCoreDeviceDisplayRotation;
use crate::fold_screen_geometry::IosFoldScreenGeometry;
use crate::lit_panel_settle::{IosFoldPanel, IosLitPanelBasis, IosLitPanelPending, IosLitPanelState};
use crate::virtual_machine_control::IosVirtualMachineOrientation;

pub(super) fn describe(state: IosLitPanelState) -> String {
    match state {
        IosLitPanelState::Settled(panel, basis) => {
            let basis = match basis {
                IosLitPanelBasis::Reported => "reported",
                IosLitPanelBasis::Hinge => "hinge",
                IosLitPanelBasis::Drawn => "drawn",
            };
            format!("settled-{}-{basis}", panel.as_str())
        }
        IosLitPanelState::Transitioning(pending) => {
            let pending = match pending {
                IosLitPanelPending::FoldMoving => "foldMoving",
                IosLitPanelPending::DisplayOscillating => "displayOscillating",
                IosLitPanelPending::NoEvidence => "noEvidence",
            };
            format!("transitioning-{pending}")
        }
    }
}

fn posture(panel: IosFoldPanel) -> DevicePosture {
    match panel {
        IosFoldPanel::Cover => DevicePosture::Folded,
        IosFoldPanel::Inner => DevicePosture::Unfolded,
    }
}

impl IosHostFoldController {
    pub(super) fn panel(posture: DevicePosture) -> IosFoldPanel {
        match posture {
            DevicePosture::Folded => IosFoldPanel::Cover,
            DevicePosture::Unfolded => IosFoldPanel::Inner,
        }
    }

    pub(super) fn fold_state(&self, state: &mut State, panel: IosFoldPanel) -> TrailResult<DeviceFoldState> {
        let panel_count = self.panel_count(state)?;
        let orientation = self.physical_orientation(state, panel);
        DeviceFoldState::new(
            posture(panel),
            state.latest_angle,
            self.layout.screen_id(panel),
            panel_count,
            orientation,
            // The iPhone Duo lights its cover half open, so it holds every pose (the tent too).
            DevicePose::ALL,
        )
    }

    pub(super) fn panel_geometry(&self, state: &mut State, panel: IosFoldPanel) -> TrailResult<ScreenGeometry> {
        let screen_id = self.layout.screen_id(panel);
        let Some(spec) = self.hardware.screen_map().and_then(|map| map.integrated_panels.get(&screen_id)) else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Simulator device type does not declare the lit panel's shape.",
            )
            .detail("screenId", screen_id.to_string()));
        };
        let Some(rotation) =
            state.latest_report.as_ref().and_then(|report| report.display(screen_id)).map(|display| display.rotation)
        else {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The iOS Simulator has not reported the lit panel yet.",
            )
            .retryable(true)
            .detail("screenId", screen_id.to_string()));
        };
        let panel_count = self.panel_count(state)?;
        let orientation = self.physical_orientation(state, panel);
        IosFoldScreenGeometry::geometry(spec, posture(panel), panel_count, rotation, orientation)
    }

    fn panel_count(&self, state: &State) -> TrailResult<i64> {
        let panels = self.hardware.screen_map().map(|map| map.integrated_panels.len()).unwrap_or_else(|| {
            state.latest_report.as_ref().map_or(0, |report| {
                report.integrated().filter(|display| self.layout.panel(display.screen_id).is_some()).count()
            })
        });
        if panels <= 1 {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The iOS Simulator reports fewer than two integrated panels.",
            )
            .detail("capability", "fold"));
        }
        Ok(panels as i64)
    }

    pub(super) fn physical_orientation(
        &self,
        state: &mut State,
        panel: IosFoldPanel,
    ) -> Option<DevicePhysicalOrientation> {
        if let Some((orientation, deadline)) = state.pending_orientation {
            if self.now() < deadline {
                return Some(orientation);
            }
            state.pending_orientation = None;
        }
        state.reported_orientation.or(state.orientation).or_else(|| {
            state
                .latest_report
                .as_ref()?
                .display(self.layout.screen_id(panel))
                .map(|display| Self::device_orientation(display.rotation, panel))
        })
    }

    /// The device orientation a panel's reported interface rotation stands for. The two panels face
    /// opposite ways and the inner one is mounted a quarter turn from the device's portrait, so
    /// they read differently. Measured on iPhone Duo (Xcode 27.2):
    /// - inner: device portrait (open wide) reports `rot90`, landscape-left (open tall, laptop)
    ///   reports `rot0`;
    /// - cover: device portrait reports `rot0`, landscape-left (tent, app in front) `rot90`.
    ///
    /// The remaining quarter turns follow by order. The rotation follows the interface, so an app
    /// that does not rotate (or the home screen) reads as its own interface orientation.
    pub fn device_orientation(
        rotation: IosCoreDeviceDisplayRotation,
        panel: IosFoldPanel,
    ) -> DevicePhysicalOrientation {
        use IosCoreDeviceDisplayRotation::{Rot0, Rot90, Rot180, Rot270};
        use IosFoldPanel::{Cover, Inner};
        match (rotation, panel) {
            (Rot0, Cover) | (Rot90, Inner) => DevicePhysicalOrientation::Portrait,
            (Rot90, Cover) | (Rot0, Inner) => DevicePhysicalOrientation::LandscapeLeft,
            (Rot180, Cover) | (Rot270, Inner) => DevicePhysicalOrientation::PortraitUpsideDown,
            (Rot270, Cover) | (Rot180, Inner) => DevicePhysicalOrientation::LandscapeRight,
        }
    }

    pub fn control_for(orientation: DevicePhysicalOrientation) -> TrailResult<IosVirtualMachineOrientation> {
        match orientation {
            DevicePhysicalOrientation::Portrait => Ok(IosVirtualMachineOrientation::Portrait),
            DevicePhysicalOrientation::PortraitUpsideDown => Ok(IosVirtualMachineOrientation::PortraitUpsideDown),
            DevicePhysicalOrientation::LandscapeLeft => Ok(IosVirtualMachineOrientation::LandscapeLeft),
            DevicePhysicalOrientation::LandscapeRight => Ok(IosVirtualMachineOrientation::LandscapeRight),
            DevicePhysicalOrientation::FaceUp
            | DevicePhysicalOrientation::FaceDown
            | DevicePhysicalOrientation::Unknown => Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The simulator orientation control cannot set this orientation.",
            )
            .detail("orientation", orientation.as_str())),
        }
    }
}
