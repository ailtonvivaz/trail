//! The one way to a device's tools: the toolbox finds the provider of the device's platform, checks
//! what it answers and binds the answer to the Session that produced it.

mod accessibility;
mod app_data;
mod camera;
mod capabilities;
mod location;
mod logs;
mod network;
mod performance;
mod react_native;
pub use react_native::{AppMetro, AppMetroProvider};

pub use network::{
    AppConnectivity, AppTrafficProvider, AppTrafficReader, AppTrafficSink, DebugNetworkToolProvider,
    DebugTrafficReader, NetworkToolProvider,
};

use crate::text::trimmed;
use crate::tool_capability_models::ToolCapabilityAvailability;
use async_trait::async_trait;
use futures_util::future::BoxFuture;
use std::collections::HashMap;
use std::fmt;
use std::future::Future;
use std::sync::{Arc, Mutex, PoisonError};
use trail_base::{
    Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult, capability_of,
};
use trail_diagnostics::DiagnosticsContext;
use trail_location::{LocationAppliedStateStore, LocationSessionAccess, LocationTools};
use trail_react_native::ReactNativeSessionAccess;
use trail_session::DeviceSessionAccess;

/// What every tool provider receives: one lease's way to the device.
///
/// A tool whose contract lives in another crate sees only the part of it that crate names, and its
/// provider gets the whole context back with [`ToolSessionContext::of`].
#[derive(Debug, Clone)]
pub struct ToolSessionContext {
    pub access: DeviceSessionAccess,
}

impl ToolSessionContext {
    pub fn new(access: &DeviceSessionAccess) -> Self {
        Self { access: access.clone() }
    }

    pub fn device_id(&self) -> &DeviceId {
        self.access.device_id()
    }

    pub fn session_id(&self) -> &str {
        self.access.session_id()
    }

    pub fn generation(&self) -> u64 {
        self.access.generation()
    }

    /// The context behind the narrower access another crate's tool contract hands a provider.
    pub fn of<A: Capabilities + ?Sized>(access: &Arc<A>) -> TrailResult<Arc<Self>> {
        capability_of::<Self, _>(access).ok_or_else(|| {
            TrailError::new(TrailErrorCode::Internal, "A Tool provider was called without a device Session.")
        })
    }
}

impl Capabilities for ToolSessionContext {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<Self>(|| self.clone());
    }
}

impl DiagnosticsContext for ToolSessionContext {
    fn device_id(&self) -> &DeviceId {
        self.access.device_id()
    }

    fn session_id(&self) -> &str {
        self.access.session_id()
    }

    fn generation(&self) -> u64 {
        self.access.generation()
    }

    fn boot_identity(&self) -> String {
        self.access.boot_identity()
    }
}

#[async_trait]
impl LocationSessionAccess for ToolSessionContext {
    fn device_id(&self) -> &DeviceId {
        self.access.device_id()
    }

    fn session_id(&self) -> &str {
        self.access.session_id()
    }

    fn generation(&self) -> u64 {
        self.access.generation()
    }

    fn boot_identity(&self) -> String {
        self.access.boot_identity()
    }

    async fn perform_ordered_mutation(
        &self,
        label: &'static str,
        changes_device: bool,
        mutation: BoxFuture<'static, TrailResult<()>>,
    ) -> TrailResult<()> {
        self.access.perform_ordered_mutation(label, changes_device, move || mutation).await.map(drop)
    }
}

impl ReactNativeSessionAccess for ToolSessionContext {
    fn device_id(&self) -> DeviceId {
        self.access.device_id().clone()
    }
}

/// The tools of one device namespace, composed at startup.
///
/// Each tool is a trait of its own that the provider offers through [`Capabilities`]; one it does
/// not offer answers `capability_unavailable`.
#[async_trait]
pub trait ToolProvider: Capabilities {
    fn provider_id(&self) -> &str;
    fn namespace(&self) -> DeviceNamespace;

    async fn capabilities(&self, context: &ToolSessionContext) -> TrailResult<Vec<ToolCapabilityAvailability>>;
}

/// The table of tool providers, fixed at composition: there is no runtime registration and no
/// generic executor of operations.
#[derive(Clone)]
pub struct TrailToolbox {
    providers_by_namespace: Arc<HashMap<DeviceNamespace, Arc<dyn ToolProvider>>>,
    location_tools: LocationTools,
}

