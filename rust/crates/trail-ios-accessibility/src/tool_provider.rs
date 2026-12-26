//! The accessibility operations of the Simulator's tool provider. The provider that owns every
//! simulator tool implements `AccessibilityToolProvider` by calling these.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};

use trail_base::{DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_ios_input::{IosAccessibilityPerceptionMapper, IosSimulatorProcessIdentity};
use trail_ios_shared::IosAccessibilityRoles;
use trail_ios_toolchain::{IosSimulatorConfiguration, SharedCommandExecutor};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{NormalizedPoint, ScreenGeometry, ScreenRect};
use trail_tools::{
    AccessibilityHitTestPayload, AccessibilityNode, AccessibilityServiceRestartPayload, AccessibilitySettingKey,
    AccessibilitySettingMutationPayload, AccessibilitySettingState, AccessibilitySettingsCatalog,
    AccessibilitySettingsPayload, AccessibilitySettingsReadMode, AccessibilityTreePayload, ToolCapabilityId,
    ToolSessionContext,
};

use crate::bridge::IosSimulatorAccessibilityBridge;
use crate::elements::TREE_LOG;
use crate::inspecting::IosSimulatorAccessibilityInspecting;
use crate::settings::{
    IosSimulatorGuestAccessibilitySettingsController, IosSimulatorGuestAccessibilitySettingsControlling,
    IosSimulatorHostAccessibilitySettingsControlling, guest_setting_keys,
};
use crate::stale_root::{IosAccessibilityAppAccessRestoring, recovering_stale_root};
use crate::surface_adapter::{IosAccessibilitySurfaceAdapter, screen_point};

static SETTINGS_LOG: Logger = Logger::new(Area::Ios, "accessibility.settings");

#[derive(Clone)]
pub struct IosSimulatorAccessibilityTools {
    pub provider_id: String,
    pub namespace: DeviceNamespace,
    pub inspector: Arc<dyn IosSimulatorAccessibilityInspecting>,
    pub host_settings: Arc<dyn IosSimulatorHostAccessibilitySettingsControlling>,
    pub guest_settings: Arc<dyn IosSimulatorGuestAccessibilitySettingsControlling>,
    pub app_access: Arc<dyn IosAccessibilityAppAccessRestoring>,
}

impl IosSimulatorAccessibilityTools {
    /// The tools over the host bridge and the guest helper.
    pub fn new(
        provider_id: impl Into<String>,
        configuration: IosSimulatorConfiguration,
        command_executor: SharedCommandExecutor,
        app_access: Arc<dyn IosAccessibilityAppAccessRestoring>,
    ) -> Self {
        let bridge = Arc::new(IosSimulatorAccessibilityBridge::new());
        Self {
            provider_id: provider_id.into(),
            namespace: DeviceNamespace::IosSimulator,
            inspector: bridge.clone(),
            host_settings: bridge,
            guest_settings: Arc::new(IosSimulatorGuestAccessibilitySettingsController::new(
                configuration,
                command_executor,
            )),
            app_access,
        }
    }

    pub async fn accessibility_tree(&self, context: &ToolSessionContext) -> TrailResult<AccessibilityTreePayload> {
        self.require_context(context)?;
        let geometry = context.access.screen_geometry().await?.geometry;
        self.tree(context.device_id().native_identifier(), geometry, self.app_access.restore_app_access(context)).await
    }

    async fn tree(
        &self,
        udid: &str,
        geometry: ScreenGeometry,
        restore: impl Future<Output = TrailResult<bool>>,
    ) -> TrailResult<AccessibilityTreePayload> {
        let report = recovering_stale_root(|| self.inspector.capture_tree_report(udid, geometry), restore).await?;
        // Each node's owner is its guest process's bundle: an alert or remote view from another
        // process stays visible and filterable. One lookup per process, not per node, and the same
        // attribution Perception reads the app with (`IosAccessibilityTree::attributed`).
        let processes: Vec<Option<i32>> = std::iter::once(report.root_process_id)
            .chain((0..report.nodes.len()).map(|position| report.process_ids.get(position).copied().flatten()))
            .collect();
        let mut owners =
            IosSimulatorProcessIdentity::application_ids(&processes, IosSimulatorProcessIdentity::bundle_identifier)
                .into_iter();
        let application_id = owners.next().flatten();
        let nodes: Vec<AccessibilityNode> =
            report.nodes.iter().zip(owners).map(|(node, owner)| node.with_application_id(owner)).collect();
        let keyboard_frame = self.keyboard_frame(&nodes, udid, geometry).await;
        AccessibilityTreePayload::new(geometry, nodes, application_id, report.truncation_reason, keyboard_frame)
    }

    /// The software keyboard's frame, from the automation view, when the screen reader's read has
    /// keys on screen. That read hangs the keyboard's unnamed parts (suggestions, the area under
    /// the keys) loose beside the keys with no container; the automation view holds them in one,
    /// so a second read (~50 ms, only with keys up) says which unnamed elements are the
    /// keyboard's.
    async fn keyboard_frame(
        &self,
        nodes: &[AccessibilityNode],
        udid: &str,
        geometry: ScreenGeometry,
    ) -> Option<ScreenRect> {
        let key = IosAccessibilityRoles::KEYBOARD_KEY_TRAIT_BIT;
        if !nodes.iter().any(|node| node.traits_raw.unwrap_or(0) & key != 0) {
            return None;
        }
        let report = match self.inspector.capture_perception_tree_report(udid, geometry).await {
            Ok(report) => report,
            Err(error) => {
                // The tree itself was read; without the keyboard's frame its unnamed parts stay
                // in the tree as content, which the reader can still see. Better than no tree.
                TREE_LOG.debug(
                    "Keys on screen, automation read for the keyboard's frame failed",
                    &[("cause", LogValue::error(&error))],
                );
                return None;
            }
        };
        if let Some(reason) = &report.truncation_reason {
            // A cut read can hold half a container: a wrong frame would hide app content.
            TREE_LOG.debug(
                "Keys on screen, automation read for the keyboard's frame was truncated: unnamed elements stay content.",
                &[("reason", LogValue::private(reason))],
            );
            return None;
        }
        let frame =
            IosAccessibilityPerceptionMapper::keyboard_frame(&IosAccessibilitySurfaceAdapter::tree(&report, geometry));
        match frame {
            Some(frame) => TREE_LOG.debug(
                "Keyboard identity from the automation view",
                &[
                    ("x", LogValue::public(frame.x)),
                    ("y", LogValue::public(frame.y)),
                    ("width", LogValue::public(frame.width)),
                    ("height", LogValue::public(frame.height)),
                ],
            ),
            None => TREE_LOG.debug(
                "Keys on screen but the automation view has no system keyboard (an app keypad, or no focused field): unnamed elements stay content.",
                &[],
            ),
        }
        frame
    }

    pub async fn accessibility_hit_test(
        &self,
        point: NormalizedPoint,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilityHitTestPayload> {
        self.require_context(context)?;
        let geometry = context.access.screen_geometry().await?.geometry;
        self.hit(context.device_id().native_identifier(), geometry, point).await
    }

    async fn hit(
        &self,
        udid: &str,
        geometry: ScreenGeometry,
        point: NormalizedPoint,
    ) -> TrailResult<AccessibilityHitTestPayload> {
        let node = self.inspector.hit_test(udid, screen_point(point, &geometry)?, geometry).await?;
        Ok(AccessibilityHitTestPayload { geometry, node })
    }

    pub async fn accessibility_settings(
        &self,
        mode: AccessibilitySettingsReadMode,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingsPayload> {
        self.require_context(context)?;
        self.read_settings(mode, context.device_id().native_identifier()).await
    }

    pub async fn apply_accessibility_setting(
        &self,
        key: AccessibilitySettingKey,
        value: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingMutationPayload> {
        self.require_context(context)?;
        AccessibilitySettingsCatalog::validate(key, value, &AccessibilitySettingsCatalog::ios())?;
        let produced = Arc::new(Mutex::new(None));
        let output = produced.clone();
        let (tools, value) = (self.clone(), value.to_owned());
        let udid = context.device_id().native_identifier().to_owned();
        context
            .access
            .perform_ordered_mutation("tools.accessibility.settings.set", true, move || async move {
                let payload = tools.change_setting(key, &value, &udid).await?;
                *output.lock().unwrap_or_else(PoisonError::into_inner) = Some(payload);
                Ok(())
            })
            .await?;
        produced.lock().unwrap_or_else(PoisonError::into_inner).take().ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::Internal,
                "The accessibility setting mutation omitted its confirmed result.",
            )
        })
    }

    async fn change_setting(
        &self,
        key: AccessibilitySettingKey,
        value: &str,
        udid: &str,
    ) -> TrailResult<AccessibilitySettingMutationPayload> {
        let previous = self.read_setting(key, udid).await?;
        if !previous.supported {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The accessibility setting is unavailable on this Simulator.",
            )
            .detail("setting", key.as_str()));
        }
        self.set_setting(key, value, udid).await?;
        let current = self.read_setting(key, udid).await?;
        if !(current.supported && current.value.as_deref() == Some(value)) {
            return Err(TrailError::new(
                TrailErrorCode::ActionOutcomeUnknown,
                "The accessibility setting could not be confirmed after mutation.",
            )
            .retryable(true)
            .detail("setting", key.as_str()));
        }
        Ok(AccessibilitySettingMutationPayload { previous, current })
    }

    pub async fn restore_accessibility_settings(
        &self,
        settings: &[AccessibilitySettingState],
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingsPayload> {
        self.require_context(context)?;
        validate_restore(settings)?;
        let (tools, targets) = (self.clone(), settings.to_vec());
        let udid = context.device_id().native_identifier().to_owned();
        context
            .access
            .perform_ordered_mutation("tools.accessibility.settings.restore", true, move || async move {
                tools.restore_settings(&targets, &udid).await
            })
            .await?;
        self.read_settings(AccessibilitySettingsReadMode::Full, context.device_id().native_identifier()).await
    }

    /// Puts each target back; a failure undoes the ones already changed, last first.
    async fn restore_settings(&self, targets: &[AccessibilitySettingState], udid: &str) -> TrailResult<()> {
        let mut originals = Vec::new();
        let outcome = self.restore_each(targets, udid, &mut originals).await;
        if outcome.is_err() {
            for (key, value) in originals.iter().rev() {
                if let Err(error) = self.set_setting(*key, value, udid).await {
                    SETTINGS_LOG.debug(
                        "Accessibility restore rollback failed",
                        &[("setting", LogValue::public(key.as_str())), ("cause", LogValue::error(&error))],
                    );
                }
            }
        }
        outcome
    }

    async fn restore_each(
        &self,
        targets: &[AccessibilitySettingState],
        udid: &str,
        originals: &mut Vec<(AccessibilitySettingKey, String)>,
    ) -> TrailResult<()> {
        for target in targets.iter().filter(|target| target.supported) {
            let Some(target_value) = &target.value else { continue };
            let current = self.read_setting(target.key, udid).await?;
            let (true, Some(current_value)) = (current.supported, current.value) else {
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "A restorable accessibility setting became unavailable.",
                )
                .detail("setting", target.key.as_str()));
            };
            if current_value == *target_value {
                continue;
            }
            originals.push((target.key, current_value));
            self.set_setting(target.key, target_value, udid).await?;
            let confirmed = self.read_setting(target.key, udid).await?;
            if confirmed.value.as_ref() != Some(target_value) {
                return Err(TrailError::new(
                    TrailErrorCode::ActionOutcomeUnknown,
                    "Accessibility settings restore could not be confirmed.",
                )
                .detail("setting", target.key.as_str()));
            }
        }
        Ok(())
    }

    /// The Simulator has no accessibility service Trail can restart.
    pub async fn restart_accessibility_service(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilityServiceRestartPayload> {
        self.require_context(context)?;
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "This device has no accessibility service to restart.",
        )
        .detail("providerId", &*self.provider_id)
        .detail("capability", ToolCapabilityId::Accessibility.as_str())
        .detail("operation", "restartService"))
    }

    async fn read_settings(
        &self,
        mode: AccessibilitySettingsReadMode,
        udid: &str,
    ) -> TrailResult<AccessibilitySettingsPayload> {
        let catalog = AccessibilitySettingsCatalog::ios();
        let host = self.read_host_settings(udid).await?;
        if mode != AccessibilitySettingsReadMode::Full {
            return AccessibilitySettingsPayload::new(AccessibilitySettingsReadMode::Fast, catalog, host);
        }
        let guest: TrailResult<Vec<AccessibilitySettingState>> = async {
            let values = self.guest_settings.read_guest_settings(udid).await?;
            guest_setting_keys()
                .map(|key| match values.get(&key) {
                    Some(value) => Ok(value.clone()),
                    None => unsupported(key, "The guest settings controller omitted this setting."),
                })
                .collect()
        }
        .await;
        let guest = match guest {
            Ok(guest) => guest,
            Err(error) => {
                SETTINGS_LOG.debug("Guest accessibility settings read degraded", &[("cause", LogValue::error(&error))]);
                guest_setting_keys().map(|key| unsupported(key, error.to_string())).collect::<TrailResult<_>>()?
            }
        };
        let by_key: HashMap<_, _> = host.into_iter().chain(guest).map(|state| (state.key, state)).collect();
        let settings = catalog.iter().filter_map(|row| by_key.get(&row.key).cloned()).collect();
        AccessibilitySettingsPayload::new(AccessibilitySettingsReadMode::Full, catalog, settings)
    }

    async fn read_host_settings(&self, udid: &str) -> TrailResult<Vec<AccessibilitySettingState>> {
        let mut settings = Vec::new();
        for key in AccessibilitySettingsCatalog::ios().into_iter().map(|row| row.key) {
            if !key.is_fast_host_setting() {
                continue;
            }
            let read = match self.host_settings.read_host_setting(key, udid).await {
                Ok(value) => AccessibilitySettingState::new(key, Some(value), true, None),
                Err(error) => Err(error),
            };
            settings.push(match read {
                Ok(state) => state,
                Err(error) => {
                    SETTINGS_LOG.debug(
                        "Host accessibility setting read degraded",
                        &[("setting", LogValue::public(key.as_str())), ("cause", LogValue::error(&error))],
                    );
                    unsupported(key, error.to_string())?
                }
            });
        }
        Ok(settings)
    }

    async fn read_setting(&self, key: AccessibilitySettingKey, udid: &str) -> TrailResult<AccessibilitySettingState> {
        if key.is_fast_host_setting() {
            let value = self.host_settings.read_host_setting(key, udid).await?;
            return AccessibilitySettingState::new(key, Some(value), true, None);
        }
        self.guest_settings.read_guest_settings(udid).await?.remove(&key).ok_or_else(|| {
            TrailError::new(TrailErrorCode::ProtocolMismatch, "The guest settings controller omitted a catalog key.")
        })
    }

    async fn set_setting(&self, key: AccessibilitySettingKey, value: &str, udid: &str) -> TrailResult<()> {
        if key.is_fast_host_setting() {
            self.host_settings.set_host_setting(key, value, udid).await
        } else {
            self.guest_settings.set_guest_setting(key, value, udid).await
        }
    }

    fn require_context(&self, context: &ToolSessionContext) -> TrailResult<()> {
        let device = context.device_id();
        if device.namespace() == self.namespace {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The iOS Simulator Accessibility provider cannot serve this device namespace.",
        )
        .detail("providerId", &*self.provider_id)
        .detail("expectedNamespace", self.namespace.as_str())
        .detail("actualNamespace", device.namespace().as_str())
        .detail("deviceId", device.as_str())
        .detail("sessionId", context.session_id()))
    }
}

fn validate_restore(settings: &[AccessibilitySettingState]) -> TrailResult<()> {
    let keys: Vec<AccessibilitySettingKey> =
        AccessibilitySettingsCatalog::ios().into_iter().map(|row| row.key).collect();
    AccessibilitySettingsCatalog::validate_restore_snapshot(settings, Some(&keys))
}

fn unsupported(key: AccessibilitySettingKey, reason: impl Into<String>) -> TrailResult<AccessibilitySettingState> {
    AccessibilitySettingState::new(key, None, false, Some(reason.into()))
}

#[cfg(test)]
mod tests;
