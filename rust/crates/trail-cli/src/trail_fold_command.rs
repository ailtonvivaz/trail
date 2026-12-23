use async_trait::async_trait;
use trail_api as api;
use trail_args::{Arg, arg_enum, arguments};
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{DeviceFoldState, DeviceFoldTarget};

use crate::environment::CommandEnvironment;
use crate::*;

arg_enum! {
    pub enum DevicePosture {
        Folded = "folded",
        Unfolded = "unfolded",
    }
}

arg_enum! {
    pub enum DevicePose {
        Closed = "closed",
        Tent = "tent",
        Laptop = "laptop",
        Book = "book",
        Open = "open",
    }
}

arg_enum! {
    pub enum HoldOrientation {
        Portrait = "portrait",
        PortraitUpsideDown = "portraitUpsideDown",
        LandscapeLeft = "landscapeLeft",
        LandscapeRight = "landscapeRight",
    }
}

pub struct FoldCommand;

impl FoldCommand {
    pub fn command() -> Command {
        Command::new("fold")
            .about("Read or move the hinge of a foldable device (iPhone Duo, Pixel Fold).")
            .discussion("Headless: the hinge is driven from the host through the device's own controls, never through Device Hub or Simulator UI. A posture change lights another panel, so it is a geometry change: snapshots and element references taken before it are stale.")
            .subcommand(FoldStatusCommand::command())
            .subcommand(FoldSetCommand::command())
            .default_subcommand("status")
    }
}

