//! When an application a launch, activation or reset brought up can be used: in front for the
//! application context, and in front for the next screen read too.

use std::sync::Arc;

use trail_application::SessionApplicationContext;
use trail_base::{RuntimeDeadlineOutcome, SharedClock, TrailResult, capability_of, with_runtime_deadline};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    ApplicationSurface, DeviceSessionConnection, PerceptionOutputConnection, PerceptionRequest, PerceptionScope,
    SessionComponentFailure,
};

static LOG: Logger = Logger::new(Area::Runtime, "application-context");

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ReadOutcome {
    Answered,
    NotYet,
    /// A failure waiting does not cure; the next read reports it to whoever asks for it.
    Unavailable,
}

pub(crate) struct LaunchReadiness;

impl LaunchReadiness {
    pub(crate) const READ_POLL_NANOSECONDS: u64 = 100_000_000;
    /// How long an app the context no longer shows in front has to come back, within the wait's
    /// deadline.
    pub(crate) const RETURN_TO_FRONT_NANOSECONDS: u64 = 1_500_000_000;

    /// Waits until `application_id` is observed in front and, on a platform that reads whatever is
    /// in front (`PerceptionScope::ForegroundSurface`), until a read answers for it. The two come
    /// from different sources there: the iOS Simulator logs an app as foreground while its process
    /// is still pending, and for up to a few seconds more the accessibility tree is still
    /// SpringBoard's, so a read right after the launch is refused `application_not_foreground`.
    ///
    /// Both waits share `timeout_nanoseconds`. Running out of it is not a failure of the launch,
    /// and neither is an app that left the front meanwhile (it crashed): the wait ends and the next
    /// read says what it finds.
    pub(crate) async fn wait(
        application_id: &str,
        relaunch: bool,
        connection: &Arc<dyn DeviceSessionConnection>,
        application_context: &SessionApplicationContext,
        timeout_nanoseconds: u64,
        clock: &SharedClock,
    ) -> TrailResult<()> {
        let deadline = clock.now().saturating_add(timeout_nanoseconds);
        let in_front = if relaunch {
            application_context.await_foreground_after_relaunch(application_id, timeout_nanoseconds).await?
        } else {
            application_context.await_foreground(application_id, timeout_nanoseconds).await?
        };
        if !in_front {
            return Ok(());
        }
        let Some(output) = capability_of::<dyn PerceptionOutputConnection, _>(connection) else { return Ok(()) };
        if output.perception_scope() != PerceptionScope::ForegroundSurface {
            return Ok(());
        }

        let request = PerceptionRequest::new(application_id)?;
        while clock.now() < deadline {
            // Bounded: a read of a busy device can outlast the whole wait.
            let reading = {
                let output = output.clone();
                let request = request.clone();
                async move { Self::read(&request, output.as_ref()).await }
            };
            let read = with_runtime_deadline(deadline, clock.clone(), reading).await;
            if read != RuntimeDeadlineOutcome::Completed(ReadOutcome::NotYet) {
                return Ok(());
            }

            match &application_context.snapshot().surface {
                ApplicationSurface::Application(identifier) if identifier == application_id => {}
                ApplicationSurface::SystemUi { .. } | ApplicationSurface::Unknown => {}
                ApplicationSurface::Application(_) | ApplicationSurface::Home => {
                    // Gone from the front, or the context still trails the relaunch that ended the
                    // previous process: a fresh read tells which.
                    let remaining = deadline.saturating_sub(clock.now());
                    if !application_context
                        .confirm_foreground_within(application_id, Self::RETURN_TO_FRONT_NANOSECONDS.min(remaining))
                        .await
                    {
                        LOG.debug(
                            "Launched application left the front before it could be read",
                            &[("applicationId", LogValue::hash(application_id))],
                        );
                        return Ok(());
                    }
                }
            }
            let next = clock.now().saturating_add(Self::READ_POLL_NANOSECONDS);
            clock.sleep_until(next.min(deadline)).await;
        }
        Ok(())
    }

    async fn read(request: &PerceptionRequest, output: &dyn PerceptionOutputConnection) -> ReadOutcome {
        match output.capture_perception(request).await {
            Ok(_) => ReadOutcome::Answered,
            Err(error) => {
                let transient = error.is_transient_read_failure();
                LOG.debug(
                    "Launched application not readable yet",
                    &[
                        ("applicationId", LogValue::hash(&request.application_id)),
                        ("retries", LogValue::public(if transient { "true" } else { "false" })),
                        ("error", LogValue::error(&error)),
                    ],
                );
                if transient { ReadOutcome::NotYet } else { ReadOutcome::Unavailable }
            }
        }
    }
}
