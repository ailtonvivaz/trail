use crate::regional::{
    RegionalApplyReceipt, RegionalChanges, RegionalEffect, RegionalMutationResult, RegionalPreviewResult,
    RegionalSettings, RegionalSettingsResult, RegionalValidation,
};
use crate::toolbox::{ToolProvider, ToolSessionContext, TrailToolbox, ordered};
use async_trait::async_trait;
use std::sync::Arc;
use std::time::Duration;
use trail_application::ApplicationLaunchOptions;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::ApplicationPresence;
use trail_session::DeviceSessionAccess;

static LOG: Logger = Logger::new(Area::Tools, "regional");

/// Native access to a device's language, region, time zone and time.
///
/// Providers read the settings from the device every time (the device's own Settings, the CLI or an
/// agent may change them) and apply an already validated, normalized change set as one step,
/// restarting the home screen when the platform needs it. Reopening the app under test is the
/// toolbox's, after the ordered mutation: a launch is itself an ordered mutation of the Session.
#[async_trait]
pub trait RegionalToolProvider: ToolProvider {
    async fn regional_settings(&self, context: &ToolSessionContext) -> TrailResult<RegionalSettings>;

    /// Refuses what this device cannot take, from what `current` already says of it (its
    /// capabilities and lists), before anything is written. `apply_regional_changes` runs the same
    /// rules and the toolbox's preview (`--dry-run`) calls this, so a preview never promises what the
    /// change refuses. `changes` are normalized and hold only what differs from the device. A
    /// platform whose only limits are the capabilities (`RegionalValidation::validated`) has nothing
    /// more to refuse.
    fn validate_regional_changes(&self, _changes: &RegionalChanges, _current: &RegionalSettings) -> TrailResult<()> {
        Ok(())
    }

    /// Applies `changes` (validated against `current`, nothing unchanged left in them) and reports
    /// whether it restarted the home screen, which ends the apps that were running.
    async fn apply_regional_changes(
        &self,
        changes: &RegionalChanges,
        current: &RegionalSettings,
        context: &ToolSessionContext,
    ) -> TrailResult<RegionalProviderOutcome>;
}

/// What a provider did to the device beyond the settings themselves.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct RegionalProviderOutcome {
    pub restarted_home_screen: bool,
    /// The provider already reopened this app as part of applying the change.
    pub relaunched_application: bool,
}

impl RegionalProviderOutcome {
    pub const IMMEDIATE: Self = Self { restarted_home_screen: false, relaunched_application: false };
}

impl TrailToolbox {
    pub async fn regional_settings(&self, access: &DeviceSessionAccess) -> TrailResult<RegionalSettingsResult> {
        let context = ToolSessionContext::new(access);
        let settings = self.regional_provider(&context)?.regional_settings(&context).await?;
        Ok(RegionalSettingsResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            settings,
        })
    }

    /// What applying `changes` would do, without touching the device: validates them, drops what
    /// the device already has and predicts the effect. The Desktop's footer, the CLI's `--dry-run`
    /// and the MCP tool all read it from here.
    pub async fn preview_regional_changes(
        &self,
        changes: &RegionalChanges,
        access: &DeviceSessionAccess,
    ) -> TrailResult<RegionalPreviewResult> {
        let context = ToolSessionContext::new(access);
        let provider = self.regional_provider(&context)?;
        let settings = provider.regional_settings(&context).await?;
        let pending = drop_unchanged(RegionalValidation::validated(changes, &settings.capabilities)?, &settings);
        // What the device refuses on apply (a region it does not list for the language, a time zone
        // it does not let Trail change…) is refused here too, by the provider's own rules.
        let effect = if pending.is_empty() {
            RegionalEffect::IMMEDIATE
        } else {
            provider.validate_regional_changes(&pending, &settings)?;
            RegionalEffect::predict(&settings, &pending)
        };
        Ok(RegionalPreviewResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            settings,
            pending,
            effect,
        })
    }

    /// Validates and applies `changes` as one ordered mutation, reopens the selected app when the
    /// change needs it and the app was running, then reads the settings back. A change set equal to
    /// what the device already has touches nothing.
    ///
    /// `relaunch_arguments` are the launch arguments the app reopens with (the Desktop keeps them
    /// per app; the CLI and MCP pass their own).
    pub async fn apply_regional_changes(
        &self,
        changes: &RegionalChanges,
        relaunch_arguments: Vec<String>,
        access: &DeviceSessionAccess,
    ) -> TrailResult<RegionalMutationResult> {
        let context = ToolSessionContext::new(access);
        let provider = self.regional_provider(&context)?;
        let current = provider.regional_settings(&context).await?;
        let pending = drop_unchanged(RegionalValidation::validated(changes, &current.capabilities)?, &current);
        let result = |settings, pending, effect, receipt| RegionalMutationResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            settings,
            pending,
            effect,
            receipt,
        };
        if pending.is_empty() {
            return Ok(result(current, pending, RegionalEffect::IMMEDIATE, RegionalApplyReceipt::IMMEDIATE));
        }
        let effect = RegionalEffect::predict(&current, &pending);
        let running = if effect.relaunches_application { running_selected_application(access) } else { None };
        let (tool, session, applied) = (provider.clone(), context.clone(), pending.clone());
        let outcome = ordered(access, "tools.regional.apply", move || async move {
            tool.apply_regional_changes(&applied, &current, &session).await
        })
        .await?
        .ok_or_else(|| {
            TrailError::new(TrailErrorCode::ActionOutcomeUnknown, "The regional change ran but reported no outcome.")
        })?;
        let relaunched_application_id = match running {
            Some(application_id) if outcome.relaunched_application => Some(application_id),
            Some(application_id) => relaunch(application_id, relaunch_arguments, access).await,
            None => None,
        };
        let settings = provider.regional_settings(&context).await?;
        let receipt =
            RegionalApplyReceipt { restarted_home_screen: outcome.restarted_home_screen, relaunched_application_id };
        Ok(result(settings, pending, effect, receipt))
    }

    fn regional_provider(&self, context: &ToolSessionContext) -> TrailResult<Arc<dyn RegionalToolProvider>> {
        let (_, provider) = self.tool::<dyn RegionalToolProvider>(context, |base| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Tool provider does not implement language, region and time.",
            )
            .detail("providerId", base.provider_id())
            .detail("capability", "regional")
        })?;
        Ok(provider)
    }
}

