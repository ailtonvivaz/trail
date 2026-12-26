//! The phone's accessibility tree as the accessibility tools read it: every node with its frame
//! and traits, and what a hit test names at a point.

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_device_accessibility::{
    IosDeviceAccessibilityHitReading, IosDeviceAccessibilityPerceptionMapper, IosDeviceAccessibilityTreeConnection,
    IosDeviceAccessibilityTreeNode, IosDeviceAccessibilityTreeReading, IosDeviceApplicationProcessLookup,
    IosDeviceAxFrame, IosDeviceAxNode, IosDeviceAxWalk,
};
use trail_ios_shared::{IosAccessibilityRoles, IosAutomationElementType};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{NormalizedPoint, ScreenDisplay, ScreenGeometry, ScreenPixelSize, ScreenRect};

use super::geometry::IosDeviceUiGrid;
use super::{IosDeviceSessionConnection, locked};

static TREE_LOG: Logger = Logger::new(Area::Ios, "device-ax-tree");

const TOGGLE_BUTTON_TRAIT_BIT: u64 = 1 << 53;

#[async_trait]
impl IosDeviceAccessibilityTreeConnection for IosDeviceSessionConnection {
    async fn read_accessibility_tree(
        &self,
        application_id: Option<&str>,
    ) -> TrailResult<IosDeviceAccessibilityTreeReading> {
        self.reading_past_a_freeze(|| self.read_tree(application_id)).await
    }

    async fn accessibility_hit_test(&self, point: NormalizedPoint) -> TrailResult<IosDeviceAccessibilityHitReading> {
        self.reading_past_a_freeze(|| self.hit_test_front_surface(point)).await
    }
}

impl IosDeviceSessionConnection {
    async fn read_tree(&self, application_id: Option<&str>) -> TrailResult<IosDeviceAccessibilityTreeReading> {
        let mut candidates = self.resolve_accessibility_applications(application_id).await?.into_iter();
        let mut application = candidates.next().ok_or_else(no_application)?;
        let (reading, owner) = match (self.read_front_surface(&application, false).await, candidates.next()) {
            // The Home screen's tree is SpringBoard's; if the phone does not vend it, the selected
            // app answers. A device that is not ready (locked) says so as it is: the selected app
            // would hide it.
            (Err(error), Some(selected)) if error.code != TrailErrorCode::DeviceNotReady => {
                TREE_LOG.debug(
                    "accessibility tree of the home application failed; reading the selected application",
                    &[("error", LogValue::error(&error))],
                );
                application = selected;
                self.read_front_surface(&application, false).await?
            }
            (walk, _) => walk?,
        };
        let walk = reading.walk;
        let geometry = self.tree_geometry(walk.nodes.first().and_then(|root| root.frame)).await?;
        Ok(IosDeviceAccessibilityTreeReading {
            application_id: owner.map(str::to_owned).unwrap_or(application),
            geometry,
            nodes: IosDeviceAccessibilityTreeMapper::nodes(&walk)?,
            truncation_reason: walk.truncation.map(|truncation| truncation.as_str().to_owned()),
            keyboard_frame: IosDeviceAccessibilityTreeMapper::keyboard_frame(&walk)?,
        })
    }

    async fn hit_test_front_surface(&self, point: NormalizedPoint) -> TrailResult<IosDeviceAccessibilityHitReading> {
        let application =
            self.resolve_accessibility_applications(None).await?.into_iter().next().ok_or_else(no_application)?;
        let (remote_ax, lookup) = self.require_readable_accessibility().await?;
        let pid = self.resolve_pid(&application, &lookup).await?;
        // The point is in the screen geometry's space, which is the UI's (turned when it draws
        // sideways): the phone's hit test speaks the UI's points.
        let space = match self.element_space(None).await? {
            Some(space) => Some(space),
            None => self.element_space(Some(&application)).await?,
        };
        let Some(space) = space else {
            return Err(TrailError::new(
                TrailErrorCode::ApplicationNotForeground,
                "The application's orientation could not be read; retry with the application in front.",
            )
            .retryable(true)
            .detail("applicationId", application));
        };
        let (x, y) = space.points_of(point);
        let (x, y) = self.hit_test_point(x, y, &space);
        let hit = remote_ax
            .with_reader(|reader| async move { reader.hit_test(x, y).await })
            .await
            .map_err(|error| self.accessibility_error(error))?;
        let geometry = self.current_screen_geometry().await?;
        let Some(hit) = hit else {
            return Ok(IosDeviceAccessibilityHitReading { geometry, node: None, application_id: None });
        };
        Ok(IosDeviceAccessibilityHitReading {
            geometry,
            node: Some(IosDeviceAccessibilityTreeMapper::node(&hit, 0)?),
            application_id: if hit.object.pid == i64::from(pid) {
                Some(application)
            } else if lookup.listed_springboard() == Some(hit.object.pid) {
                Some(IosDeviceApplicationProcessLookup::SPRING_BOARD.to_owned())
            } else {
                None
            },
        })
    }
}

