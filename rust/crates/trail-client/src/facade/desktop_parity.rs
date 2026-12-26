//! The typed operations behind what the Desktop shows: the application in context and its icon,
//! saved Deep Links, places and trips, host cameras and the Network capture's artifacts.

use trail_api as api;
use trail_client_models::{
    ApplicationContextSnapshot, ApplicationIconResult, HostCameraCatalogResult, LocationPlacesSnapshot,
    LocationReadbackResult, LocationSearchResult, LocationTripDestination, LocationTripStatus, NetworkBodyReadResult,
    NetworkBodyReference, NetworkCondition, NetworkConditionState, NetworkEventBackfillResult, NetworkHARExportResult,
    SavedDeepLinkCollection, SavedDeepLinkDeletion, SavedLocationPlace, TrailProtocolVersion, application_icon_answer,
    check_application_icon_asset, invalid_parity_data, saved_deep_link_deletion, saved_deep_links,
    validate_deep_link_application_id, validate_desktop_parity_target, validate_icon_revision_hint,
    validate_location_search, validate_location_trip_control, validate_location_trip_destination,
    validate_network_event_backfill_limit, validate_parity_application_id, validate_parity_network_traffic_id,
    validate_saved_deep_link_id, validate_saved_deep_link_name, validate_saved_deep_link_url,
    validate_saved_location_place,
};
use uuid::Uuid;