impl fmt::Debug for TrailToolbox {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut providers: Vec<&str> =
            self.providers_by_namespace.values().map(|provider| provider.provider_id()).collect();
        providers.sort_unstable();
        f.debug_struct("TrailToolbox").field("providers", &providers).finish_non_exhaustive()
    }
}

impl TrailToolbox {
    pub fn new(
        providers: Vec<Arc<dyn ToolProvider>>,
        location_state_store: Arc<LocationAppliedStateStore>,
    ) -> TrailResult<Self> {
        let mut indexed: HashMap<DeviceNamespace, Arc<dyn ToolProvider>> = HashMap::new();
        let mut namespace_by_id: HashMap<String, DeviceNamespace> = HashMap::new();
        for provider in providers {
            let provider_id = provider.provider_id();
            let namespace = provider.namespace();
            let canonical = trimmed(provider_id);
            if canonical.is_empty() || canonical != provider_id {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "Tool provider ID must be non-empty and trimmed.",
                )
                .detail("field", "providerId")
                .detail("namespace", namespace.as_str()));
            }
            if let Some(existing) = namespace_by_id.get(provider_id) {
                return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Tool provider IDs must be unique.")
                    .detail("providerId", provider_id)
                    .detail("existingNamespace", existing.as_str())
                    .detail("duplicateNamespace", namespace.as_str()));
            }
            if let Some(existing) = indexed.get(&namespace) {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "Only one Tool provider is allowed per device namespace.",
                )
                .detail("namespace", namespace.as_str())
                .detail("existingProviderId", existing.provider_id())
                .detail("duplicateProviderId", provider_id));
            }
            namespace_by_id.insert(provider_id.to_owned(), namespace);
            indexed.insert(namespace, provider);
        }
        Ok(Self { providers_by_namespace: Arc::new(indexed), location_tools: LocationTools::new(location_state_store) })
    }

    pub(crate) fn provider(&self, context: &ToolSessionContext) -> TrailResult<Arc<dyn ToolProvider>> {
        self.provider_of(context.device_id().namespace())
    }

    pub(crate) fn provider_of(&self, namespace: DeviceNamespace) -> TrailResult<Arc<dyn ToolProvider>> {
        self.provider_in(namespace).cloned().ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "No Tool provider is available for this device namespace.",
            )
            .detail("namespace", namespace.as_str())
        })
    }

    /// The provider of a namespace, for static facts about it: no Session and no device I/O.
    pub(crate) fn provider_in(&self, namespace: DeviceNamespace) -> Option<&Arc<dyn ToolProvider>> {
        self.providers_by_namespace.get(&namespace)
    }

    /// The provider of this context's device, as itself and as the tool `T` (written `dyn Trait`).
    /// `missing` words the failure of a platform without that tool.
    pub(crate) fn tool<T: ?Sized + 'static>(
        &self,
        context: &ToolSessionContext,
        missing: impl FnOnce(&dyn ToolProvider) -> TrailError,
    ) -> TrailResult<(Arc<dyn ToolProvider>, Arc<T>)> {
        let provider = self.provider(context)?;
        match capability_of::<T, _>(&provider) {
            Some(tool) => Ok((provider, tool)),
            None => Err(missing(&*provider)),
        }
    }
}

/// Runs `operation` in the device's mutation order and returns what it produced.
pub(crate) async fn ordered<T, F, Fut>(
    access: &DeviceSessionAccess,
    label: &str,
    operation: F,
) -> TrailResult<Option<T>>
where
    T: Send + 'static,
    F: FnOnce() -> Fut + Send + 'static,
    Fut: Future<Output = TrailResult<T>> + Send + 'static,
{
    let produced = Arc::new(Mutex::new(None));
    let output = produced.clone();
    access
        .perform_ordered_mutation(label, true, move || async move {
            let value = operation().await?;
            *output.lock().unwrap_or_else(PoisonError::into_inner) = Some(value);
            Ok(())
        })
        .await?;
    let value = produced.lock().unwrap_or_else(PoisonError::into_inner).take();
    Ok(value)
}
