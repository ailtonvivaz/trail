//! What a platform observed about which application shows.

use std::collections::{BTreeSet, HashSet};

use trail_base::{TrailError, TrailErrorCode, TrailResult};

use super::{ApplicationContextEvidence, ApplicationContextRevision};
use crate::input::ApplicationTarget;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ApplicationSurface {
    Application(String),
    Home,
    /// A system surface over the apps (a permission dialog). `owner` is the platform package that
    /// draws it when the platform reports one, so input can be grounded on it.
    SystemUi {
        owner: Option<String>,
    },
    Unknown,
}

impl ApplicationSurface {
    pub fn default_evidence(&self) -> ApplicationContextEvidence {
        match self {
            Self::Application(identifier) => ApplicationContextEvidence::Foreground {
                application_id: identifier.clone(),
                instance_id: None,
            },
            Self::Home => ApplicationContextEvidence::Home,
            Self::SystemUi { owner } => ApplicationContextEvidence::SystemUi {
                owner: owner.clone(),
            },
            Self::Unknown => ApplicationContextEvidence::Unknown { reason: None },
        }
    }

    /// The application drawn in front, when the surface is one (not Home, a system surface or
    /// unknown).
    pub fn foreground_application_id(&self) -> Option<&str> {
        match self {
            Self::Application(identifier) => Some(identifier),
            _ => None,
        }
    }
}

/// Which applications run, as far as the platform's record goes: the ones it saw running and the
/// ones it saw end. `complete` means the record covers the whole boot, so an application it never
/// saw does not run.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct ApplicationRunState {
    pub running: BTreeSet<String>,
    pub ended: BTreeSet<String>,
    pub complete: bool,
}

impl ApplicationRunState {
    pub fn new(running: BTreeSet<String>, ended: BTreeSet<String>, complete: bool) -> Self {
        let ended = ended.difference(&running).cloned().collect();
        Self {
            running,
            ended,
            complete,
        }
    }

    /// Whether `application_id` runs; `None` when the record cannot tell.
    pub fn is_running(&self, application_id: &str) -> Option<bool> {
        if self.running.contains(application_id) {
            return Some(true);
        }
        (self.ended.contains(application_id) || self.complete).then_some(false)
    }
}

/// The parts of an [`ApplicationContextObservation`], before validation.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ApplicationContextFields {
    pub surface: ApplicationSurface,
    /// `None` = only the focused one.
    pub visible_application_ids: Option<Vec<String>>,
    /// `None` = what the surface alone says.
    pub evidence: Option<ApplicationContextEvidence>,
    pub run_state: Option<ApplicationRunState>,
    pub home_application_id: Option<String>,
    pub generation: u64,
    pub sequence: u64,
    pub observed_at_monotonic_nanoseconds: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct ApplicationContextObservation {
    /// The application with focus, or what shows instead of one.
    pub surface: ApplicationSurface,
    /// Every application on screen, the focused one first: more than one when the screen is split.
    pub visible_application_ids: Vec<String>,
    pub evidence: ApplicationContextEvidence,
    /// Which applications run, when the platform keeps that record; `None` when it does not.
    pub run_state: Option<ApplicationRunState>,
    /// The application that draws the Home screen (SpringBoard, the Android launcher) when the
    /// platform knows it. It always runs, and with Home showing it is the one in front.
    pub home_application_id: Option<String>,
    pub generation: u64,
    pub sequence: u64,
    pub observed_at_monotonic_nanoseconds: u64,
}

impl ApplicationContextObservation {
    pub fn new(fields: ApplicationContextFields) -> TrailResult<Self> {
        let invalid = |message| Err(TrailError::new(TrailErrorCode::InvalidArgument, message));
        let ApplicationContextFields {
            surface,
            visible_application_ids,
            evidence,
            run_state,
            home_application_id,
            generation,
            sequence,
            observed_at_monotonic_nanoseconds,
        } = fields;
        if generation == 0 || sequence == 0 {
            return invalid("Application context generation and sequence must be positive.");
        }
        if let ApplicationSurface::Application(identifier) = &surface {
            ApplicationTarget::identifier(identifier.as_str())?;
        }
        let evidence = evidence.unwrap_or_else(|| surface.default_evidence());
        evidence.validate(&surface)?;
        let focused = surface.foreground_application_id().map(str::to_owned);
        let visible =
            visible_application_ids.unwrap_or_else(|| focused.clone().into_iter().collect());
        let unique: HashSet<&String> = visible.iter().collect();
        if !((focused.is_none() || visible.first() == focused.as_ref())
            && unique.len() == visible.len())
        {
            return invalid("Visible applications must start with the focused one, without repeats.");
        }
        for identifier in &visible {
            ApplicationTarget::identifier(identifier.as_str())?;
        }
        Ok(Self {
            surface,
            visible_application_ids: visible,
            evidence,
            run_state,
            home_application_id,
            generation,
            sequence,
            observed_at_monotonic_nanoseconds,
        })
    }

    pub fn revision(&self) -> ApplicationContextRevision {
        ApplicationContextRevision {
            generation: self.generation,
            sequence: self.sequence,
        }
    }
}