use super::{Refusal, mapped, send, validate_resolved_device_id};
use crate::observations::{LocationTripFollow, LocationTripObservationBridge, TrailObservationTopic};
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub(crate) fn validate_desktop_parity_target(&self, device_id: &str) -> TrailClientResult<()> {
        self.validate_operation_identity(device_id)?;
        validate_desktop_parity_target(device_id, &self.client_instance_id).map_err(Refusal::into_client)
    }

    pub async fn application_context(&self, device_id: &str) -> TrailClientResult<ApplicationContextSnapshot> {
        self.validate_desktop_parity_target(device_id)?;
        let request = api::ApplicationContextRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        let context: ApplicationContextSnapshot = mapped(send!(self, get_application_context, request))?;
        validate_resolved_device_id(&context.device_id, "application.context")?;
        Ok(context)
    }

    /// The application's icon; no bytes when the caller's revision is current or there is none.
    pub async fn application_icon(
        &self,
        device_id: &str,
        application_id: &str,
        revision_hint: Option<&str>,
    ) -> TrailClientResult<ApplicationIconResult> {
        self.validate_desktop_parity_target(device_id)?;
        validate_parity_application_id(application_id).map_err(Refusal::into_client)?;
        if let Some(revision_hint) = revision_hint {
            validate_icon_revision_hint(revision_hint).map_err(Refusal::into_client)?;
        }
        let request = api::ApplicationIconRequest {
            device_id: device_id.to_owned(),
            application_id: application_id.to_owned(),
            revision_hint: revision_hint.map(str::to_owned),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        let answer = application_icon_answer(send!(self, get_application_icon, request), application_id, revision_hint)
            .map_err(Refusal::into_client)?;
        let descriptor = answer.descriptor;
        let data = match (&descriptor.revision, &descriptor.sha256) {
            (Some(revision), Some(sha256)) if answer.asset_available => {
                let request = api::ApplicationIconAssetRequest {
                    device_id: device_id.to_owned(),
                    application_id: application_id.to_owned(),
                    revision: revision.clone(),
                    sha256: sha256.clone(),
                    client_kind: self.client_kind,
                    client_instance_id: self.client_instance_id.clone(),
                };
                let asset = send!(self, read_application_icon_asset, request);
                check_application_icon_asset(|name| asset.header(name), &asset.body, &descriptor)
                    .map_err(Refusal::into_client)?;
                Some(asset.body)
            }
            _ => None,
        };
        Ok(ApplicationIconResult { descriptor, data, metadata: answer.metadata })
    }

    pub async fn saved_deep_links(&self, application_id: &str) -> TrailClientResult<SavedDeepLinkCollection> {
        validate_deep_link_application_id(application_id).map_err(Refusal::into_client)?;
        let request = api::SavedDeepLinkApplicationRequest { application_id: application_id.to_owned() };
        saved_deep_links(send!(self, list_saved_deep_links, request), application_id).map_err(Refusal::into_client)
    }

    pub async fn save_deep_link(
        &self,
        application_id: &str,
        name: &str,
        url: &str,
    ) -> TrailClientResult<SavedDeepLinkCollection> {
        validate_deep_link_application_id(application_id).map_err(Refusal::into_client)?;
        validate_saved_deep_link_name(name).map_err(Refusal::into_client)?;
        validate_saved_deep_link_url(url).map_err(Refusal::into_client)?;
        let request = api::SavedDeepLinkSaveRequest {
            application_id: application_id.to_owned(),
            name: name.to_owned(),
            url: url.to_owned(),
        };
        saved_deep_links(send!(self, save_deep_link, request), application_id).map_err(Refusal::into_client)
    }

    pub async fn delete_saved_deep_link(
        &self,
        application_id: &str,
        link_id: &str,
    ) -> TrailClientResult<SavedDeepLinkDeletion> {
        validate_deep_link_application_id(application_id).map_err(Refusal::into_client)?;
        validate_saved_deep_link_id(link_id).map_err(Refusal::into_client)?;
        let request =
            api::SavedDeepLinkDeleteRequest { application_id: application_id.to_owned(), link_id: link_id.to_owned() };
        saved_deep_link_deletion(send!(self, delete_saved_deep_link, request), application_id, link_id)
            .map_err(Refusal::into_client)
    }

    pub async fn current_location(&self, device_id: &str) -> TrailClientResult<LocationReadbackResult> {
        self.validate_desktop_parity_target(device_id)?;
        let request = self.tool_request(device_id);
        let readback: LocationReadbackResult = mapped(send!(self, get_current_location, request))?;
        validate_resolved_device_id(&readback.device_id, "location.readback")?;
        Ok(readback)
    }

    pub async fn location_places(&self) -> TrailClientResult<LocationPlacesSnapshot> {
        mapped(send!(self, get_location_places))
    }

    pub async fn upsert_location_place(&self, place: &SavedLocationPlace) -> TrailClientResult<LocationPlacesSnapshot> {
        validate_saved_location_place(place).map_err(Refusal::into_client)?;
        mapped(send!(self, upsert_location_place, place.into()))
    }

    pub async fn delete_location_place(&self, id: Uuid) -> TrailClientResult<LocationPlacesSnapshot> {
        let request = api::LocationPlaceDeleteRequest { id: id.to_string().to_uppercase() };
        mapped(send!(self, delete_location_place, request))
    }

    pub async fn search_location_places(
        &self,
        query: &str,
        device_id: Option<&str>,
        limit: Option<i64>,
    ) -> TrailClientResult<LocationSearchResult> {
        if let Some(device_id) = device_id {
            self.validate_desktop_parity_target(device_id)?;
        }
        validate_location_search(query, limit).map_err(Refusal::into_client)?;
        let request = api::LocationSearchRequest {
            device_id: device_id.map(str::to_owned),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            query: query.to_owned(),
            limit,
        };
        mapped(send!(self, search_location_places, request))
    }

    pub async fn start_location_trip(
        &self,
        device_id: &str,
        destination: &LocationTripDestination,
        mode: api::LocationTravelMode,
    ) -> TrailClientResult<LocationTripStatus> {
        self.validate_desktop_parity_target(device_id)?;
        validate_location_trip_destination(destination).map_err(Refusal::into_client)?;
        let request = api::LocationTripStartRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            destination: destination.into(),
            mode,
        };
        self.trip(send!(self, start_location_trip, request))
    }

    pub async fn location_trip(&self, device_id: &str) -> TrailClientResult<LocationTripStatus> {
        self.validate_desktop_parity_target(device_id)?;
        let request = self.tool_request(device_id);
        self.trip(send!(self, get_location_trip, request))
    }

    fn trip(&self, answer: api::LocationTripStatusResponse) -> TrailClientResult<LocationTripStatus> {
        let status: LocationTripStatus = mapped(answer)?;
        validate_resolved_device_id(&status.device_id, "location.trip")?;
        Ok(status)
    }

    pub async fn open_location_trip_observation(&self, device_id: &str) -> TrailClientResult<LocationTripFollow> {
        self.validate_desktop_parity_target(device_id)?;
        let upstream = self.observe(TrailObservationTopic::<api::LocationTripStatusResponse>::location_trip(device_id));
        LocationTripObservationBridge::open(device_id, upstream).await
    }

    pub async fn control_location_trip(
        &self,
        device_id: &str,
        action: api::LocationTripControlAction,
        mode: Option<api::LocationTravelMode>,
    ) -> TrailClientResult<LocationTripStatus> {
        self.validate_desktop_parity_target(device_id)?;
        let checked = trail_client_models::LocationTripControlAction::from_raw(action.as_str())
            .ok_or_else(|| invalid_parity_data("action").into_client())?;
        let checked_mode = mode
            .map(|mode| {
                trail_client_models::LocationTravelMode::from_raw(mode.as_str())
                    .ok_or_else(|| invalid_parity_data("mode").into_client())
            })
            .transpose()?;
        validate_location_trip_control(checked, checked_mode).map_err(Refusal::into_client)?;
        let request = api::LocationTripControlRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            action,
            mode,
        };
        self.trip(send!(self, control_location_trip, request))
    }

    pub async fn host_cameras(&self, device_id: &str) -> TrailClientResult<HostCameraCatalogResult> {
        self.validate_desktop_parity_target(device_id)?;
        let request = self.camera_request(device_id);
        let catalog: HostCameraCatalogResult = mapped(send!(self, list_host_cameras, request))?;
        validate_resolved_device_id(&catalog.device_id, "camera.host")?;
        Ok(catalog)
    }

    pub async fn read_network_body(
        &self,
        traffic_id: &str,
        reference: &NetworkBodyReference,
    ) -> TrailClientResult<NetworkBodyReadResult> {
        validate_parity_network_traffic_id(traffic_id).map_err(Refusal::into_client)?;
        let request = api::NetworkBodyReadRequest { traffic_id: traffic_id.to_owned(), reference: reference.into() };
        let answer = send!(self, read_network_body, request);
        let holds = |name: &str, expected: &str| answer.header(name).as_deref() == Some(expected);
        if !(holds("X-Trail-Traffic-ID", traffic_id)
            && holds("X-Trail-Body-SHA256", &reference.sha256)
            && holds("X-Trail-Body-Byte-Count", &reference.captured_count.to_string()))
        {
            return Err(invalid_parity_data("networkBody.headers").into_client());
        }
        NetworkBodyReadResult::new(traffic_id, reference.clone(), answer.body, TrailProtocolVersion::CURRENT)
            .map_err(Refusal::into_client)
    }

    pub async fn export_network_har(&self, traffic_id: &str) -> TrailClientResult<NetworkHARExportResult> {
        validate_parity_network_traffic_id(traffic_id).map_err(Refusal::into_client)?;
        let request = api::NetworkTrafficArtifactRequest { traffic_id: traffic_id.to_owned() };
        let answer = send!(self, export_network_har, request);
        if answer.header("X-Trail-Traffic-ID").as_deref() != Some(traffic_id) {
            return Err(invalid_parity_data("trafficId").into_client());
        }
        // The document travels as a JSON string.
        let document: String =
            serde_json::from_slice(&answer.body).map_err(|_| invalid_parity_data("data").into_client())?;
        NetworkHARExportResult::new(traffic_id, document.into_bytes(), TrailProtocolVersion::CURRENT)
            .map_err(Refusal::into_client)
    }

    pub async fn read_network_event_backfill(
        &self,
        traffic_id: &str,
        limit: i64,
    ) -> TrailClientResult<NetworkEventBackfillResult> {
        validate_parity_network_traffic_id(traffic_id).map_err(Refusal::into_client)?;
        validate_network_event_backfill_limit(limit).map_err(Refusal::into_client)?;
        let request = api::NetworkEventBackfillRequest { traffic_id: traffic_id.to_owned(), limit };
        let result: NetworkEventBackfillResult = mapped(send!(self, read_network_event_backfill, request))?;
        if result.traffic_id != traffic_id || usize::try_from(limit).is_ok_and(|limit| result.events.len() > limit) {
            return Err(invalid_parity_data("networkBackfill").into_client());
        }
        Ok(result)
    }

    pub async fn apply_network_condition(
        &self,
        traffic_id: &str,
        condition: &NetworkCondition,
    ) -> TrailClientResult<NetworkConditionState> {
        validate_parity_network_traffic_id(traffic_id).map_err(Refusal::into_client)?;
        let request =
            api::NetworkConditionApplyRequest { traffic_id: traffic_id.to_owned(), condition: condition.into() };
        condition_of(traffic_id, send!(self, apply_network_condition, request))
    }

    pub async fn network_condition_state(&self, traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        validate_parity_network_traffic_id(traffic_id).map_err(Refusal::into_client)?;
        let request = api::NetworkTrafficArtifactRequest { traffic_id: traffic_id.to_owned() };
        condition_of(traffic_id, send!(self, get_network_condition_state, request))
    }

    pub async fn clear_network_condition(&self, traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        validate_parity_network_traffic_id(traffic_id).map_err(Refusal::into_client)?;
        let request = api::NetworkTrafficArtifactRequest { traffic_id: traffic_id.to_owned() };
        condition_of(traffic_id, send!(self, clear_network_condition, request))
    }

    pub async fn reconcile_network_condition(&self, traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        validate_parity_network_traffic_id(traffic_id).map_err(Refusal::into_client)?;
        let request = api::NetworkTrafficArtifactRequest { traffic_id: traffic_id.to_owned() };
        condition_of(traffic_id, send!(self, reconcile_network_condition, request))
    }
}

fn condition_of(
    traffic_id: &str,
    answer: api::NetworkConditionStateResponse,
) -> TrailClientResult<NetworkConditionState> {
    let state: NetworkConditionState = mapped(answer)?;
    if state.traffic_id != traffic_id {
        return Err(invalid_parity_data("trafficId").into_client());
    }
    Ok(state)
}
