//! Applications, application context, icons, deep links and scenarios as read from the wire.

use serde::Serialize;
use serde::de::DeserializeOwned;

use super::*;

impl From<trail_api::InstalledApplication> for InstalledApplication {
    fn from(source: trail_api::InstalledApplication) -> Self {
        Self {
            application_id: source.application_id,
            name: source.name,
            is_system: source.system,
            bundle_path: source.bundle_path,
            version: source.version,
            build: source.build,
        }
    }
}

impl TryFrom<trail_api::ApplicationListResponse> for ApplicationList {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ApplicationListResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            applications: source.applications.into_iter().map(Into::into).collect(),
            selected_application_id: source.selected_application_id,
            metadata: wire_metadata(source.metadata),
        })
    }
}

fn timestamp(text: &str, field: &str) -> Result<Timestamp, TrailClientError> {
    Timestamp::parse(text).ok_or_else(|| invalid_output(field))
}

impl TryFrom<trail_api::ApplicationDetailsResponse> for ApplicationDetails {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ApplicationDetailsResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            application: source.application.into(),
            installed_at: source
                .installed_at
                .map(|text| timestamp(&text, "applicationDetails.installedAt"))
                .transpose()?,
            updated_at: source
                .updated_at
                .map(|text| timestamp(&text, "applicationDetails.updatedAt"))
                .transpose()?,
            minimum_os_version: source.minimum_os_version,
            target_sdk_version: source.target_sdk_version,
            compile_sdk_version: source.compile_sdk_version,
            xcode_version: source.xcode_version,
            xcode_build: source.xcode_build,
            build_type: source
                .build_type
                .and_then(|value| ApplicationBuildType::from_raw(value.as_str())),
            url_schemes: source.url_schemes,
            link_domains: source.link_domains,
            bundle_size_bytes: source.bundle_size_bytes,
            data_size_bytes: source.data_size_bytes,
            data_container_path: source.data_container_path,
            data_access: source
                .data_access
                .and_then(|value| ApplicationDataAccess::from_raw(value.as_str())),
            distribution: source
                .distribution
                .and_then(|value| ApplicationDistribution::from_raw(value.as_str())),
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl From<trail_api::ApplicationExportResponse> for ApplicationExport {
    fn from(source: trail_api::ApplicationExportResponse) -> Self {
        Self {
            application_id: source.application_id,
            files: source.files,
            metadata: wire_metadata(source.metadata),
        }
    }
}

impl From<trail_api::ApplicationOperation> for ApplicationOperation {
    fn from(source: trail_api::ApplicationOperation) -> Self {
        match source {
            trail_api::ApplicationOperation::Select => Self::Select,
            trail_api::ApplicationOperation::Install => Self::Install,
            trail_api::ApplicationOperation::Uninstall => Self::Uninstall,
            trail_api::ApplicationOperation::Launch => Self::Launch,
            trail_api::ApplicationOperation::Activate => Self::Activate,
            trail_api::ApplicationOperation::Terminate => Self::Terminate,
            trail_api::ApplicationOperation::Reset => Self::Reset,
            trail_api::ApplicationOperation::ClearData => Self::ClearData,
            trail_api::ApplicationOperation::OpenUrl => Self::OpenUrl,
        }
    }
}

impl TryFrom<trail_api::ApplicationOperationResponse> for ApplicationOperationReceipt {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ApplicationOperationResponse) -> Result<Self, Self::Error> {
        let (Ok(generation), Ok(sequence)) = (
            u64::try_from(source.generation),
            u64::try_from(source.sequence),
        ) else {
            return Err(TrailClientError::new(
                TrailClientErrorCode::ProtocolMismatch,
                "Application operation counters are outside their public range.",
            ));
        };
        Ok(Self {
            operation: source.operation.into(),
            device_id: source.device_id,
            application_id: source.application_id,
            selected_application_id: source.selected_application_id,
            session_id: source.session_id,
            generation,
            sequence,
            metadata: wire_metadata(source.metadata),
        })
    }
}

/// The error for an answer about a Desktop feature that does not hold together.
pub fn invalid_parity_data(field: &str) -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::ProtocolMismatch,
        "The daemon returned invalid Desktop parity data.",
    )
    .with_details(vec![TrailErrorDetail::new("field", field)])
}

/// Reads a model whose JSON keys are the wire's own.
fn parity_decode<T: DeserializeOwned>(
    source: &impl Serialize,
    field: &str,
) -> Result<T, TrailClientError> {
    serde_json::to_value(source)
        .and_then(serde_json::from_value)
        .map_err(|_| invalid_parity_data(field))
}

impl TryFrom<trail_api::ApplicationContextResponse> for ApplicationContextSnapshot {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ApplicationContextResponse) -> Result<Self, Self::Error> {
        parity_decode(&source, "applicationContext")
    }
}

impl TryFrom<trail_api::ScenarioValidationResponse> for TrailScenarioValidation {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ScenarioValidationResponse) -> Result<Self, Self::Error> {
        parity_decode(&source, "scenarioValidation")
    }
}

impl TryFrom<trail_api::ScenarioRunStartResponse> for TrailScenarioRunStart {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ScenarioRunStartResponse) -> Result<Self, Self::Error> {
        parity_decode(&source, "scenarioRunStart")
    }
}

impl TryFrom<trail_api::ScenarioRunResponse> for TrailScenarioRunResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ScenarioRunResponse) -> Result<Self, Self::Error> {
        parity_decode(&source, "scenarioRun")
    }
}

fn has_url_scheme(url: &str) -> bool {
    url.split_once(':').is_some_and(|(scheme, _)| {
        scheme.starts_with(|c: char| c.is_ascii_alphabetic())
            && scheme
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.'))
    })
}

