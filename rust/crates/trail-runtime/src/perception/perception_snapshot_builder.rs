//! Builds the canonical snapshot from a provider's nodes: validation, preorder depths, stable ids,
//! readiness and the semantic fingerprint.


use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

use super::*;
use crate::synchronization::{SemanticFingerprint, StableIdentityContext};
use crate::text::non_blank;

/// Who captured the observation and when.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PerceptionProvenance {
    pub snapshot_id: String,
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
    pub mutation_sequence: u64,
    pub captured_at_monotonic_nanoseconds: u64,
}

pub struct PerceptionSnapshotBuilder;

impl PerceptionSnapshotBuilder {
    pub fn build(
        observation: PlatformPerceptionObservation,
        request: &PerceptionRequest,
        provenance: PerceptionProvenance,
    ) -> TrailResult<PerceptionSnapshot> {
        let mismatch =
            |message: &str| TrailError::new(TrailErrorCode::ProtocolMismatch, message.to_owned());
        if observation.application_id != request.application_id {
            return Err(mismatch(
                "Perception returned a different application identifier.",
            ));
        }
        if provenance.snapshot_id.is_empty()
            || provenance.session_id.is_empty()
            || provenance.generation == 0
        {
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                "Perception provenance is incomplete.",
            ));
        }
        if observation.nodes.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Perception returned no application nodes.",
            ));
        }
        if observation.nodes.len() > perception_limits::MAXIMUM_NODES {
            return Err(mismatch("Perception exceeded the canonical node limit."));
        }
        let reason = observation
            .truncation_reason
            .as_deref()
            .and_then(non_blank)
            .map(str::to_owned);
        if observation.truncated {
            if !reason
                .as_ref()
                .is_some_and(|r| r.len() <= perception_limits::MAXIMUM_TEXT_BYTES)
            {
                return Err(mismatch(
                    "Truncated perception must include a bounded reason.",
                ));
            }
        } else if reason.is_some() {
            return Err(mismatch(
                "Complete perception cannot include a truncation reason.",
            ));
        }

        let PlatformPerceptionObservation {
            application_id,
            geometry,
            nodes,
            truncated,
            keyboard_visible,
            ..
        } = observation;
        let mut open_preorder_path: Vec<usize> = Vec::new();
        let mut identity = StableIdentityContext::new(&nodes);
        let mut elements: Vec<PerceptionElement> = Vec::with_capacity(nodes.len());

        for (expected_index, node) in nodes.into_iter().enumerate() {
            if node.index != expected_index {
                return Err(mismatch(
                    "Perception nodes must use contiguous preorder indices.",
                ));
            }
            let depth = if expected_index == 0 {
                if node.parent_index.is_some() {
                    return Err(mismatch("The first perception node must be the root."));
                }
                0
            } else {
                let Some(parent) = node.parent_index.filter(|&p| p < expected_index) else {
                    return Err(mismatch("Perception parents must precede their children."));
                };
                let Some(parent_depth) = open_preorder_path.iter().rposition(|&i| i == parent)
                else {
                    return Err(mismatch(
                        "Perception nodes must be emitted in depth-first preorder.",
                    ));
                };
                open_preorder_path.truncate(parent_depth + 1);
                parent_depth + 1
            };
            open_preorder_path.push(expected_index);
            validate(&node)?;
            let parent_stable_id = node
                .parent_index
                .and_then(|p| elements.get(p))
                .map(|e| e.stable_id.as_str());
            let stable_id = identity.stable_id(&node, parent_stable_id);
            elements.push(PerceptionElement::from_node(node, depth, stable_id));
        }

        let semantic_fingerprint =
            SemanticFingerprint::snapshot(&application_id, &geometry, &elements);
        let readiness = PerceptionReadinessClassifier::readiness(&elements, &geometry);
        Ok(PerceptionSnapshot {
            snapshot_id: provenance.snapshot_id,
            projection: PerceptionProjection::Canonical,
            device_id: provenance.device_id,
            application_id,
            geometry,
            quality: if truncated {
                PerceptionQuality::Truncated
            } else {
                PerceptionQuality::Complete
            },
            truncated,
            truncation_reason: reason,
            omitted_element_count: 0,
            keyboard_visible,
            readiness,
            elements,
            offscreen: None,
            presence: None,
            screen_reader: None,
            session_id: provenance.session_id,
            generation: provenance.generation,
            mutation_sequence: provenance.mutation_sequence,
            captured_at_monotonic_nanoseconds: provenance.captured_at_monotonic_nanoseconds,
            semantic_fingerprint,
        })
    }
}

fn validate(node: &PlatformPerceptionNode) -> TrailResult<()> {
    let mismatch = |message| Err(TrailError::new(TrailErrorCode::ProtocolMismatch, message));
    if !non_blank(&node.platform_role)
        .is_some_and(|r| r.len() <= perception_limits::MAXIMUM_PLATFORM_ROLE_BYTES)
    {
        return mismatch("Perception platform roles must be bounded and non-empty.");
    }
    let texts = [
        &node.accessibility_identifier,
        &node.label,
        &node.title,
        &node.value,
        &node.placeholder,
    ];
    if texts
        .iter()
        .any(|t| t.as_ref().is_some_and(|t| t.len() > perception_limits::MAXIMUM_TEXT_BYTES))
    {
        return mismatch("Perception text exceeded the per-field limit.");
    }
    Ok(())
}
