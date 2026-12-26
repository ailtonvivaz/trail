use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_android_runner::AndroidRunnerArtifactDigest;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{DeviceId, DeviceNamespace};
use trail_runtime::{
    DeviceFrameCornerRadii, DeviceFrameLayerRole, DeviceFrameMaskPolarity, DeviceFrameOutputConnection, DevicePosture,
    ScreenDisplay, ScreenGeometry, ScreenOrientation, ScreenPixelSize, ScreenRect,
};

use super::*;
use crate::device_art::{
    AndroidDeviceArtError, AndroidDeviceArtFetching, AndroidDeviceArtManifest, AndroidDeviceArtManifestFile,
    AndroidDeviceArtStore,
};
use crate::test_support::{FakeRunnerConnection, LockedADBExecutor, StaticArtFetcher, session_cleanup};
use crate::{AndroidEmulatorSessionConnection, AndroidEmulatorSessionConnectionParts};

/// Files keyed by their standardized path; counts every read.
/// A debug event the resolver logged, with its context.
type LoggedEvent = (&'static str, BTreeMap<&'static str, String>);

struct FrameFixtureFileSystem {
    files: HashMap<PathBuf, Vec<u8>>,
    read_count: AtomicUsize,
}

impl FrameFixtureFileSystem {
    fn new(files: HashMap<PathBuf, Vec<u8>>) -> Arc<Self> {
        let files = files.into_iter().map(|(path, data)| (standardized(&path), data)).collect();
        Arc::new(Self { files, read_count: AtomicUsize::new(0) })
    }

    fn read_count(&self) -> usize {
        self.read_count.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl AndroidDeviceFrameFileSystem for FrameFixtureFileSystem {
    async fn read_file(&self, path: &Path, maximum_bytes: usize) -> io::Result<Vec<u8>> {
        self.read_count.fetch_add(1, Ordering::SeqCst);
        let Some(data) = self.files.get(&standardized(path)) else {
            return Err(io::Error::new(io::ErrorKind::NotFound, "missing file"));
        };
        if data.len() > maximum_bytes {
            return Err(io::Error::other("file too large"));
        }
        Ok(data.clone())
    }
}

/// Answers no request: the download it stands for hangs until dropped.
struct NeverAnsweringArtFetcher;

#[async_trait]
impl AndroidDeviceArtFetching for NeverAnsweringArtFetcher {
    async fn fetch(&self, _url: &str) -> Result<Vec<u8>, AndroidDeviceArtError> {
        std::future::pending().await
    }
}

fn resolver(avd_directory: &str, file_system: Arc<dyn AndroidDeviceFrameFileSystem>) -> AndroidAVDDeviceFrameResolver {
    AndroidAVDDeviceFrameResolver::new(AndroidAVDDeviceFrameResolverOptions {
        avd_directory: Some(PathBuf::from(avd_directory)),
        file_system: Some(file_system),
        ..Default::default()
    })
}

fn resolver_with_sdk(
    avd_directory: &str,
    file_system: Arc<dyn AndroidDeviceFrameFileSystem>,
) -> AndroidAVDDeviceFrameResolver {
    AndroidAVDDeviceFrameResolver::new(AndroidAVDDeviceFrameResolverOptions {
        avd_directory: Some(PathBuf::from(avd_directory)),
        sdk_roots: Some(vec![PathBuf::from("/virtual/sdk")]),
        file_system: Some(file_system),
        ..Default::default()
    })
}

fn screen_geometry(scale: f64) -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 1_080.0 / scale, 2_340.0 / scale).unwrap(),
        Some(ScreenPixelSize::new(1_080, 2_340).unwrap()),
        scale,
        None,
        None,
        None,
    )
    .unwrap()
}

fn full_frame_rect() -> ScreenRect {
    ScreenRect::new(0.0, 0.0, 1_527.0, 3_289.0).unwrap()
}

fn landscape_screen_geometry() -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 2_340.0, 1_080.0).unwrap(),
        Some(ScreenPixelSize::new(2_340, 1_080).unwrap()),
        1.0,
        None,
        None,
        None,
    )
    .unwrap()
}

fn landscape_frame_rect() -> ScreenRect {
    ScreenRect::new(0.0, 0.0, 3_289.0, 1_527.0).unwrap()
}

fn fold_geometry(width: i64, height: i64, posture: Option<DevicePosture>) -> ScreenGeometry {
    let pixels = ScreenPixelSize::new(width, height).unwrap();
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, width as f64, height as f64).unwrap(),
        Some(pixels),
        1.0,
        None,
        Some(ScreenDisplay::new(0, if posture.is_none() { 1 } else { 2 }, posture, pixels, 0).unwrap()),
        None,
    )
    .unwrap()
}

