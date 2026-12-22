use std::collections::HashSet;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use trail_android::AndroidRunningInstance;
use trail_android::device_restore::android_accessibility_key;
use trail_android_runner::{AndroidRunnerAccessibilityNode, AndroidRunnerAccessibilityToolsConnection};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::SafeDiagnostic;
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ConfirmableEffect, NormalizedPoint};
use trail_tools::{
    AccessibilityHitTestPayload, AccessibilityNode, AccessibilityNodeInit, AccessibilityServiceRestartPayload,
    AccessibilitySettingKey, AccessibilitySettingMutationPayload, AccessibilitySettingState,
    AccessibilitySettingsCatalog, AccessibilitySettingsPayload, AccessibilitySettingsReadMode,
    AccessibilityToolProvider, AccessibilityTreePayload, ToolCapabilityAvailability, ToolCapabilityId,
    ToolCapabilityStatus, ToolOperationAvailability, ToolSessionContext, accessibility_limits,
};

use super::{AndroidAccessibilitySettingsController, AndroidAccessibilitySettingsScope, PLATFORM_KEYS};
use crate::backing::{AndroidToolsBacking, AndroidToolsPlatform};

static LOG: Logger = Logger::new(Area::Android, "accessibility");

const MAXIMUM_NODE_COUNT: i64 = accessibility_limits::MAXIMUM_NODE_COUNT as i64;
const MAXIMUM_DEPTH: i64 = accessibility_limits::MAXIMUM_DEPTH as i64;

#[async_trait]
impl<P: AndroidToolsPlatform> AccessibilityToolProvider for AndroidToolsBacking<P> {
    async fn accessibility_tree(&self, context: &ToolSessionContext) -> TrailResult<AccessibilityTreePayload> {
        self.validate(context)?;
        let snapshot = context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidRunnerAccessibilityToolsConnection>| async move {
                connection.capture_accessibility_tree(MAXIMUM_NODE_COUNT, MAXIMUM_DEPTH).await
            })
            .await?;
        let nodes = snapshot.nodes.into_iter().map(accessibility_node).collect::<TrailResult<_>>()?;
        AccessibilityTreePayload::new(
            snapshot.geometry,
            nodes,
            snapshot.application_id,
            snapshot.truncation_reason,
            None,
        )
    }

    async fn accessibility_hit_test(
        &self,
        point: NormalizedPoint,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilityHitTestPayload> {
        self.validate(context)?;
        let hit = context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidRunnerAccessibilityToolsConnection>| async move {
                connection.hit_test_accessibility(point, MAXIMUM_NODE_COUNT, MAXIMUM_DEPTH).await
            })
            .await?;
        Ok(AccessibilityHitTestPayload { geometry: hit.geometry, node: hit.node.map(accessibility_node).transpose()? })
    }

    async fn accessibility_settings(
        &self,
        mode: AccessibilitySettingsReadMode,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingsPayload> {
        self.validate(context)?;
        let (controller, instance) = self.accessibility_settings_controller(context).await?;
        let payload = controller.read(mode).await?;
        self.confirm_instance(&instance, context).await?;
        Ok(payload)
    }

    async fn apply_accessibility_setting(
        &self,
        key: AccessibilitySettingKey,
        value: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingMutationPayload> {
        self.validate(context)?;
        // The value is checked against the steps this device offers, read with the snapshot.
        AndroidAccessibilitySettingsController::require_platform_key(key)?;
        self.confirm_device_change(
            ConfirmableEffect::ACCESSIBILITY_SETTINGS_CHANGE,
            "Changes an accessibility setting of this Android device until the Session ends; \
             Trail then puts it back as it was.",
            context,
        )?;
        let (controller, instance) = self.accessibility_settings_controller(context).await?;
        let produced = Arc::new(Mutex::new(None));
        let output = produced.clone();
        let (tools, session, value) = (self.clone(), context.clone(), value.to_owned());
        context
            .access
            .perform_ordered_mutation("tools.accessibility.settings.set", true, move || async move {
                // Read from the device now: the ledger keeps the first original of the key, so a
                // second change never overwrites what the device had before Trail.
                let snapshot = controller.capture_native_setting(key).await?;
                tools.record_device_restore(
                    android_accessibility_key(key.as_str()),
                    &snapshot.ledger_restore(),
                    &session,
                )?;
                tools.accessibility_restore_store.preserve_if_absent(&snapshot, &settings_scope(&session));
                let payload = controller.set_and_confirm(key, &value, &snapshot).await?;
                *output.lock().unwrap_or_else(PoisonError::into_inner) = Some(payload);
                Ok(())
            })
            .await?;
        let payload = produced.lock().unwrap_or_else(PoisonError::into_inner).take().ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::Internal,
                "The Android accessibility setting mutation omitted its confirmed result.",
            )
        })?;
        self.confirm_instance(&instance, context).await?;
        Ok(payload)
    }

    async fn restore_accessibility_settings(
        &self,
        settings: &[AccessibilitySettingState],
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingsPayload> {
        self.validate(context)?;
        AccessibilitySettingsCatalog::validate_restore_snapshot(settings, Some(&PLATFORM_KEYS))?;
        self.confirm_device_change(
            ConfirmableEffect::ACCESSIBILITY_SETTINGS_CHANGE,
            "Puts the accessibility settings of this Android device back to the snapshot the caller saved.",
            context,
        )?;
        let (controller, instance) = self.accessibility_settings_controller(context).await?;
        let (tools, scope, targets) = (self.clone(), settings_scope(context), settings.to_vec());
        let restoring = controller.clone();
        context
            .access
            .perform_ordered_mutation("tools.accessibility.settings.restore", true, move || async move {
                tools.restore_settings(&restoring, &targets, &scope).await
            })
            .await?;
        let payload = controller.read(AccessibilitySettingsReadMode::Full).await?;
        self.confirm_instance(&instance, context).await?;
        Ok(payload)
    }

    async fn restart_accessibility_service(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilityServiceRestartPayload> {
        self.validate(context)?;
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "This platform has no accessibility service Trail can restart.",
        )
        .detail("providerId", self.id())
        .detail("deviceId", context.device_id().as_str()))
    }
}

