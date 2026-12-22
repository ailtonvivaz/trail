//! The steps of the settings tools. A change needs a confirmation (once per Session); the raw value
//! the device had is written to the restore ledger BEFORE the first change of that setting and put
//! back at the end of the Session (after a lost connection, at the next acquisition). The original
//! is read first, so a setting the device refuses to read is not changed (nothing could put it
//! back).

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_base::{TrailError, TrailErrorCode};
use trail_device::DeviceRestoreKey;
use trail_ios_device_contracts::{
    IosDeviceConfigurationRestore, IosDeviceConfigurationSetting, IosDeviceConfigurationSnapshot, IosDeviceRestoreKey,
    IosDeviceStateToolsConnection,
};
use trail_ios_device_diagnostics::IosDeviceCallError;
use trail_runtime::{ConfirmableEffect, ConfirmationRequest};
use trail_tools::{
    AccessibilitySettingKey, AccessibilitySettingMutationPayload, AccessibilitySettingState,
    AccessibilitySettingsCatalog, AccessibilitySettingsPayload, AccessibilitySettingsReadMode,
};

use super::IosDeviceAccessibilityMapper;
use crate::change_guard::{IosDeviceChangeGuarding, restore_value};
use crate::tool_provider::IosDeviceToolsProvider;

/// Per generation cache of the device's last configuration snapshot, so a live slider drag does not
/// pay a full read per tick while the real original is still read before every mutation.
#[derive(Default)]
pub(crate) struct IosDeviceConfigurationCache {
    snapshot: Mutex<Option<IosDeviceConfigurationSnapshot>>,
}

impl IosDeviceConfigurationCache {
    pub fn of(connection: &dyn IosDeviceStateToolsConnection) -> Arc<Self> {
        connection.attachments().value(Self::default)
    }

    fn lock(&self) -> MutexGuard<'_, Option<IosDeviceConfigurationSnapshot>> {
        self.snapshot.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn store(&self, snapshot: IosDeviceConfigurationSnapshot) {
        *self.lock() = Some(snapshot);
    }

    pub fn invalidate(&self) {
        *self.lock() = None;
    }

    pub fn updating(&self, setting: IosDeviceConfigurationSetting, wire_json: &str) -> IosDeviceConfigurationSnapshot {
        let mut current = self.lock();
        let mut updated = current.take().unwrap_or_default();
        updated.values.insert(setting, wire_json.to_owned());
        updated.unreadable.remove(&setting);
        *current = Some(updated.clone());
        updated
    }
}

impl IosDeviceToolsProvider {
    pub(crate) async fn read_accessibility_settings(
        mode: AccessibilitySettingsReadMode,
        connection: &dyn IosDeviceStateToolsConnection,
    ) -> Result<AccessibilitySettingsPayload, IosDeviceCallError> {
        let snapshot = IosDeviceAccessibilityMapper::read_snapshot(connection).await?;
        IosDeviceConfigurationCache::of(connection).store(snapshot.clone());
        let catalog = IosDeviceAccessibilityMapper::catalog();
        let settings = AccessibilitySettingsCatalog::expected_keys(mode, &catalog)
            .into_iter()
            .map(|key| IosDeviceAccessibilityMapper::state(key, &snapshot))
            .collect::<Result<Vec<_>, _>>()?;
        Ok(AccessibilitySettingsPayload::new(mode, catalog, settings)?)
    }

