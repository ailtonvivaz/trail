use std::collections::VecDeque;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::{
    SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult, SimulatorCommandTermination,
    SimulatorRunningCommand,
};
use trail_runtime::{DevicePhysicalOrientation, ScreenGeometry, ScreenPixelSize, ScreenRect};

use crate::error::FrameResult;
use crate::{
    IosDeviceFrameNineSliceComposition, IosDeviceFrameRaster, IosDeviceFrameRendering, IosDeviceFrameRotation,
};

pub(super) fn size(width: i64, height: i64) -> ScreenPixelSize {
    ScreenPixelSize::new(width, height).expect("a size")
}

pub(super) fn rect(x: f64, y: f64, width: f64, height: f64) -> ScreenRect {
    ScreenRect::new(x, y, width, height).expect("a rect")
}

pub(super) fn geometry(width: f64, height: f64, scale: f64, orientation: DevicePhysicalOrientation) -> ScreenGeometry {
    ScreenGeometry::new(
        rect(0.0, 0.0, width, height),
        Some(size((width * scale).round() as i64, (height * scale).round() as i64)),
        scale,
        Some(orientation),
        None,
        None,
    )
    .expect("a geometry")
}

pub(super) fn write_manifest(root: &Path, chrome: &str, manifest: &str) {
    let resources = root.join(format!("{chrome}.devicechrome/Contents/Resources"));
    std::fs::create_dir_all(&resources).expect("resources");
    std::fs::write(resources.join("chrome.json"), manifest).expect("a manifest");
}

#[derive(Default)]
pub(super) struct FakeExecutor {
    responses: Mutex<VecDeque<String>>,
    commands: Mutex<Vec<SimulatorCommand>>,
}

impl FakeExecutor {
    pub(super) fn new(responses: impl IntoIterator<Item = String>) -> Arc<Self> {
        Arc::new(Self { responses: Mutex::new(responses.into_iter().collect()), commands: Mutex::default() })
    }

    pub(super) fn command_count(&self) -> usize {
        self.commands.lock().expect("commands").len()
    }

    pub(super) fn push(&self, responses: impl IntoIterator<Item = String>) {
        self.responses.lock().expect("responses").extend(responses);
    }
}

#[async_trait]
impl SimulatorCommandExecuting for FakeExecutor {
    async fn run(&self, command: SimulatorCommand, _timeout: Duration) -> TrailResult<SimulatorCommandResult> {
        self.commands.lock().expect("commands").push(command);
        let response = self.responses.lock().expect("responses").pop_front();
        let standard_output =
            response.ok_or_else(|| TrailError::new(TrailErrorCode::Internal, "Unexpected DeviceKit command."))?;
        Ok(SimulatorCommandResult {
            termination: SimulatorCommandTermination::Exited(0),
            standard_output,
            standard_error: String::new(),
        })
    }

    fn start(&self, _command: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        unreachable!("device frame resolution uses only finite commands")
    }
}

#[derive(Default)]
pub(super) struct Recorded {
    pub rendered_names: Vec<String>,
    pub compositions: Vec<IosDeviceFrameNineSliceComposition>,
    pub rotations: Vec<IosDeviceFrameRotation>,
}

pub(super) struct RecordingRenderer {
    composite_size: ScreenPixelSize,
    recorded: Mutex<Recorded>,
}

impl RecordingRenderer {
    pub(super) fn new(composite_size: ScreenPixelSize) -> Arc<Self> {
        Arc::new(Self { composite_size, recorded: Mutex::default() })
    }

    pub(super) fn recorded(&self) -> MutexGuard<'_, Recorded> {
        self.recorded.lock().expect("recorded")
    }
}

pub(super) fn stem(path: &Path) -> String {
    path.file_stem().expect("a name").to_string_lossy().into_owned()
}

pub(super) fn turned(raster: &IosDeviceFrameRaster, rotation: IosDeviceFrameRotation) -> IosDeviceFrameRaster {
    let pixel_size = if rotation.swaps_dimensions() {
        size(raster.pixel_size.height, raster.pixel_size.width)
    } else {
        raster.pixel_size
    };
    let mut png = raster.png.clone();
    png.extend_from_slice(format!("-{}", rotation.as_str()).as_bytes());
    IosDeviceFrameRaster { png, pixel_size }
}

impl IosDeviceFrameRendering for RecordingRenderer {
    fn render_pdf(&self, path: &Path, _scale: f64) -> FrameResult<IosDeviceFrameRaster> {
        let name = stem(path);
        self.recorded().rendered_names.push(name.clone());
        let pixel_size = match name.as_str() {
            "PhoneComposite" => self.composite_size,
            "Top" | "Bottom" => size(1, 20),
            "Left" | "Right" => size(20, 1),
            "TL" | "TR" | "BR" | "BL" => size(20, 20),
            _ => size(8, 8),
        };
        Ok(IosDeviceFrameRaster { png: format!("png-{name}").into_bytes(), pixel_size })
    }

    fn compose_nine_slice(
        &self,
        composition: &IosDeviceFrameNineSliceComposition,
    ) -> FrameResult<IosDeviceFrameRaster> {
        self.recorded().compositions.push(composition.clone());
        let frame = composition.frame_size;
        Ok(IosDeviceFrameRaster {
            png: format!("nine-{}x{}", frame.width, frame.height).into_bytes(),
            pixel_size: frame,
        })
    }

    fn rotate(
        &self,
        raster: &IosDeviceFrameRaster,
        rotation: IosDeviceFrameRotation,
    ) -> FrameResult<IosDeviceFrameRaster> {
        self.recorded().rotations.push(rotation);
        Ok(turned(raster, rotation))
    }
}
