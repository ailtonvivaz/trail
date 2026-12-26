//! One observed surface for a whole operation, and the reads that follow a tap on a system
//! surface.

use std::future::Future;
use std::sync::{Arc, Mutex, PoisonError};

use trail_application::{
    ApplicationContextHealth, ApplicationContextSnapshot, ApplicationSurfaceDiagnostics, SessionApplicationContext,
};
use trail_base::{TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};
use trail_runtime::{
    ApplicationContextRevision, ApplicationPresence, ApplicationSelectionKey, ApplicationSurface, ElementInputAction,
    ElementQuery, ElementQueryResolver, InputAction, PerceptionRequest, PerceptionSnapshot,
};

use super::session_handle::DeviceSessionAccess;

/// One observed surface for the whole operation, including each scroll and retry.
#[derive(Clone)]
pub(crate) struct ApplicationFocus {
    pub(crate) identifier: String,
    context: Option<SessionApplicationContext>,
    revision: Option<ApplicationContextRevision>,
    /// Only for an explicit action on a system surface. The selection belongs to the caller.
    return_application_id: Option<String>,
}

impl ApplicationFocus {
    /// The requested application on a Session without an application context: nothing to fence.
    pub(crate) fn unobserved(identifier: String) -> Self {
        Self { identifier, context: None, revision: None, return_application_id: None }
    }

    /// Fails `application_context_changed` when the surface moved since the operation observed it.
    pub(crate) fn check(&self) -> TrailResult<()> {
        let (Some(context), Some(revision)) = (&self.context, &self.revision) else { return Ok(()) };
        let current = context.snapshot();
        if current.health == ApplicationContextHealth::Healthy
            && current.generation == Some(revision.generation)
            && current.sequence == Some(revision.sequence)
            && current.focused_owner() == Some(self.identifier.as_str())
        {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::ApplicationContextChanged,
            "Focus changed during the operation. Read the screen again.",
        )
        .detail("expected", self.identifier.as_str())
        .detail("observed", current.surface.diagnostic_value()))
    }

    /// `check` for a point that may wait for one read of the context. A context whose reader
    /// failed (a hiccup of the link) says nothing about the focus: it is read again first. A read
    /// that does not answer either is `retryable`: nothing says the focus moved. A stopped context
    /// ended with its Session: the operation's next use of the lease says so.
    pub(crate) async fn confirm(&self) -> TrailResult<()> {
        let Some(context) = &self.context else { return Ok(()) };
        let health = || context.snapshot().health;
        let read = match health() {
            ApplicationContextHealth::Healthy => Ok(()),
            _ => {
                let requested = Some(self.identifier.as_str());
                context.operation_snapshot(&ApplicationSelectionKey::Shared, requested).await.map(drop)
            }
        };
        if health() == ApplicationContextHealth::Stopped {
            return Ok(());
        }
        read.map_err(|error| error.retryable(true))?;
        self.check()
    }

    /// The focus an operation runs under, from the context's snapshot: `requested` when given,
    /// otherwise the selection (an action) or whatever is in front (a read).
    pub(crate) fn of(
        snapshot: &ApplicationContextSnapshot,
        requested: Option<&str>,
        reading: bool,
        context: &SessionApplicationContext,
    ) -> TrailResult<Self> {
        let expected = requested.or(if reading { None } else { snapshot.selected_application_id.as_deref() });
        let allows_surface = match &snapshot.surface {
            ApplicationSurface::Application(_) => true,
            ApplicationSurface::SystemUi { .. } | ApplicationSurface::Home => reading || requested.is_some(),
            ApplicationSurface::Unknown => false,
        };
        let focused = match (snapshot.health, snapshot.generation, snapshot.sequence, snapshot.focused_owner()) {
            (ApplicationContextHealth::Healthy, Some(generation), Some(sequence), Some(owner))
                if allows_surface && expected.is_none_or(|expected| expected == owner) =>
            {
                Some((generation, sequence, owner))
            }
            _ => None,
        };
        let Some((generation, sequence, owner)) = focused else {
            let mut details = vec![TrailErrorDetail::new(
                "observed",
                snapshot.focused_owner().unwrap_or(snapshot.surface.diagnostic_value()),
            )];
            if let Some(expected) = expected {
                details.push(TrailErrorDetail::new("expected", expected));
            }
            details.extend(snapshot.surface.foreground_application_detail(expected));
            let mut error = TrailError::new(
                TrailErrorCode::ApplicationNotForeground,
                "Cannot confirm the focused app. Read the screen and specify the app to target.",
            );
            error.details.extend(details);
            return Err(error);
        };
        let mut focus = Self {
            identifier: owner.to_owned(),
            context: Some(context.clone()),
            revision: Some(ApplicationContextRevision { generation, sequence }),
            return_application_id: None,
        };
        if matches!(snapshot.surface, ApplicationSurface::SystemUi { .. })
            && !reading
            && requested == Some(owner)
            && snapshot.selected_application_id.as_deref() != Some(owner)
            && snapshot.application_presence.as_ref().map(|presence| presence.presence)
                != Some(ApplicationPresence::NotRunning)
        {
            focus.return_application_id = snapshot.selected_application_id.clone();
        }
        Ok(focus)
    }
}

