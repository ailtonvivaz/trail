//! Wire types of the core operations as client models, and the requests a client sends.

use trail_base::{DeviceEnvironment, DevicePlatform};

use super::*;

/// Reads a wire enum as the model enum with the same value, or reports the field as invalid.
pub(crate) fn mapped<T>(
    raw: &str,
    from_raw: impl Fn(&str) -> Option<T>,
    field: &str,
) -> Result<T, TrailClientError> {
    from_raw(raw).ok_or_else(|| invalid_output(field))
}

fn platform(raw: &str, field: &str) -> Result<DevicePlatform, TrailClientError> {
    mapped(
        raw,
        |raw| DevicePlatform::ALL.into_iter().find(|p| p.as_str() == raw),
        field,
    )
}

fn environment(raw: &str, field: &str) -> Result<DeviceEnvironment, TrailClientError> {
    mapped(
        raw,
        |raw| {
            DeviceEnvironment::ALL
                .into_iter()
                .find(|e| e.as_str() == raw)
        },
        field,
    )
}

/// `UInt64(exactly:)`: `None` for a negative value.
fn unsigned(value: i64) -> Option<u64> {
    u64::try_from(value).ok()
}

/// An unsigned value that must be greater than zero.
pub(crate) fn positive(value: i64) -> Option<u64> {
    unsigned(value).filter(|value| *value > 0)
}

impl TryFrom<trail_api::HealthResponse> for DaemonHealth {
    type Error = TrailClientError;