fn pixel_size(width: i64, height: i64) -> ScreenPixelSize {
    ScreenPixelSize::new(width, height).unwrap()
}

fn rect(x: f64, y: f64, width: f64, height: f64) -> ScreenRect {
    ScreenRect::new(x, y, width, height).unwrap()
}

fn webp(width: i64, height: i64) -> Vec<u8> {
    let three_bytes = |value: i64| [(value & 0xFF) as u8, ((value >> 8) & 0xFF) as u8, ((value >> 16) & 0xFF) as u8];
    let mut data = b"RIFF".to_vec();
    data.extend_from_slice(&22_u32.to_le_bytes());
    data.extend_from_slice(b"WEBP");
    data.extend_from_slice(b"VP8X");
    data.extend_from_slice(&10_u32.to_le_bytes());
    data.extend_from_slice(&[0, 0, 0, 0]);
    data.extend_from_slice(&three_bytes(width - 1));
    data.extend_from_slice(&three_bytes(height - 1));
    data
}

/// A `Pixel_6_Pro` AVD declaring the SDK's `pixel_6_pro` skin.
struct FrameFixture {
    avd_name: &'static str,
    avd_directory: &'static str,
    skin_directory: PathBuf,
    files: HashMap<PathBuf, Vec<u8>>,
}

impl FrameFixture {
    fn config_path(&self) -> PathBuf {
        Path::new(self.avd_directory).join(format!("{}.avd", self.avd_name)).join("config.ini")
    }

    fn layout_path(&self) -> PathBuf {
        self.skin_directory.join("layout")
    }

    fn make(mask_size: (i64, i64)) -> Self {
        Self::make_with(mask_size, 0, false)
    }

    fn make_with(mask_size: (i64, i64), corner_radius: i64, include_landscape: bool) -> Self {
        let skin_directory = PathBuf::from("/virtual/sdk/skins/pixel_6_pro");
        let config = "AvdId=Pixel_6_Pro\nskin.path=/virtual/sdk/skins/pixel_6_pro";
        let radius = if corner_radius > 0 { format!("corner_radius {corner_radius}") } else { String::new() };
        let landscape_part = if include_landscape {
            "  landscape {\n    background {\n      image land-back.webp\n    }\n    foreground {\n      mask land-mask.webp\n      cutout hole\n    }\n  }"
        } else {
            ""
        };
        let landscape_layout = if include_landscape {
            "  landscape {\n    width 3289\n    height 1527\n    part1 {\n      name landscape\n      x 0\n      y 0\n    }\n    part2 {\n      name device\n      x 72\n      y 1481\n      rotation 3\n    }\n  }"
        } else {
            ""
        };
        let layout = format!(
            "parts {{\n  device {{\n    display {{\n      width 1440\n      height 3120\n      x 0\n      y 0\n      {radius}\n    }}\n  }}\n  portrait {{\n    background {{\n      image back.webp\n    }}\n    foreground {{\n      mask mask.webp\n      cutout hole\n    }}\n  }}\n{landscape_part}\n}}\nlayouts {{\n  portrait {{\n    width 1527\n    height 3289\n    part1 {{\n      name portrait\n      x 0\n      y 0\n    }}\n    part2 {{\n      name device\n      x 41\n      y 72\n    }}\n  }}\n{landscape_layout}\n}}"
        );
        let mut fixture = Self {
            avd_name: "Pixel_6_Pro",
            avd_directory: "/virtual/avd",
            skin_directory: skin_directory.clone(),
            files: HashMap::new(),
        };
        fixture.files.insert(fixture.config_path(), config.as_bytes().to_vec());
        fixture.files.insert(fixture.layout_path(), layout.into_bytes());
        fixture.files.insert(skin_directory.join("back.webp"), webp(1_527, 3_289));
        fixture.files.insert(skin_directory.join("mask.webp"), webp(mask_size.0, mask_size.1));
        if include_landscape {
            fixture.files.insert(skin_directory.join("land-back.webp"), webp(3_289, 1_527));
            fixture.files.insert(skin_directory.join("land-mask.webp"), webp(3_120, 1_440));
        }
        fixture
    }
}

/// The official `pixel_9_pro_fold` skin: no root `layout`, one folder per posture.
struct FoldFixture {
    avd_name: &'static str,
    avd_directory: &'static str,
    skin_directory: PathBuf,
    files: HashMap<PathBuf, Vec<u8>>,
}

