//! Which app is in front. The server is asked with the person's commands, never on a cadence of
//! Trail's own.

use std::sync::Mutex;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_application::{ApplicationContextConnection, ApplicationContextObservationStream};
use trail_base::{Buffering, EventSender, TrailResult, event_stream};
use trail_device::ANDROID_SYSTEM_UI_PACKAGES;
use trail_runtime::{ApplicationContextFields, ApplicationContextObservation, ApplicationSurface};

use crate::commands::Call;
use crate::connection::{AppiumConnection, OWN_QUESTION_WINDOW};
use crate::failure::{Effect, WebDriverFailure};
use crate::geometry::unreadable;
use crate::tree::{SPRINGBOARD, XmlElement, has_alert};
use crate::{LOG, locked};

#[derive(Default)]
struct Watched {
    sender: Option<EventSender<TrailResult<ApplicationContextObservation>>>,
    last: Option<ApplicationSurface>,
    sequence: u64,
    /// The app last seen in front, which a system alert or dialog is drawn over.
    app: Option<String>,
}

pub(crate) struct FrontApp {
    generation: u64,
    watched: Mutex<Watched>,
}

impl FrontApp {
    pub(crate) fn new(generation: u64) -> Self {
        Self { generation: generation.max(1), watched: Mutex::default() }
    }

    pub(crate) fn close(&self) {
        if let Some(sender) = locked(&self.watched).sender.take() {
            sender.finish();
        }
    }
}

impl AppiumConnection {
    fn observation(&self, surface: ApplicationSurface) -> TrailResult<ApplicationContextObservation> {
        let sequence = {
            let mut watched = locked(&self.front.watched);
            watched.sequence += 1;
            watched.last = Some(surface.clone());
            if let ApplicationSurface::Application(application_id) = &surface {
                watched.app = Some(application_id.clone());
            }
            watched.sequence
        };
        ApplicationContextObservation::new(ApplicationContextFields {
            surface,
            visible_application_ids: None,
            evidence: None,
            run_state: None,
            home_application_id: None,
            generation: self.front.generation,
            sequence,
            observed_at_monotonic_nanoseconds: self.session.now(),
        })
    }

    fn publish(&self, surface: ApplicationSurface) {
        match self.observation(surface) {
            Ok(observation) => {
                if let Some(sender) = &locked(&self.front.watched).sender {
                    sender.send(Ok(observation));
                }
            }
            Err(error) => LOG.debug(
                "The front app could not be reported",
                &[("error.type", trail_logging::LogValue::error(&error))],
            ),
        }
    }

    /// The app in front on an iOS device.
    pub(crate) async fn front_bundle(&self) -> TrailResult<String> {
        let forms = vec![Call::mobile("activeAppInfo", json!({}))];
        let answer = self.session.run("front app", Effect::Read, forms).await?;
        answer.get("bundleId").and_then(Value::as_str).map(str::to_owned).ok_or_else(unreadable)
    }

    async fn front_package_name(&self) -> TrailResult<String> {
        let forms = vec![Call::mobile("getCurrentPackage", json!({})), Call::get("appium/device/current_package")];
        let answer = self.session.run("front app", Effect::Read, forms).await?;
        answer.as_str().map(str::to_owned).ok_or_else(unreadable)
    }

    /// Takes what a tree showed, and answers the owner of the system surface over `application_id`.
    pub(crate) fn observed_ios_front(
        &self,
        bundle: String,
        source: &XmlElement,
        application_id: &str,
    ) -> Option<&'static str> {
        let alert = bundle == SPRINGBOARD && has_alert(source);
        self.publish(self.ios_surface(bundle, alert, Some(application_id)));
        (alert && application_id != SPRINGBOARD).then_some(SPRINGBOARD)
    }

    pub(crate) fn observed_android_front(&self, package: &str, application_id: &str) {
        self.publish(self.android_surface(package.to_owned(), Some(application_id)));
    }

    /// A system alert or dialog does not change which app is underneath, so that app stays the one
    /// in front; the tree says who owns the window. With no app known yet, the system surface is
    /// reported without an owner, which still lets the screen be read.
    fn over_app(&self, owner: String, requested: Option<&str>) -> ApplicationSurface {
        let app = locked(&self.front.watched).app.clone();
        match app.or_else(|| requested.filter(|requested| *requested != owner).map(str::to_owned)) {
            Some(app) => ApplicationSurface::Application(app),
            None => ApplicationSurface::SystemUi { owner: None },
        }
    }

    fn ios_surface(&self, bundle: String, alert: bool, requested: Option<&str>) -> ApplicationSurface {
        match bundle.as_str() {
            SPRINGBOARD if alert => self.over_app(bundle, requested),
            SPRINGBOARD => ApplicationSurface::Home,
            _ => ApplicationSurface::Application(bundle),
        }
    }

    fn android_surface(&self, package: String, requested: Option<&str>) -> ApplicationSurface {
        if ANDROID_SYSTEM_UI_PACKAGES.contains(&package.as_str()) {
            self.over_app(package, requested)
        } else {
            ApplicationSurface::Application(package)
        }
    }

    async fn read_surface(&self) -> TrailResult<ApplicationSurface> {
        if !self.is_ios() {
            return Ok(self.android_surface(self.front_package_name().await?, None));
        }
        let bundle = self.front_bundle().await?;
        // The home screen and a system alert are the same app; only the alert answers its text.
        let alert = bundle == SPRINGBOARD
            && match self.session.send(&reqwest::Method::GET, "alert/text", None, Effect::Read).await {
                Ok(_) => true,
                Err(failure) if failure.is_no_such("alert") => false,
                Err(failure @ WebDriverFailure::Refused { .. }) if failure.is_unsupported() => {
                    LOG.debug("The server cannot say whether an alert is shown", &[]);
                    false
                }
                Err(failure) => return Err(self.session.error(&failure, "front app", Effect::Read)),
            };
        Ok(self.ios_surface(bundle, alert, None))
    }

    /// Reads the front app after something that may have changed it. Failing only leaves the last
    /// answer standing.
    pub(crate) async fn refresh_front(&self) {
        match self.read_surface().await {
            Ok(surface) => self.publish(surface),
            Err(error) => {
                LOG.debug("The front app was not read", &[("error.type", trail_logging::LogValue::error(&error))]);
            }
        }
    }
}

#[async_trait]
impl ApplicationContextConnection for AppiumConnection {
    async fn observe_application_context(&self) -> TrailResult<ApplicationContextObservationStream> {
        self.require_open()?;
        let (sender, stream) = event_stream(Buffering::Unbounded);
        locked(&self.front.watched).sender = Some(sender);
        Ok(stream)
    }

    async fn reconcile_application_context(&self) -> TrailResult<ApplicationContextObservation> {
        self.require_open()?;
        let known = locked(&self.front.watched).last.clone();
        let surface = match known {
            Some(known) if !self.session.used_within(OWN_QUESTION_WINDOW) => known,
            None if !self.session.used_within(OWN_QUESTION_WINDOW) => ApplicationSurface::Unknown,
            _ => self.read_surface().await?,
        };
        self.observation(surface)
    }

    fn application_context_observation_reads(&self) -> bool {
        true
    }
}
