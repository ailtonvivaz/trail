use async_trait::async_trait;
use trail_runtime::{ScreenPixelSize, ScreenPoint};
use trail_tools::AccessibilityNodeInit;

use super::*;

struct Inspector {
    hit_points: Mutex<Vec<ScreenPoint>>,
}

fn node(index: usize, role: &str, label: &str) -> TrailResult<AccessibilityNode> {
    AccessibilityNode::new(AccessibilityNodeInit {
        index,
        parent_index: index.checked_sub(1),
        depth: index,
        role: Some(role.to_owned()),
        label: Some(label.to_owned()),
        ..Default::default()
    })
}

#[async_trait]
impl IosSimulatorAccessibilityInspecting for Inspector {
    async fn capture_tree(&self, _: &str, _: ScreenGeometry) -> TrailResult<Vec<AccessibilityNode>> {
        Ok(vec![node(0, "AXApplication", "Root")?, node(1, "AXButton", "Continue")?])
    }

    async fn hit_test_batch(
        &self,
        _: &str,
        points: &[ScreenPoint],
        _: ScreenGeometry,
    ) -> TrailResult<Vec<Option<AccessibilityNode>>> {
        self.hit_points.lock().unwrap_or_else(PoisonError::into_inner).extend_from_slice(points);
        points.iter().map(|_| node(0, "AXButton", "Continue").map(Some)).collect()
    }
}

struct Settings {
    unavailable: AccessibilitySettingKey,
    values: Mutex<HashMap<AccessibilitySettingKey, String>>,
}

impl Settings {
    fn new(unavailable: AccessibilitySettingKey) -> Self {
        use AccessibilitySettingKey as Key;
        let values = [
            (Key::Appearance, "light"),
            (Key::TextSize, "L"),
            (Key::BoldText, "off"),
            (Key::IncreaseContrast, "off"),
            (Key::ReduceMotion, "off"),
            (Key::ReduceTransparency, "off"),
            (Key::ButtonShapes, "off"),
            (Key::InvertColors, "off"),
            (Key::ColorFilter, "none"),
        ];
        Self { unavailable, values: Mutex::new(values.map(|(key, value)| (key, value.to_owned())).into()) }
    }

    fn values(&self) -> std::sync::MutexGuard<'_, HashMap<AccessibilitySettingKey, String>> {
        self.values.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

#[async_trait]
impl IosSimulatorHostAccessibilitySettingsControlling for Settings {
    async fn read_host_setting(&self, key: AccessibilitySettingKey, _: &str) -> TrailResult<String> {
        Ok(self.values()[&key].clone())
    }

    async fn set_host_setting(&self, key: AccessibilitySettingKey, value: &str, _: &str) -> TrailResult<()> {
        self.values().insert(key, value.to_owned());
        Ok(())
    }
}

#[async_trait]
impl IosSimulatorGuestAccessibilitySettingsControlling for Settings {
    async fn read_guest_settings(
        &self,
        _: &str,
    ) -> TrailResult<HashMap<AccessibilitySettingKey, AccessibilitySettingState>> {
        self.values()
            .iter()
            .filter(|(key, _)| !key.is_fast_host_setting())
            .map(|(&key, value)| {
                let state = if key == self.unavailable {
                    unsupported(key, "Private symbol unavailable.")?
                } else {
                    AccessibilitySettingState::new(key, Some(value.clone()), true, None)?
                };
                Ok((key, state))
            })
            .collect()
    }

    async fn set_guest_setting(&self, key: AccessibilitySettingKey, value: &str, _: &str) -> TrailResult<()> {
        self.values().insert(key, value.to_owned());
        Ok(())
    }
}

struct NoAppAccess;

#[async_trait]
impl IosAccessibilityAppAccessRestoring for NoAppAccess {
    async fn restore_app_access(&self, _: &ToolSessionContext) -> TrailResult<bool> {
        Ok(false)
    }
}

fn tools(inspector: Arc<Inspector>) -> IosSimulatorAccessibilityTools {
    let settings = Arc::new(Settings::new(AccessibilitySettingKey::ColorFilter));
    IosSimulatorAccessibilityTools {
        provider_id: "ios-simulator".to_owned(),
        namespace: DeviceNamespace::IosSimulator,
        inspector,
        host_settings: settings.clone(),
        guest_settings: settings,
        app_access: Arc::new(NoAppAccess),
    }
}

#[tokio::test]
async fn the_tree_and_hit_test_keep_the_sessions_geometry_and_normalized_coordinates() -> TrailResult<()> {
    let inspector = Arc::new(Inspector { hit_points: Mutex::default() });
    let tools = tools(inspector.clone());
    let geometry = ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 100.0, 200.0)?,
        Some(ScreenPixelSize::new(300, 600)?),
        3.0,
        None,
        None,
        None,
    )?;

    let tree = tools.tree("udid", geometry, async { Ok(false) }).await?;
    assert_eq!(
        tree.nodes.iter().map(|node| node.label.as_deref()).collect::<Vec<_>>(),
        [Some("Root"), Some("Continue")]
    );
    assert_eq!(tree.geometry, geometry);
    assert_eq!(tree.keyboard_frame, None);

    let hit = tools.hit("udid", geometry, NormalizedPoint::new(0.25, 0.75)?).await?;
    assert_eq!(hit.node.and_then(|node| node.label), Some("Continue".to_owned()));
    let observed = inspector.hit_points.lock().unwrap_or_else(PoisonError::into_inner).clone();
    assert_eq!(observed, [ScreenPoint::new(25.0, 150.0)?]);
    Ok(())
}

#[tokio::test]
async fn settings_support_fast_and_full_reads_a_confirmed_change_and_an_idempotent_restore() -> TrailResult<()> {
    use AccessibilitySettingKey as Key;
    let tools = tools(Arc::new(Inspector { hit_points: Mutex::default() }));
    let keys = |settings: &[AccessibilitySettingState]| settings.iter().map(|state| state.key).collect::<Vec<_>>();

    let fast = tools.read_settings(AccessibilitySettingsReadMode::Fast, "udid").await?;
    assert_eq!(keys(&fast.settings), [Key::Appearance, Key::TextSize, Key::IncreaseContrast]);

    let original = tools.read_settings(AccessibilitySettingsReadMode::Full, "udid").await?;
    let ios: Vec<Key> = AccessibilitySettingsCatalog::ios().into_iter().map(|row| row.key).collect();
    // iOS lists only its own settings: no display size.
    assert_eq!(original.catalog.iter().map(|row| row.key).collect::<Vec<_>>(), ios);
    assert_eq!(keys(&original.settings), ios);
    assert!(!ios.contains(&Key::DisplaySize));
    let state = |key| original.settings.iter().find(|state| state.key == key).cloned();
    assert_eq!(state(Key::TextSize).and_then(|state| state.value), Some("L".to_owned()));
    assert_eq!(state(Key::ColorFilter).map(|state| state.supported), Some(false));
    assert_eq!(state(Key::ReduceMotion).map(|state| state.supported), Some(true));

    let mutation = tools.change_setting(Key::ReduceMotion, "on", "udid").await?;
    assert_eq!(mutation.previous.value.as_deref(), Some("off"));
    assert_eq!(mutation.current.value.as_deref(), Some("on"));
    tools.change_setting(Key::Appearance, "dark", "udid").await?;

    validate_restore(&original.settings)?;
    for _ in 0..2 {
        tools.restore_settings(&original.settings, "udid").await?;
        let restored = tools.read_settings(AccessibilitySettingsReadMode::Full, "udid").await?;
        assert_eq!(restored.settings, original.settings);
    }
    Ok(())
}