impl FoldFixture {
    fn make() -> Self {
        let skin_directory = PathBuf::from("/virtual/sdk/skins/pixel_9_pro_fold");
        let config = "AvdId=Trail_Fold\nskin.path=/virtual/sdk/skins/pixel_9_pro_fold";
        let closed_layout = "parts {\n  device {\n    display {\n      width 1080\n      height 2424\n      x 0\n      y 0\n      corner_radius 75\n    }\n  }\n  portrait {\n    background {\n      image back.webp\n    }\n    foreground {\n      mask mask.webp\n      cutout hole\n    }\n  }\n}\nlayouts {\n  portrait {\n    width 1236\n    height 2554\n    event EV_SW:0:1\n    part1 {\n      name portrait\n      x 0\n      y 0\n    }\n    part2 {\n      name device\n      x 94\n      y 70\n    }\n  }\n}";
        let default_layout = "parts {\n  device {\n    display {\n      width 2076\n      height 2152\n      x 0\n      y 0\n    }\n  }\n  portrait {\n    background {\n      image back.webp\n    }\n    foreground {\n      mask mask.webp\n    }\n  }\n}\nlayouts {\n  landscape {\n    width 2204\n    height 2274\n    event EV_SW:0:1\n    part1 {\n      name portrait\n      x 0\n      y 0\n    }\n    part2 {\n      name device\n      x 62\n      y 62\n    }\n  }\n}";
        let path = |name: &str| skin_directory.join(name);
        let files = HashMap::from([
            (PathBuf::from("/virtual/avd/Trail_Fold.avd/config.ini"), config.as_bytes().to_vec()),
            (path("closed/layout"), closed_layout.as_bytes().to_vec()),
            (path("closed/back.webp"), webp(1_236, 2_554)),
            (path("closed/mask.webp"), webp(1_080, 2_424)),
            (path("default/layout"), default_layout.as_bytes().to_vec()),
            (path("default/back.webp"), webp(2_204, 2_274)),
            (path("default/mask.webp"), webp(2_076, 2_152)),
        ]);
        Self { avd_name: "Trail_Fold", avd_directory: "/virtual/avd", skin_directory, files }
    }
}

/// Resolves portrait AVD skin geometry, real underlay and occlusion mask.
#[tokio::test]
async fn resolves_portrait_skin() {
    let fixture = FrameFixture::make_with((1_440, 3_120), 87, false);
    let resolver = resolver(fixture.avd_directory, FrameFixtureFileSystem::new(fixture.files.clone()));

    let frame = resolver.resolve_device_frame(fixture.avd_name, &screen_geometry(1.0)).await.expect("a frame");
    let expected_frame_size = pixel_size(1_527, 3_289);

    assert_eq!(frame.frame_size, expected_frame_size);
    assert_eq!(frame.display_rect, rect(41.0, 72.0, 1_440.0, 3_120.0));
    assert_eq!(frame.corner_radii, DeviceFrameCornerRadii::new(87.0, 87.0, 87.0, 87.0).unwrap());
    assert!(frame.source_revision.starts_with("android-avd-skin-"));
    assert!(!frame.source_revision.contains('/'));
    assert_eq!(frame.layers.len(), 2);

    let underlay = &frame.layers[0];
    assert_eq!(underlay.role, DeviceFrameLayerRole::ShellUnderlay);
    assert_eq!(underlay.mask_polarity, None);
    assert_eq!(underlay.pixel_size, expected_frame_size);
    assert_eq!(underlay.destination_rect, full_frame_rect());

    let mask = &frame.layers[1];
    assert_eq!(mask.role, DeviceFrameLayerRole::DisplayMask);
    // The skin's opaque pixels are a camera/corner OCCLUSION, never a visible-alpha mask.
    assert_eq!(mask.mask_polarity, Some(DeviceFrameMaskPolarity::OccludedAlpha));
    assert_eq!(mask.pixel_size, pixel_size(1_440, 3_120));
    assert_eq!(mask.destination_rect, frame.display_rect);
}

/// A relative skin.path resolves against the SDK, as the Emulator does.
#[tokio::test]
async fn resolves_relative_skin_path_against_sdk() {
    for skin_path in ["skins/pixel_6_pro", "pixel_6_pro"] {
        let fixture = FrameFixture::make((1_440, 3_120));
        let mut files = fixture.files.clone();
        files.insert(fixture.config_path(), format!("AvdId=Pixel_6_Pro\nskin.path={skin_path}\n").into_bytes());
        let resolver = resolver_with_sdk(fixture.avd_directory, FrameFixtureFileSystem::new(files));

        let frame = resolver.resolve_device_frame(fixture.avd_name, &screen_geometry(1.0)).await;
        assert!(frame.is_some(), "{skin_path}");
    }
}

