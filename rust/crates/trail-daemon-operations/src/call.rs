//! One operation being served: its request with the services it uses.

use std::sync::Arc;

use serde::de::DeserializeOwned;
use trail_api as api;
use trail_base::{DeviceId, TrailResult};
use trail_daemon_application::DaemonApplication;
use trail_device::DeviceSelectionScope;
use trail_remote::RemoteAccessService;
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_wire::AgentScreenReader;

use crate::{OperationFailure, OperationRequest, OperationServices};

pub(crate) struct Call {
    services: OperationServices,
    request: OperationRequest,
}

impl Call {
    pub(crate) fn new(services: OperationServices, request: OperationRequest) -> Self {
        Self { services, request }
    }

    pub(crate) fn application(&self) -> &DaemonApplication {
        &self.services.application
    }

    pub(crate) fn remote_access(&self) -> Option<&Arc<RemoteAccessService>> {
        self.services.remote_access.as_ref()
    }

    /// The body of an operation that may come without one.
    pub(crate) fn optional_body<T: DeserializeOwned>(&self) -> Result<Option<T>, OperationFailure> {
        if self.request.body.is_empty() { Ok(None) } else { self.body().map(Some) }
    }

    pub(crate) fn body<T: DeserializeOwned>(&self) -> Result<T, OperationFailure> {
        let body = &self.request.body;
        // Every body of the contract is an object; serde would also read one from an array.
        if body.iter().find(|byte| !byte.is_ascii_whitespace()) != Some(&b'{') {
            return Err(OperationFailure::RequestMismatch);
        }
        serde_json::from_slice(body).map_err(|_| OperationFailure::RequestMismatch)
    }

    /// A typed Option treats null as absent. For mutually exclusive inputs the
    /// presence of a field matters, even when it contains no value. Only check
    /// the outer fields, leaving nested JSON documents free to contain nulls.
    pub(crate) fn body_without_null_fields<T: DeserializeOwned>(&self) -> Result<T, OperationFailure> {
        let request = self.body()?;
        if self.request.body.windows(4).any(|word| word == b"null") {
            let fields: serde_json::Map<String, serde_json::Value> = self.body()?;
            if fields.values().any(serde_json::Value::is_null) {
                return Err(OperationFailure::RequestMismatch);
            }
        }
        Ok(request)
    }

    pub(crate) fn path_parameter(&self, name: &str) -> Option<&str> {
        self.request.path.get(name).map(String::as_str)
    }

    pub(crate) fn query_item(&self, name: &str) -> Option<&str> {
        self.request.query.get(name).map(String::as_str)
    }

    pub(crate) fn correlation_id(&self) -> &str {
        &self.request.correlation_id
    }

    /// Whether the request came from a paired device over remote access.
    pub(crate) fn through_remote(&self) -> bool {
        self.request.through_remote
    }

    pub(crate) fn version(&self) -> api::ProtocolVersion {
        self.request.protocol_version
    }

    async fn resolve_device(&self, selector: &str, scope: DeviceSelectionScope) -> TrailResult<DeviceId> {
        if self.through_remote()
            && let Ok(id) = DeviceId::parse(selector)
        {
            id.check_access(true)?;
        }
        self.application().resolve_device_selector(selector, scope).await
    }

    /// The device a Session operation names: it must be started.
    pub(crate) async fn device(&self, selector: &str) -> TrailResult<DeviceId> {
        self.resolve_device(selector, DeviceSelectionScope::Started).await
    }

    /// The device a life cycle operation names, in any state.
    pub(crate) async fn device_in_any_state(&self, selector: &str) -> TrailResult<DeviceId> {
        self.resolve_device(selector, DeviceSelectionScope::Discovered).await
    }

    pub(crate) fn client_kind(&self, kind: api::ClientKind) -> TrailResult<SessionClientKind> {
        trail_wire::session_client_kind(kind, self.request.through_remote)
    }

    pub(crate) fn owner(
        &self,
        kind: api::ClientKind,
        instance_id: &str,
        operation: impl Into<String>,
    ) -> TrailResult<SessionOwnerRequest> {
        SessionOwnerRequest::new(
            self.client_kind(kind)?,
            instance_id,
            operation,
            self.correlation_id(),
            self.request.client_name.as_deref(),
        )
    }

    /// The started device a request names and who asks for it, checked in that order.
    pub(crate) async fn device_and_owner(
        &self,
        device_id: &str,
        kind: api::ClientKind,
        instance_id: &str,
        operation: impl Into<String>,
    ) -> TrailResult<(DeviceId, SessionOwnerRequest)> {
        let device_id = self.device(device_id).await?;
        let owner = self.owner(kind, instance_id, operation)?;
        Ok((device_id, owner))
    }

    /// Who reads the screen, so the `@eN` it names later mean what it was shown.
    pub(crate) fn reader(
        &self,
        device_id: &DeviceId,
        kind: api::ClientKind,
        instance_id: &str,
    ) -> TrailResult<AgentScreenReader> {
        Ok(AgentScreenReader {
            device_id: device_id.clone(),
            kind: self.client_kind(kind)?,
            instance_id: instance_id.to_owned(),
        })
    }

    pub(crate) fn reader_owner(
        &self,
        reader: &AgentScreenReader,
        operation: impl Into<String>,
    ) -> TrailResult<SessionOwnerRequest> {
        SessionOwnerRequest::new(
            reader.kind,
            reader.instance_id.as_str(),
            operation,
            self.correlation_id(),
            self.request.client_name.as_deref(),
        )
    }
}
