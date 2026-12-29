//! A Session over one open farm session: the picture, the tree, the input and the apps. Ending
//! the Session leaves the farm session open; only stopping the device ends that.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use reqwest::Method;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use trail_application::{ApplicationConnection, ApplicationContextConnection};
use trail_base::{Capabilities, CapabilityRequest, DevicePlatform, TrailResult};
use trail_device::{DeviceOrientationConnection, HeldOrientation};
use trail_runtime::{
    DevicePhysicalOrientation, DeviceSessionConnection, InputConnection, PerceptionOutputConnection, PerceptionRequest,
    PerceptionScope, PlatformPerceptionObservation, PlatformScreenshot, ScreenGeometry, ScreenOutputConnection,
    SessionConnectionContext, SessionContextBindingConnection, SessionTeardownReport, png_pixel_size,
};

use crate::commands::Call;
use crate::context::FrontApp;
use crate::failure::{Effect, unavailable};
use crate::farm_session::{FarmSession, SessionEnd};
use crate::geometry::{Surface, unreadable};
use crate::locked;
use crate::tree::{XmlElement, android_tree, ios_tree};

/// How long after a command of the person Trail may still ask the server something on its own.
pub(crate) const OWN_QUESTION_WINDOW: Duration = Duration::from_secs(10);

pub(crate) struct AppiumConnection {
    pub(crate) session: Arc<FarmSession>,
    pub(crate) front: FrontApp,
    surface: Mutex<Option<Surface>>,
    context: Mutex<Option<SessionConnectionContext>>,
    closed: AtomicBool,
}

impl AppiumConnection {
    pub(crate) fn new(session: Arc<FarmSession>, generation: u64) -> Self {
        Self {
            session,
            front: FrontApp::new(generation),
            surface: Mutex::new(None),
            context: Mutex::new(None),
            closed: AtomicBool::new(false),
        }
    }

    pub(crate) fn require_open(&self) -> TrailResult<()> {
        match self.session.end() {
            Some(end) => Err(end.error()),
            None if self.closed.load(Ordering::Acquire) => Err(SessionEnd::Stopped.error()),
            None => Ok(()),
        }
    }

    pub(crate) fn is_ios(&self) -> bool {
        self.session.platform() == DevicePlatform::Ios
    }

