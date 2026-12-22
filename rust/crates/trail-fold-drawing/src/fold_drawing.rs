use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

use async_trait::async_trait;
use image::RgbaImage;
use trail_base::{TrailError, TrailErrorCode};
use trail_daemon_services::{CaptureImageScene, CaptureMediaError, CaptureStyle, CaptureVideoSource, DaemonVideoCodec};
use trail_logging::{Area, LogValue, Logger};
use trail_media_video::FoldPictureDrawing;

use crate::native::{Answer, Library, Progress};
use crate::request::{Image, Request, Video, codec_name, model_name};

static LOG: Logger = Logger::new(Area::Media, "render");

const LIBRARY: &str = "libTrailFoldDrawing.dylib";
/// Names the library file; for a daemon run from its build folder.
const LIBRARY_KEY: &str = "TRAIL_FOLD_DRAWING_LIBRARY";

/// Draws foldables on their 3D model. The library loads on the first drawing, so a daemon nobody
/// asks for one never carries RealityKit.
pub struct FoldDrawing {
    candidates: Vec<PathBuf>,
    data_directory: PathBuf,
    library: OnceLock<Option<Library>>,
}

impl FoldDrawing {
    /// Looks for the library where the app bundle and the command-line layout keep it.
    pub fn beside(executable: Option<&Path>, data_directory: &Path) -> Self {
        let named = std::env::var_os(LIBRARY_KEY).filter(|path| !path.is_empty()).map(PathBuf::from);
        let folder = executable
            .map(|executable| executable.canonicalize().unwrap_or_else(|_| executable.to_path_buf()))
            .and_then(|executable| executable.parent().map(Path::to_path_buf));
        let beside = folder.into_iter().flat_map(|folder| {
            [folder.join("../Frameworks").join(LIBRARY), folder.join("../lib").join(LIBRARY), folder.join(LIBRARY)]
        });
        Self {
            candidates: named.into_iter().chain(beside).collect(),
            data_directory: data_directory.to_path_buf(),
            library: OnceLock::new(),
        }
    }

    fn library(&self) -> Option<Library> {
        *self.library.get_or_init(|| {
            let Some(path) = self.candidates.iter().find(|path| path.is_file()) else {
                LOG.debug("The 3D drawing library is not installed", &[]);
                return None;
            };
            Library::open(path, &self.data_directory)
                .inspect_err(|reason| {
                    LOG.debug(
                        "The 3D drawing library did not load",
                        &[("path", LogValue::private(path.display())), ("reason", LogValue::private(reason))],
                    );
                })
                .ok()
        })
    }

    async fn ask(&self, request: &Request<'_>, picture: Option<Vec<u8>>, progress: Option<Progress>) -> Answer {
        // Loading maps RealityKit in, which takes a while the first time.
        let Some(library) = tokio::task::block_in_place(|| self.library()) else { return Answer::NoModel };
        match serde_json::to_vec(request) {
            Ok(request) => library.run(request, picture, progress).await,
            Err(error) => Answer::Failed(error.to_string()),
        }
    }

    async fn picture(&self, request: &Request<'_>, picture: Option<Vec<u8>>) -> Option<RgbaImage> {
        let answer = self.ask(request, picture, None).await;
        let Answer::Done(png) = answer else {
            LOG.debug("Fold picture not drawn", &[("answer", LogValue::private(format!("{answer:?}")))]);
            return None;
        };
        image::load_from_memory_with_format(&png, image::ImageFormat::Png)
            .inspect_err(|error| LOG.debug("Fold picture not read", &[("error", LogValue::error(error))]))
            .ok()
            .map(image::DynamicImage::into_rgba8)
    }
}

#[async_trait]
impl FoldPictureDrawing for FoldDrawing {
    fn has_model(&self, hardware_model: Option<&str>) -> bool {
        model_name(hardware_model).is_some()
    }

    async fn can_draw(&self, hardware_model: Option<&str>) -> bool {
        let Some(model) = model_name(hardware_model) else { return false };
        matches!(self.ask(&Request::CanDraw { model }, None, None).await, Answer::Done(_))
    }

    async fn framed_image(&self, scene: CaptureImageScene, style: CaptureStyle) -> Option<RgbaImage> {
        let model = model_name(scene.fold_hardware_model.as_deref())?;
        let screen = scene.screen_png.clone();
        self.picture(&Request::Image { image: Image::new(&scene, model, style) }, Some(screen)).await
    }

    async fn video_preview(&self, video: CaptureVideoSource) -> Option<RgbaImage> {
        let model = model_name(video.fold_hardware_model.as_deref())?;
        self.picture(&Request::Preview { video: Video::new(&video, model) }, None).await
    }

    async fn export_video(
        &self,
        video: CaptureVideoSource,
        style: CaptureStyle,
        codec: DaemonVideoCodec,
        file: &Path,
        progress: Arc<dyn Fn(f64) + Send + Sync>,
    ) -> Result<(), CaptureMediaError> {
        let model = model_name(video.fold_hardware_model.as_deref()).ok_or(CaptureMediaError::NoFoldModel)?;
        let request = Request::Export {
            video: Video::new(&video, model),
            style: style.into(),
            codec: codec_name(codec),
            file: file.to_string_lossy().into_owned(),
        };
        let failure = |code, message: &str| Err(CaptureMediaError::Other(TrailError::new(code, message)));
        match self.ask(&request, None, Some(progress)).await {
            Answer::Done(_) => Ok(()),
            Answer::NoModel => Err(CaptureMediaError::NoFoldModel),
            Answer::Nothing => Err(CaptureMediaError::NotDrawn),
            Answer::Cancelled => failure(TrailErrorCode::Cancelled, "The export was cancelled."),
            Answer::Failed(reason) => {
                LOG.debug("Fold video not written", &[("error", LogValue::private(&reason))]);
                failure(TrailErrorCode::Internal, &reason)
            }
        }
    }
}
