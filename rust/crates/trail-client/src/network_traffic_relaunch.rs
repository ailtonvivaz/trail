//! Relaunching an app so a proxy traffic attaches to it, then waiting until the traffic intercepts.
//! One algorithm for every client.

use std::future::Future;
use std::time::Duration;

use futures_util::{Stream, StreamExt as _};
use trail_api::{NetworkTrafficStateResponse as State, NetworkTrafficStateResponseLifecycle as Lifecycle};
use trail_base::SharedClock;

use crate::{TrailClientError, TrailClientErrorCode, TrailClientResult};

pub struct NetworkTrafficRelaunch;

impl NetworkTrafficRelaunch {
    /// How long the relaunched application has to attach.
    pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(10);

    /// Relaunches through `relaunch`, then follows `readings` (the daemon's `networkTraffic`
    /// observation: the daemon reads, the client only listens) until the traffic of `application_id`
    /// is intercepting and not refuted by verification. Fails when the traffic ends, moves to another
    /// application, or does not intercept within `timeout`; then one finite read through `state`
    /// decides. `readings` must already be listening, so an attachment that lands during the relaunch
    /// is not missed.
    pub async fn run<S, F>(
        application_id: &str,
        relaunch: impl Future<Output = TrailClientResult<()>>,
        readings: S,
        state: F,
        timeout: Duration,
        clock: &SharedClock,
    ) -> TrailClientResult<State>
    where
        S: Stream<Item = TrailClientResult<State>>,
        F: Future<Output = TrailClientResult<State>>,
    {
        relaunch.await?;
        let follow = async {
            let mut readings = std::pin::pin!(readings);
            while let Some(current) = readings.next().await {
                let current = current?;
                if decide(&current, application_id)? {
                    return Ok::<_, TrailClientError>(Some(current));
                }
            }
            Ok(None)
        };
        let followed = tokio::select! {
            biased;
            result = follow => result?,
            () = clock.sleep_for(timeout) => None,
        };
        if let Some(followed) = followed {
            return Ok(followed);
        }
        let last = state.await?;
        if decide(&last, application_id)? {
            return Ok(last);
        }
        Err(with_lifecycle(
            TrailClientError::new(
                TrailClientErrorCode::Timeout,
                "The relaunched application did not attach to the Network traffic.",
            )
            .retryable(true),
            &last,
        ))
    }
}

fn with_lifecycle(error: TrailClientError, state: &State) -> TrailClientError {
    let error = error.detail("lifecycle", state.lifecycle.as_str());
    match &state.reason {
        Some(reason) => error.detail("reason", reason.to_string()),
        None => error,
    }
}

/// True when `current` is the attached traffic; an error when it can no longer become one.
fn decide(current: &State, application_id: &str) -> TrailClientResult<bool> {
    if let Some(owner) = &current.application_id
        && owner != application_id
    {
        return Err(TrailClientError::new(
            TrailClientErrorCode::ApplicationContextChanged,
            "The Network traffic now belongs to another application.",
        )
        .detail("expectedApplicationId", application_id)
        .detail("applicationId", owner.clone()));
    }
    match current.lifecycle {
        Lifecycle::Intercepting if current.verified != Some(false) => Ok(true),
        Lifecycle::Off | Lifecycle::Stopping | Lifecycle::Failed => Err(with_lifecycle(
            TrailClientError::new(
                TrailClientErrorCode::CapabilityUnavailable,
                "The Network traffic ended while the application relaunched.",
            ),
            current,
        )),
        Lifecycle::Intercepting | Lifecycle::Starting | Lifecycle::ReattachRequired => Ok(false),
    }
}
