//! Applications: list, context, presence, icon, details, operations and saved deep links.

use trail_api as api;
use trail_application::{
    ApplicationBuildType, ApplicationContextHealth, ApplicationDataAccess, ApplicationDetails,
    ApplicationDistribution, ApplicationIconAvailability, ApplicationIconUnavailableReason,
    ApplicationList, ApplicationOperation, ApplicationOperationReceipt, InstalledApplication,
    SavedDeepLink, SavedDeepLinkCollection,
};
use trail_base::TrailResult;
use trail_daemon_services::DaemonApplicationIconDescriptorResult;
use trail_runtime::{
    ApplicationPresence, ApplicationPresenceOrigin, ApplicationPresenceSnapshot, ApplicationSurface,
};

use crate::core::inputs::DaemonApplicationContextResult;
use crate::core::mapping::{clamped, exact_int, exact_int64, same_variants, wire_date};
use crate::core::metadata::metadata;

pub fn application_list(
    source: &ApplicationList,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::ApplicationListResponse {
    api::ApplicationListResponse {
        applications: source
            .applications
            .iter()
            .map(installed_application)
            .collect(),
        selected_application_id: source.selected_application_id.clone(),
        metadata: metadata(correlation_id, version),
    }
}

pub fn application_context(
    source: &DaemonApplicationContextResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ApplicationContextResponse> {
    let snapshot = &source.snapshot;
    let (surface, surface_application_id) = application_surface(&snapshot.surface);
    Ok(api::ApplicationContextResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        session_generation: exact_int64(source.session_generation, "sessionGeneration")?,
        surface,
        surface_application_id,
        visible_application_ids: Some(snapshot.visible_application_ids.clone()),
        selected_application_id: snapshot.selected_application_id.clone(),
        application_presence: snapshot
            .application_presence
            .as_ref()
            .map(application_presence_snapshot)
            .transpose()?,
        observation_generation: snapshot
            .generation
            .map(|value| exact_int64(value, "observationGeneration"))
            .transpose()?,
        observation_sequence: snapshot
            .sequence
            .map(|value| exact_int64(value, "observationSequence"))
            .transpose()?,
        observed_at_monotonic_nanoseconds: snapshot
            .observed_at_monotonic_nanoseconds
            .map(|value| exact_int64(value, "observedAtMonotonicNanoseconds"))
            .transpose()?,
        health: context_health(snapshot.health),
        last_failure_code: snapshot
            .last_failure_code
            .map(|code| code.as_str().to_owned()),
        metrics: api::ApplicationContextMetrics {
            event_count: exact_int64(snapshot.metrics.event_count, "eventCount")?,
            pull_count: exact_int64(snapshot.metrics.pull_count, "pullCount")?,
            recovery_count: exact_int64(snapshot.metrics.recovery_count, "recoveryCount")?,
            ignored_observation_count: exact_int64(
                snapshot.metrics.ignored_observation_count,
                "ignoredObservationCount",
            )?,
        },
        metadata: metadata(correlation_id, version),
    })
}

pub fn application_icon(
    source: &DaemonApplicationIconDescriptorResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::ApplicationIconResponse {
    let (availability, unavailable_reason) = match source.descriptor.availability {
        ApplicationIconAvailability::Available => {
            (api::ApplicationIconAvailability::Available, None)
        }
        ApplicationIconAvailability::Unavailable(reason) => (
            api::ApplicationIconAvailability::Unavailable,
            Some(icon_unavailable_reason(reason)),
        ),
    };
    let media_type = match source.descriptor.media_type.as_deref() {
        Some("image/png") => Some(api::ApplicationIconResponseMediaType::ImagePng),
        Some("image/jpeg") => Some(api::ApplicationIconResponseMediaType::ImageJpeg),
        _ => None,
    };
    api::ApplicationIconResponse {
        application_id: source.descriptor.application_id.clone(),
        availability,
        unavailable_reason,
        media_type,
        byte_count: clamped(source.descriptor.byte_count),
        sha256: source.descriptor.sha256.clone(),
        revision: source.descriptor.revision.clone(),
        unchanged: source.unchanged,
        asset_available: source.asset_available,
        metadata: metadata(correlation_id, version),
    }
}

same_variants!(
    fn icon_unavailable_reason(ApplicationIconUnavailableReason) -> api::ApplicationIconUnavailableReason {
        ApplicationNotInstalled, IconNotDeclared, IconAssetMissing, IconAssetUnreadable,
        InvalidImage, UnsupportedMediaType, PayloadTooLarge, ProviderUnavailable,
    }
);

pub fn installed_application(source: &InstalledApplication) -> api::InstalledApplication {
    api::InstalledApplication {
        application_id: source.application_id.clone(),
        name: source.name.clone(),
        system: source.is_system,
        bundle_path: source.bundle_path.clone(),
        version: source.version.clone(),
        build: source.build.clone(),
    }
}

pub fn application_details(
    source: &ApplicationDetails,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::ApplicationDetailsResponse {
    api::ApplicationDetailsResponse {
        application: installed_application(&source.application),
        installed_at: source.installed_at.map(|date| wire_date(date.into())),
        updated_at: source.updated_at.map(|date| wire_date(date.into())),
        minimum_os_version: source.minimum_os_version.clone(),
        target_sdk_version: source.target_sdk_version.clone(),
        compile_sdk_version: source.compile_sdk_version.clone(),
        xcode_version: source.xcode_version.clone(),
        xcode_build: source.xcode_build.clone(),
        build_type: source.build_type.map(build_type),
        url_schemes: source.url_schemes.clone(),
        link_domains: source.link_domains.clone(),
        bundle_size_bytes: source.bundle_size_bytes,
        data_size_bytes: source.data_size_bytes,
        data_container_path: source.data_container_path.clone(),
        data_access: source.data_access.map(data_access),
        distribution: source.distribution.map(distribution),
        metadata: metadata(correlation_id, version),
    }
}

same_variants!(fn build_type(ApplicationBuildType) -> api::ApplicationBuildType {
    Debug, Profile, Release,
});

same_variants!(fn data_access(ApplicationDataAccess) -> api::ApplicationDataAccess {
    Full, Documents, None,
});

same_variants!(fn distribution(ApplicationDistribution) -> api::ApplicationDistribution {
    Development, AdHoc, Enterprise, Store, System, Unknown,
});

pub fn saved_deep_links(
    source: &SavedDeepLinkCollection,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::SavedDeepLinkCollectionResponse {
    api::SavedDeepLinkCollectionResponse {
        application_id: source.application_id.clone(),
        links: source.links.iter().map(saved_deep_link).collect(),
        metadata: metadata(correlation_id, version),
    }
}

fn saved_deep_link(source: &SavedDeepLink) -> api::SavedDeepLink {
    api::SavedDeepLink {
        id: source.id.clone(),
        application_id: source.application_id.clone(),
        name: source.name.clone(),
        url: source.url.clone(),
        created_at: wire_date(source.created_at.into()),
    }
}

pub fn saved_deep_link_deletion(
    application_id: &str,
    link_id: &str,
    deleted: bool,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::SavedDeepLinkDeletionResponse {
    api::SavedDeepLinkDeletionResponse {
        application_id: application_id.to_owned(),
        link_id: link_id.to_owned(),
        deleted,
        metadata: metadata(correlation_id, version),
    }
}

pub fn application_operation(
    source: &ApplicationOperationReceipt,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ApplicationOperationResponse> {
    Ok(api::ApplicationOperationResponse {
        operation: application_operation_kind(source.operation),
        device_id: source.device_id.as_str().to_owned(),
        application_id: source.application_id.clone(),
        selected_application_id: source.selected_application_id.clone(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        sequence: exact_int(source.sequence, "sequence")?,
        metadata: metadata(correlation_id, version),
    })
}

same_variants!(pub(crate) fn application_operation_kind(ApplicationOperation) -> api::ApplicationOperation {
    Select, Install, Uninstall, Launch, Activate, Terminate, Reset, ClearData, OpenUrl,
});

same_variants!(pub fn application_presence(ApplicationPresence) -> api::ApplicationPresence {
    Foreground, Visible, Obscured, Background, NotRunning, Unknown,
});

same_variants!(fn context_health(ApplicationContextHealth) -> api::ApplicationContextHealth {
    Starting, Healthy, Recovering, PullOnly, Stopped,
});

same_variants!(fn presence_origin(ApplicationPresenceOrigin) -> api::ApplicationPresenceOrigin {
    Observed, Inferred, Preserved, Unresolved,
});

fn application_surface(
    source: &ApplicationSurface,
) -> (api::ApplicationContextSurface, Option<String>) {
    match source {
        ApplicationSurface::Application(application_id) => (
            api::ApplicationContextSurface::Application,
            Some(application_id.clone()),
        ),
        ApplicationSurface::Home => (api::ApplicationContextSurface::Home, None),
        ApplicationSurface::SystemUi { .. } => (api::ApplicationContextSurface::SystemUi, None),
        ApplicationSurface::Unknown => (api::ApplicationContextSurface::Unknown, None),
    }
}

fn application_presence_snapshot(
    source: &ApplicationPresenceSnapshot,
) -> TrailResult<api::ApplicationPresenceSnapshot> {
    let (observed_surface, observed_application_id) =
        application_surface(&source.observed_surface);
    let hint = source
        .hint
        .as_ref()
        .map(|hint| {
            TrailResult::Ok(api::ApplicationPresenceHint {
                application_id: hint.application_id.clone(),
                instance_id: hint.instance_id.clone(),
                revision: api::ApplicationContextRevision {
                    generation: exact_int64(hint.revision.generation, "hint.generation")?,
                    sequence: exact_int64(hint.revision.sequence, "hint.sequence")?,
                },
                observed_at_monotonic_nanoseconds: exact_int64(
                    hint.observed_at_monotonic_nanoseconds,
                    "hint.observedAtMonotonicNanoseconds",
                )?,
            })
        })
        .transpose()?;
    Ok(api::ApplicationPresenceSnapshot {
        target_application_id: source.target_application_id.clone(),
        target_application_instance_id: source.target_application_instance_id.clone(),
        presence: application_presence(source.presence),
        observed_surface,
        observed_application_id,
        origin: presence_origin(source.origin),
        hint,
        revision: api::ApplicationContextRevision {
            generation: exact_int64(source.revision.generation, "presence.generation")?,
            sequence: exact_int64(source.revision.sequence, "presence.sequence")?,
        },
        observed_at_monotonic_nanoseconds: exact_int64(
            source.observed_at_monotonic_nanoseconds,
            "presence.observedAtMonotonicNanoseconds",
        )?,
        relaunched: source.relaunched,
    })
}