fn no_application() -> TrailError {
    TrailError::new(
        TrailErrorCode::ApplicationNotRunning,
        "No application is in front of the device and none is selected. Launch one first.",
    )
    .retryable(true)
}

impl IosDeviceSessionConnection {
    /// The geometry the tree's frames are in, remembered as the interface's grid.
    pub(super) async fn tree_geometry(&self, root_frame: Option<IosDeviceAxFrame>) -> TrailResult<ScreenGeometry> {
        let lockdown = self.current_screen_geometry().await?;
        let geometry = reconciled_tree_geometry(lockdown, root_frame);
        if root_frame.is_some() {
            *locked(&self.ui_grid) = Some(IosDeviceUiGrid {
                lockdown_viewport: lockdown.viewport_in_screen_points,
                held: lockdown.device_physical_orientation,
                viewport: geometry.viewport_in_screen_points,
            });
        }
        Ok(geometry)
    }

    /// The applications to read, the preferred one first. Never empty.
    pub(super) async fn resolve_accessibility_applications(
        &self,
        application_id: Option<&str>,
    ) -> TrailResult<Vec<String>> {
        if let Some(application_id) = application_id {
            return Ok(vec![application_id.to_owned()]);
        }
        let mut fallback_reason = "no application context";
        let mut home = None;
        if let Some(context) = &self.application_context {
            match context.reconcile().await {
                Ok(observation) => {
                    if let Some(foreground) = observation.visible_application_ids.first() {
                        return Ok(vec![foreground.clone()]);
                    }
                    home = observation.home_application_id.clone();
                    fallback_reason = "nothing in front of the device";
                }
                Err(error) => {
                    fallback_reason = "foreground read failed";
                    TREE_LOG.debug(
                        "accessibility tree could not read the application in front",
                        &[("error", LogValue::error(&error))],
                    );
                }
            }
        }
        let selected = self.session_binding.selected_application_id().await;
        if let Some(home) = home {
            return Ok(std::iter::once(home).chain(selected).collect());
        }
        if let Some(selected) = selected {
            TREE_LOG.debug(
                "accessibility tree falls back to the Session's selected application",
                &[("reason", LogValue::public(fallback_reason))],
            );
            return Ok(vec![selected]);
        }
        Err(no_application())
    }
}

/// `geometry` on the grid the app's root frame says the interface draws in, when it differs from
/// lockdown's by more than rounding.
pub(super) fn reconciled_tree_geometry(
    geometry: ScreenGeometry,
    root_frame: Option<IosDeviceAxFrame>,
) -> ScreenGeometry {
    let Some(root) = root_frame.filter(|root| {
        root.width.is_finite() && root.height.is_finite() && root.width >= 100.0 && root.height >= 100.0
    }) else {
        return geometry;
    };
    let current = geometry.viewport_in_screen_points;
    if (current.width - root.width).abs() <= 2.0 && (current.height - root.height).abs() <= 2.0 {
        return geometry;
    }
    let scale = geometry.scale;
    let pixel_width = (root.width * scale).round() as i64;
    let pixel_height = (root.height * scale).round() as i64;
    let (Ok(rect), Ok(pixels)) =
        (ScreenRect::new(0.0, 0.0, root.width, root.height), ScreenPixelSize::new(pixel_width, pixel_height))
    else {
        return geometry;
    };
    let display = geometry.display.and_then(|existing| {
        let native = if pixel_width > pixel_height {
            ScreenPixelSize::new(pixel_height, pixel_width).unwrap_or(existing.native_pixel_size)
        } else {
            pixels
        };
        // A display that cannot describe the grid is left out.
        ScreenDisplay::new(
            existing.identifier,
            existing.panel_count,
            existing.posture,
            native,
            existing.content_rotation,
        )
        .ok()
    });
    ScreenGeometry::new(rect, Some(pixels), scale, geometry.device_physical_orientation, display, geometry.corner_radii)
        .unwrap_or(geometry)
}

/// The phone's nodes in the shape the accessibility tools read.
pub struct IosDeviceAccessibilityTreeMapper;

impl IosDeviceAccessibilityTreeMapper {
    pub fn nodes(walk: &IosDeviceAxWalk) -> TrailResult<Vec<IosDeviceAccessibilityTreeNode>> {
        walk.nodes.iter().enumerate().map(|(index, node)| Self::node(node, index)).collect()
    }

