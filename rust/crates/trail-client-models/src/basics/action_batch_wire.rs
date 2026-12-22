//! Action batch answers as client models.

use super::*;

fn invalid(field: &str) -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::ProtocolMismatch,
        "The daemon returned an invalid action batch.",
    )
    .with_details(vec![TrailErrorDetail::new("field", field)])
}

impl TryFrom<trail_api::ActionBatchStepResult> for TrailActionBatchStepResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ActionBatchStepResult) -> Result<Self, Self::Error> {
        let verdict = TrailActionBatchStepVerdict::from_raw(source.verdict.as_str())
            .ok_or_else(|| invalid("steps.verdict"))?;
        Ok(Self {
            index: source.index,
            title: source.title,
            tool: source.tool,
            summary: source.summary,
            verdict,
            code: source.code,
            message: source.message,
            duration_milliseconds: source.duration_milliseconds,
            effect_uncertain: source.effect_uncertain,
            note: source.note,
        })
    }
}

impl TryFrom<trail_api::ActionBatchResult> for TrailActionBatchResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ActionBatchResult) -> Result<Self, Self::Error> {
        let verdict = TrailActionBatchVerdict::from_raw(source.verdict.as_str())
            .ok_or_else(|| invalid("verdict"))?;
        let time = |text: &str, field: &str| Timestamp::parse(text).ok_or_else(|| invalid(field));
        let started_at = time(&source.started_at, "startedAt")?;
        let finished_at = source
            .finished_at
            .as_deref()
            .map(|text| time(text, "finishedAt"))
            .transpose()?;
        // The last step that ran decides whether the screen after it may be one a dismissed
        // system dialog returned to.
        let tapped = source
            .steps
            .iter()
            .rev()
            .find(|step| step.verdict.as_str() != "skipped")
            .is_some_and(|step| step.tool == "tap");
        let steps = source
            .steps
            .into_iter()
            .map(TrailActionBatchStepResult::try_from)
            .collect::<Result<_, _>>()?;
        let synchronization = source
            .synchronization
            .map(|result| {
                let target = result
                    .baseline
                    .as_ref()
                    .filter(|_| tapped)
                    .map(|baseline| baseline.application_id.clone());
                synchronization_result(result, target.as_deref())
            })
            .transpose()?;
        Ok(Self {
            batch_id: source.batch_id,
            device_id: source.device_id,
            verdict,
            started_at,
            finished_at,
            stopped_at: source.stopped_at,
            steps,
            synchronization,
        })
    }
}

impl TryFrom<trail_api::ActionBatchDetail> for TrailActionBatchDetail {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ActionBatchDetail) -> Result<Self, Self::Error> {
        let result = source.result.try_into()?;
        let steps = source
            .steps
            .iter()
            .map(serde_json::to_value)
            .collect::<Result<_, _>>()
            .map_err(|_| invalid("steps"))?;
        Ok(Self { result, steps })
    }
}