/// Full-frame skin mask retains its full-frame destination.
#[tokio::test]
async fn keeps_full_frame_mask_coordinates() {
    let fixture = FrameFixture::make((1_527, 3_289));
    let resolver = resolver(fixture.avd_directory, FrameFixtureFileSystem::new(fixture.files.clone()));

    let frame = resolver.resolve_device_frame(fixture.avd_name, &screen_geometry(1.0)).await.expect("a frame");
    let mask = frame.layers.last().expect("a mask");

    assert_eq!(mask.role, DeviceFrameLayerRole::DisplayMask);
    assert_eq!(mask.mask_polarity, Some(DeviceFrameMaskPolarity::OccludedAlpha));
    assert_eq!(mask.destination_rect, full_frame_rect());
}

/// Selects the native landscape layout and artwork when the skin declares it.
#[tokio::test]
async fn selects_landscape_variant() {
    let fixture = FrameFixture::make_with((1_440, 3_120), 0, true);
    let resolver = resolver(fixture.avd_directory, FrameFixtureFileSystem::new(fixture.files.clone()));

    let portrait = resolver.resolve_device_frame(fixture.avd_name, &screen_geometry(1.0)).await.expect("portrait");
    let landscape_geometry = landscape_screen_geometry();
    let landscape = resolver.resolve_device_frame(fixture.avd_name, &landscape_geometry).await.expect("landscape");
    let expected_frame_size = pixel_size(3_289, 1_527);
    let expected_display = rect(72.0, 41.0, 3_120.0, 1_440.0);

    assert_eq!(landscape.screen_geometry, landscape_geometry);
    assert_eq!(landscape.frame_size, expected_frame_size);
    assert_eq!(landscape.display_rect, expected_display);
    assert_eq!(landscape.layers.len(), 2);
    assert_eq!(landscape.layers[0].role, DeviceFrameLayerRole::ShellUnderlay);
    assert_eq!(landscape.layers[0].pixel_size, expected_frame_size);
    assert_eq!(landscape.layers[0].destination_rect, landscape_frame_rect());
    assert_eq!(landscape.layers[1].role, DeviceFrameLayerRole::DisplayMask);
    assert_eq!(landscape.layers[1].mask_polarity, Some(DeviceFrameMaskPolarity::OccludedAlpha));
    assert_eq!(landscape.layers[1].destination_rect, expected_display);
    assert_ne!(landscape.source_revision, portrait.source_revision);
}

/// Landscape remains unavailable when the AVD has no native landscape variant.
#[tokio::test]
async fn missing_landscape_variant_is_unavailable() {
    let fixture = FrameFixture::make((1_440, 3_120));
    let resolver = resolver(fixture.avd_directory, FrameFixtureFileSystem::new(fixture.files.clone()));

    let frame = resolver.resolve_device_frame(fixture.avd_name, &landscape_screen_geometry()).await;

    assert!(frame.is_none());
}

/// Memoizes read-only skin assets while rebinding the current authenticated geometry.
#[tokio::test]
async fn memoizes_skin_and_rebinds_geometry() {
    let fixture = FrameFixture::make((1_440, 3_120));
    let file_system = FrameFixtureFileSystem::new(fixture.files.clone());
    let resolver = resolver(fixture.avd_directory, file_system.clone());
    let initial = screen_geometry(1.0);
    let current = screen_geometry(2.0);

    let first = resolver.resolve_device_frame(fixture.avd_name, &initial).await.expect("first");
    let second = resolver.resolve_device_frame(fixture.avd_name, &current).await.expect("second");

    assert_eq!(first.screen_geometry, initial);
    assert_eq!(second.screen_geometry, current);
    assert_eq!(first.source_revision, second.source_revision);
    // The AVD's <name>.ini (absent here), config.ini, layout, artwork, mask.
    assert_eq!(file_system.read_count(), 5);
}

/// Connection resolves frame with current Runner geometry without opening a stream.
#[tokio::test]
async fn connection_uses_authenticated_runner_geometry() {
    let fixture = FrameFixture::make((1_440, 3_120));
    let file_system = FrameFixtureFileSystem::new(fixture.files.clone());
    let resolver = Arc::new(resolver(fixture.avd_directory, file_system.clone()));
    let geometry = screen_geometry(1.0);
    let raw = Arc::new(FakeRunnerConnection::new(geometry));
    let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, fixture.avd_name).unwrap();
    let runner: trail_android::command::SharedCommandRunner = Arc::new(LockedADBExecutor::default());
    let mut parts = AndroidEmulatorSessionConnectionParts::new(
        Some(raw.clone()),
        session_cleanup(&device_id, runner.clone()),
        "adb",
        "emulator-5554",
        1_000_000_000,
        runner,
        Arc::new(FakeRuntimeClock::new(0)),
    );
    parts.device_frame_resolver = resolver;
    parts.avd_name = fixture.avd_name.to_owned();
    let connection = AndroidEmulatorSessionConnection::new(parts);

    let frame = connection.resolve_device_frame().await.unwrap().expect("a frame");

    assert_eq!(frame.screen_geometry, geometry);
    assert_eq!(raw.geometry_reads(), 1);
    // The AVD's <name>.ini (absent here), config.ini, layout, artwork, mask.
    assert_eq!(file_system.read_count(), 5);
}