    fn try_from(source: trail_api::HealthResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            daemon_boot_id: source.daemon_boot_id,
            adapters: source
                .adapters
                .into_iter()
                .map(|adapter| AdapterHealth {
                    adapter_id: adapter.adapter_id,
                    status: AdapterStatus::from_raw(adapter.status.as_str())
                        .unwrap_or(AdapterStatus::Unavailable),
                    diagnostic: adapter.diagnostic.map(safe_diagnostic),
                })
                .collect(),
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::HostPlatformSetup> for HostPlatformSetup {
    type Error = TrailClientError;

    fn try_from(source: trail_api::HostPlatformSetup) -> Result<Self, Self::Error> {
        let field = "hostPlatformSetup";
        if !is_canonical_identifier(&source.adapter_id) {
            return Err(invalid_output(field));
        }
        Ok(Self {
            platform: platform(source.platform.as_str(), field)?,
            reason: mapped(
                source.reason.as_str(),
                HostPlatformSetupReason::from_raw,
                field,
            )?,
            adapter_id: source.adapter_id,
        })
    }
}

impl TryFrom<trail_api::DeviceListResponse> for DeviceList {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DeviceListResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            devices: source
                .devices
                .into_iter()
                .map(DeviceDescriptor::try_from)
                .collect::<Result<_, _>>()?,
            diagnostics: source
                .diagnostics
                .into_iter()
                .map(safe_diagnostic)
                .collect(),
            not_configured: source
                .not_configured
                .unwrap_or_default()
                .into_iter()
                .map(HostPlatformSetup::try_from)
                .collect::<Result<_, _>>()?,
            configuration_required: source.configuration_required.unwrap_or(false),
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::DeviceStartResponse> for DeviceStartReceipt {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DeviceStartResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            device: source.device.try_into()?,
            already_started: source.already_started,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::DeviceStopResponse> for DeviceStopReceipt {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DeviceStopResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            device: source.device.try_into()?,
            already_stopped: source.already_stopped,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::DeviceRestartResponse> for DeviceRestartReceipt {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DeviceRestartResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            device: source.device.try_into()?,
            was_stopped: source.was_stopped,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl From<trail_api::DeviceHolder> for TrailDeviceHolder {
    fn from(source: trail_api::DeviceHolder) -> Self {
        Self {
            process_id: source.process_id,
            data_home: source.data_home,
            executable: source.executable,
            build_identity: source.build_identity,
            since_milliseconds: source.since_milliseconds,
        }
    }
}

impl From<trail_api::DeviceTakeOverResponse> for DeviceTakeOverReceipt {
    fn from(source: trail_api::DeviceTakeOverResponse) -> Self {
        Self {
            device_id: source.device_id,
            previous_holder: source.previous_holder.map(TrailDeviceHolder::from),
            metadata: wire_metadata(source.metadata),
        }
    }
}

impl TryFrom<trail_api::ScreenInfoResponse> for ScreenInfo {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ScreenInfoResponse) -> Result<Self, Self::Error> {
        let generation = positive(source.generation);
        let captured_at = unsigned(source.captured_at_monotonic_nanoseconds);
        let (Some(generation), Some(captured_at)) = (generation, captured_at) else {
            return Err(invalid_output("screenInfo.provenance"));
        };
        if source.device_id.is_empty() || source.session_id.is_empty() {
            return Err(invalid_output("screenInfo.provenance"));
        }
        Ok(Self {
            device_id: source.device_id,
            geometry: source.geometry.try_into()?,
            session_id: source.session_id,
            generation,
            captured_at_monotonic_nanoseconds: captured_at,
            metadata: wire_metadata(source.metadata),
        })
    }
}

pub(crate) fn is_canonical_fingerprint(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

impl TryFrom<trail_api::PerceptionSnapshotResponse> for PerceptionSnapshot {
    type Error = TrailClientError;

    fn try_from(source: trail_api::PerceptionSnapshotResponse) -> Result<Self, Self::Error> {
        let invalid = || invalid_output("perceptionSnapshot");
        let generation = positive(source.generation).ok_or_else(invalid)?;
        let mutation_sequence = unsigned(source.mutation_sequence).ok_or_else(invalid)?;
        let captured_at = unsigned(source.captured_at_monotonic_nanoseconds).ok_or_else(invalid)?;
        let omitted = source.omitted_element_count.unwrap_or(0);
        if source.snapshot_id.is_empty()
            || source.device_id.is_empty()
            || source.application_id.is_empty()
            || source.application_id.len() > 255
            || source.session_id.is_empty()
            || !is_canonical_fingerprint(&source.semantic_fingerprint)
            || source.elements.len() > 10_000
            || omitted < 0
        {
            return Err(invalid());
        }
        let quality =
            PerceptionQuality::from_raw(source.quality.as_str()).ok_or_else(invalid)?;
        let projection =
            PerceptionProjection::from_raw(source.projection.as_str()).ok_or_else(invalid)?;

        let quality_holds = match quality {
            PerceptionQuality::Complete => {
                !source.truncated && source.truncation_reason.is_none()
            }
            PerceptionQuality::Truncated => {
                source.truncated
                    && source
                        .truncation_reason
                        .as_ref()
                        .is_some_and(|reason| !reason.is_empty() && reason.len() <= 16 * 1024)
            }
        };
        if !quality_holds {
            return Err(invalid_output("perceptionSnapshot.quality"));
        }

        let mut elements: Vec<PerceptionElement> = Vec::with_capacity(source.elements.len());
        for (offset, element) in source.elements.into_iter().enumerate() {
            let element = perception_element(element, projection, offset, &elements)?;
            elements.push(element);
        }

        Ok(Self {
            snapshot_id: source.snapshot_id,
            projection,
            device_id: source.device_id,
            application_id: source.application_id,
            geometry: source.geometry.try_into()?,
            quality,
            truncated: source.truncated,
            truncation_reason: source.truncation_reason,
            omitted_element_count: omitted,
            keyboard_visible: source.keyboard_visible,
            readiness: source
                .readiness
                .map(|readiness| {
                    mapped(
                        readiness.as_str(),
                        PerceptionReadiness::from_raw,
                        "perceptionSnapshot.readiness",
                    )
                })
                .transpose()?,
            elements,
            offscreen: perception_offscreen(source.offscreen, projection)?,
            presence: source
                .presence
                .map(|presence| {
                    mapped(
                        presence.as_str(),
                        ApplicationPresence::from_raw,
                        "perceptionSnapshot.presence",
                    )
                })
                .transpose()?,
            screen_reader: source.screen_reader.map(ScreenReaderState::from),
            session_id: source.session_id,
            generation,
            mutation_sequence,
            captured_at_monotonic_nanoseconds: captured_at,
            semantic_fingerprint: source.semantic_fingerprint,
            metadata: wire_metadata(source.metadata),
        })
    }
}

/// Agent projection only; one hint per side, each naming at least one element.
fn perception_offscreen(
    source: Option<Vec<trail_api::PerceptionOffscreenHint>>,
    projection: PerceptionProjection,
) -> Result<Option<Vec<PerceptionOffscreenHint>>, TrailClientError> {
    let Some(source) = source else {
        return Ok(None);
    };
    let invalid = || invalid_output("perceptionSnapshot.offscreen");
    let mut hints: Vec<PerceptionOffscreenHint> = Vec::new();
    for wire in source {
        let side = PerceptionOffscreenSide::from_raw(wire.side.as_str()).ok_or_else(invalid)?;
        let labels = wire.labels.len() as i64;
        if wire.count < 1 || labels > 5 || labels > wire.count {
            return Err(invalid());
        }
        hints.push(PerceptionOffscreenHint {
            side,
            count: wire.count,
            labels: wire.labels,
        });
    }
    let sides: std::collections::BTreeSet<_> = hints.iter().map(|hint| hint.side).collect();
    if projection != PerceptionProjection::Agent || hints.is_empty() || sides.len() != hints.len()
    {
        return Err(invalid());
    }
    Ok(Some(hints))
}

fn perception_element(
    source: trail_api::PerceptionElement,
    projection: PerceptionProjection,
    expected_index: usize,
    preceding: &[PerceptionElement],
) -> Result<PerceptionElement, TrailClientError> {
    let expected = expected_index as i64;
    let invalid = |suffix: &str| {
        invalid_output(&format!(
            "perceptionSnapshot.elements[{expected_index}]{suffix}"
        ))
    };
    // An agent projection leaves out `index` and `depth`: its list is flat and renumbered, so
    // `elementId` says the position and depth is 0. A canonical tree carries both.
    if projection != PerceptionProjection::Agent
        && (source.index.is_none() || source.depth.is_none())
    {
        return Err(invalid(""));
    }
    let index = source.index.unwrap_or(expected);
    let depth = source.depth.unwrap_or(0);
    let role = PerceptionRole::from_raw(source.role.as_str());
    let Some(role) = role.filter(|_| {
        index == expected
            && depth >= 0
            && source.element_id == format!("node-{index}")
            && !source.platform_role.is_empty()
            && source.platform_role.len() <= 255
    }) else {
        return Err(invalid(""));
    };

    // Canonical elements form one pre-order tree rooted at node-0; the agent projection is a flat,
    // re-indexed list whose only grounding reference is `stableId`.
    let expected_depth = if projection == PerceptionProjection::Agent {
        if source.parent_element_id.is_some() {
            return Err(invalid(".parentElementId"));
        }
        0
    } else if expected_index == 0 {
        if source.parent_element_id.is_some() {
            return Err(invalid_output(
                "perceptionSnapshot.elements[0].parentElementId",
            ));
        }
        0
    } else {
        let parent = source.parent_element_id.as_ref().and_then(|parent_id| {
            let parent_index: usize = parent_id.strip_prefix("node-")?.parse().ok()?;
            let parent = preceding.get(parent_index)?;
            (parent.element_id == *parent_id).then_some(parent)
        });
        match parent {
            Some(parent) => parent.depth + 1,
            None => return Err(invalid(".parentElementId")),
        }
    };
    if depth != expected_depth {
        return Err(invalid(".depth"));
    }

    for (field, value) in [
        ("accessibilityIdentifier", &source.accessibility_identifier),
        ("label", &source.label),
        ("title", &source.title),
        ("value", &source.value),
        ("placeholder", &source.placeholder),
    ] {
        if value.as_ref().is_some_and(|value| value.len() > 16 * 1024) {
            return Err(invalid(&format!(".{field}")));
        }
    }

    if source.checked.is_some() && source.checkable != Some(true) {
        return Err(invalid(".checked"));
    }
    // `systemOwner` belongs to a `window` only; anywhere else the payload is malformed.
    if let Some(owner) = &source.system_owner
        && (role != PerceptionRole::Window || owner.is_empty() || owner.len() > 255)
    {
        return Err(invalid(".systemOwner"));
    }
    // Only the agent projection cuts text, and it names each field once.
    let clipped_fields = match source.clipped_fields {
        None => None,
        Some(wire) => {
            let fields: Vec<PerceptionClippedField> = wire
                .iter()
                .filter_map(|field| PerceptionClippedField::from_raw(field.as_str()))
                .collect();
            let distinct: std::collections::BTreeSet<_> = fields.iter().collect();
            if projection != PerceptionProjection::Agent
                || fields.is_empty()
                || fields.len() != wire.len()
                || distinct.len() != fields.len()
            {
                return Err(invalid(".clippedFields"));
            }
            Some(fields)
        }
    };

    Ok(PerceptionElement {
        element_id: source.element_id,
        stable_id: source.stable_id,
        parent_element_id: source.parent_element_id,
        index,
        depth,
        role,
        platform_role: source.platform_role,
        accessibility_identifier: source.accessibility_identifier,
        label: source.label,
        title: source.title,
        value: source.value,
        placeholder: source.placeholder,
        frame_in_screen_points: screen_rect(source.frame_in_screen_points, false)?,
        enabled: source.enabled,
        focused: source.focused,
        selected: source.selected,
        heading: source.heading,
        checkable: source.checkable,
        checked: source.checked,
        system_owner: source.system_owner,
        scrollable: source.scrollable,
        can_scroll_forward: source.can_scroll_forward,
        can_scroll_backward: source.can_scroll_backward,
        clipped_fields,
        offscreen: source
            .offscreen
            .and_then(|side| PerceptionOffscreenSide::from_raw(side.as_str())),
        covered_by: source.covered_by,
    })
}

/// A rectangle with finite, non-negative sides; `requires_area` refuses an empty one.
pub(crate) fn screen_rect(
    source: trail_api::ScreenRect,
    requires_area: bool,
) -> Result<ScreenRect, TrailClientError> {
    let finite = [source.x, source.y, source.width, source.height]
        .iter()
        .all(|value| value.is_finite());
    if !finite
        || source.width < 0.0
        || source.height < 0.0
        || (requires_area && (source.width <= 0.0 || source.height <= 0.0))
    {
        return Err(invalid_output("screenRect"));
    }
    Ok(ScreenRect {
        x: source.x,
        y: source.y,
        width: source.width,
        height: source.height,
    })
}

impl From<ScreenReaderExpectation> for trail_api::ScreenReaderExpectation {
    fn from(source: ScreenReaderExpectation) -> Self {
        match source {
            ScreenReaderExpectation::On => Self::On,
            ScreenReaderExpectation::Off => Self::Off,
        }
    }
}

impl TryFrom<trail_api::TypedFieldReading> for TypedFieldReading {
    type Error = TrailClientError;

    fn try_from(source: trail_api::TypedFieldReading) -> Result<Self, Self::Error> {
        use unicode_segmentation::UnicodeSegmentation;
        // A secure field is never echoed; an echo never exceeds its bound.
        let length = source
            .value
            .as_ref()
            .map_or(0, |value| value.graphemes(true).count());
        if (source.secure && source.value.is_some())
            || length > 512
            || (source.clipped && source.value.is_none())
        {
            return Err(invalid_output("actionReceipt.typedField"));
        }
        Ok(Self {
            value: source.value,
            secure: source.secure,
            clipped: source.clipped,
        })
    }
}

impl TryFrom<trail_api::ScreenGeometry> for ScreenGeometry {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ScreenGeometry) -> Result<Self, Self::Error> {
        let viewport = screen_rect(source.viewport_in_screen_points, true)?;
        let orientation = ScreenOrientation::from_raw(source.orientation.as_str())
            .filter(|_| source.scale.is_finite() && source.scale > 0.0)
            .ok_or_else(|| invalid_output("screenGeometry"))?;

        let expected = if viewport.width < viewport.height {
            ScreenOrientation::Portrait
        } else if viewport.width > viewport.height {
            ScreenOrientation::Landscape
        } else {
            ScreenOrientation::Unknown
        };
        if orientation != expected {
            return Err(invalid_output("screenGeometry.orientation"));
        }

        let pixel_size = match source.pixel_size {
            None => None,
            Some(size) => {
                if size.width <= 0 || size.height <= 0 {
                    return Err(invalid_output("screenGeometry.pixelSize"));
                }
                if (size.width as f64 - viewport.width * source.scale).abs() > 1.0
                    || (size.height as f64 - viewport.height * source.scale).abs() > 1.0
                {
                    return Err(invalid_output("screenGeometry.scale"));
                }
                Some(ScreenPixelSize {
                    width: size.width,
                    height: size.height,
                })
            }
        };

        let device_physical_orientation = source
            .device_physical_orientation
            .map(|orientation| {
                mapped(
                    orientation.as_str(),
                    DevicePhysicalOrientation::from_raw,
                    "screenGeometry.devicePhysicalOrientation",
                )
            })
            .transpose()?;

        let corner_radii = source
            .corner_radii
            .map(|radii| {
                let values = [
                    radii.top_left,
                    radii.top_right,
                    radii.bottom_right,
                    radii.bottom_left,
                ];
                if !values.iter().all(|value| value.is_finite() && *value >= 0.0) {
                    return Err(invalid_output("screenGeometry.cornerRadii"));
                }
                Ok(ScreenCornerRadii {
                    top_left: radii.top_left,
                    top_right: radii.top_right,
                    bottom_right: radii.bottom_right,
                    bottom_left: radii.bottom_left,
                })
            })
            .transpose()?;

        Ok(Self {
            viewport_in_screen_points: viewport,
            pixel_size,
            scale: source.scale,
            orientation,
            device_physical_orientation,
            display: source.display.map(ScreenDisplay::try_from).transpose()?,
            corner_radii,
        })
    }
}

impl TryFrom<trail_api::ScreenDisplay> for ScreenDisplay {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ScreenDisplay) -> Result<Self, Self::Error> {
        if source.identifier < 0
            || source.panel_count < 1
            || !(0..=3).contains(&source.content_rotation)
            || source.native_pixel_size.width <= 0
            || source.native_pixel_size.height <= 0
            || (source.panel_count > 1) != source.posture.is_some()
        {
            return Err(invalid_output("screenGeometry.display"));
        }
        Ok(Self {
            identifier: source.identifier,
            panel_count: source.panel_count,
            posture: source.posture.map(DevicePosture::from),
            native_pixel_size: ScreenPixelSize {
                width: source.native_pixel_size.width,
                height: source.native_pixel_size.height,
            },
            content_rotation: source.content_rotation,
        })
    }
}

impl From<trail_api::DevicePosture> for DevicePosture {
    fn from(source: trail_api::DevicePosture) -> Self {
        match source {
            trail_api::DevicePosture::Folded => Self::Folded,
            trail_api::DevicePosture::Unfolded => Self::Unfolded,
        }
    }
}

impl From<DevicePosture> for trail_api::DevicePosture {
    fn from(source: DevicePosture) -> Self {
        match source {
            DevicePosture::Folded => Self::Folded,
            DevicePosture::Unfolded => Self::Unfolded,
        }
    }
}

impl From<trail_api::DevicePose> for DevicePose {
    fn from(source: trail_api::DevicePose) -> Self {
        match source {
            trail_api::DevicePose::Closed => Self::Closed,
            trail_api::DevicePose::Tent => Self::Tent,
            trail_api::DevicePose::Laptop => Self::Laptop,
            trail_api::DevicePose::Book => Self::Book,
            trail_api::DevicePose::Open => Self::Open,
        }
    }
}

impl From<DevicePose> for trail_api::DevicePose {
    fn from(source: DevicePose) -> Self {
        match source {
            DevicePose::Closed => Self::Closed,
            DevicePose::Tent => Self::Tent,
            DevicePose::Laptop => Self::Laptop,
            DevicePose::Book => Self::Book,
            DevicePose::Open => Self::Open,
        }
    }
}

impl TryFrom<trail_api::DeviceFoldState> for DeviceFoldState {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DeviceFoldState) -> Result<Self, Self::Error> {
        if source.panel_count <= 1
            || source.display_identifier < 0
            || source
                .hinge_angle_degrees
                .is_some_and(|angle| !angle.is_finite())
        {
            return Err(invalid_output("deviceFold.state"));
        }
        Ok(Self {
            posture: source.posture.into(),
            hinge_angle_degrees: source.hinge_angle_degrees,
            display_identifier: source.display_identifier,
            panel_count: source.panel_count,
            orientation: source
                .orientation
                .map(|orientation| {
                    mapped(
                        orientation.as_str(),
                        DevicePhysicalOrientation::from_raw,
                        "deviceFold.state.orientation",
                    )
                })
                .transpose()?,
            pose: source.pose.map(DevicePose::from),
            supported_poses: source
                .supported_poses
                .into_iter()
                .map(DevicePose::from)
                .collect(),
        })
    }
}

/// The identity every Session-scoped answer carries: canonical ids and a positive generation.
pub(crate) fn session_identity(
    device_id: &str,
    session_id: &str,
    generation: i64,
    field: &str,
) -> Result<u64, TrailClientError> {
    positive(generation)
        .filter(|_| is_canonical_identifier(device_id) && is_canonical_identifier(session_id))
        .ok_or_else(|| invalid_output(field))
}

impl TryFrom<trail_api::DeviceFoldResponse> for DeviceFoldResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DeviceFoldResponse) -> Result<Self, Self::Error> {
        let generation = session_identity(
            &source.device_id,
            &source.session_id,
            source.generation,
            "deviceFold.identity",
        )?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            state: source.state.try_into()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::DeviceRotationLockResponse> for DeviceRotationLockResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DeviceRotationLockResponse) -> Result<Self, Self::Error> {
        let generation = session_identity(
            &source.device_id,
            &source.session_id,
            source.generation,
            "deviceRotationLock.identity",
        )?;
        let state = source.state;
        // Locked turns exist exactly while the rotation is locked.
        if state.locked_turns.is_none() != state.automatic
            || state
                .locked_turns
                .is_some_and(|turns| !(0..=3).contains(&turns))
        {
            return Err(invalid_output("deviceRotationLock.state"));
        }
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            state: DeviceRotationLockState {
                automatic: state.automatic,
                changed_by_trail: state.changed_by_trail,
                locked_turns: state.locked_turns,
            },
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::DeviceFoldChangeResponse> for DeviceFoldChangeResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DeviceFoldChangeResponse) -> Result<Self, Self::Error> {
        let field = "deviceFoldChange.identity";
        let generation = session_identity(
            &source.device_id,
            &source.session_id,
            source.generation,
            field,
        )?;
        let sequence = positive(source.sequence)
            .filter(|_| source.duration_milliseconds >= 0)
            .ok_or_else(|| invalid_output(field))?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            sequence,
            before: source.before.try_into()?,
            after: source.after.try_into()?,
            duration_milliseconds: source.duration_milliseconds,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::SessionSnapshot> for SessionSnapshot {
    type Error = TrailClientError;

    fn try_from(source: trail_api::SessionSnapshot) -> Result<Self, Self::Error> {
        let invalid = || invalid_wire_integer("session");
        let generation = unsigned(source.generation).ok_or_else(invalid)?;
        let created_at = unsigned(source.created_monotonic_nanoseconds).ok_or_else(invalid)?;
        let stale_release_count = unsigned(source.stale_release_count).ok_or_else(invalid)?;
        if source.refcount < 0 {
            return Err(invalid());
        }
        let idle_since = source
            .idle_since_monotonic_nanoseconds
            .map(|idle| {
                unsigned(idle)
                    .ok_or_else(|| invalid_wire_integer("session.idleSinceMonotonicNanoseconds"))
            })
            .transpose()?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            daemon_boot_id: source.daemon_boot_id,
            generation,
            boot_identity: source.boot_identity,
            state: SessionState::from_raw(source.state.as_str())
                .unwrap_or(SessionState::Quarantined),
            readiness: SessionReadiness::from_raw(source.readiness.as_str())
                .unwrap_or(SessionReadiness::Failed),
            owners: source
                .owners
                .into_iter()
                .map(SessionOwner::try_from)
                .collect::<Result<_, _>>()?,
            claims: source
                .claims
                .into_iter()
                .map(|claim| SessionClaim {
                    claim_id: claim.claim_id,
                    kind: claim.kind.as_str().to_owned(),
                    owner_id: claim.owner_id,
                })
                .collect(),
            refcount: source.refcount,
            health: SessionHealth::from_raw(source.health.as_str())
                .unwrap_or(SessionHealth::Unknown),
            created_monotonic_nanoseconds: created_at,
            idle_since_monotonic_nanoseconds: idle_since,
            last_failure: source
                .last_failure
                .and_then(|code| TrailClientErrorCode::from_raw(code.as_str())),
            stale_release_count,
        })
    }
}

impl TryFrom<trail_api::SessionOwner> for SessionOwner {
    type Error = TrailClientError;