/// A tap can close the system dialog it targeted. Only the post-dispatch reads can follow that
/// transition. Once the selected app returns, all remaining reads use its focus fence.
pub(crate) struct SystemSurfaceCompletion {
    context: SessionApplicationContext,
    selection: ApplicationSelectionKey,
    revision: ApplicationContextRevision,
    owner: String,
    application_id: String,
    returned: Mutex<Option<ApplicationFocus>>,
}

impl SystemSurfaceCompletion {
    pub(crate) fn new(
        focus: Option<&ApplicationFocus>,
        action: &InputAction,
        selection: &ApplicationSelectionKey,
    ) -> Option<Self> {
        let InputAction::Element(element) = action else { return None };
        if !matches!(**element, ElementInputAction::Tap { .. }) {
            return None;
        }
        let focus = focus?;
        Some(Self {
            context: focus.context.clone()?,
            selection: selection.clone(),
            revision: focus.revision?,
            owner: focus.identifier.clone(),
            application_id: focus.return_application_id.clone()?,
            returned: Mutex::new(None),
        })
    }

    pub(crate) async fn capture<R, RF>(&self, read: R) -> TrailResult<Arc<PerceptionSnapshot>>
    where
        R: Fn(PerceptionRequest) -> RF,
        RF: Future<Output = TrailResult<Arc<PerceptionSnapshot>>>,
    {
        let returned = self.returned.lock().unwrap_or_else(PoisonError::into_inner).clone();
        let app = match returned {
            Some(returned) => returned,
            None => {
                let dialog = match PerceptionRequest::new(self.owner.as_str()) {
                    Ok(request) => read(request).await,
                    Err(error) => Err(error),
                };
                match dialog {
                    Ok(dialog) => {
                        if ElementQueryResolver::system_overlay_owner(&dialog)
                            .is_some_and(|overlay| overlay != self.owner)
                        {
                            return Err(Self::context_changed());
                        }
                        return Ok(dialog);
                    }
                    Err(error) if error.code == TrailErrorCode::ApplicationNotForeground => {
                        let current = self
                            .context
                            .operation_snapshot(&self.selection, Some(self.application_id.as_str()))
                            .await?;
                        if current.generation == Some(self.revision.generation)
                            && matches!(&current.surface, ApplicationSurface::SystemUi { owner: Some(owner) } if *owner == self.owner)
                        {
                            // The accessibility windows can change before the activity stack catches up.
                            return Err(error);
                        }
                        let returned_to_application = current.health == ApplicationContextHealth::Healthy
                            && current.generation == Some(self.revision.generation)
                            && current.sequence.is_some_and(|sequence| sequence > self.revision.sequence)
                            && current.selected_application_id.as_deref() == Some(self.application_id.as_str())
                            && matches!(&current.surface, ApplicationSurface::Application(identifier) if *identifier == self.application_id)
                            && current.application_presence.as_ref().map(|presence| presence.presence)
                                == Some(ApplicationPresence::Foreground)
                            && current.application_presence.as_ref().map(|presence| presence.relaunched) == Some(false);
                        if !returned_to_application {
                            return Err(Self::context_changed());
                        }
                        let app =
                            ApplicationFocus::of(&current, Some(self.application_id.as_str()), true, &self.context)?;
                        *self.returned.lock().unwrap_or_else(PoisonError::into_inner) = Some(app.clone());
                        app
                    }
                    Err(error) => return Err(error),
                }
            }
        };
        app.confirm().await?;
        let snapshot = read(PerceptionRequest::new(self.application_id.as_str())?).await?;
        app.confirm().await?;
        if ElementQueryResolver::system_overlay_owner(&snapshot).is_some() {
            return Err(Self::context_changed());
        }
        Ok(snapshot)
    }

    fn context_changed() -> TrailError {
        TrailError::new(
            TrailErrorCode::ApplicationContextChanged,
            "Focus changed during the operation. Read the screen again.",
        )
    }
}

impl DeviceSessionAccess {
    /// Fails `target_not_found` (`stale_ref`) when `query` refers to a screen of another
    /// generation, Session, device or application.
    pub(crate) fn validate_reference(&self, query: Option<&ElementQuery>, application_id: &str) -> TrailResult<()> {
        let Some(screen) = query.and_then(|query| query.reference_screen.as_ref()) else { return Ok(()) };
        if screen.device_id == *self.device_id()
            && screen.session_id == self.session_id()
            && screen.generation == self.generation()
            && screen.application_id == application_id
        {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::TargetNotFound,
            "The reference belongs to a different screen. Read the snapshot again.",
        )
        .detail("reason", "stale_ref"))
    }
}