/// Malformed layouts are an unavailable frame, never an invented shell.
#[tokio::test]
async fn malformed_layout_is_unavailable() {
    let fixture = FrameFixture::make((1_440, 3_120));
    let mut malformed = fixture.files.clone();
    malformed.insert(fixture.layout_path(), b"parts { device { display { width nope } } }".to_vec());
    let events: Arc<Mutex<Vec<LoggedEvent>>> = Arc::default();
    let resolver = AndroidAVDDeviceFrameResolver::new(AndroidAVDDeviceFrameResolverOptions {
        avd_directory: Some(PathBuf::from(fixture.avd_directory)),
        file_system: Some(FrameFixtureFileSystem::new(malformed)),
        debug_log: Some({
            let events = events.clone();
            Arc::new(move |event, context| events.lock().unwrap().push((event, context.clone())))
        }),
        ..Default::default()
    });

    let frame = resolver.resolve_device_frame(fixture.avd_name, &screen_geometry(1.0)).await;

    assert!(frame.is_none());
    assert!(events.lock().unwrap().iter().any(|(event, _)| *event == "android_device_frame_unavailable"));
}

/// A stopped AVD's configured panel yields its portrait shell without a Session.
#[tokio::test]
async fn natural_geometry_from_config() {
    let base = FrameFixture::make((1_440, 3_120));
    let mut files = base.files.clone();
    let config = String::from_utf8(files[&base.config_path()].clone()).unwrap();
    files.insert(
        base.config_path(),
        format!("{config}\nhw.lcd.width=1080\nhw.lcd.height=2340\nhw.lcd.density=480").into_bytes(),
    );
    let resolver = resolver(base.avd_directory, FrameFixtureFileSystem::new(files));

    let geometry = resolver.natural_screen_geometry(base.avd_name).await.expect("a geometry");
    assert_eq!(geometry.pixel_size, Some(pixel_size(1_080, 2_340)));
    assert_eq!(geometry.scale, 3.0);
    assert_eq!(geometry.orientation, ScreenOrientation::Portrait);
    assert_eq!(geometry.viewport_in_screen_points.width, 360.0);

    let frame = resolver.resolve_device_frame(base.avd_name, &geometry).await.expect("a frame");
    assert_eq!(frame.screen_geometry, geometry);
}

/// A stopped Pixel Tablet keeps its landscape shell: the layout places the art part it names.
#[tokio::test]
async fn stopped_tablet_landscape_shell() {
    let skin = Path::new("/virtual/sdk/skins/pixel_tablet");
    // Android Studio's `pixel_tablet` layout, verbatim: one `landscape` layout placing the art
    // part called `portrait`.
    let layout = "parts {\n  device {\n    display {\n      width 2560\n      height 1600\n      x 0\n      y 0\n    }\n  }\n  portrait {\n    background {\n      image back.webp\n    }\n    foreground {\n      mask mask.webp\n    }\n  }\n}\nlayouts {\n  landscape {\n    width 2798\n    height 1837\n    event EV_SW:0:1\n    part1 {\n      name portrait\n      x 0\n      y 0\n    }\n    part2 {\n      name device\n      x 119\n      y 117\n    }\n  }\n}";
    let config = "AvdId=Painter_Tablet\nskin.path=/virtual/sdk/skins/pixel_tablet\nhw.initialOrientation=portrait\nhw.lcd.width=2560\nhw.lcd.height=1600\nhw.lcd.density=320";
    let files = HashMap::from([
        (PathBuf::from("/virtual/avd/Painter_Tablet.avd/config.ini"), config.as_bytes().to_vec()),
        (skin.join("layout"), layout.as_bytes().to_vec()),
        (skin.join("back.webp"), webp(2_798, 1_837)),
        (skin.join("mask.webp"), webp(2_560, 1_600)),
    ]);
    let resolver = resolver("/virtual/avd", FrameFixtureFileSystem::new(files));

    let geometry = resolver.natural_screen_geometry("Painter_Tablet").await.expect("a geometry");
    assert_eq!(geometry.pixel_size, Some(pixel_size(2_560, 1_600)));
    assert_eq!(geometry.orientation, ScreenOrientation::Landscape);

    let frame = resolver.resolve_device_frame("Painter_Tablet", &geometry).await.expect("a frame");
    assert_eq!(frame.frame_size, pixel_size(2_798, 1_837));
    assert_eq!(frame.display_rect, rect(119.0, 117.0, 2_560.0, 1_600.0));
}

