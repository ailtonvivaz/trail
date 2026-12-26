use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use futures_util::FutureExt as _;
use futures_util::future::BoxFuture;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::{IosSimulatorConfiguration, SharedCommandExecutor};
use trail_logging::LogValue;

use crate::LOG;
use crate::hooks_ownership::{DeviceHookState, HookDomain, domain_error, owner_detail};
use crate::hooks_paths::{HookOwnerIdentity, IosSimulatorHooksPaths};
use crate::host_process::IosSimulatorHostProcess;

/// The library to inject, when there is one.
pub type DylibResolver = Arc<dyn Fn() -> BoxFuture<'static, TrailResult<Option<PathBuf>>> + Send + Sync>;
pub type DylibAvailability = Arc<dyn Fn() -> bool + Send + Sync>;
/// Whether the handshake's pid is a live process of this Simulator.
pub type ProcessLiveness = Arc<dyn Fn(i64, &str) -> bool + Send + Sync>;

/// Owns the hooks of every Simulator: the files the injected library reads and the launchd
/// environment that injects it. Clones share the same state.
#[derive(Clone)]
pub struct IosSimulatorHooksCoordinator {
    pub(crate) configuration: IosSimulatorConfiguration,
    pub(crate) command_executor: SharedCommandExecutor,
    pub(crate) timeout: Duration,
    resolve_dylib: DylibResolver,
    dylib_availability: Option<DylibAvailability>,
    pub(crate) process_is_alive: ProcessLiveness,
    /// The owners this coordinator created are authoritative. Environment variables are
    /// observation and baseline only: their presence is never proof of ownership.
    devices: Arc<Mutex<HashMap<String, DeviceHookState>>>,
    pub(crate) transactions: Arc<Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>>,
}

impl IosSimulatorHooksCoordinator {
    pub fn new(configuration: IosSimulatorConfiguration, command_executor: SharedCommandExecutor) -> Self {
        Self {
            configuration,
            command_executor,
            timeout: Duration::from_secs(8),
            resolve_dylib: Arc::new(|| {
                let explicit = std::env::var_os("TRAIL_IOS_HOOKS_DYLIB").filter(|value| !value.is_empty());
                async move { Ok(explicit.map(PathBuf::from)) }.boxed()
            }),
            dylib_availability: None,
            process_is_alive: Arc::new(IosSimulatorHostProcess::is_alive),
            devices: Arc::default(),
            transactions: Arc::default(),
        }
    }

    #[must_use]
    pub fn timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }

    #[must_use]
    pub fn dylib_resolver(mut self, resolver: DylibResolver) -> Self {
        self.resolve_dylib = resolver;
        self
    }

    #[must_use]
    pub fn dylib_availability(mut self, availability: DylibAvailability) -> Self {
        self.dylib_availability = Some(availability);
        self
    }

    #[must_use]
    pub fn process_liveness(mut self, liveness: ProcessLiveness) -> Self {
        self.process_is_alive = liveness;
        self
    }

    /// Takes the library from a builder: it builds on first use and answers discovery cheaply.
    #[must_use]
    pub fn library_builder(self, builder: crate::IosHooksLibraryBuilder) -> Self {
        let available = builder.clone();
        self.dylib_resolver(Arc::new(move || {
            let builder = builder.clone();
            async move { builder.library().await.map(Some) }.boxed()
        }))
        .dylib_availability(Arc::new(move || available.can_provide()))
    }

    /// Capability discovery: cheap when a builder answers, else whether the resolver already has a
    /// library.
    pub async fn hook_binary_is_available(&self) -> bool {
        if let Some(available) = &self.dylib_availability {
            return available();
        }
        match (self.resolve_dylib)().await {
            Ok(library) => library.is_some(),
            Err(error) => {
                LOG.debug(
                    "Could not resolve the iOS hooks binary during capability discovery",
                    &[("cause", LogValue::error(&error))],
                );
                false
            }
        }
    }

    pub(crate) async fn require_dylib(&self, domain: HookDomain) -> TrailResult<String> {
        match (self.resolve_dylib)().await? {
            Some(path) => Ok(path.to_string_lossy().into_owned()),
            None => Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "The iOS hooks dylib is unavailable.")
                .detail("capability", domain.as_str())),
        }
    }

    pub(crate) fn paths(&self, native_identifier: &str) -> IosSimulatorHooksPaths {
        IosSimulatorHooksPaths::new(&self.configuration, native_identifier)
    }

    fn devices(&self) -> MutexGuard<'_, HashMap<String, DeviceHookState>> {
        self.devices.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn state(&self, native_identifier: &str) -> Option<DeviceHookState> {
        self.devices().get(native_identifier).cloned()
    }

    pub(crate) fn remember(&self, native_identifier: &str, state: DeviceHookState) {
        self.devices().insert(native_identifier.to_owned(), state);
    }

    pub(crate) fn forget(&self, native_identifier: &str) {
        self.devices().remove(native_identifier);
    }

    pub(crate) fn require_owner(
        &self,
        identity: &HookOwnerIdentity,
        domain: HookDomain,
        native_identifier: &str,
    ) -> TrailResult<()> {
        let existing = self.state(native_identifier).and_then(|mut state| state.owner(domain).take());
        let Some(existing) = existing else {
            return Err(domain_error(
                "The iOS hook domain has no owner in this coordinator generation.",
                domain,
                native_identifier,
            ));
        };
        if existing.identity == *identity {
            return Ok(());
        }
        Err(owner_detail(
            TrailError::new(
                TrailErrorCode::SessionStale,
                "The iOS hook operation belongs to a stale Session generation.",
            ),
            &existing,
            domain,
            native_identifier,
        ))
    }
}

#[cfg(test)]
#[path = "tests/network_tool.rs"]
mod network_tests;
#[cfg(test)]
#[path = "tests/hooks_coordinator.rs"]
mod tests;