/// Reopens `application_id`; the settings are already applied, so a failure is reported as "not
/// reopened" (`None`) instead of failing the change. One retry: a home screen that just restarted
/// can refuse the first launch.
async fn relaunch(application_id: String, arguments: Vec<String>, access: &DeviceSessionAccess) -> Option<String> {
    let options = ApplicationLaunchOptions { relaunch: true, arguments };
    for attempt in 1..=2 {
        match access.launch_application(Some(&application_id), options.clone()).await {
            Ok(_) => return Some(application_id),
            Err(error) => LOG.notice(
                "Could not reopen the app after a regional change",
                &[
                    ("app", LogValue::hash(&application_id)),
                    ("attempt", LogValue::public(attempt)),
                    ("cause", LogValue::error(&error)),
                ],
            ),
        }
        if attempt == 1 {
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
    }
    None
}

/// The selected app when it is running (on screen or in the background); `None` when none is
/// selected, it is not running, or the Session cannot tell.
fn running_selected_application(access: &DeviceSessionAccess) -> Option<String> {
    let snapshot = match access.application_context_snapshot() {
        Ok(snapshot) => snapshot,
        Err(error) => {
            LOG.debug(
                "No application context; the app will not reopen",
                &[("device", LogValue::id(access.device_id().as_str())), ("cause", LogValue::error(&error))],
            );
            return None;
        }
    };
    let application_id = snapshot.selected_application_id?;
    let presence = snapshot
        .application_presence
        .filter(|presence| presence.target_application_id.as_deref() == Some(application_id.as_str()))
        .map(|presence| presence.presence);
    match presence {
        Some(
            ApplicationPresence::Foreground
            | ApplicationPresence::Visible
            | ApplicationPresence::Obscured
            | ApplicationPresence::Background,
        ) => Some(application_id),
        // Unknown is not proof the app ran: reopening it would start an app nobody opened.
        Some(ApplicationPresence::NotRunning | ApplicationPresence::Unknown) | None => {
            LOG.debug(
                "Selected app not known to run; not reopening",
                &[
                    ("app", LogValue::hash(&application_id)),
                    ("presence", LogValue::private(presence.map_or("none", |presence| presence.as_str()))),
                ],
            );
            None
        }
    }
}

/// Keeps only what differs from the device, so an unchanged field never restarts anything.
pub(crate) fn drop_unchanged(changes: RegionalChanges, current: &RegionalSettings) -> RegionalChanges {
    RegionalChanges {
        languages: changes.languages.filter(|languages| *languages != current.languages),
        region: changes.region.filter(|region| Some(region) != current.region.as_ref()),
        time_zone: changes.time_zone.filter(|time_zone| *time_zone != current.time_zone),
        clock: changes.clock.filter(|clock| *clock != current.clock),
    }
}
