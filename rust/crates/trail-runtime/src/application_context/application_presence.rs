//! The selected application's relationship to what is on screen.

use trail_base::{TrailError, TrailErrorCode, TrailResult};

pub use trail_api::{ApplicationPresence, ApplicationPresenceOrigin};

use super::{ApplicationContextObservation, ApplicationSurface};
use crate::input::ApplicationTarget;

/// Typed evidence carried by the session-owned application-context observation. The visible surface
/// stays separate because Home or System UI does not, by itself, prove whether the selected
/// application is alive, backgrounded, or obscured.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ApplicationContextEvidence {
    Foreground {
        application_id: String,
        instance_id: Option<String>,
    },
    Obscured {
        application_id: String,
        instance_id: Option<String>,
    },
    Background {
        application_id: String,
        instance_id: Option<String>,
    },
    NotRunning {
        application_id: String,
        instance_id: Option<String>,
    },
    Home,
    SystemUi {
        owner: Option<String>,
    },
    Unknown {
        reason: Option<String>,
    },
}

impl ApplicationContextEvidence {
    pub(crate) fn validate(&self, surface: &ApplicationSurface) -> TrailResult<()> {
        use ApplicationContextEvidence as Evidence;
        use ApplicationSurface as Surface;
        if let Evidence::Foreground { application_id, .. }
        | Evidence::Obscured { application_id, .. }
        | Evidence::Background { application_id, .. }
        | Evidence::NotRunning { application_id, .. } = self
        {
            ApplicationTarget::identifier(application_id.as_str())?;
        }
        let matches_surface = match (self, surface) {
            (Evidence::Foreground { application_id, .. }, Surface::Application(shown)) => {
                application_id == shown
            }
            (Evidence::Obscured { .. }, Surface::SystemUi { .. })
            | (Evidence::Home, Surface::Home)
            | (Evidence::SystemUi { .. }, Surface::SystemUi { .. })
            | (Evidence::Unknown { .. }, Surface::Unknown) => true,
            (
                Evidence::Background { application_id, .. }
                | Evidence::NotRunning { application_id, .. },
                Surface::Application(shown),
            ) => application_id != shown,
            (Evidence::Background { .. } | Evidence::NotRunning { .. }, _) => true,
            _ => false,
        };
        if !matches_surface {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Application context evidence conflicts with the observed surface.",
            ));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct ApplicationContextRevision {
    pub generation: u64,
    pub sequence: u64,
}

/// Another observed application. This is an offer to change the selected target, never a target
/// change by itself.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ApplicationPresenceHint {
    pub application_id: String,
    pub instance_id: Option<String>,
    pub revision: ApplicationContextRevision,
    pub observed_at_monotonic_nanoseconds: u64,
}

/// Runtime-internal snapshot. It is not a wire model.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ApplicationPresenceSnapshot {
    pub target_application_id: Option<String>,
    pub target_application_instance_id: Option<String>,
    pub presence: ApplicationPresence,
    pub observed_surface: ApplicationSurface,
    pub origin: ApplicationPresenceOrigin,
    pub hint: Option<ApplicationPresenceHint>,
    pub revision: ApplicationContextRevision,
    pub observed_at_monotonic_nanoseconds: u64,
    pub relaunched: bool,
}

pub trait ApplicationPresenceExt {
    /// Whether the application draws a screen Perception can read. A UI tree exists only while the
    /// app renders: in the background or not running, a capture would hand back an empty or stale
    /// tree labelled as the app's screen. `obscured` reads: a system surface over the app (an alert,
    /// a biometric prompt) is exactly what the agent must read to dismiss it. `unknown` reads too:
    /// missing evidence never refuses.
    fn draws_readable_screen(&self) -> bool;
}

impl ApplicationPresenceExt for ApplicationPresence {
    fn draws_readable_screen(&self) -> bool {
        match self {
            Self::Background | Self::NotRunning => false,
            Self::Foreground | Self::Visible | Self::Obscured | Self::Unknown => true,
        }
    }
}

type Previous<'a> = Option<&'a ApplicationPresenceSnapshot>;

/// What a presence and origin pair says.
type Judged = (ApplicationPresence, ApplicationPresenceOrigin);

pub struct ApplicationPresenceReducer;