    fn try_from(source: trail_api::SessionOwner) -> Result<Self, Self::Error> {
        let invalid = || invalid_wire_integer("session.owner");
        Ok(Self {
            owner_id: source.owner_id,
            client_kind: TrailClientKind::from_raw(source.client_kind.as_str())
                .ok_or_else(invalid)?,
            client_instance_id: source.client_instance_id,
            operation: source.operation,
            correlation_id: source.correlation_id,
            acquired_monotonic_nanoseconds: unsigned(source.acquired_monotonic_nanoseconds)
                .ok_or_else(invalid)?,
        })
    }
}

impl TryFrom<trail_api::DeviceDescriptor> for DeviceDescriptor {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DeviceDescriptor) -> Result<Self, Self::Error> {
        let invalid = |_| invalid_wire_integer("device");
        let observed_at = unsigned(source.observed_monotonic_nanoseconds)
            .ok_or_else(|| invalid_wire_integer("device"))?;
        Ok(Self {
            platform: platform(source.platform.as_str(), "device").map_err(invalid)?,
            environment: environment(source.environment.as_str(), "device").map_err(invalid)?,
            observed_state: DeviceObservedState::from_raw(source.observed_state.as_str())
                .ok_or_else(|| invalid_wire_integer("device"))?,
            session_readiness: SessionReadiness::from_raw(source.session_readiness.as_str())
                .ok_or_else(|| invalid_wire_integer("device"))?,
            presence: source
                .presence
                .map(|presence| {
                    mapped(presence.as_str(), DevicePresence::from_raw, "device").map_err(invalid)
                })
                .transpose()?,
            last_transport: source
                .last_transport
                .map(|transport| {
                    mapped(transport.as_str(), DeviceTransport::from_raw, "device")
                        .map_err(invalid)
                })
                .transpose()?,
            display_state: source
                .display_state
                .map(|state| {
                    mapped(state.as_str(), DeviceDisplayState::from_raw, "device").map_err(invalid)
                })
                .transpose()?,
            device_id: source.device_id,
            reference: source.reference,
            name: source.name,
            runtime: source.runtime,
            hardware_model: source.hardware_model,
            model_name: source.model_name,
            manufacturer: source.manufacturer,
            boot_identity: source.boot_identity,
            diagnostic: source.diagnostic.map(safe_diagnostic),
            screen_reader: source.screen_reader.map(ScreenReaderState::from),
            physical_connection: source
                .physical_connection
                .map(PhysicalDeviceConnection::try_from)
                .transpose()?,
            observed_monotonic_nanoseconds: observed_at,
            holder: source.holder.map(TrailDeviceHolder::from),
            is_known: source.known.unwrap_or(false),
            last_seen_milliseconds: source.last_seen_milliseconds,
            usage: source.usage.map(DeviceUsage::try_from).transpose()?,
        })
    }
}

impl TryFrom<trail_api::PhysicalDeviceConnection> for PhysicalDeviceConnection {
    type Error = TrailClientError;

    fn try_from(source: trail_api::PhysicalDeviceConnection) -> Result<Self, Self::Error> {
        let field = "device.physicalConnection";
        Ok(Self {
            transports: source
                .transports
                .iter()
                .map(|transport| {
                    mapped(transport.as_str(), DeviceTransport::from_raw, field)
                })
                .collect::<Result<_, _>>()?,
            active_transport: mapped(
                source.active_transport.as_str(),
                DeviceTransport::from_raw,
                field,
            )?,
            hardware_model: source.hardware_model,
            wireless_set_up: source.wireless_set_up,
            network_address: source.network_address,
        })
    }
}

impl TryFrom<trail_api::PhysicalDeviceConnectionResponse> for PhysicalDeviceConnectionResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::PhysicalDeviceConnectionResponse) -> Result<Self, Self::Error> {
        if source.device_id.as_deref() == Some("") {
            return Err(invalid_output("physicalDeviceConnection.deviceId"));
        }
        Ok(Self {
            device_id: source.device_id,
            metadata: wire_metadata(source.metadata),
        })
    }
}
