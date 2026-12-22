//! Input actions: the request read, the receipt written.

use std::collections::HashSet;

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{
    ActionReceipt, ActionTiming, ApplicationTarget,
    ElementInputAction, ElementMultiTouch, ElementQuery, ElementQueryFields, HardwareButton,
    InputAction, InputActionKind, InputActionRequest, InputActionSummary, InputDuration,
    InputKey, InputKeyModifier, InputResolution, InputResolutionMethod, InputScope,
    MultiTouchGesture, NormalizedPoint, PhysicalInputAction, TypedFieldReading,
};

use crate::core::agent_screen_references::AgentScreenReferences;
use crate::core::mapping::{clamped, exact_int, same_variants};
use crate::core::metadata::metadata;
use crate::core::perception::{
    perception_role, runtime_perception_role, screen_reader_expectation, screen_reader_state,
};
use crate::core::screen::{screen_geometry, screen_rect};
use crate::core::waits::{
    element_match_kind, input_completion_policy, scroll_outcome, synchronization_result,
};

pub fn input_action_request(source: &api::InputActionRequest) -> TrailResult<InputActionRequest> {
    InputActionRequest::new(
        source.action_id.clone(),
        input_action(&source.action)?,
        input_completion_policy(&source.completion)?,
        source.scroll_into_view.unwrap_or(false),
        source.expect_screen_reader.map(screen_reader_expectation),
        false,
    )
}

/// `perception_projection` shapes the snapshot a synchronization carries; a request without one
/// asks for the canonical screen.
pub fn input_action_response(
    source: &ActionReceipt,
    correlation_id: &str,
    version: api::ProtocolVersion,
    perception_projection: api::PerceptionProjection,
) -> TrailResult<api::InputActionResponse> {
    Ok(api::InputActionResponse {
        receipt: action_receipt(source, correlation_id, version, perception_projection)?,
        metadata: metadata(correlation_id, version),
    })
}

fn fingers(value: i64) -> usize {
    // A negative count is refused by the gesture's own bounds, as zero is.
    usize::try_from(value).unwrap_or(0)
}

fn element(action: ElementInputAction) -> InputAction {
    InputAction::Element(Box::new(action))
}

fn physical(action: PhysicalInputAction) -> InputAction {
    InputAction::Physical(action)
}