impl ApplicationPresenceReducer {
    pub fn reduce(
        selected_application_id: Option<&str>,
        previous: Previous<'_>,
        observation: &ApplicationContextObservation,
    ) -> ApplicationPresenceSnapshot {
        use ApplicationContextEvidence as Evidence;
        use ApplicationPresence as Presence;
        use ApplicationPresenceOrigin as Origin;

        let revision = observation.revision();
        let previous_for_target =
            previous.filter(|p| p.target_application_id.as_deref() == selected_application_id);

        if let Some(previous) = previous
            && revision < previous.revision
        {
            if let Some(kept) = previous_for_target {
                return kept.clone();
            }
            return retargeted(selected_application_id, previous);
        }
        if let Some(kept) = previous_for_target
            && revision == kept.revision
        {
            return kept.clone();
        }

        let prior_instance =
            previous_for_target.and_then(|p| p.target_application_instance_id.as_deref());

        // The Home screen's own application (reading the Home to open an app from it) always
        // runs: in front while Home shows, behind anything else.
        if let Some(selected) = selected_application_id
            && observation.home_application_id.as_deref() == Some(selected)
        {
            let presence = if observation.surface == ApplicationSurface::Home {
                Presence::Foreground
            } else {
                Presence::Background
            };
            return snapshot(
                selected,
                prior_instance,
                (presence, Origin::Observed),
                None,
                prior_instance,
                observation,
            );
        }

        let Some(selected) = selected_application_id else {
            return ApplicationPresenceSnapshot {
                target_application_id: None,
                target_application_instance_id: None,
                presence: Presence::Unknown,
                observed_surface: observation.surface.clone(),
                origin: Origin::Unresolved,
                hint: hint_from(observation),
                revision,
                observed_at_monotonic_nanoseconds: observation.observed_at_monotonic_nanoseconds,
                relaunched: false,
            };
        };

        // Evidence about the selected application itself is observed as said.
        let observed = |presence, instance_id: &Option<String>| {
            snapshot(
                selected,
                instance_id.as_deref().or(prior_instance),
                (presence, Origin::Observed),
                None,
                prior_instance,
                observation,
            )
        };
        match &observation.evidence {
            Evidence::Foreground {
                application_id,
                instance_id,
            } => {
                if application_id == selected {
                    return observed(Presence::Foreground, instance_id);
                }
                if observation
                    .visible_application_ids
                    .iter()
                    .any(|v| v == selected)
                {
                    return observed(Presence::Visible, &None);
                }
                other_application(
                    application_id,
                    instance_id.as_deref(),
                    selected,
                    previous_for_target,
                    observation,
                )
            }
            Evidence::Obscured {
                application_id,
                instance_id,
            } if application_id == selected => observed(Presence::Obscured, instance_id),
            Evidence::Background {
                application_id,
                instance_id,
            } if application_id == selected => observed(Presence::Background, instance_id),
            Evidence::NotRunning {
                application_id,
                instance_id,
            } if application_id == selected => observed(Presence::NotRunning, instance_id),
            Evidence::Obscured { .. }
            | Evidence::Background { .. }
            | Evidence::NotRunning { .. } => {
                preserving(selected, previous_for_target, observation)
            }
            Evidence::Home => {
                surface_without_application(selected, previous_for_target, observation, true)
            }
            Evidence::SystemUi { .. } => {
                surface_without_application(selected, previous_for_target, observation, false)
            }
            Evidence::Unknown { .. } => unknown(selected, previous_for_target, observation),
        }
    }
}

fn retargeted(
    selected_application_id: Option<&str>,
    previous: &ApplicationPresenceSnapshot,
) -> ApplicationPresenceSnapshot {
    let hint = previous
        .observed_surface
        .foreground_application_id()
        .filter(|&observed| Some(observed) != selected_application_id)
        .map(|observed| {
            let instance_id = if previous.target_application_id.as_deref() == Some(observed) {
                previous.target_application_instance_id.clone()
            } else {
                previous.hint.as_ref().and_then(|h| h.instance_id.clone())
            };
            ApplicationPresenceHint {
                application_id: observed.to_owned(),
                instance_id,
                revision: previous.revision,
                observed_at_monotonic_nanoseconds: previous.observed_at_monotonic_nanoseconds,
            }
        });
    ApplicationPresenceSnapshot {
        target_application_id: selected_application_id.map(str::to_owned),
        target_application_instance_id: None,
        presence: ApplicationPresence::Unknown,
        observed_surface: previous.observed_surface.clone(),
        origin: ApplicationPresenceOrigin::Unresolved,
        hint,
        revision: previous.revision,
        observed_at_monotonic_nanoseconds: previous.observed_at_monotonic_nanoseconds,
        relaunched: false,
    }
}

fn running(selected: &str, observation: &ApplicationContextObservation) -> Option<bool> {
    observation.run_state.as_ref()?.is_running(selected)
}

fn run_presence(running: bool) -> Judged {
    let presence = if running {
        ApplicationPresence::Background
    } else {
        ApplicationPresence::NotRunning
    };
    (presence, ApplicationPresenceOrigin::Observed)
}

fn was_shown(previous: Previous<'_>) -> bool {
    previous.is_some_and(|p| {
        matches!(
            p.presence,
            ApplicationPresence::Foreground | ApplicationPresence::Visible
        )
    })
}