impl<P: AndroidToolsPlatform> AndroidToolsBacking<P> {
    /// Puts each target back from the Session's native snapshot; a failure undoes the ones already
    /// put back.
    async fn restore_settings(
        &self,
        controller: &AndroidAccessibilitySettingsController,
        targets: &[AccessibilitySettingState],
        scope: &AndroidAccessibilitySettingsScope,
    ) -> TrailResult<()> {
        let mut rollbacks = Vec::new();
        let mut restored = HashSet::new();
        let outcome: TrailResult<()> = async {
            for target in targets.iter().filter(|target| target.supported) {
                let Some(target_value) = &target.value else { continue };
                let current = controller.capture_native_setting(target.key).await?;
                let Some(original) = self.accessibility_restore_store.snapshot(target.key, scope) else {
                    if current.semantic_state.value.as_ref() != Some(target_value) {
                        return Err(TrailError::new(
                            TrailErrorCode::CapabilityUnavailable,
                            "The Session has no exact native snapshot for this accessibility setting.",
                        )
                        .detail("setting", target.key.as_str()));
                    }
                    continue;
                };
                if original.semantic_state.value.as_ref() != Some(target_value) {
                    return Err(TrailError::new(
                        TrailErrorCode::InvalidArgument,
                        "The requested accessibility restore value does not match the Session snapshot.",
                    )
                    .detail("setting", target.key.as_str())
                    .detail("snapshotValue", original.semantic_state.value.as_deref().unwrap_or("unsupported"))
                    .detail("requestedValue", target_value.as_str()));
                }
                if current != original {
                    rollbacks.push(current);
                    controller.restore_native_setting(&original).await?;
                }
                restored.insert(target.key);
            }
            Ok(())
        }
        .await;
        if outcome.is_err() {
            for rollback in rollbacks.iter().rev() {
                if let Err(error) = controller.restore_native_setting(rollback).await {
                    LOG.debug(
                        "Accessibility restore rollback failed.",
                        &[("setting", LogValue::public(rollback.key.as_str())), ("cause", LogValue::error(&error))],
                    );
                }
            }
            return outcome;
        }
        self.accessibility_restore_store.remove(&restored, scope);
        Ok(())
    }

