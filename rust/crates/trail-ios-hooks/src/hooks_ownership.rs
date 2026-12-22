//! Which Session generation owns each hooks domain of a Simulator.

use std::collections::BTreeSet;

use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::hooks_environment::RemoteState;
use crate::hooks_paths::HookOwnerIdentity;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum HookDomain {
    Network,
    Camera,
}

impl HookDomain {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Network => "network",
            Self::Camera => "camera",
        }
    }
}

#[derive(Debug, Clone)]
pub(crate) struct HookOwner {
    pub identity: HookOwnerIdentity,
    pub application_id: String,
    pub config_path: String,
}

#[derive(Debug, Clone)]
pub(crate) struct DeviceHookState {
    pub baseline: RemoteState,
    pub network: Option<HookOwner>,
    pub camera: Option<HookOwner>,
    pub released_network: Option<HookOwnerIdentity>,
    pub released_camera: Option<HookOwnerIdentity>,
    pub canonical_dylib_path: Option<String>,
}

impl DeviceHookState {
    pub(crate) fn new(baseline: RemoteState) -> Self {
        Self {
            baseline,
            network: None,
            camera: None,
            released_network: None,
            released_camera: None,
            canonical_dylib_path: None,
        }
    }

    pub(crate) fn owner(&mut self, domain: HookDomain) -> &mut Option<HookOwner> {
        match domain {
            HookDomain::Network => &mut self.network,
            HookDomain::Camera => &mut self.camera,
        }
    }

    pub(crate) fn released(&mut self, domain: HookDomain) -> &mut Option<HookOwnerIdentity> {
        match domain {
            HookDomain::Network => &mut self.released_network,
            HookDomain::Camera => &mut self.released_camera,
        }
    }

    pub(crate) fn has_owner(&self) -> bool {
        self.network.is_some() || self.camera.is_some()
    }

    pub(crate) fn claim(
        &mut self,
        domain: HookDomain,
        owner: HookOwner,
        dylib_path: String,
        native_identifier: &str,
    ) -> TrailResult<()> {
        if self.has_owner()
            && let Some(canonical) = &self.canonical_dylib_path
            && *canonical != dylib_path
        {
            return Err(TrailError::new(
                TrailErrorCode::ClaimConflict,
                "Network and Camera must use the same immutable iOS hooks binary.",
            )
            .detail("device", native_identifier)
            .detail("domain", domain.as_str())
            .detail("expectedDylib", canonical.clone())
            .detail("actualDylib", dylib_path));
        }
        if let Some(existing) = self.owner(domain)
            && existing.identity != owner.identity
            && owner.identity.generation <= existing.identity.generation
        {
            let code = if owner.identity.generation < existing.identity.generation {
                TrailErrorCode::SessionStale
            } else {
                TrailErrorCode::ClaimConflict
            };
            return Err(owner_detail(
                TrailError::new(code, "The iOS hook domain belongs to another Session generation."),
                existing,
                domain,
                native_identifier,
            ));
        }
        self.canonical_dylib_path = Some(dylib_path);
        *self.released(domain) = None;
        *self.owner(domain) = Some(owner);
        Ok(())
    }

    /// The environment the owners ask for over what was there before the first of them.
    pub(crate) fn desired(&self) -> RemoteState {
        let mut bundles = bundle_id_set(self.baseline.bundle_ids.as_deref());
        bundles.extend(self.network.iter().chain(&self.camera).map(|owner| owner.application_id.clone()));
        let config = |owner: &Option<HookOwner>, baseline: &Option<String>| {
            owner.as_ref().map(|owner| owner.config_path.clone()).or_else(|| baseline.clone())
        };
        RemoteState {
            dylib_path: if self.has_owner() {
                self.canonical_dylib_path.clone()
            } else {
                self.baseline.dylib_path.clone()
            },
            bundle_ids: (!bundles.is_empty()).then(|| bundles.into_iter().collect::<Vec<_>>().join(",")),
            proxy_config_path: config(&self.network, &self.baseline.proxy_config_path),
            camera_config_path: config(&self.camera, &self.baseline.camera_config_path),
        }
    }

    /// What a coordinator that owns nothing yet takes as the baseline when it clears a domain.
    pub(crate) fn recovered(remote: &RemoteState, excluding: HookDomain) -> Self {
        let other_is_configured = match excluding {
            HookDomain::Network => remote.camera_config_path.is_some(),
            HookDomain::Camera => remote.proxy_config_path.is_some(),
        };
        let kept = |value: &Option<String>, keep: bool| if keep { value.clone() } else { None };
        Self::new(RemoteState {
            dylib_path: kept(&remote.dylib_path, other_is_configured),
            bundle_ids: kept(&remote.bundle_ids, other_is_configured),
            proxy_config_path: kept(&remote.proxy_config_path, excluding != HookDomain::Network),
            camera_config_path: kept(&remote.camera_config_path, excluding != HookDomain::Camera),
        })
    }
}

pub(crate) fn owner_detail(
    error: TrailError,
    existing: &HookOwner,
    domain: HookDomain,
    native_identifier: &str,
) -> TrailError {
    error
        .detail("device", native_identifier)
        .detail("domain", domain.as_str())
        .detail("sessionId", existing.identity.session_id.clone())
        .detail("generation", existing.identity.generation.to_string())
}

pub(crate) fn domain_error(message: &str, domain: HookDomain, native_identifier: &str) -> TrailError {
    TrailError::new(TrailErrorCode::SessionStale, message)
        .detail("device", native_identifier)
        .detail("domain", domain.as_str())
}

fn bundle_id_set(value: Option<&str>) -> BTreeSet<String> {
    value.unwrap_or_default().split(',').filter(|id| !id.is_empty()).map(str::to_owned).collect()
}
