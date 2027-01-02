//! The applications of a lease's device: the list, icons, the application context and the
//! changes (select, install, uninstall, launch, activate, terminate, reset, clear data, open URL).

use std::cmp::Ordering;
use std::path::Path;

use tokio_util::sync::CancellationToken;
use trail_application::{
    ApplicationConnection, ApplicationContextSnapshot, ApplicationContextSnapshotStream, ApplicationDetails,
    ApplicationExport, ApplicationIcon, ApplicationLaunchOptions, ApplicationList, ApplicationOperation,
    ApplicationOperationReceipt,
};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{ApplicationSelectionKey, ApplicationTarget};
use unicode_normalization::UnicodeNormalization;
use unicode_normalization::char::is_combining_mark;

use super::mutations::{ApplicationSelectionUpdate, SessionMutationCompletion, SessionMutationValue};
use super::{LeaseIdentity, SessionSlot, cancellation_error};
use crate::session::launch_readiness::LaunchReadiness;

/// How long a launch, activation or reset waits for its application to be usable in front.
const FOREGROUND_CONFIRMATION_TIMEOUT_NANOSECONDS: u64 = 5_000_000_000;

fn application_unavailable() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "Application control is unavailable for this Session.")
        .detail("capability", "application")
}

fn application_context_unavailable() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "The Session does not expose application context.")
        .detail("capability", "applicationContext")
}

fn validate_application_id(application_id: &str) -> TrailResult<()> {
    if application_id.trim().is_empty() || application_id.len() > 255 {
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Application identifier is invalid.")
            .detail("field", "applicationId"));
    }
    Ok(())
}

/// Whether `url` starts with a scheme (`ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ) ":"`).
fn has_scheme(url: &str) -> bool {
    let Some((scheme, _)) = url.split_once(':') else { return false };
    let mut characters = scheme.chars();
    characters.next().is_some_and(|first| first.is_ascii_alphabetic())
        && characters.all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.'))
}

/// Names in the order a person reads them in a list: letters before their accented forms, case
/// ignored.
fn localized_case_insensitive_order(lhs: &str, rhs: &str) -> Ordering {
    fn base(text: &str) -> String {
        text.nfd().filter(|&c| !is_combining_mark(c)).flat_map(char::to_lowercase).collect()
    }
    fn folded(text: &str) -> String {
        text.nfc().flat_map(char::to_lowercase).collect()
    }
    base(lhs).cmp(&base(rhs)).then_with(|| folded(lhs).cmp(&folded(rhs)))
}

/// Runs `operation` unless the generation retires first; a retirement ends it as cancelled.
async fn unless_retired<F: Future<Output = TrailResult<()>>>(
    cancelled: &CancellationToken,
    operation: F,
) -> TrailResult<()> {
    tokio::select! {
        biased;
        () = cancelled.cancelled() => Err(cancellation_error()),
        outcome = operation => outcome,
    }
}