    pub(crate) async fn change_accessibility_setting(
        key: AccessibilitySettingKey,
        value: &str,
        connection: &dyn IosDeviceStateToolsConnection,
        change_guard: &dyn IosDeviceChangeGuarding,
    ) -> Result<AccessibilitySettingMutationPayload, IosDeviceCallError> {
        AccessibilitySettingsCatalog::validate(key, value, &IosDeviceAccessibilityMapper::catalog())?;
        let (Some(setting), Some(wire)) =
            (IosDeviceAccessibilityMapper::setting(key), IosDeviceAccessibilityMapper::wire_json(key, value))
        else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The physical iOS device cannot take that accessibility value.",
            )
            .detail("setting", key.as_str())
            .detail("value", value)
            .into());
        };
        let services = connection.configuration_services()?;
        change_guard.confirm(&ConfirmationRequest::new(
            ConfirmableEffect::ACCESSIBILITY_SETTINGS_CHANGE,
            format!(
                "Changes the {} setting of this iPhone to {value} until the Session ends; Trail then puts the previous \
                 value back.",
                key.as_str()
            ),
        ))?;

        let cache = IosDeviceConfigurationCache::of(connection);
        // Always asks the device: the value recorded as "original" is what the end of the Session
        // puts back, and a cached read could predate a change the user made on the iPhone itself.
        let before = IosDeviceAccessibilityMapper::read_snapshot(connection).await?;
        cache.store(before.clone());
        let previous = IosDeviceAccessibilityMapper::state(key, &before)?;
        // The raw value is what goes back: a setting the device will not read cannot be put back, so
        // it is not changed.
        let Some(original) = before.values.get(&setting) else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The accessibility setting is unavailable on this physical iOS device.",
            )
            .detail("setting", key.as_str())
            .into());
        };
        record_original(change_guard, setting, original)?;
        if let Err(failure) = services.apply_setting(setting, &wire).await {
            // Leave no stale value in the cache: the next read or change must ask the device.
            cache.invalidate();
            return Err(failure.into());
        }

        let updated = cache.updating(setting, &wire);
        let current = IosDeviceAccessibilityMapper::state(key, &updated)?;
        Ok(AccessibilitySettingMutationPayload { previous, current })
    }

    pub(crate) async fn put_back_accessibility_settings(
        targets: &[AccessibilitySettingState],
        connection: &dyn IosDeviceStateToolsConnection,
        change_guard: &dyn IosDeviceChangeGuarding,
    ) -> Result<(), IosDeviceCallError> {
        AccessibilitySettingsCatalog::validate_restore_snapshot(
            targets,
            Some(&IosDeviceAccessibilityMapper::catalog_keys()),
        )?;
        let services = connection.configuration_services()?;
        change_guard.confirm(&ConfirmationRequest::new(
            ConfirmableEffect::ACCESSIBILITY_SETTINGS_CHANGE,
            "Puts the accessibility settings of this iPhone back to the snapshot the caller saved.",
        ))?;
        let cache = IosDeviceConfigurationCache::of(connection);
        let mut snapshot = IosDeviceAccessibilityMapper::read_snapshot(connection).await?;
        cache.store(snapshot.clone());
        for target in targets.iter().filter(|target| target.supported) {
            let Some(target_value) = target.value.as_deref() else { continue };
            let (Some(setting), Some(wire)) = (
                IosDeviceAccessibilityMapper::setting(target.key),
                IosDeviceAccessibilityMapper::wire_json(target.key, target_value),
            ) else {
                continue;
            };
            let current = IosDeviceAccessibilityMapper::state(target.key, &snapshot)?;
            let Some(current_value) = current.value.filter(|_| current.supported) else {
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "A restorable accessibility setting became unavailable.",
                )
                .detail("setting", target.key.as_str())
                .into());
            };
            if current_value == target_value {
                continue;
            }
            // Keeps the Session's own original (the first one wins), so the end of the Session still
            // undoes it.
            if let Some(original) = snapshot.values.get(&setting) {
                record_original(change_guard, setting, original)?;
            }
            if let Err(failure) = services.apply_setting(setting, &wire).await {
                cache.invalidate();
                return Err(failure.into());
            }
            snapshot = IosDeviceAccessibilityMapper::read_snapshot(connection).await?;
            cache.store(snapshot.clone());
            let confirmed = IosDeviceAccessibilityMapper::state(target.key, &snapshot)?;
            if confirmed.value.as_deref() != Some(target_value) {
                return Err(TrailError::new(
                    TrailErrorCode::ActionOutcomeUnknown,
                    "Accessibility settings restore could not be confirmed.",
                )
                .detail("setting", target.key.as_str())
                .into());
            }
        }
        Ok(())
    }
}

fn record_original(
    change_guard: &dyn IosDeviceChangeGuarding,
    setting: IosDeviceConfigurationSetting,
    original: &str,
) -> Result<(), IosDeviceCallError> {
    change_guard.record_restore(
        DeviceRestoreKey::accessibility(setting),
        restore_value(&IosDeviceConfigurationRestore { setting, value_json: original.to_owned() })?,
    )?;
    Ok(())
}