/// A layout that places more parts than its art keeps the art named after it.
#[tokio::test]
async fn layout_with_controls_part() {
    let skin = Path::new("/virtual/sdk/skins/old_phone");
    let layout = "parts {\n  device {\n    display {\n      width 1080\n      height 2400\n      x 0\n      y 0\n    }\n  }\n  portrait {\n    background {\n      image back.webp\n    }\n  }\n  controls {\n    background {\n      image controls.webp\n    }\n  }\n}\nlayouts {\n  portrait {\n    width 1200\n    height 2600\n    part1 {\n      name portrait\n      x 0\n      y 0\n    }\n    part2 {\n      name device\n      x 60\n      y 100\n    }\n    part3 {\n      name controls\n      x 0\n      y 2500\n    }\n  }\n}";
    let config = "AvdId=Old_Phone\nskin.path=/virtual/sdk/skins/old_phone\nhw.lcd.width=1080\nhw.lcd.height=2400\nhw.lcd.density=420";
    let files = HashMap::from([
        (PathBuf::from("/virtual/avd/Old_Phone.avd/config.ini"), config.as_bytes().to_vec()),
        (skin.join("layout"), layout.as_bytes().to_vec()),
        (skin.join("back.webp"), webp(1_200, 2_600)),
    ]);
    let resolver = resolver("/virtual/avd", FrameFixtureFileSystem::new(files));
    let geometry = resolver.natural_screen_geometry("Old_Phone").await.expect("a geometry");
    let frame = resolver.resolve_device_frame("Old_Phone", &geometry).await.expect("a frame");
    assert_eq!(frame.frame_size, pixel_size(1_200, 2_600));
}

/// A stopped foldable takes the posture its AVD boots in, so it keeps a frame.
#[tokio::test]
async fn stopped_foldable_boot_posture() {
    let base = FrameFixture::make((1_440, 3_120));
    let config = String::from_utf8(base.files[&base.config_path()].clone()).unwrap();
    let geometry = async |defaults: &str| {
        let mut files = base.files.clone();
        files.insert(
            base.config_path(),
            format!(
                "{config}\nhw.lcd.width=2208\nhw.lcd.height=1840\nhw.lcd.density=420\nhw.displayRegion.0.1.width=1080\nhw.displayRegion.0.1.height=2092\nhw.sensor.hinge=yes\nhw.sensor.hinge.defaults={defaults}\nhw.sensor.hinge_angles_posture_definitions=0-30, 30-150, 150-180"
            )
            .into_bytes(),
        );
        resolver(base.avd_directory, FrameFixtureFileSystem::new(files))
            .natural_screen_geometry(base.avd_name)
            .await
            .expect("a geometry")
    };
    // 180, as every Pixel fold's AVD declares: open, the inner panel as the Emulator lays it out.
    let open = geometry("180").await;
    assert_eq!(open.posture(), Some(DevicePosture::Unfolded));
    assert_eq!(open.pixel_size, Some(pixel_size(2_208, 1_840)));
    // Closed: the cover panel.
    let closed = geometry("0").await;
    assert_eq!(closed.posture(), Some(DevicePosture::Folded));
    assert_eq!(closed.pixel_size, Some(pixel_size(1_080, 2_092)));
}

/// An AVD without a configured panel has no Session-less shell.
#[tokio::test]
async fn missing_panel_has_no_natural_geometry() {
    let base = FrameFixture::make((1_440, 3_120));
    let resolver = resolver(base.avd_directory, FrameFixtureFileSystem::new(base.files.clone()));

    assert_eq!(resolver.natural_screen_geometry(base.avd_name).await, None);
}

/// A foldable skin resolves the cover frame when folded and the inner frame when open.
#[tokio::test]
async fn resolves_foldable_skin_per_posture() {
    let fixture = FoldFixture::make();
    let resolver = resolver(fixture.avd_directory, FrameFixtureFileSystem::new(fixture.files.clone()));

    let folded = resolver
        .resolve_device_frame(fixture.avd_name, &fold_geometry(1_080, 2_424, Some(DevicePosture::Folded)))
        .await
        .expect("the cover frame");
    assert_eq!(folded.frame_size, pixel_size(1_236, 2_554));
    assert_eq!(folded.display_rect, rect(94.0, 70.0, 1_080.0, 2_424.0));
    assert_eq!(folded.corner_radii, DeviceFrameCornerRadii::new(75.0, 75.0, 75.0, 75.0).unwrap());
    assert_eq!(folded.layers.len(), 2);
    assert_eq!(folded.layers[0].pixel_size, folded.frame_size);
    assert_eq!(folded.layers[1].role, DeviceFrameLayerRole::DisplayMask);
    assert_eq!(folded.layers[1].destination_rect, folded.display_rect);

    // The inner panel is a `landscape` layout block holding the `portrait` artwork part.
    let unfolded = resolver
        .resolve_device_frame(fixture.avd_name, &fold_geometry(2_076, 2_152, Some(DevicePosture::Unfolded)))
        .await
        .expect("the inner frame");
    assert_eq!(unfolded.frame_size, pixel_size(2_204, 2_274));
    assert_eq!(unfolded.display_rect, rect(62.0, 62.0, 2_076.0, 2_152.0));
    assert_eq!(unfolded.layers.len(), 2);
    assert_eq!(unfolded.layers[0].pixel_size, unfolded.frame_size);
    assert_eq!(unfolded.layers[1].destination_rect, unfolded.display_rect);
    assert_ne!(unfolded.source_revision, folded.source_revision);
}