fn input_action(source: &api::InputAction) -> TrailResult<InputAction> {
    Ok(match source {
        api::InputAction::PhysicalTapAction(value) => match value.fingers {
            Some(count) => physical(PhysicalInputAction::MultiTouch(MultiTouchGesture::Tap {
                point: normalized_point(&value.point)?,
                fingers: fingers(count),
            })),
            None => physical(PhysicalInputAction::Tap {
                point: normalized_point(&value.point)?,
            }),
        },
        api::InputAction::ElementTapAction(value) => {
            let application = application_target(&value.application)?;
            let query = element_query(&value.query)?;
            element(match value.fingers {
                Some(count) => ElementInputAction::MultiTouch {
                    application,
                    query,
                    gesture: ElementMultiTouch::Tap {
                        fingers: fingers(count),
                    },
                },
                None => ElementInputAction::Tap { application, query },
            })
        }
        api::InputAction::PhysicalDoubleTapAction(value) => {
            physical(PhysicalInputAction::DoubleTap {
                point: normalized_point(&value.point)?,
            })
        }
        api::InputAction::ElementDoubleTapAction(value) => element(ElementInputAction::DoubleTap {
            application: application_target(&value.application)?,
            query: element_query(&value.query)?,
        }),
        api::InputAction::PhysicalLongPressAction(value) => {
            physical(PhysicalInputAction::LongPress {
                point: normalized_point(&value.point)?,
                duration: input_duration(value.duration_milliseconds)?,
            })
        }
        api::InputAction::ElementLongPressAction(value) => element(ElementInputAction::LongPress {
            application: application_target(&value.application)?,
            query: element_query(&value.query)?,
            duration: input_duration(value.duration_milliseconds)?,
        }),
        api::InputAction::PhysicalSwipeAction(value) => {
            let from = normalized_point(&value.from)?;
            let to = normalized_point(&value.to)?;
            match value.fingers {
                Some(count) => physical(PhysicalInputAction::MultiTouch(MultiTouchGesture::Swipe {
                    from,
                    to,
                    fingers: fingers(count),
                    duration: input_duration(value.duration_milliseconds)?,
                })),
                None => physical(PhysicalInputAction::Swipe {
                    from,
                    to,
                    duration: input_duration(value.duration_milliseconds)?,
                }),
            }
        }
        api::InputAction::PhysicalDragAction(value) => physical(PhysicalInputAction::Drag {
            from: normalized_point(&value.from)?,
            to: normalized_point(&value.to)?,
            hold_duration: input_duration(value.hold_duration_milliseconds)?,
            move_duration: input_duration(value.duration_milliseconds)?,
        }),
        api::InputAction::PhysicalTypeAction(value) => {
            physical(PhysicalInputAction::TypeFocused {
                text: value.text.clone(),
            })
        }
        api::InputAction::ElementTypeAction(value) => element(ElementInputAction::Type {
            application: application_target(&value.application)?,
            query: element_query(&value.query)?,
            text: value.text.clone(),
        }),
        api::InputAction::ElementFillAction(value) => element(ElementInputAction::Fill {
            application: application_target(&value.application)?,
            query: element_query(&value.query)?,
            text: value.text.clone(),
        }),
        api::InputAction::PhysicalPressKeyAction(value) => {
            physical(PhysicalInputAction::PressKey {
                key: input_key(value.key),
                modifiers: value
                    .modifiers
                    .iter()
                    .flatten()
                    .copied()
                    .map(input_key_modifier)
                    .collect::<HashSet<_>>(),
            })
        }
        api::InputAction::PhysicalHomeAction(_) => physical(PhysicalInputAction::Home),
        api::InputAction::PhysicalBackAction(value) => physical(PhysicalInputAction::Back {
            best_effort: value.best_effort,
        }),
        api::InputAction::PhysicalAppSwitcherAction(_) => {
            physical(PhysicalInputAction::AppSwitcher)
        }
        api::InputAction::PhysicalShakeAction(_) => physical(PhysicalInputAction::Shake),
        api::InputAction::PhysicalPressButtonAction(value) => {
            physical(PhysicalInputAction::PressButton {
                button: hardware_button(value.button),
                hold: input_duration(value.hold_milliseconds)?,
            })
        }
        api::InputAction::PhysicalPinchAction(value) => {
            physical(PhysicalInputAction::MultiTouch(MultiTouchGesture::Pinch {
                center: normalized_point(&value.center)?,
                scale: value.scale.unwrap_or(1.0),
                degrees: value.degrees.unwrap_or(0.0),
                fingers: fingers(value.fingers.unwrap_or(2)),
                duration: input_duration(value.duration_milliseconds)?,
            }))
        }
        api::InputAction::ElementPinchAction(value) => element(ElementInputAction::MultiTouch {
            application: application_target(&value.application)?,
            query: element_query(&value.query)?,
            gesture: ElementMultiTouch::Pinch {
                scale: value.scale.unwrap_or(1.0),
                degrees: value.degrees.unwrap_or(0.0),
                fingers: fingers(value.fingers.unwrap_or(2)),
                duration: input_duration(value.duration_milliseconds)?,
            },
        }),
        api::InputAction::PhysicalMultiTouchAction(value) => {
            physical(PhysicalInputAction::MultiTouch(MultiTouchGesture::Paths {
                from: value
                    .from
                    .iter()
                    .map(normalized_point)
                    .collect::<TrailResult<_>>()?,
                to: value
                    .to
                    .iter()
                    .map(normalized_point)
                    .collect::<TrailResult<_>>()?,
                duration: input_duration(value.duration_milliseconds)?,
            }))
        }
    })
}

same_variants!(pub fn hardware_button(api::HardwareButton) -> HardwareButton {
    VolumeUp, VolumeDown, Power, Action, CameraControl,
});

