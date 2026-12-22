//! The last icons served, kept in memory to answer the binary endpoint.

use std::collections::{HashMap, VecDeque};
use std::sync::{Mutex, PoisonError};

use trail_application::{ApplicationIcon, ApplicationIconDescriptor};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

const MAXIMUM_ENTRIES: usize = 32;

/// An application icon as a Session read it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonApplicationIconResult {
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
    pub icon: ApplicationIcon,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonApplicationIconDescriptorResult {
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
    pub descriptor: ApplicationIconDescriptor,
    pub unchanged: bool,
    pub asset_available: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonApplicationIconAsset {
    pub device_id: DeviceId,
    pub application_id: String,
    pub revision: String,
    pub sha256: String,
    pub media_type: String,
    pub data: Vec<u8>,
}

type Identity = (DeviceId, String);

#[derive(Default)]
struct State {
    entries: HashMap<Identity, DaemonApplicationIconAsset>,
    order: VecDeque<Identity>,
}

#[derive(Default)]
pub struct DaemonApplicationIconStore {
    state: Mutex<State>,
}

impl DaemonApplicationIconStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn cache(
        &self,
        result: &DaemonApplicationIconResult,
        revision_hint: Option<&str>,
    ) -> DaemonApplicationIconDescriptorResult {
        let descriptor = result.icon.descriptor.clone();
        let unchanged = descriptor.revision.is_some() && descriptor.revision.as_deref() == revision_hint;
        if let (Some(data), Some(revision), Some(sha256), Some(media_type)) = (
            &result.icon.data,
            &descriptor.revision,
            &descriptor.sha256,
            &descriptor.media_type,
        ) {
            let identity = (result.device_id.clone(), descriptor.application_id.clone());
            let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            state.entries.insert(
                identity.clone(),
                DaemonApplicationIconAsset {
                    device_id: result.device_id.clone(),
                    application_id: descriptor.application_id.clone(),
                    revision: revision.clone(),
                    sha256: sha256.clone(),
                    media_type: media_type.clone(),
                    data: data.clone(),
                },
            );
            state.order.retain(|kept| *kept != identity);
            state.order.push_back(identity);
            while state.order.len() > MAXIMUM_ENTRIES {
                if let Some(oldest) = state.order.pop_front() {
                    state.entries.remove(&oldest);
                }
            }
        }
        DaemonApplicationIconDescriptorResult {
            device_id: result.device_id.clone(),
            session_id: result.session_id.clone(),
            generation: result.generation,
            unchanged,
            asset_available: result.icon.data.is_some() && !unchanged,
            descriptor,
        }
    }

    pub fn asset(
        &self,
        device_id: &DeviceId,
        application_id: &str,
        revision: &str,
        sha256: &str,
    ) -> TrailResult<DaemonApplicationIconAsset> {
        let identity = (device_id.clone(), application_id.to_owned());
        self.state
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .entries
            .get(&identity)
            .filter(|asset| asset.revision == revision && asset.sha256 == sha256)
            .cloned()
            .ok_or_else(|| {
                TrailError::new(
                    TrailErrorCode::TargetNotFound,
                    "The requested application icon asset is not in the daemon cache.",
                )
                .detail("deviceId", device_id.to_string())
                .detail("applicationId", application_id)
            })
    }
}