arguments! {
    pub struct FoldStatusCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl FoldStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .about("Show the posture of the lit panel, the hinge angle, the pose and the poses the device can hold.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct FoldSetCommand {
        posture: Option<DevicePosture> = Arg::argument().help("Target posture: folded or unfolded."),
        pose: Option<DevicePose> = Arg::option().help("Named pose instead of a posture: closed, tent, laptop, book or open."),
        angle: Option<f64> = Arg::option().help("Hinge angle in degrees, 0...180, instead of a posture."),
        orientation: Option<HoldOrientation> = Arg::option().help("Hold the device this way: portrait, portraitUpsideDown, landscapeLeft or landscapeRight."),
        sweep_ms: Option<i64> = Arg::option().help("Sweep duration in milliseconds, 0...5000. (default: 1500)"),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl FoldSetCommand {
    pub fn command() -> Command {
        Command::new("set")
            .about("Fold to a posture, a named pose or a hinge angle, optionally held in an orientation.")
            .discussion("Exactly one target: a posture (folded 0°, unfolded 180°), --pose or --angle. A pose is the shape of the fold, apart from how the device is held: closed (0°, cover), tent (50°, cover), laptop (110°, inner), book (130°, inner) and open (180°, inner). tent and laptop are put down on their side and turn the device landscapeLeft; every other target leaves the device held as it is. --orientation holds it that way instead (open held landscapeLeft shows the iPhone Duo's inner panel tall). A posture or pose waits until the device lights its panel and fails with a timeout otherwise; a tent from an open fold closes first, because the device keeps the inner panel lit coming down. An angle only moves the hinge; the device decides which panel it lights (with hysteresis).")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RotateCommand {
        orientation: HoldOrientation = Arg::argument().help("Orientation: portrait, portraitUpsideDown, landscapeLeft (top turned left) or landscapeRight."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RotateCommand {
    pub fn command() -> Command {
        Command::new("rotate")
            .about("Hold the device in a physical orientation (any device: Simulator, Emulator or physical iPhone/Android, foldable or not).")
            .discussion("Headless, as Device Hub's orientation picker: the guest redraws for the turn, and an app that keeps one orientation stays as it is. On a physical iPhone the device turns as if held so (the UI follows unless the user's rotation lock is on). The screen geometry reports the turn a moment later, so snapshots and element references taken before it are stale.")
            .parses::<Self>()
    }
}

impl HoldOrientation {
    pub(crate) fn physical(self) -> api::DevicePhysicalOrientation {
        match self {
            Self::Portrait => api::DevicePhysicalOrientation::Portrait,
            Self::PortraitUpsideDown => api::DevicePhysicalOrientation::PortraitUpsideDown,
            Self::LandscapeLeft => api::DevicePhysicalOrientation::LandscapeLeft,
            Self::LandscapeRight => api::DevicePhysicalOrientation::LandscapeRight,
        }
    }
}

impl DevicePosture {
    fn model(self) -> trail_client_models::DevicePosture {
        match self {
            Self::Folded => trail_client_models::DevicePosture::Folded,
            Self::Unfolded => trail_client_models::DevicePosture::Unfolded,
        }
    }
}

impl DevicePose {
    fn model(self) -> trail_client_models::DevicePose {
        match self {
            Self::Closed => trail_client_models::DevicePose::Closed,
            Self::Tent => trail_client_models::DevicePose::Tent,
            Self::Laptop => trail_client_models::DevicePose::Laptop,
            Self::Book => trail_client_models::DevicePose::Book,
            Self::Open => trail_client_models::DevicePose::Open,
        }
    }
}

pub(crate) fn fold_state_text(state: &DeviceFoldState) -> String {
    let hinge =
        state.hinge_angle_degrees.map_or_else(|| "Hinge: no reading".to_owned(), |angle| format!("Hinge: {angle:.1}°"));
    let poses: Vec<&str> = state.supported_poses.iter().map(|pose| pose.as_str()).collect();
    [
        format!("Posture: {}", state.posture.as_str()),
        hinge,
        format!("Orientation: {}", state.orientation.as_ref().map(raw).unwrap_or_else(|| "unknown".to_owned())),
        format!("Pose: {}", state.pose.map_or("none", |pose| pose.as_str())),
        format!("Poses: {}", poses.join(", ")),
        format!("Display: {} ({} panels)", state.display_identifier, state.panel_count),
    ]
    .join("\n")
}

/// Exactly one of a posture, a pose or an angle, as the API takes it.
fn fold_target(
    posture: Option<DevicePosture>,
    pose: Option<DevicePose>,
    angle: Option<f64>,
) -> TrailClientResult<DeviceFoldTarget> {
    match (posture, pose, angle) {
        (Some(posture), None, None) => Ok(DeviceFoldTarget::Posture(posture.model())),
        (None, Some(pose), None) => Ok(DeviceFoldTarget::Pose(pose.model())),
        (None, None, Some(angle)) => Ok(DeviceFoldTarget::Angle(angle)),
        _ => Err(TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            "Pass exactly one of a posture (folded|unfolded), --pose or --angle.",
        )),
    }
}

#[async_trait]
impl TrailRun for FoldStatusCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.device_fold(&selected).await?;
            let human = format!("Fold for {}\n{}", result.device_id, fold_state_text(&result.state));
            output.success("fold.status", &result, self.json, &human)
        }
        .await;
        output.finish("fold.status", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for FoldSetCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let target = fold_target(self.posture, self.pose, self.angle)?;
            let selected = select_device(self.device.as_deref(), environment)?;
            let pose = self.pose.map(|pose| pose.model().as_str());
            let stage =
                pose.map_or_else(|| "Moving the hinge…".to_owned(), |pose| format!("Moving to the {pose} pose…"));
            let orientation = self.orientation.map(HoldOrientation::physical);
            let result = with_progress(
                environment,
                self.json,
                &stage,
                environment.change_device_fold(&selected, target, orientation, self.sweep_ms),
            )
            .await?;
            let headline = pose.map_or_else(
                || format!("Fold changed for {}", result.device_id),
                |pose| format!("Pose {pose} for {}", result.device_id),
            );
            let human = format!(
                "{headline} in {} ms\nBefore:\n{}\nAfter:\n{}",
                result.duration_milliseconds,
                fold_state_text(&result.before),
                fold_state_text(&result.after)
            );
            output.success("fold.set", &result, self.json, &human)
        }
        .await;
        output.finish("fold.set", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for RotateCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.change_device_orientation(&selected, self.orientation.physical()).await?;
            let human = format!(
                "Held {} {} in {} ms",
                result.device_id,
                raw(&result.orientation),
                result.duration_milliseconds
            );
            output.success("device.rotate", &result, self.json, &human)
        }
        .await;
        output.finish("device.rotate", self.json, outcome)
    }
}