same_variants!(pub fn hardware_button_wire(HardwareButton) -> api::HardwareButton {
    VolumeUp, VolumeDown, Power, Action, CameraControl,
});

fn normalized_point(source: &api::NormalizedPoint) -> TrailResult<NormalizedPoint> {
    NormalizedPoint::new(source.x, source.y)
}

fn normalized_point_wire(source: NormalizedPoint) -> api::NormalizedPoint {
    api::NormalizedPoint {
        x: source.x,
        y: source.y,
    }
}

fn input_duration(milliseconds: i64) -> TrailResult<InputDuration> {
    let Ok(value) = u64::try_from(milliseconds) else {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "Input duration must be zero or greater.",
        )
        .detail("field", "duration"));
    };
    InputDuration::new(value)
}

fn application_target(source: &api::ApplicationTarget) -> TrailResult<ApplicationTarget> {
    match source.kind {
        api::ApplicationTargetKind::Foreground => {
            if source.identifier.is_some() {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "Foreground application target cannot include an identifier.",
                ));
            }
            Ok(ApplicationTarget::Foreground)
        }
        api::ApplicationTargetKind::Identifier => {
            let Some(identifier) = &source.identifier else {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "Identifier application target requires an identifier.",
                ));
            };
            ApplicationTarget::identifier(identifier.clone())
        }
    }
}

fn application_target_wire(source: &ApplicationTarget) -> api::ApplicationTarget {
    match source {
        ApplicationTarget::Foreground => api::ApplicationTarget {
            kind: api::ApplicationTargetKind::Foreground,
            identifier: None,
        },
        ApplicationTarget::Identifier(identifier) => api::ApplicationTarget {
            kind: api::ApplicationTargetKind::Identifier,
            identifier: Some(identifier.clone()),
        },
    }
}

pub(crate) fn element_query(source: &api::ElementQuery) -> TrailResult<ElementQuery> {
    let mut resolved = None;
    if let Some(reference) = &source.element_id {
        // `e23` names an element of the last screen shown for the device. It becomes that
        // element's identity here, and the Runtime finds it again in a fresh read.
        let identity = AgentScreenReferences::reader()
            .and_then(|reader| AgentScreenReferences::shared().resolve(reference, &reader));
        let Some(identity) = identity else {
            return Err(TrailError::new(
                TrailErrorCode::TargetNotFound,
                "No screen was shown with that reference for this device. Read the snapshot, then \
                 use the references it prints (for example e23).",
            )
            .detail("reason", "stale_ref"));
        };
        resolved = Some(identity);
    }
    let (stable_id, reference_screen) = match resolved {
        Some(identity) => (Some(identity.stable_id), Some(identity.screen)),
        None => (None, None),
    };
    ElementQuery::new(ElementQueryFields {
        value: source.value.clone(),
        label: source.label.clone(),
        accessibility_identifier: source.accessibility_identifier.clone(),
        role: source.role.map(runtime_perception_role),
        index: source.index,
        stable_id,
        element_reference: source.element_id.clone(),
        reference_screen,
    })
}

fn element_query_wire(source: &ElementQuery) -> api::ElementQuery {
    api::ElementQuery {
        value: source.value.clone(),
        label: source.label.clone(),
        accessibility_identifier: source.accessibility_identifier.clone(),
        role: source.role.map(perception_role),
        index: source.index,
        element_id: source.element_reference.clone(),
    }
}

fn action_receipt(
    source: &ActionReceipt,
    correlation_id: &str,
    version: api::ProtocolVersion,
    perception_projection: api::PerceptionProjection,
) -> TrailResult<api::ActionReceipt> {
    Ok(api::ActionReceipt {
        action_id: source.action_id.clone(),
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        sequence: exact_int(source.sequence, "sequence")?,
        kind: input_action_kind(source.kind),
        scope: input_scope(source.scope),
        outcome: api::ActionReceiptOutcome::Performed,
        action: input_action_summary(&source.action),
        resolution: source.resolution.as_ref().map(input_resolution),
        timing: action_timing(&source.timing)?,
        synchronization: source
            .synchronization
            .as_deref()
            .map(|result| {
                synchronization_result(result, correlation_id, version, perception_projection)
            })
            .transpose()?,
        typed_field: source.typed_field.as_ref().map(typed_field_reading),
        scroll: source.scroll.as_ref().map(scroll_outcome),
        screen_reader: source.screen_reader.as_ref().map(screen_reader_state),
    })
}