impl SessionSlot {
    fn resolved_application_id(&self, requested: Option<&str>, lease: &LeaseIdentity) -> TrailResult<String> {
        if let Some(requested) = requested {
            validate_application_id(requested)?;
            return Ok(requested.to_owned());
        }
        self.lock().selections.get(&lease.selection).cloned().ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::InvalidArgument,
                "An application identifier or prior application selection is required.",
            )
            .detail("field", "applicationId")
        })
    }

    fn application_receipt(
        &self,
        operation: ApplicationOperation,
        application_id: Option<String>,
        completion: SessionMutationCompletion,
    ) -> ApplicationOperationReceipt {
        ApplicationOperationReceipt {
            operation,
            device_id: self.device_id.clone(),
            application_id,
            selected_application_id: completion.selected_application_id,
            session_id: completion.receipt.session_id,
            generation: completion.receipt.generation,
            sequence: completion.receipt.sequence,
        }
    }

    pub(crate) async fn list_applications(&self, lease: &LeaseIdentity) -> TrailResult<ApplicationList> {
        let output = self.output_in::<dyn ApplicationConnection>(&self.lock(), lease, application_unavailable)?;
        let read = async {
            let mut applications = output.output.list_installed_applications().await?;
            let selected_application_id = {
                let state = self.lock();
                self.completed_output_in(&state, lease, &output.token)?;
                state.selections.get(&lease.selection).cloned()
            };
            applications.sort_by(|lhs, rhs| {
                lhs.is_system.cmp(&rhs.is_system).then_with(|| localized_case_insensitive_order(&lhs.name, &rhs.name))
            });
            Ok(ApplicationList { applications, selected_application_id })
        };
        read.await.map_err(|error| self.handle_output_failure(error, &output.token, &output.owner))
    }

    pub(crate) async fn application_icon(
        &self,
        application_id: &str,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationIcon> {
        if application_id.trim().is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Application icon lookup requires an application identifier.",
            )
            .detail("field", "applicationId"));
        }
        let output = self.output_in::<dyn ApplicationConnection>(&self.lock(), lease, application_unavailable)?;
        let read = async {
            let icon = output.output.application_icon(application_id).await?;
            if icon.descriptor.application_id != application_id {
                return Err(TrailError::new(
                    TrailErrorCode::ProtocolMismatch,
                    "The Application provider returned an icon for a different application.",
                )
                .detail("requestedApplicationId", application_id)
                .detail("receivedApplicationId", icon.descriptor.application_id.as_str()));
            }
            self.validate_completed_output(lease, &output.token)?;
            Ok(icon)
        };
        read.await.map_err(|error| self.handle_output_failure(error, &output.token, &output.owner))
    }

    pub(crate) fn application_context_snapshot(
        &self,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationContextSnapshot> {
        let state = self.lock();
        let (context, _) = self.ready_lease(&state, lease)?;
        let Some(application_context) = &context.application_context else {
            return Err(application_context_unavailable());
        };
        Ok(application_context.snapshot_for(&lease.selection))
    }

    pub(crate) fn observe_application_context(
        &self,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationContextSnapshotStream> {
        let state = self.lock();
        let (context, _) = self.ready_lease(&state, lease)?;
        let Some(application_context) = &context.application_context else {
            return Err(application_context_unavailable());
        };
        Ok(application_context.observe_snapshots_for(&lease.selection))
    }

    pub(crate) async fn select_application(
        &self,
        application_id: &str,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationOperationReceipt> {
        validate_application_id(application_id)?;
        let output = self.output_in::<dyn ApplicationConnection>(&self.lock(), lease, application_unavailable)?;
        let (connection, application_context) = (output.output, output.application_context);
        let selected = application_id.to_owned();
        let selection = lease.selection.clone();
        let completion = self
            .enqueue_mutation(lease, "application.select", false, false, move |_| async move {
                if !connection.is_application_installed(&selected).await? {
                    return Err(TrailError::new(
                        TrailErrorCode::ApplicationNotInstalled,
                        "The application is not installed on the selected device.",
                    )
                    .detail("applicationId", selected.as_str()));
                }
                if let Some(application_context) = &application_context {
                    application_context.select_for(&ApplicationTarget::Identifier(selected.clone()), &selection)?;
                }
                Ok(SessionMutationValue::ApplicationSelection(ApplicationSelectionUpdate::Select(selected)))
            })
            .await?;
        Ok(self.application_receipt(ApplicationOperation::Select, Some(application_id.to_owned()), completion))
    }

    pub(crate) async fn install_application(
        &self,
        bundle: &Path,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationOperationReceipt> {
        let connection =
            self.output_in::<dyn ApplicationConnection>(&self.lock(), lease, application_unavailable)?.output;
        let bundle = bundle.to_path_buf();
        let completion = self
            .enqueue_mutation(lease, "application.install", false, false, move |_| async move {
                Ok(SessionMutationValue::InstalledApplication(connection.install_application(&bundle).await?))
            })
            .await?;
        let installed_application_id = match &completion.value {
            SessionMutationValue::InstalledApplication(application_id) => application_id.clone(),
            _ => None,
        };
        Ok(self.application_receipt(ApplicationOperation::Install, installed_application_id, completion))
    }

    pub(crate) async fn uninstall_application(
        &self,
        application_id: &str,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationOperationReceipt> {
        validate_application_id(application_id)?;
        let output = self.output_in::<dyn ApplicationConnection>(&self.lock(), lease, application_unavailable)?;
        let (connection, application_context) = (output.output, output.application_context);
        let uninstalled = application_id.to_owned();
        let selection = lease.selection.clone();
        let completion = self
            .enqueue_mutation(lease, "application.uninstall", false, false, move |_| async move {
                connection.uninstall_application(&uninstalled).await?;
                if let Some(application_context) = &application_context {
                    application_context.clear_selection_for(&uninstalled, &selection);
                }
                Ok(SessionMutationValue::ApplicationSelection(ApplicationSelectionUpdate::ClearIfMatching(uninstalled)))
            })
            .await?;
        Ok(self.application_receipt(ApplicationOperation::Uninstall, Some(application_id.to_owned()), completion))
    }

    pub(crate) async fn launch_application(
        &self,
        requested: Option<&str>,
        mut options: ApplicationLaunchOptions,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationOperationReceipt> {
        let application_id = self.resolved_application_id(requested, lease)?;
        let output = self.output_in::<dyn ApplicationConnection>(&self.lock(), lease, application_unavailable)?;
        let (connection, session_connection, application_context) =
            (output.output, output.connection, output.application_context);
        let clock = self.clock.clone();
        let launched = application_id.clone();
        let selection = lease.selection.clone();
        let completion = self
            .enqueue_mutation(lease, "application.launch", false, false, move |context| async move {
                let relaunch = options.relaunch;
                if relaunch
                    && let Some(application_context) = &application_context
                    && application_context.expect_relaunch(&launched)
                {
                    // In two steps, to know which process a late notice is about.
                    connection.terminate_application(&launched).await?;
                    application_context.relaunch_terminated();
                    options.relaunch = false;
                }
                connection.launch_application(&launched, options).await?;
                if let Some(application_context) = &application_context {
                    unless_retired(
                        &context.cancelled,
                        LaunchReadiness::wait(
                            &launched,
                            relaunch,
                            &session_connection,
                            application_context,
                            FOREGROUND_CONFIRMATION_TIMEOUT_NANOSECONDS,
                            &clock,
                        ),
                    )
                    .await?;
                    let target = ApplicationTarget::Identifier(launched.clone());
                    application_context.select_for(&target, &selection)?;
                    if selection != ApplicationSelectionKey::Shared {
                        application_context.select_for(&target, &ApplicationSelectionKey::Shared)?;
                    }
                }
                Ok(SessionMutationValue::ApplicationSelection(ApplicationSelectionUpdate::SelectAfterLaunch(launched)))
            })
            .await?;
        Ok(self.application_receipt(ApplicationOperation::Launch, Some(application_id), completion))
    }

    pub(crate) async fn activate_application(
        &self,
        requested: Option<&str>,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationOperationReceipt> {
        let application_id = self.resolved_application_id(requested, lease)?;
        let output = self.output_in::<dyn ApplicationConnection>(&self.lock(), lease, application_unavailable)?;
        let (connection, session_connection, application_context) =
            (output.output, output.connection, output.application_context);
        let clock = self.clock.clone();
        let activated = application_id.clone();
        let selection = lease.selection.clone();
        let completion = self
            .enqueue_mutation(lease, "application.activate", false, false, move |context| async move {
                connection.activate_application(&activated).await?;
                if let Some(application_context) = &application_context {
                    unless_retired(
                        &context.cancelled,
                        LaunchReadiness::wait(
                            &activated,
                            false,
                            &session_connection,
                            application_context,
                            FOREGROUND_CONFIRMATION_TIMEOUT_NANOSECONDS,
                            &clock,
                        ),
                    )
                    .await?;
                    application_context.select_for(&ApplicationTarget::Identifier(activated.clone()), &selection)?;
                }
                Ok(SessionMutationValue::ApplicationSelection(ApplicationSelectionUpdate::Select(activated)))
            })
            .await?;
        Ok(self.application_receipt(ApplicationOperation::Activate, Some(application_id), completion))
    }

    pub(crate) async fn terminate_application(
        &self,
        requested: Option<&str>,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationOperationReceipt> {
        let application_id = self.resolved_application_id(requested, lease)?;
        let connection =
            self.output_in::<dyn ApplicationConnection>(&self.lock(), lease, application_unavailable)?.output;
        let terminated = application_id.clone();
        let completion = self
            .enqueue_mutation(lease, "application.terminate", false, false, move |_| async move {
                connection.terminate_application(&terminated).await?;
                Ok(SessionMutationValue::None)
            })
            .await?;
        Ok(self.application_receipt(ApplicationOperation::Terminate, Some(application_id), completion))
    }

    pub(crate) async fn clear_application_data(
        &self,
        requested: Option<&str>,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationOperationReceipt> {
        let application_id = self.resolved_application_id(requested, lease)?;
        let connection =
            self.output_in::<dyn ApplicationConnection>(&self.lock(), lease, application_unavailable)?.output;
        let cleared = application_id.clone();
        let completion = self
            .enqueue_mutation(lease, "application.clear_data", false, false, move |_| async move {
                connection.clear_application_data(&cleared).await?;
                Ok(SessionMutationValue::None)
            })
            .await?;
        Ok(self.application_receipt(ApplicationOperation::ClearData, Some(application_id), completion))
    }

    pub(crate) async fn application_details(
        &self,
        requested: Option<&str>,
        include_data_size: bool,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationDetails> {
        let application_id = self.resolved_application_id(requested, lease)?;
        let output = self.output_in::<dyn ApplicationConnection>(&self.lock(), lease, application_unavailable)?;
        let read = async {
            let details = output.output.application_details(&application_id, include_data_size).await?;
            self.validate_completed_output(lease, &output.token)?;
            Ok(details)
        };
        read.await.map_err(|error| self.handle_output_failure(error, &output.token, &output.owner))
    }

    pub(crate) async fn export_application(
        &self,
        requested: Option<&str>,
        directory: &Path,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationExport> {
        let application_id = self.resolved_application_id(requested, lease)?;
        let output = self.output_in::<dyn ApplicationConnection>(&self.lock(), lease, application_unavailable)?;
        let read = async {
            let files = output.output.export_application(&application_id, directory).await?;
            self.validate_completed_output(lease, &output.token)?;
            Ok(ApplicationExport {
                application_id: application_id.clone(),
                files: files.iter().map(|file| file.to_string_lossy().into_owned()).collect(),
            })
        };
        read.await.map_err(|error| self.handle_output_failure(error, &output.token, &output.owner))
    }

    pub(crate) async fn reset_application(
        &self,
        requested: Option<&str>,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationOperationReceipt> {
        let application_id = self.resolved_application_id(requested, lease)?;
        let output = self.output_in::<dyn ApplicationConnection>(&self.lock(), lease, application_unavailable)?;
        let (connection, session_connection, application_context) =
            (output.output, output.connection, output.application_context);
        let clock = self.clock.clone();
        let reset = application_id.clone();
        let selection = lease.selection.clone();
        let completion = self
            .enqueue_mutation(lease, "application.reset", false, false, move |context| async move {
                connection.reset_application(&reset).await?;
                if let Some(application_context) = &application_context {
                    unless_retired(
                        &context.cancelled,
                        LaunchReadiness::wait(
                            &reset,
                            false,
                            &session_connection,
                            application_context,
                            FOREGROUND_CONFIRMATION_TIMEOUT_NANOSECONDS,
                            &clock,
                        ),
                    )
                    .await?;
                    application_context.select_for(&ApplicationTarget::Identifier(reset.clone()), &selection)?;
                }
                Ok(SessionMutationValue::ApplicationSelection(ApplicationSelectionUpdate::Select(reset)))
            })
            .await?;
        Ok(self.application_receipt(ApplicationOperation::Reset, Some(application_id), completion))
    }

    pub(crate) async fn perform_notification(
        &self,
        operation: trail_application::NotificationOperation,
        lease: &LeaseIdentity,
    ) -> TrailResult<Option<bool>> {
        let output = self.output_in::<dyn ApplicationConnection>(&self.lock(), lease, application_unavailable)?;
        let (connection, application_context) = (output.output, output.application_context);
        let selection = lease.selection.clone();
        let label = match &operation {
            trail_application::NotificationOperation::SendPush(message) => {
                validate_application_id(&message.application_id)?;
                "application.send_push"
            }
            trail_application::NotificationOperation::OpenNotifications => "device.open_notifications",
        };
        let completion = self
            .enqueue_mutation(lease, label, false, false, move |_| async move {
                let permission = connection.perform_notification(&operation).await?;
                if matches!(operation, trail_application::NotificationOperation::OpenNotifications) {
                    // Expanding the shade doesn't switch activities. Confirm window focus before
                    // reporting success and publish the change to application-context observers.
                    let context = application_context.ok_or_else(application_context_unavailable)?;
                    let owner = "com.android.systemui";
                    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
                    loop {
                        let snapshot = context.operation_snapshot(&selection, Some(owner)).await?;
                        if matches!(snapshot.surface, trail_runtime::ApplicationSurface::SystemUi { owner: Some(ref app) } if app == owner) {
                            return Ok(SessionMutationValue::NotificationPermission(None));
                        }
                        if tokio::time::Instant::now() >= deadline {
                            break;
                        }
                        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
                    }
                    return Err(TrailError::new(TrailErrorCode::ActionOutcomeUnknown, "Android did not confirm that the notification shade opened. Check the screen."));
                }
                Ok(SessionMutationValue::NotificationPermission(permission))
            })
            .await?;
        let SessionMutationValue::NotificationPermission(permission) = completion.value else {
            return Err(TrailError::new(TrailErrorCode::Internal, "The notification operation has no result."));
        };
        Ok(permission)
    }

    pub(crate) async fn open_application_url(
        &self,
        url: &str,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationOperationReceipt> {
        if url.is_empty() || !has_scheme(url) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Application URL must be absolute and include a scheme.",
            )
            .detail("field", "url"));
        }
        let connection =
            self.output_in::<dyn ApplicationConnection>(&self.lock(), lease, application_unavailable)?.output;
        let opened = url.to_owned();
        let completion = self
            .enqueue_mutation(lease, "application.open_url", false, false, move |_| async move {
                connection.open_application_url(&opened).await?;
                Ok(SessionMutationValue::None)
            })
            .await?;
        Ok(self.application_receipt(ApplicationOperation::OpenUrl, None, completion))
    }
}
