//! Synchronization waits, element waits, scroll and observation references.

use std::borrow::Cow;

use trail_api as api;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{
    AgentPerceptionProjector, ElementMatchKind, ElementWaitCondition, ElementWaitOutcome, ElementWaitState,
    ElementWaitUntil, InputCompletionPolicy, InputCompletionPolicyFields, ObservationReference, PerceptionSnapshot,
    ScreenStreamEpoch, ScrollDirection, ScrollOutcome, ScrollRequest, ScrollResult, SynchronizationMode,
    SynchronizationResult, SynchronizationSignal, SynchronizationTerminal, SynchronizationWaitRequest,
    VisualObservationReference, includes_semantic, includes_visual, synchronization_limits,
};

use crate::core::errors::error_code;
use crate::core::input::element_query;
use crate::core::mapping::{clamped, exact_int, same_variants};
use crate::core::metadata::metadata;
use crate::core::perception::{perception_role, perception_snapshot, screen_reader_expectation, screen_reader_state};
use crate::core::screen::screen_rect;

pub fn synchronization_wait_request(
    source: &api::SynchronizationWaitRequest,
) -> TrailResult<SynchronizationWaitRequest> {
    wait_request(source, false)
}

pub(super) fn wait_request(
    source: &api::SynchronizationWaitRequest,
    inherits_scenario_timeout: bool,
) -> TrailResult<SynchronizationWaitRequest> {
    SynchronizationWaitRequest::new(
        source.application_id.clone(),
        completion_policy(&source.policy, inherits_scenario_timeout)?,
        source.baseline.as_ref().map(observation_reference).transpose()?,
        source.visual_baseline.as_ref().map(visual_observation_reference).transpose()?,
        source.element.as_ref().map(element_wait_condition).transpose()?,
    )
}

pub fn full_page_request(source: &api::FullPageScreenshotRequest) -> TrailResult<ScrollRequest> {
    ScrollRequest::new(
        source.application_id.clone(),
        None,
        ScrollDirection::Down,
        source.within.as_ref().map(element_query).transpose()?,
        source.max_pages.map_or(10, |count| u32::try_from(count).unwrap_or(0)),
        source.timeout_ms.map_or(30_000, |ms| u64::try_from(ms).unwrap_or(0)),
        None,
    )
}

pub fn scroll_request(source: &api::ScrollRequest) -> TrailResult<ScrollRequest> {
    let direction = source.direction.map_or(ScrollDirection::Auto, scroll_direction);
    ScrollRequest::new(
        source.application_id.clone(),
        source.until.as_ref().map(element_wait_condition).transpose()?,
        direction,
        source.within.as_ref().map(element_query).transpose()?,
        // A count outside `u32` is outside the accepted range too.
        source.max_swipes.map_or(ScrollRequest::DEFAULT_MAX_SWIPES, |count| {
            u32::try_from(count).unwrap_or(if count < 0 { 0 } else { u32::MAX })
        }),
        source
            .timeout_ms
            .map_or(ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS, |timeout| u64::try_from(timeout).unwrap_or(0)),
        source.expect_screen_reader.map(screen_reader_expectation),
    )
}

pub fn scroll_response(
    source: &ScrollResult,
    device_id: &DeviceId,
    correlation_id: &str,
    version: api::ProtocolVersion,
    perception_projection: api::PerceptionProjection,
) -> TrailResult<api::ScrollResponse> {
    Ok(api::ScrollResponse {
        device_id: device_id.as_str().to_owned(),
        application_id: source.application_id.clone(),
        scroll: scroll_outcome(&source.outcome),
        element: source.element.as_ref().map(element_wait_outcome),
        terminal_snapshot: source
            .terminal_snapshot
            .as_deref()
            .map(|snapshot| perception_snapshot(&projected(snapshot, perception_projection), correlation_id, version))
            .transpose()?,
        screen_reader: source.screen_reader.as_ref().map(screen_reader_state),
        metadata: metadata(correlation_id, version),
    })
}

fn projected(snapshot: &PerceptionSnapshot, projection: api::PerceptionProjection) -> Cow<'_, PerceptionSnapshot> {
    if projection == api::PerceptionProjection::Agent {
        Cow::Owned(AgentPerceptionProjector::default().project(snapshot))
    } else {
        Cow::Borrowed(snapshot)
    }
}

same_variants!(fn scroll_direction(api::ScrollDirection) -> ScrollDirection {
    Auto, Up, Down, Left, Right,
});

same_variants!(fn scroll_direction_wire(ScrollDirection) -> api::ScrollDirection {
    Auto, Up, Down, Left, Right,
});

pub(crate) fn scroll_outcome(source: &ScrollOutcome) -> api::ScrollOutcome {
    api::ScrollOutcome {
        swipes: i64::from(source.swipes),
        direction: scroll_direction_wire(source.direction),
        container_id: source.container_id.clone(),
        reached_end: source.reached_end,
    }
}