pub fn typed_field_reading(source: &TypedFieldReading) -> api::TypedFieldReading {
    api::TypedFieldReading {
        value: source.value.clone(),
        secure: source.secure,
        clipped: source.clipped,
    }
}

fn input_action_summary(source: &InputActionSummary) -> api::InputActionSummary {
    api::InputActionSummary {
        kind: input_action_kind(source.kind),
        scope: input_scope(source.scope),
        application: source.application.as_ref().map(application_target_wire),
        query: source.query.as_ref().map(element_query_wire),
        point: source.point.map(normalized_point_wire),
        end_point: source.end_point.map(normalized_point_wire),
        duration_milliseconds: source.duration_milliseconds.map(clamped),
        hold_duration_milliseconds: source.hold_duration_milliseconds.map(clamped),
        key: source.key.map(input_key_wire),
        button: source.button.map(hardware_button_wire),
        modifiers: source.modifiers.as_ref().map(|modifiers| {
            modifiers
                .iter()
                .copied()
                .map(input_key_modifier_wire)
                .collect()
        }),
        finger_count: source.finger_count.map(clamped),
        text_utf8_byte_count: source.text_utf8_byte_count.map(clamped),
    }
}

same_variants!(fn resolution_method(InputResolutionMethod) -> api::InputResolutionMethod {
    ExplicitPoint, NativeElement, LiveResolvedPoint,
});

fn input_resolution(source: &InputResolution) -> api::InputResolution {
    api::InputResolution {
        method: resolution_method(source.method),
        point: source.point.map(normalized_point_wire),
        end_point: source.end_point.map(normalized_point_wire),
        frame_in_screen_points: source.frame_in_screen_points.map(screen_rect),
        geometry: source.geometry.as_ref().map(screen_geometry),
        matched_by: source.matched_by.map(element_match_kind),
    }
}

fn action_timing(source: &ActionTiming) -> TrailResult<api::ActionTiming> {
    Ok(api::ActionTiming {
        queue_nanoseconds: exact_int(source.queue_nanoseconds, "queueNanoseconds")?,
        resolution_nanoseconds: exact_int(source.resolution_nanoseconds, "resolutionNanoseconds")?,
        dispatch_nanoseconds: exact_int(source.dispatch_nanoseconds, "dispatchNanoseconds")?,
        total_nanoseconds: exact_int(source.total_nanoseconds, "totalNanoseconds")?,
    })
}

same_variants!(fn input_action_kind(InputActionKind) -> api::InputActionKind {
    Tap, DoubleTap, LongPress, Swipe, Drag, Type, Fill, PressKey, Home, Back, AppSwitcher, Shake,
    PressButton, Pinch, MultiTouch,
});

same_variants!(fn input_scope(InputScope) -> api::InputScope { Physical, Element });

same_variants!(fn input_key_modifier_wire(InputKeyModifier) -> api::InputKeyModifier {
    Shift, Control, Option, Command,
});

same_variants!(fn input_key_modifier(api::InputKeyModifier) -> InputKeyModifier {
    Shift, Control, Option, Command,
});

same_variants!(fn input_key_wire(InputKey) -> api::InputKey {
    Return, DeleteBackward, Tab, Escape, Space, ArrowUp, ArrowDown, ArrowLeft, ArrowRight,
});

same_variants!(fn input_key(api::InputKey) -> InputKey {
    Return, DeleteBackward, Tab, Escape, Space, ArrowUp, ArrowDown, ArrowLeft, ArrowRight,
});