    pub fn node(node: &IosDeviceAxNode, index: usize) -> TrailResult<IosDeviceAccessibilityTreeNode> {
        use IosAutomationElementType as Type;
        let kind = Type::from_raw_value(node.automation_type);
        let (role, type_subrole) = ax_role(kind);
        let secure = kind == Some(Type::SecureTextField)
            || node.traits & IosDeviceAccessibilityPerceptionMapper::SECURE_TRAIT_BIT != 0;
        let checkable = matches!(kind, Some(Type::CheckBox | Type::Switch | Type::Toggle))
            || node.traits & TOGGLE_BUTTON_TRAIT_BIT != 0;
        let text = if node.value.is_empty() { &node.value_description } else { &node.value };
        let is_text_entry =
            matches!(kind, Some(Type::TextField | Type::SecureTextField | Type::TextView | Type::SearchField));
        Ok(IosDeviceAccessibilityTreeNode {
            index,
            parent_index: node.parent_index,
            depth: node.depth,
            role: role.to_owned(),
            subrole: if secure { Some("AXSecureTextField") } else { type_subrole }.map(str::to_owned),
            label: non_empty(&node.label),
            identifier: non_empty(&node.identifier),
            value: if secure { None } else { non_empty(text) },
            placeholder: non_empty(&node.placeholder),
            frame_in_screen_points: rect(node.frame)?,
            activation_point_in_screen_points: node.activation_point_in_screen_points(),
            enabled: node.is_enabled,
            focused: is_text_entry.then_some(node.is_focused),
            selected: node.is_selected,
            traits_raw: node.traits,
            secure,
            heading: node.traits & IosDeviceAccessibilityPerceptionMapper::HEADER_TRAIT_BIT != 0,
            checkable,
            checked: if checkable { check_state(&node.value) } else { None },
            native_role: format!("automation:{}", node.automation_type),
        })
    }

    /// The keyboard's frame, else the union of its keys'.
    pub fn keyboard_frame(walk: &IosDeviceAxWalk) -> TrailResult<Option<ScreenRect>> {
        let frames = |wanted: &dyn Fn(&IosDeviceAxNode) -> bool| -> Vec<IosDeviceAxFrame> {
            walk.nodes
                .iter()
                .filter(|node| wanted(node))
                .filter_map(|node| node.frame)
                .filter(|frame| frame.width != 0.0 && frame.height != 0.0)
                .collect()
        };
        let kind = |node: &IosDeviceAxNode| IosAutomationElementType::from_raw_value(node.automation_type);
        let containers = frames(&|node| kind(node) == Some(IosAutomationElementType::Keyboard));
        if let Some(container) = containers.first() {
            return rect(Some(*container));
        }
        let keys = frames(&|node| {
            kind(node) == Some(IosAutomationElementType::Key)
                || node.traits & IosAccessibilityRoles::KEYBOARD_KEY_TRAIT_BIT != 0
        });
        rect(keys.into_iter().reduce(union))
    }
}

fn union(a: IosDeviceAxFrame, b: IosDeviceAxFrame) -> IosDeviceAxFrame {
    let x = a.x.min(b.x);
    let y = a.y.min(b.y);
    IosDeviceAxFrame {
        x,
        y,
        width: (a.x + a.width).max(b.x + b.width) - x,
        height: (a.y + a.height).max(b.y + b.height) - y,
    }
}

fn ax_role(kind: Option<IosAutomationElementType>) -> (&'static str, Option<&'static str>) {
    use IosAutomationElementType as Type;
    let Some(kind) = kind else { return ("AXGroup", None) };
    let role = match kind {
        Type::Application => "AXApplication",
        Type::Window => "AXWindow",
        Type::Button => "AXButton",
        Type::PopUpButton => "AXPopUpButton",
        Type::MenuButton => "AXMenuButton",
        Type::ComboBox => "AXComboBox",
        Type::Picker | Type::DatePicker => "AXPicker",
        Type::PickerWheel => "AXPickerWheel",
        Type::Switch | Type::Toggle => "AXSwitch",
        Type::CheckBox => "AXCheckBox",
        Type::RadioButton => "AXRadioButton",
        Type::Tab => return ("AXRadioButton", Some("AXTabButton")),
        Type::Link => "AXLink",
        Type::Image | Type::Icon => "AXImage",
        Type::SearchField => "AXSearchField",
        Type::ScrollView => "AXScrollArea",
        Type::StaticText => "AXStaticText",
        Type::TextField | Type::SecureTextField => "AXTextField",
        Type::TextView => "AXTextArea",
        Type::Slider => "AXSlider",
        Type::Stepper => "AXIncrementor",
        Type::ProgressIndicator | Type::ActivityIndicator => "AXProgressIndicator",
        Type::Table => "AXTable",
        Type::Outline => "AXOutline",
        Type::CollectionView => "AXCollection",
        Type::Grid => "AXGrid",
        Type::TableRow | Type::OutlineRow => "AXRow",
        Type::Cell => "AXCell",
        Type::TabBar => "AXTabBar",
        Type::TabGroup => "AXTabGroup",
        Type::WebView => "AXWebArea",
        Type::Keyboard => "AXKeyboard",
        Type::Key => "AXKey",
        _ => "AXGroup",
    };
    (role, None)
}

fn check_state(value: &str) -> Option<bool> {
    match value {
        "1" => Some(true),
        "0" => Some(false),
        _ => None,
    }
}

fn non_empty(text: &str) -> Option<String> {
    (!text.is_empty()).then(|| text.to_owned())
}

fn rect(frame: Option<IosDeviceAxFrame>) -> TrailResult<Option<ScreenRect>> {
    let Some(frame) = frame else { return Ok(None) };
    if ![frame.x, frame.y, frame.width, frame.height].iter().all(|number| number.is_finite()) {
        return Ok(None);
    }
    ScreenRect::new(frame.x, frame.y, frame.width.max(0.0), frame.height.max(0.0)).map(Some)
}