same_variants!(fn wait_until(api::ElementWaitUntil) -> ElementWaitUntil {
    Appears, Disappears, Actionable, HasText,
});

same_variants!(fn wait_until_wire(ElementWaitUntil) -> api::ElementWaitUntil {
    Appears, Disappears, Actionable, HasText,
});

fn element_wait_condition(source: &api::ElementWaitCondition) -> TrailResult<ElementWaitCondition> {
    ElementWaitCondition::new(element_query(&source.query)?, wait_until(source.until), source.text.clone())
}

pub fn synchronization_wait_response(
    source: &SynchronizationResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
    perception_projection: api::PerceptionProjection,
) -> TrailResult<api::SynchronizationWaitResponse> {
    Ok(api::SynchronizationWaitResponse {
        result: synchronization_result(source, correlation_id, version, perception_projection)?,
        metadata: metadata(correlation_id, version),
    })
}

same_variants!(fn synchronization_mode(api::SynchronizationMode) -> SynchronizationMode {
    Dispatch, Change, Settled, Element,
});

same_variants!(fn synchronization_mode_wire(SynchronizationMode) -> api::SynchronizationMode {
    Dispatch, Change, Settled, Element,
});

same_variants!(fn synchronization_signal(api::SynchronizationSignal) -> SynchronizationSignal {
    Semantic, Visual, SemanticAndVisual,
});

same_variants!(fn synchronization_signal_wire(SynchronizationSignal) -> api::SynchronizationSignal {
    Semantic, Visual, SemanticAndVisual,
});

same_variants!(fn terminal_wire(SynchronizationTerminal) -> api::SynchronizationTerminal {
    Changed, Settled, Satisfied, TimedOut, Failed,
});

pub(crate) fn input_completion_policy(source: &api::InputCompletionPolicy) -> TrailResult<InputCompletionPolicy> {
    completion_policy(source, false)
}

fn completion_policy(
    source: &api::InputCompletionPolicy,
    inherits_scenario_timeout: bool,
) -> TrailResult<InputCompletionPolicy> {
    let invalid =
        || TrailError::new(TrailErrorCode::InvalidArgument, "Synchronization timings must be zero or greater.");
    let timeout = u64::try_from(source.timeout_milliseconds).map_err(|_| invalid())?;
    let poll = u64::try_from(source.poll_interval_milliseconds).map_err(|_| invalid())?;
    let quiet = u64::try_from(source.quiet_window_milliseconds).map_err(|_| invalid())?;
    let visual_threshold = match source.visual_difference_threshold_permille {
        Some(value) => u16::try_from(value).map_err(|_| invalid())?,
        None => synchronization_limits::DEFAULT_VISUAL_DIFFERENCE_THRESHOLD_PERMILLE,
    };
    let fields = InputCompletionPolicyFields {
        mode: synchronization_mode(source.mode),
        signal: Some(source.signal.map_or(SynchronizationSignal::Semantic, synchronization_signal)),
        application_id: source.application_id.clone(),
        timeout_milliseconds: Some(timeout),
        poll_interval_milliseconds: Some(poll),
        quiet_window_milliseconds: Some(quiet),
        visual_difference_threshold_permille: Some(visual_threshold),
    };
    if inherits_scenario_timeout { InputCompletionPolicy::for_step(fields) } else { InputCompletionPolicy::new(fields) }
}

fn observation_is_canonical(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

fn positive(value: i64) -> Option<u64> {
    u64::try_from(value).ok().filter(|value| *value > 0)
}

fn observation_reference(source: &api::ObservationReference) -> TrailResult<ObservationReference> {
    let (Some(generation), Ok(mutation_sequence), false, true) = (
        positive(source.generation),
        u64::try_from(source.mutation_sequence),
        source.session_id.is_empty(),
        observation_is_canonical(&source.semantic_fingerprint),
    ) else {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "Observation provenance contains invalid integers.",
        ));
    };
    Ok(ObservationReference {
        snapshot_id: source.snapshot_id.clone(),
        device_id: DeviceId::parse(&source.device_id)?,
        application_id: source.application_id.clone(),
        session_id: source.session_id.clone(),
        generation,
        mutation_sequence,
        semantic_fingerprint: source.semantic_fingerprint.clone(),
    })
}

fn visual_observation_reference(source: &api::VisualObservationReference) -> TrailResult<VisualObservationReference> {
    let (Some(generation), Ok(mutation_sequence), Some(epoch), Some(sequence), false, true) = (
        positive(source.generation),
        u64::try_from(source.mutation_sequence),
        positive(source.epoch),
        positive(source.sequence),
        source.session_id.is_empty(),
        observation_is_canonical(&source.fingerprint),
    ) else {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "Visual observation provenance contains invalid integers.",
        ));
    };
    Ok(VisualObservationReference {
        device_id: DeviceId::parse(&source.device_id)?,
        session_id: source.session_id.clone(),
        generation,
        mutation_sequence,
        epoch: ScreenStreamEpoch::new(epoch)?,
        sequence,
        fingerprint: source.fingerprint.clone(),
    })
}