/// A background or not-running fact, which a later observation that cannot disprove it keeps.
fn left(previous: Previous<'_>) -> Option<ApplicationPresence> {
    previous.map(|p| p.presence).filter(|p| {
        matches!(
            p,
            ApplicationPresence::Background | ApplicationPresence::NotRunning
        )
    })
}

fn preserved_or_unresolved(previous: Previous<'_>) -> Judged {
    match left(previous) {
        Some(presence) => (presence, ApplicationPresenceOrigin::Preserved),
        None => (
            ApplicationPresence::Unknown,
            ApplicationPresenceOrigin::Unresolved,
        ),
    }
}

const INFERRED_BACKGROUND: Judged = (
    ApplicationPresence::Background,
    ApplicationPresenceOrigin::Inferred,
);

fn instance_of(previous: Previous<'_>) -> Option<&str> {
    previous.and_then(|p| p.target_application_instance_id.as_deref())
}

fn other_application(
    application_id: &str,
    instance_id: Option<&str>,
    selected: &str,
    previous: Previous<'_>,
    observation: &ApplicationContextObservation,
) -> ApplicationPresenceSnapshot {
    let judged = match running(selected, observation) {
        Some(running) => run_presence(running),
        None if was_shown(previous) => INFERRED_BACKGROUND,
        None => preserved_or_unresolved(previous),
    };
    let hint = ApplicationPresenceHint {
        application_id: application_id.to_owned(),
        instance_id: instance_id.map(str::to_owned),
        revision: observation.revision(),
        observed_at_monotonic_nanoseconds: observation.observed_at_monotonic_nanoseconds,
    };
    snapshot(
        selected,
        instance_of(previous),
        judged,
        Some(hint),
        instance_of(previous),
        observation,
    )
}

fn surface_without_application(
    selected: &str,
    previous: Previous<'_>,
    observation: &ApplicationContextObservation,
    can_infer_background: bool,
) -> ApplicationPresenceSnapshot {
    // A system surface may sit over the selection, so there only an ended run is evidence.
    let judged = match running(selected, observation) {
        Some(running) if can_infer_background || !running => run_presence(running),
        _ if can_infer_background && was_shown(previous) => INFERRED_BACKGROUND,
        _ => preserved_or_unresolved(previous),
    };
    snapshot(
        selected,
        instance_of(previous),
        judged,
        None,
        instance_of(previous),
        observation,
    )
}

fn unknown(
    selected: &str,
    previous: Previous<'_>,
    observation: &ApplicationContextObservation,
) -> ApplicationPresenceSnapshot {
    let judged = if running(selected, observation) == Some(false) {
        run_presence(false)
    } else {
        preserved_or_unresolved(previous)
    };
    snapshot(
        selected,
        instance_of(previous),
        judged,
        None,
        instance_of(previous),
        observation,
    )
}

fn preserving(
    selected: &str,
    previous: Previous<'_>,
    observation: &ApplicationContextObservation,
) -> ApplicationPresenceSnapshot {
    let judged = match previous {
        Some(p) => (p.presence, ApplicationPresenceOrigin::Preserved),
        None => (
            ApplicationPresence::Unknown,
            ApplicationPresenceOrigin::Unresolved,
        ),
    };
    snapshot(
        selected,
        instance_of(previous),
        judged,
        previous.and_then(|p| p.hint.clone()),
        instance_of(previous),
        observation,
    )
}

fn snapshot(
    target_application_id: &str,
    instance_id: Option<&str>,
    (presence, origin): Judged,
    hint: Option<ApplicationPresenceHint>,
    previous_instance_id: Option<&str>,
    observation: &ApplicationContextObservation,
) -> ApplicationPresenceSnapshot {
    let shows = matches!(
        presence,
        ApplicationPresence::Foreground
            | ApplicationPresence::Visible
            | ApplicationPresence::Obscured
    );
    ApplicationPresenceSnapshot {
        target_application_id: Some(target_application_id.to_owned()),
        target_application_instance_id: instance_id.map(str::to_owned),
        presence,
        observed_surface: observation.surface.clone(),
        origin,
        hint,
        revision: observation.revision(),
        observed_at_monotonic_nanoseconds: observation.observed_at_monotonic_nanoseconds,
        relaunched: previous_instance_id.is_some()
            && instance_id.is_some()
            && previous_instance_id != instance_id
            && shows,
    }
}

fn hint_from(observation: &ApplicationContextObservation) -> Option<ApplicationPresenceHint> {
    let ApplicationContextEvidence::Foreground {
        application_id,
        instance_id,
    } = &observation.evidence
    else {
        return None;
    };
    Some(ApplicationPresenceHint {
        application_id: application_id.clone(),
        instance_id: instance_id.clone(),
        revision: observation.revision(),
        observed_at_monotonic_nanoseconds: observation.observed_at_monotonic_nanoseconds,
    })
}