/// One application's saved Deep Links, checked against the application that was asked about.
pub fn saved_deep_links(
    source: trail_api::SavedDeepLinkCollectionResponse,
    expected_application_id: &str,
) -> Result<SavedDeepLinkCollection, TrailClientError> {
    if source.application_id != expected_application_id {
        return Err(invalid_parity_data("applicationId"));
    }
    let links = source
        .links
        .into_iter()
        .map(|link| {
            if link.application_id != expected_application_id || !has_url_scheme(&link.url) {
                return Err(invalid_parity_data("deepLink"));
            }
            let created_at = Timestamp::parse(&link.created_at)
                .ok_or_else(|| invalid_parity_data("deepLink"))?;
            Ok(SavedDeepLink {
                id: link.id,
                application_id: link.application_id,
                name: link.name,
                url: link.url,
                created_at,
            })
        })
        .collect::<Result<_, _>>()?;
    Ok(SavedDeepLinkCollection {
        application_id: source.application_id,
        links,
        metadata: wire_metadata(source.metadata),
    })
}

/// The answer to deleting `link_id`, which must name what was asked.
pub fn saved_deep_link_deletion(
    source: trail_api::SavedDeepLinkDeletionResponse,
    application_id: &str,
    link_id: &str,
) -> Result<SavedDeepLinkDeletion, TrailClientError> {
    if source.application_id != application_id || source.link_id != link_id {
        return Err(invalid_parity_data("deepLinkDeletion"));
    }
    Ok(SavedDeepLinkDeletion {
        application_id: source.application_id,
        link_id: source.link_id,
        deleted: source.deleted,
        metadata: wire_metadata(source.metadata),
    })
}

/// The error for application icon data that does not hold together.
pub fn invalid_icon_data(field: &str) -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::ProtocolMismatch,
        "The daemon returned invalid Application icon data.",
    )
    .with_details(vec![TrailErrorDetail::new("field", field)])
}

/// What an icon request answered. With `asset_available` the bytes are read next and checked with
/// [`check_application_icon_asset`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApplicationIconAnswer {
    pub descriptor: ApplicationIconDescriptor,
    pub asset_available: bool,
    pub metadata: ResponseMetadata,
}

/// Checks an icon answer against the application asked about and the revision the caller already
/// holds.
pub fn application_icon_answer(
    source: trail_api::ApplicationIconResponse,
    application_id: &str,
    revision_hint: Option<&str>,
) -> Result<ApplicationIconAnswer, TrailClientError> {
    if source.application_id != application_id {
        return Err(invalid_icon_data("applicationId"));
    }
    let media_type = source.media_type.map(|media| media.as_str().to_owned());
    let availability = match source.availability.as_str() {
        "available" => {
            let holds = source.unavailable_reason.is_none()
                && media_type.is_some()
                && source.byte_count > 0
                && source.byte_count <= 4 * 1_024 * 1_024
                && source.sha256.is_some()
                && source.sha256 == source.revision;
            if !holds {
                return Err(invalid_icon_data("availableDescriptor"));
            }
            ApplicationIconAvailability::Available {}
        }
        _ => {
            let reason = source.unavailable_reason.and_then(|reason| {
                ApplicationIconUnavailableReason::from_raw(reason.as_str())
            });
            let empty = media_type.is_none()
                && source.byte_count == 0
                && source.sha256.is_none()
                && source.revision.is_none()
                && !source.asset_available
                && !source.unchanged;
            match reason.filter(|_| empty) {
                Some(reason) => ApplicationIconAvailability::Unavailable { reason },
                None => return Err(invalid_icon_data("unavailableDescriptor")),
            }
        }
    };
    if source.unchanged
        && (revision_hint != source.revision.as_deref() || source.asset_available)
    {
        return Err(invalid_icon_data("unchanged"));
    }
    if source.asset_available
        && (source.unchanged
            || source.revision.is_none()
            || source.sha256.is_none()
            || media_type.is_none())
    {
        return Err(invalid_icon_data("assetDescriptor"));
    }
    Ok(ApplicationIconAnswer {
        descriptor: ApplicationIconDescriptor {
            application_id: source.application_id,
            availability,
            media_type,
            byte_count: source.byte_count,
            sha256: source.sha256,
            revision: source.revision,
        },
        asset_available: source.asset_available,
        metadata: wire_metadata(source.metadata),
    })
}

/// Checks the headers and bytes of an icon asset against its descriptor. `header` reads a response
/// header by name.
pub fn check_application_icon_asset(
    header: impl Fn(&str) -> Option<String>,
    data: &[u8],
    descriptor: &ApplicationIconDescriptor,
) -> Result<(), TrailClientError> {
    let is = |name: &str, expected: Option<&str>| header(name).as_deref() == expected;
    let length = header("Content-Length").and_then(|value| value.parse::<i64>().ok());
    if !(is("X-Trail-Application-ID", Some(&descriptor.application_id))
        && is("X-Trail-Icon-Revision", descriptor.revision.as_deref())
        && is("X-Trail-Asset-SHA256", descriptor.sha256.as_deref())
        && is("X-Trail-Asset-Content-Type", descriptor.media_type.as_deref())
        && length == Some(descriptor.byte_count))
    {
        return Err(invalid_icon_data("assetHeaders"));
    }
    if !matches!(
        descriptor.media_type.as_deref(),
        Some("image/png" | "image/jpeg")
    ) {
        return Err(invalid_icon_data("assetMediaType"));
    }
    if i64::try_from(data.len()) != Ok(descriptor.byte_count)
        || Some(sha256_hex(data).as_str()) != descriptor.sha256.as_deref()
    {
        return Err(invalid_icon_data("assetIntegrity"));
    }
    Ok(())
}