/// A foldable skin never resolves without a posture.
#[tokio::test]
async fn foldable_skin_needs_posture() {
    let fixture = FoldFixture::make();
    let resolver = resolver(fixture.avd_directory, FrameFixtureFileSystem::new(fixture.files.clone()));

    let frame = resolver.resolve_device_frame(fixture.avd_name, &fold_geometry(1_080, 2_424, None)).await;
    assert!(frame.is_none());
}

/// A foldable skin missing the posture's folder has no frame, never a substitute.
#[tokio::test]
async fn foldable_skin_missing_folder_is_unavailable() {
    let fixture = FoldFixture::make();
    let without_inner: HashMap<PathBuf, Vec<u8>> = fixture
        .files
        .iter()
        .filter(|(path, _)| path.components().all(|part| part.as_os_str() != "default"))
        .map(|(path, data)| (path.clone(), data.clone()))
        .collect();
    let resolver = resolver(fixture.avd_directory, FrameFixtureFileSystem::new(without_inner));

    let unfolded = resolver
        .resolve_device_frame(fixture.avd_name, &fold_geometry(2_076, 2_152, Some(DevicePosture::Unfolded)))
        .await;
    assert!(unfolded.is_none());
    let folded = resolver
        .resolve_device_frame(fixture.avd_name, &fold_geometry(1_080, 2_424, Some(DevicePosture::Folded)))
        .await;
    assert!(folded.is_some());
}

/// A posture folder that declares several layouts is ambiguous and unavailable.
#[tokio::test]
async fn ambiguous_posture_folder_is_unavailable() {
    let fixture = FoldFixture::make();
    let mut files = fixture.files.clone();
    let layout_path = fixture.skin_directory.join("default/layout");
    let original = String::from_utf8(files[&layout_path].clone()).unwrap();
    let ambiguous = original.replace("  landscape {", "  portrait {\n    width 1\n    height 1\n  }\n  landscape {");
    files.insert(layout_path, ambiguous.into_bytes());
    let resolver = resolver(fixture.avd_directory, FrameFixtureFileSystem::new(files));

    let frame = resolver
        .resolve_device_frame(fixture.avd_name, &fold_geometry(2_076, 2_152, Some(DevicePosture::Unfolded)))
        .await;
    assert!(frame.is_none());
}

/// An AVD without usable skin lines shows its hardware profile's skin, writing nothing.
#[tokio::test]
async fn falls_back_to_hardware_profile_skin() {
    for config in [
        "AvdId=Pixel_6_Pro\nhw.device.name=pixel_6_pro\n",
        "AvdId=Pixel_6_Pro\nhw.device.name=pixel_6_pro\nskin.path=/gone/skins/pixel_6_pro\n",
    ] {
        let fixture = FrameFixture::make((1_440, 3_120));
        let mut files = fixture.files.clone();
        files.insert(fixture.config_path(), config.as_bytes().to_vec());
        let resolver = resolver_with_sdk(fixture.avd_directory, FrameFixtureFileSystem::new(files));

        let frame = resolver.resolve_device_frame(fixture.avd_name, &screen_geometry(1.0)).await.expect("a frame");
        assert_eq!(frame.frame_size, pixel_size(1_527, 3_289));
    }
}