    /// Runner-backed operations are advertised only when this exact Session connection has them;
    /// settings additionally need adb. The settings catalog lists only what Android has, so adb
    /// alone decides whether settings are ready.
    pub fn accessibility_capability(&self, ready: bool) -> ToolCapabilityAvailability {
        let has_adb = self.adb_executable_path.is_some();
        let status = |ready| if ready { ToolCapabilityStatus::Ready } else { ToolCapabilityStatus::Unavailable };
        let settings_diagnostic = (!has_adb).then(|| {
            self.host_tool_diagnostic.clone().unwrap_or_else(|| {
                SafeDiagnostic::new(
                    "android_adb_unavailable",
                    "ADB is unavailable for Android accessibility settings.",
                    Vec::new(),
                )
            })
        });
        let runner_diagnostic = (!ready).then(|| {
            SafeDiagnostic::new(
                "android_accessibility_runner_unavailable",
                "The active Android Session does not expose assistive tree operations.",
                Vec::new(),
            )
        });
        let diagnostic = match (ready, has_adb) {
            (false, _) => Some(SafeDiagnostic::new(
                "android_accessibility_runner_unavailable",
                "This Android Session connection does not expose the Runner accessibility capability.",
                Vec::new(),
            )),
            (true, false) => Some(SafeDiagnostic::new(
                "android_accessibility_settings_unavailable",
                "The assistive tree is ready, but Android accessibility settings require ADB.",
                Vec::new(),
            )),
            (true, true) => None,
        };
        let overall = match (ready, has_adb) {
            (true, true) => ToolCapabilityStatus::Ready,
            (false, false) => ToolCapabilityStatus::Unavailable,
            _ => ToolCapabilityStatus::Degraded,
        };
        let settings = |id: &str| ToolOperationAvailability::new(id, status(has_adb), settings_diagnostic.clone());
        ToolCapabilityAvailability::new(
            ToolCapabilityId::Accessibility,
            overall,
            vec![
                ToolOperationAvailability::new("hitTest", status(ready), runner_diagnostic.clone()),
                settings("settings.read"),
                settings("settings.restore"),
                settings("settings.set"),
                ToolOperationAvailability::new("tree", status(ready), runner_diagnostic),
            ],
            diagnostic,
        )
    }

    async fn accessibility_settings_controller(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<(AndroidAccessibilitySettingsController, AndroidRunningInstance)> {
        let Some(adb_path) = &self.adb_executable_path else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "ADB is unavailable for Android accessibility settings.",
            )
            .detail("capability", ToolCapabilityId::Accessibility.as_str())
            .detail("operation", "settings")
            .detail("deviceId", context.device_id().as_str())
            .cause(TrailErrorCode::HostTransportUnavailable));
        };
        let instance = self.require_instance(context).await?;
        let controller = AndroidAccessibilitySettingsController::new(
            adb_path,
            self.command_runner.clone(),
            self.policy.command_timeout.max(Duration::from_nanos(1)),
            &instance,
        );
        Ok((controller, instance))
    }
}

fn settings_scope(context: &ToolSessionContext) -> AndroidAccessibilitySettingsScope {
    AndroidAccessibilitySettingsScope {
        device_id: context.device_id().clone(),
        session_id: context.session_id().to_owned(),
        generation: context.generation(),
    }
}

fn accessibility_node(source: AndroidRunnerAccessibilityNode) -> TrailResult<AccessibilityNode> {
    let position = |value: i64| {
        usize::try_from(value).map_err(|_| {
            TrailError::new(TrailErrorCode::ProtocolMismatch, "The Android Runner sent an invalid tree position.")
        })
    };
    AccessibilityNode::new(AccessibilityNodeInit {
        index: position(source.index)?,
        parent_index: source.parent_index.map(position).transpose()?,
        depth: position(source.depth)?,
        role: source.role,
        subrole: source.subrole,
        label: source.label,
        identifier: source.identifier,
        value: source.value,
        help: source.help,
        placeholder: source.placeholder,
        role_description: source.role_description,
        frame_in_screen_points: source.frame_in_screen_points,
        activation_point_in_screen_points: None,
        enabled: source.enabled,
        focused: source.focused,
        selected: source.selected,
        traits_raw: source.traits_raw,
        secure: source.secure,
        heading: source.heading,
        checkable: source.checkable,
        checked: source.checked,
        application_id: source.package_name,
        native_role: source.class_name,
    })
}
