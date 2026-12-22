//! What each Session found on the device before it changed an accessibility setting.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Mutex, MutexGuard, PoisonError};

use trail_base::DeviceId;
use trail_tools::AccessibilitySettingKey;

use super::AndroidAccessibilityNativeSettingSnapshot;

const MAXIMUM_SCOPES: usize = 64;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidAccessibilitySettingsScope {
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
}

type Snapshots = HashMap<AccessibilitySettingKey, AndroidAccessibilityNativeSettingSnapshot>;

#[derive(Default)]
struct State {
    snapshots: HashMap<AndroidAccessibilitySettingsScope, Snapshots>,
    order: VecDeque<AndroidAccessibilitySettingsScope>,
}

/// The first native snapshot of each setting a Session changed; the oldest scope leaves when there
/// are too many.
#[derive(Default)]
pub struct AndroidAccessibilitySettingsRestoreStore {
    state: Mutex<State>,
}

impl AndroidAccessibilitySettingsRestoreStore {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn preserve_if_absent(
        &self,
        snapshot: &AndroidAccessibilityNativeSettingSnapshot,
        scope: &AndroidAccessibilitySettingsScope,
    ) {
        let mut state = self.state();
        if !state.snapshots.contains_key(scope) {
            state.snapshots.insert(scope.clone(), Snapshots::new());
            state.order.push_back(scope.clone());
            if state.order.len() > MAXIMUM_SCOPES
                && let Some(evicted) = state.order.pop_front()
            {
                state.snapshots.remove(&evicted);
            }
        }
        if let Some(scoped) = state.snapshots.get_mut(scope) {
            scoped.entry(snapshot.key).or_insert_with(|| snapshot.clone());
        }
    }

    pub fn snapshot(
        &self,
        key: AccessibilitySettingKey,
        scope: &AndroidAccessibilitySettingsScope,
    ) -> Option<AndroidAccessibilityNativeSettingSnapshot> {
        self.state().snapshots.get(scope)?.get(&key).cloned()
    }

    pub fn remove(&self, keys: &HashSet<AccessibilitySettingKey>, scope: &AndroidAccessibilitySettingsScope) {
        let mut state = self.state();
        let Some(scoped) = state.snapshots.get_mut(scope) else { return };
        scoped.retain(|key, _| !keys.contains(key));
        if scoped.is_empty() {
            state.snapshots.remove(scope);
            state.order.retain(|kept| kept != scope);
        }
    }
}