/// A profile with no skin on this host shows Android Studio's art once downloaded (never awaited),
/// once, into Trail's data folder.
#[tokio::test]
async fn downloads_hardware_profile_art_on_demand() {
    let fixture = FrameFixture::make((1_440, 3_120));
    let art: HashMap<String, Vec<u8>> = fixture
        .files
        .iter()
        .filter_map(|(path, data)| {
            let relative = path.strip_prefix(&fixture.skin_directory).ok()?;
            Some((relative.to_string_lossy().into_owned(), data.clone()))
        })
        .collect();
    let mut paths: Vec<&String> = art.keys().collect();
    paths.sort();
    let manifest = AndroidDeviceArtManifest::new(
        "abc123",
        HashMap::from([(
            "pixel_6_pro".to_owned(),
            paths
                .iter()
                .map(|path| {
                    AndroidDeviceArtManifestFile::new(
                        path.as_str(),
                        art[*path].len(),
                        AndroidRunnerArtifactDigest::hex_digest(&art[*path]),
                    )
                })
                .collect(),
        )]),
    );
    let root = tempfile::tempdir().unwrap();
    let avd_directory = root.path().join("avd");
    let avd_root = avd_directory.join(format!("{}.avd", fixture.avd_name));
    std::fs::create_dir_all(&avd_root).unwrap();
    std::fs::write(avd_root.join("config.ini"), "AvdId=Pixel_6_Pro\nhw.device.name=pixel_6_pro\n").unwrap();
    let fetcher = Arc::new(StaticArtFetcher::new(art.clone()));
    let store = AndroidDeviceArtStore::with(
        &root.path().join("data"),
        manifest,
        fetcher.clone(),
        Duration::from_secs(300),
        Arc::new(FakeRuntimeClock::new(1_000_000_000)),
    );
    let resolver = AndroidAVDDeviceFrameResolver::new(AndroidAVDDeviceFrameResolverOptions {
        avd_directory: Some(avd_directory),
        sdk_roots: Some(vec![root.path().join("sdk")]),
        art_store: Some(store.clone()),
        ..Default::default()
    });

    // The request never waits for the network: it answers without the shell and the art's
    // arrival is announced.
    let mut landed = store.changes();
    assert!(resolver.resolve_device_frame(fixture.avd_name, &screen_geometry(1.0)).await.is_none());
    landed.next().await;
    assert_eq!(store.downloaded_models(), vec!["pixel_6_pro".to_owned()]);
    assert_eq!(fetcher.requested().len(), art.len());

    let frame = resolver.resolve_device_frame(fixture.avd_name, &screen_geometry(1.0)).await.expect("a frame");
    assert_eq!(frame.frame_size, pixel_size(1_527, 3_289));

    resolver.invalidate_device_frame(fixture.avd_name).await;
    assert!(resolver.resolve_device_frame(fixture.avd_name, &screen_geometry(1.0)).await.is_some());
    assert_eq!(fetcher.requested().len(), art.len());
}

/// A download that never answers does not hold the frame request.
#[tokio::test]
async fn art_download_never_blocks() {
    let fixture = FrameFixture::make((1_440, 3_120));
    let manifest = AndroidDeviceArtManifest::new(
        "abc123",
        HashMap::from([(
            "pixel_6_pro".to_owned(),
            vec![AndroidDeviceArtManifestFile::new("layout", 1, "0".repeat(64))],
        )]),
    );
    let root = tempfile::tempdir().unwrap();
    let avd_directory = root.path().join("avd");
    let avd_root = avd_directory.join(format!("{}.avd", fixture.avd_name));
    std::fs::create_dir_all(&avd_root).unwrap();
    std::fs::write(avd_root.join("config.ini"), "AvdId=Pixel_6_Pro\nhw.device.name=pixel_6_pro\n").unwrap();
    let store = AndroidDeviceArtStore::with(
        &root.path().join("data"),
        manifest,
        Arc::new(NeverAnsweringArtFetcher),
        Duration::from_secs(300),
        Arc::new(FakeRuntimeClock::new(1_000_000_000)),
    );
    let resolver = AndroidAVDDeviceFrameResolver::new(AndroidAVDDeviceFrameResolverOptions {
        avd_directory: Some(avd_directory),
        sdk_roots: Some(vec![root.path().join("sdk")]),
        art_store: Some(store),
        ..Default::default()
    });
    let started = std::time::Instant::now();
    assert!(resolver.resolve_device_frame(fixture.avd_name, &screen_geometry(1.0)).await.is_none());
    assert!(started.elapsed() < Duration::from_secs(5));
}

/// A frame turned off on purpose stays off even with the profile's skin on this host.
#[tokio::test]
async fn frame_turned_off_stays_off() {
    for skin_path in ["_no_skin", "1080x2400"] {
        let fixture = FrameFixture::make((1_440, 3_120));
        let mut files = fixture.files.clone();
        files.insert(
            fixture.config_path(),
            format!("AvdId=Pixel_6_Pro\nhw.device.name=pixel_6_pro\nskin.path={skin_path}\n").into_bytes(),
        );
        let resolver = resolver_with_sdk(fixture.avd_directory, FrameFixtureFileSystem::new(files));

        assert!(resolver.resolve_device_frame(fixture.avd_name, &screen_geometry(1.0)).await.is_none(), "{skin_path}");
    }
}