    pub(crate) fn session_context(&self) -> Option<SessionConnectionContext> {
        self.context.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    async fn screenshot_png(&self) -> TrailResult<Vec<u8>> {
        let value = self.session.read("screenshot", "screenshot").await?;
        // Some drivers break the Base64 into lines.
        let encoded: String = value.as_str().ok_or_else(unreadable)?.split_ascii_whitespace().collect();
        STANDARD.decode(encoded).map_err(|_| unreadable())
    }

    /// The surface of the picture `png`, measured again when the picture changed size.
    async fn surface_of(&self, png: &[u8]) -> TrailResult<Surface> {
        let pixels = png_pixel_size(png)?;
        if let Some(surface) = locked(&self.surface).clone()
            && surface.geometry.pixel_size.as_ref() == Some(&pixels)
        {
            return Ok(surface);
        }
        let surface = if self.is_ios() {
            let rect = self.session.read("window/rect", "screen size").await?;
            let side = |name: &str| rect.get(name).and_then(Value::as_f64).ok_or_else(unreadable);
            Surface::ios(pixels, side("width")?, side("height")?)?
        } else {
            let forms = vec![Call::mobile("getDisplayDensity", json!({})), Call::get("appium/device/display_density")];
            let answer = self.session.run("display density", Effect::Read, forms).await?;
            let density = answer.as_f64();
            Surface::android(pixels, density.ok_or_else(unreadable)?)?
        };
        *locked(&self.surface) = Some(surface.clone());
        Ok(surface)
    }

    pub(crate) async fn surface(&self) -> TrailResult<Surface> {
        if let Some(surface) = locked(&self.surface).clone() {
            return Ok(surface);
        }
        let png = self.screenshot_png().await?;
        self.surface_of(&png).await
    }

    async fn source(&self) -> TrailResult<XmlElement> {
        let value = self.session.read("source", "screen read").await?;
        XmlElement::parse(value.as_str().ok_or_else(unreadable)?)
    }

    /// The surface the tree's frames are on: a tree of another size says the screen turned.
    async fn surface_for(&self, width: Option<f64>, height: Option<f64>) -> TrailResult<Surface> {
        let surface = self.surface().await?;
        let same = |side: Option<f64>, known: f64| side.is_none_or(|side| (side - known).abs() < 1.0);
        if same(width, surface.driver_width) && same(height, surface.driver_height) {
            return Ok(surface);
        }
        let png = self.screenshot_png().await?;
        *locked(&self.surface) = None;
        self.surface_of(&png).await
    }

    async fn ios_observation(&self, application_id: &str) -> TrailResult<PlatformPerceptionObservation> {
        let (source, front) = futures_util::join!(self.source(), self.front_bundle());
        let source = source?;
        let application = source.children.iter().find(|child| child.name == "XCUIElementTypeApplication");
        let application = if source.name == "XCUIElementTypeApplication" { Some(&source) } else { application };
        let surface = self
            .surface_for(application.and_then(|a| a.number("width")), application.and_then(|a| a.number("height")))
            .await?;
        let owner = self.observed_ios_front(front?, &source, application_id);
        let tree = ios_tree(&source, owner, &surface)?;
        let keyboard = crate::tree::has_keyboard(&source, &surface);
        let mut observation = PlatformPerceptionObservation::new(application_id, surface.geometry, tree.nodes);
        observation.keyboard_visible = Some(keyboard);
        observation.truncated = tree.truncated;
        Ok(observation)
    }

    async fn android_observation(&self, application_id: &str) -> TrailResult<PlatformPerceptionObservation> {
        let source = self.source().await?;
        let surface = self.surface_for(source.number("width"), source.number("height")).await?;
        if let Some(package) = crate::tree::front_package(&source, &surface) {
            self.observed_android_front(package, application_id);
        }
        let tree = android_tree(&source, application_id, &surface)?;
        let keyboard = crate::tree::shows_keyboard(&source, &surface);
        let mut observation = PlatformPerceptionObservation::new(application_id, surface.geometry, tree.nodes);
        observation.keyboard_visible = Some(keyboard);
        observation.truncated = tree.truncated;
        Ok(observation)
    }
}

impl Capabilities for AppiumConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn DeviceSessionConnection>(|| self.clone());
        request.offer::<dyn ScreenOutputConnection>(|| self.clone());
        request.offer::<dyn PerceptionOutputConnection>(|| self.clone());
        request.offer::<dyn InputConnection>(|| self.clone());
        request.offer::<dyn ApplicationConnection>(|| self.clone());
        request.offer::<dyn ApplicationContextConnection>(|| self.clone());
        request.offer::<dyn DeviceOrientationConnection>(|| self.clone());
        request.offer::<dyn SessionContextBindingConnection>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for AppiumConnection {
    async fn ping(&self) -> TrailResult<()> {
        self.require_open()?;
        // A server is not asked anything while nobody uses the device.
        if !self.session.used_within(OWN_QUESTION_WINDOW) {
            return Ok(());
        }
        self.session.read("window/rect", "ping").await.map(drop)
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        self.closed.store(true, Ordering::Release);
        self.front.close();
        SessionTeardownReport::clean()
    }
}

impl SessionContextBindingConnection for AppiumConnection {
    fn bind_session(&self, context: SessionConnectionContext) {
        *self.context.lock().unwrap_or_else(PoisonError::into_inner) = Some(context);
    }
}

#[async_trait]
impl ScreenOutputConnection for AppiumConnection {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.require_open()?;
        if let Some(surface) = locked(&self.surface).clone() {
            return Ok(surface.geometry);
        }
        let _command = self.session.command()?;
        Ok(self.surface().await?.geometry)
    }

    async fn capture_screenshot(&self) -> TrailResult<PlatformScreenshot> {
        self.require_open()?;
        let _command = self.session.command()?;
        let png = self.screenshot_png().await?;
        let surface = self.surface_of(&png).await?;
        let sha256 = Sha256::digest(&png).iter().map(|byte| format!("{byte:02x}")).collect::<String>();
        PlatformScreenshot::new(png, surface.geometry, sha256)
    }
}

#[async_trait]
impl PerceptionOutputConnection for AppiumConnection {
    fn perception_scope(&self) -> PerceptionScope {
        PerceptionScope::ForegroundSurface
    }

    async fn capture_perception(&self, request: &PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        self.require_open()?;
        let _command = self.session.command()?;
        if self.is_ios() {
            self.ios_observation(&request.application_id).await
        } else {
            self.android_observation(&request.application_id).await
        }
    }
}

#[async_trait]
impl DeviceOrientationConnection for AppiumConnection {
    async fn set_device_orientation(&self, orientation: DevicePhysicalOrientation) -> TrailResult<()> {
        self.require_open()?;
        let value = match orientation.validated_held()? {
            DevicePhysicalOrientation::Portrait => "PORTRAIT",
            DevicePhysicalOrientation::LandscapeLeft => "LANDSCAPE",
            // WebDriver knows only two ways to hold a device.
            _ => return Err(unavailable("this orientation")),
        };
        let _command = self.session.command()?;
        let call =
            Call { method: Method::POST, path: "orientation".into(), body: Some(json!({ "orientation": value })) };
        self.session.run("rotation", Effect::Change, vec![call]).await?;
        *locked(&self.surface) = None;
        Ok(())
    }
}