fn visual_observation_reference_wire(
    source: &VisualObservationReference,
) -> TrailResult<api::VisualObservationReference> {
    Ok(api::VisualObservationReference {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "visualGeneration")?,
        mutation_sequence: exact_int(source.mutation_sequence, "visualMutationSequence")?,
        epoch: exact_int(source.epoch.raw_value(), "visualEpoch")?,
        sequence: exact_int(source.sequence, "visualSequence")?,
        fingerprint: source.fingerprint.clone(),
    })
}

fn observation_reference_wire(source: &ObservationReference) -> TrailResult<api::ObservationReference> {
    Ok(api::ObservationReference {
        snapshot_id: source.snapshot_id.clone(),
        device_id: source.device_id.as_str().to_owned(),
        application_id: source.application_id.clone(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        mutation_sequence: exact_int(source.mutation_sequence, "mutationSequence")?,
        semantic_fingerprint: source.semantic_fingerprint.clone(),
    })
}

/// An element wait reads the element itself: no baseline, and its final snapshot is best effort on
/// a surface other than Perception. Every other mode proves its signal, except a `failed` one: an
/// action dispatched and acknowledged whose generation retired afterwards carries whatever was
/// read before, possibly nothing. The action happened, so the receipt says so instead of turning
/// into a protocol error.
fn evidence_matches_signal(source: &SynchronizationResult) -> bool {
    if source.mode == SynchronizationMode::Element {
        return source.element.is_some() || source.observation_count == 0;
    }
    source.terminal == SynchronizationTerminal::Failed
        || ((!includes_semantic(source.signal) || (source.baseline.is_some() && source.terminal_snapshot.is_some()))
            && (!includes_visual(source.signal)
                || (source.visual_baseline.is_some() && source.terminal_visual_observation.is_some())))
}

pub(crate) fn synchronization_result(
    source: &SynchronizationResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
    perception_projection: api::PerceptionProjection,
) -> TrailResult<api::SynchronizationResult> {
    if !evidence_matches_signal(source) {
        return Err(TrailError::new(
            TrailErrorCode::ProtocolMismatch,
            "Synchronization evidence does not match its declared signal.",
        ));
    }
    Ok(api::SynchronizationResult {
        mode: synchronization_mode_wire(source.mode),
        signal: Some(synchronization_signal_wire(source.signal)),
        terminal: terminal_wire(source.terminal),
        changed: source.changed,
        observation_count: clamped(source.observation_count),
        baseline: source.baseline.as_ref().map(observation_reference_wire).transpose()?,
        terminal_snapshot: source
            .terminal_snapshot
            .as_deref()
            .map(|snapshot| perception_snapshot(&projected(snapshot, perception_projection), correlation_id, version))
            .transpose()?,
        visual_baseline: source.visual_baseline.as_ref().map(visual_observation_reference_wire).transpose()?,
        terminal_visual_observation: source
            .terminal_visual_observation
            .as_ref()
            .map(|observation| visual_observation_reference_wire(&observation.reference))
            .transpose()?,
        timing: api::SynchronizationTiming {
            first_change_nanoseconds: source
                .timing
                .first_change_nanoseconds
                .map(|value| exact_int(value, "firstChangeNanoseconds"))
                .transpose()?,
            settle_nanoseconds: source
                .timing
                .settle_nanoseconds
                .map(|value| exact_int(value, "settleNanoseconds"))
                .transpose()?,
            total_nanoseconds: exact_int(source.timing.total_nanoseconds, "synchronizationTotalNanoseconds")?,
        },
        failure_code: source.failure_code.map(error_code),
        element: source.element.as_ref().map(element_wait_outcome),
    })
}

same_variants!(fn wait_state(ElementWaitState) -> api::ElementWaitState {
    NotFound, Ambiguous, Offscreen, Disabled, Moving, Covered, SystemOverlay, TextMismatch,
    Present, Actionable,
});

fn element_wait_outcome(source: &ElementWaitOutcome) -> api::ElementWaitOutcome {
    api::ElementWaitOutcome {
        until: wait_until_wire(source.until),
        satisfied: source.satisfied,
        state: wait_state(source.state),
        matched_by: source.matched_by.map(element_match_kind),
        text_matched_by: source.text_matched_by.map(element_match_kind),
        candidate_count: clamped(source.candidate_count),
        element: source.element.as_ref().map(|element| api::ElementWaitElement {
            accessibility_identifier: element.accessibility_identifier.clone(),
            label: element.label.clone(),
            title: element.title.clone(),
            value: element.value.clone(),
            role: element.role.map(perception_role),
            frame_in_screen_points: element.frame_in_screen_points.map(screen_rect),
            enabled: element.enabled,
            on_screen: element.on_screen,
        }),
        covered_by: source.covered_by.clone(),
        system_owner: source.system_owner.clone(),
    }
}

same_variants!(pub(crate) fn element_match_kind(ElementMatchKind) -> api::ElementMatchKind {
    Exact, Tolerant,
});
