//! Where an element is in the interface's point space, and what answers a hit test there.

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::DeviceLockErrors;
use trail_ios_device_accessibility::{
    IosDeviceAccessibilityPerceptionMapper, IosDeviceApplicationProcessLookup, IosDeviceAxCoordinates,
    IosDeviceAxError, IosDeviceAxFrame, IosDeviceAxNode, IosDeviceAxReadError, IosDeviceAxWalk,
};
use trail_ios_shared::{
    IosAccessibilityActivation, IosAccessibilityCandidate, IosAccessibilityTextFocus, IosFieldEditor, IosFocusMiss,
};
use trail_logging::LogValue;
use trail_runtime::{
    DevicePhysicalOrientation, ElementCoverage, ElementObservationConnection, ElementSignature, GroundedElement,
    NormalizedPoint, PerceptionRole, ScreenGeometry, ScreenPoint, ScreenRect, TapHitTest, TapHitVerdict,
};

use super::{IosDeviceSessionConnection, LOG, locked};

/// The interface's point space as the device is held now.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(super) struct IosDeviceElementSpace {
    pub ui_viewport: ScreenRect,
    pub held: DevicePhysicalOrientation,
    pub scale: f64,
}

impl IosDeviceElementSpace {
    pub fn ui_is_landscape(&self) -> bool {
        self.ui_viewport.width > self.ui_viewport.height
    }

    pub fn geometry(&self) -> TrailResult<ScreenGeometry> {
        ScreenGeometry::new(self.ui_viewport, None, self.scale, None, None, None)
    }

    pub fn points_of(&self, point: NormalizedPoint) -> (f64, f64) {
        (self.ui_viewport.x + point.x * self.ui_viewport.width, self.ui_viewport.y + point.y * self.ui_viewport.height)
    }

    pub fn panel_point_from_ui(&self, point: NormalizedPoint) -> TrailResult<NormalizedPoint> {
        let (x, y) = IosDeviceAxCoordinates::panel_point(point.x, point.y, self.held, self.ui_is_landscape());
        NormalizedPoint::new(x, y)
    }
}

fn is_device_locked(error: &TrailError) -> bool {
    error.details.iter().any(|detail| detail.key == "reason" && detail.value == TrailError::DEVICE_LOCKED_REASON)
}

impl IosDeviceSessionConnection {
    /// An accessibility read's failure as the error a caller gets.
    pub(super) fn accessibility_error(&self, error: IosDeviceAxError) -> TrailError {
        match error {
            IosDeviceAxError::Trail(error) => error,
            other => TrailError::new(TrailErrorCode::Internal, other.to_string()),
        }
    }

    /// `None` when the device is held sideways and nothing says whether the interface turned.
    pub(super) async fn element_space(
        &self,
        application_id: Option<&str>,
    ) -> TrailResult<Option<IosDeviceElementSpace>> {
        let geometry = self.current_screen_geometry().await?;
        let held = geometry.device_physical_orientation.unwrap_or(DevicePhysicalOrientation::Portrait);
        // The tree already established the screen's point grid. Asking the covered app
        // again here can block the very tap that would dismiss a system dialog.
        let grid = *locked(&self.ui_grid);
        let system_front = locked(&self.tree_outline).root(IosDeviceApplicationProcessLookup::SPRING_BOARD).is_some();
        if (application_id.is_none() || system_front)
            && let Some(ui_viewport) = grid.and_then(|grid| grid.viewport_for(&geometry))
        {
            self.require_readable_accessibility().await?;
            return Ok(Some(IosDeviceElementSpace { ui_viewport, held, scale: geometry.scale }));
        }
        let mut viewport = geometry.viewport_in_screen_points;
        let root = match application_id {
            Some(application_id) => self.application_root_frame(application_id).await?,
            None => None,
        };
        // An unusable frame says as little as none.
        let root = root
            .filter(|root| root.width > 0.0 && root.height > 0.0)
            .and_then(|root| ScreenRect::new(root.x, root.y, root.width, root.height).ok());
        use DevicePhysicalOrientation as Held;
        if let Some(rect) = root {
            viewport = rect;
        } else if viewport.width <= viewport.height && matches!(held, Held::LandscapeLeft | Held::LandscapeRight) {
            return Ok(None);
        }
        Ok(Some(IosDeviceElementSpace { ui_viewport: viewport, held, scale: geometry.scale }))
    }

    pub(super) async fn application_root_frame(&self, application_id: &str) -> TrailResult<Option<IosDeviceAxFrame>> {
        // The lock screen answers nothing a reader may use: refuse before any read.
        let (remote_ax, process_lookup) = self.require_readable_accessibility().await?;
        let pid = match process_lookup.process_id(application_id).await {
            Ok(Some(pid)) => i64::from(pid),
            Ok(None) => return Ok(None),
            Err(error) => {
                LOG.debug(
                    "physical device app process lookup for the UI space failed",
                    &[
                        ("device", LogValue::id(&self.udid)),
                        ("error.type", LogValue::error_type(&error)),
                        ("error", LogValue::error(&error)),
                    ],
                );
                return Ok(None);
            }
        };
        let last_root = locked(&self.tree_outline).root(application_id);
        let frame = remote_ax
            .with_reader(|reader| async move {
                let (_, element) = reader.application_element(pid, last_root).await?;
                Ok(element.and_then(|element| element.node.frame))
            })
            .await;
        match frame {
            Ok(frame) => Ok(frame),
            Err(IosDeviceAxError::Read(IosDeviceAxReadError::NoApplicationObject { .. })) => Ok(None),
            Err(error) => Err(self.accessibility_error(error)),
        }
    }

    pub(super) fn element_point(grounding: &GroundedElement, geometry: &ScreenGeometry) -> Option<NormalizedPoint> {
        IosAccessibilityActivation::normalized_point(
            element_activation(grounding),
            Some(grounding.signature.frame_in_screen_points),
            geometry,
        )
    }

    pub(super) fn element_position(grounding: &GroundedElement, geometry: &ScreenGeometry) -> Option<(f64, f64)> {
        IosAccessibilityActivation::normalized_position(element_activation(grounding), geometry)
    }

    pub(super) fn element_ui_point(grounding: &GroundedElement) -> Option<ScreenPoint> {
        element_activation(grounding)
    }

    pub(super) async fn hit_test_occupant(&self, x: f64, y: f64) -> TrailResult<Option<IosDeviceAxNode>> {
        // A hit test names whatever is drawn at the point, text included: a locked device must
        // not answer it.
        let (remote_ax, _) = self.require_readable_accessibility().await?;
        remote_ax
            .with_reader(|reader| async move { reader.hit_test(x, y).await })
            .await
            .map_err(|error| self.accessibility_error(error))
    }

    /// The hit test of iOS 26 answers in the upright panel's space; a UI point is turned into it.
    pub(super) fn hit_test_point(&self, x: f64, y: f64, space: &IosDeviceElementSpace) -> (f64, f64) {
        if self.supports_command_rotation || !space.ui_is_landscape() {
            return (x, y);
        }
        let viewport = space.ui_viewport;
        match space.held {
            DevicePhysicalOrientation::LandscapeLeft => (viewport.height - (y - viewport.y), x - viewport.x),
            DevicePhysicalOrientation::LandscapeRight => (y - viewport.y, viewport.width - (x - viewport.x)),
            _ => (x, y),
        }
    }

    pub(super) fn ui_rect(&self, rect: ScreenRect, space: &IosDeviceElementSpace) -> Option<ScreenRect> {
        if self.supports_command_rotation || !space.ui_is_landscape() {
            return Some(rect);
        }
        let viewport = space.ui_viewport;
        match space.held {
            DevicePhysicalOrientation::LandscapeLeft => ScreenRect::new(
                rect.y + viewport.x,
                viewport.y + viewport.height - (rect.x + rect.width),
                rect.height,
                rect.width,
            )
            .ok(),
            DevicePhysicalOrientation::LandscapeRight => ScreenRect::new(
                viewport.x + viewport.width - (rect.y + rect.height),
                rect.x + viewport.y,
                rect.height,
                rect.width,
            )
            .ok(),
            _ => Some(rect),
        }
    }

    pub(super) async fn coverage_at(
        &self,
        grounding: &GroundedElement,
        point: ScreenPoint,
        space: &IosDeviceElementSpace,
    ) -> TrailResult<ElementCoverage> {
        Ok(TapHitTest::coverage(&self.hit_test_verdict(grounding, point, space).await?))
    }

    pub(super) async fn hit_test_verdict(
        &self,
        grounding: &GroundedElement,
        point: ScreenPoint,
        space: &IosDeviceElementSpace,
    ) -> TrailResult<TapHitVerdict> {
        let (x, y) = self.hit_test_point(point.x, point.y, space);
        let Some(occupant) = self.hit_test_occupant(x, y).await? else {
            LOG.debug("Hit-test found nothing accessible at the touch point; treating it as clear", &[]);
            return Ok(TapHitVerdict::Clear);
        };
        let answered = IosDeviceElementReading::signature(&occupant).and_then(|answered| {
            let frame = self.ui_rect(answered.frame_in_screen_points, space)?;
            Some(ElementSignature { frame_in_screen_points: frame, ..answered })
        });
        let Some(signature) = answered else {
            LOG.debug("Hit-test occupant has no readable frame; treating it as clear", &[]);
            return Ok(TapHitVerdict::Clear);
        };
        let verdict = TapHitTest::judge(
            grounding,
            &signature,
            &IosDeviceElementReading::cause(&occupant),
            point,
            Some(occupant.object.pid),
        );
        // The hit test answers the text drawn in a control even when the control names itself
        // otherwise. The app does not count such a text as an element of its own, as it does a text
        // over the control: it is a part of the control and takes no touch. What another process
        // draws is never a part.
        let is_part = occupant.is_element == Some(false)
            && locked(&self.tree_outline).process() == Some(occupant.object.pid)
            && matches!(signature.role, PerceptionRole::Text | PerceptionRole::Image)
            && grounding.holds(&signature.frame_in_screen_points);
        if is_part && matches!(verdict, TapHitVerdict::Covered { .. }) {
            LOG.debug("Hit-test found a part of the element that the app does not expose", &[]);
            return Ok(TapHitVerdict::Clear);
        }
        Ok(verdict)
    }
}

fn element_activation(grounding: &GroundedElement) -> Option<ScreenPoint> {
    grounding.activation_point_in_screen_points.or_else(|| {
        let frame = grounding.signature.frame_in_screen_points;
        // A frame whose centre is not a number gives no point.
        ScreenPoint::new(frame.x + frame.width / 2.0, frame.y + frame.height / 2.0).ok()
    })
}

#[async_trait]
impl ElementObservationConnection for IosDeviceSessionConnection {
    async fn element_coverage(&self, grounding: &GroundedElement) -> TrailResult<Option<ElementCoverage>> {
        self.admit_input()?;
        if self.remote_ax.is_none() {
            return Ok(None);
        }
        let application_id = self.session_binding.selected_application_id().await;
        let space = match self.element_space(application_id.as_deref()).await {
            Err(error) if is_device_locked(&error) => return Ok(None),
            space => space?,
        };
        let Some(space) = space else { return Ok(None) };
        let on_screen = Self::element_point(grounding, &space.geometry()?).is_some();
        let Some(point) = Self::element_ui_point(grounding).filter(|_| on_screen) else { return Ok(None) };
        match self.coverage_at(grounding, point, &space).await {
            Ok(coverage) => Ok(Some(coverage)),
            // A locked device cannot tell what covers the element, and says nothing about it.
            Err(error) if is_device_locked(&error) => Ok(None),
            Err(error) => Err(error),
        }
    }
}

/// What a node of the phone's tree says about itself, in the Runtime's terms.
pub(super) struct IosDeviceElementReading;

impl IosDeviceElementReading {
    pub fn signature(node: &IosDeviceAxNode) -> Option<ElementSignature> {
        let frame = rect(node.frame)?;
        let role = IosDeviceAccessibilityPerceptionMapper::role(node);
        Some(ElementSignature {
            role,
            platform_role: format!("automation:{}/role:{}", node.automation_type, node.role),
            accessibility_identifier: non_empty(&node.identifier),
            label: non_empty(&node.label),
            value: if is_secure(node, role) { None } else { non_empty(value_text(node)) },
            frame_in_screen_points: frame,
        })
    }

    pub fn cause(node: &IosDeviceAxNode) -> String {
        non_empty(&node.label)
            .or_else(|| non_empty(&node.identifier))
            .unwrap_or_else(|| "an unnamed element".to_owned())
    }

    pub fn candidate(node: &IosDeviceAxNode) -> IosAccessibilityCandidate {
        let role = IosDeviceAccessibilityPerceptionMapper::role(node);
        let secure = is_secure(node, role);
        IosAccessibilityCandidate {
            role: Some(Self::accessibility_role(role).to_owned()),
            label: non_empty(&node.label),
            identifier: non_empty(&node.identifier),
            value: if secure { None } else { non_empty(value_text(node)) },
            frame_in_screen_points: rect(node.frame),
            enabled: Some(node.is_enabled),
            placeholder: non_empty(&node.placeholder),
            secure,
            focused: is_text_entry(role).then_some(node.is_focused),
            ..IosAccessibilityCandidate::default()
        }
    }

    pub fn keyboard_shown(walk: &IosDeviceAxWalk) -> bool {
        walk.nodes.iter().any(|node| {
            matches!(IosDeviceAccessibilityPerceptionMapper::role(node), PerceptionRole::Key | PerceptionRole::Keyboard)
        })
    }

    /// The requested field, proven to be the one element that holds the keyboard.
    pub fn focused_editor<'a>(
        editor: &IosFieldEditor,
        walk: &'a IosDeviceAxWalk,
    ) -> Result<&'a IosDeviceAxNode, IosFocusMiss> {
        if walk.truncation.is_some() {
            return Err(IosFocusMiss::TreeTruncated);
        }
        if walk.nodes.iter().filter(|node| node.identifier == editor.identifier).count() != 1 {
            return Err(IosFocusMiss::IdentifierNotUnique);
        }
        let keyboard = Self::keyboard_shown(walk);
        let holders: Vec<_> = walk
            .nodes
            .iter()
            .filter(|node| {
                is_text_entry(IosDeviceAccessibilityPerceptionMapper::role(node))
                    && (IosAccessibilityTextFocus::is_editing(Some(node.traits)) || (node.is_focused && keyboard))
            })
            .collect();
        let node = match holders.as_slice() {
            &[node] => node,
            [] => return Err(IosFocusMiss::NoFocusHolder),
            _ => return Err(IosFocusMiss::SeveralFocusHolders),
        };
        if !node.is_visible || !editor.matches(&Self::candidate(node), Some(node.traits)) {
            return Err(IosFocusMiss::FocusOnAnotherElement);
        }
        let mut containers = Vec::new();
        let mut parent = node.parent_index;
        while let Some(index) = parent {
            let ancestor = walk.nodes.get(index).ok_or(IosFocusMiss::ContainersDiffer)?;
            let role = IosDeviceAccessibilityPerceptionMapper::role(ancestor);
            if matches!(role, PerceptionRole::List | PerceptionRole::ListItem) {
                return Err(IosFocusMiss::InsideList);
            }
            if !matches!(role, PerceptionRole::Application | PerceptionRole::Window)
                && let Some(identifier) = non_empty(&ancestor.identifier)
            {
                containers.push(identifier);
            }
            parent = ancestor.parent_index;
        }
        if editor.matches_containers(&containers) { Ok(node) } else { Err(IosFocusMiss::ContainersDiffer) }
    }

    pub fn accessibility_role(role: PerceptionRole) -> &'static str {
        match role {
            PerceptionRole::Application => "AXApplication",
            PerceptionRole::Window => "AXWindow",
            PerceptionRole::Button => "AXButton",
            PerceptionRole::Text => "AXStaticText",
            PerceptionRole::TextField => "AXTextField",
            PerceptionRole::SecureTextField => "AXSecureTextField",
            PerceptionRole::TextArea => "AXTextArea",
            PerceptionRole::SearchField => "AXSearchField",
            PerceptionRole::Switch => "AXSwitch",
            PerceptionRole::Slider => "AXSlider",
            PerceptionRole::Link => "AXLink",
            PerceptionRole::Image => "AXImage",
            PerceptionRole::List => "AXList",
            PerceptionRole::ListItem => "AXCell",
            PerceptionRole::ScrollView => "AXScrollArea",
            PerceptionRole::TabBar => "AXTabGroup",
            PerceptionRole::Tab => "AXTabButton",
            PerceptionRole::Picker => "AXPicker",
            PerceptionRole::ProgressIndicator => "AXProgressIndicator",
            PerceptionRole::Menu => "AXMenu",
            PerceptionRole::MenuItem => "AXMenuItem",
            PerceptionRole::Keyboard => "AXKeyboard",
            PerceptionRole::Key => "AXKey",
            _ => "AXGenericElement",
        }
    }
}

fn is_text_entry(role: PerceptionRole) -> bool {
    matches!(
        role,
        PerceptionRole::TextField
            | PerceptionRole::SecureTextField
            | PerceptionRole::TextArea
            | PerceptionRole::SearchField
    )
}

fn is_secure(node: &IosDeviceAxNode, role: PerceptionRole) -> bool {
    role == PerceptionRole::SecureTextField
        || node.traits & IosDeviceAccessibilityPerceptionMapper::SECURE_TRAIT_BIT != 0
}

fn value_text(node: &IosDeviceAxNode) -> &str {
    if node.value.is_empty() { &node.value_description } else { &node.value }
}

fn rect(frame: Option<IosDeviceAxFrame>) -> Option<ScreenRect> {
    let frame = frame?;
    if ![frame.width, frame.height, frame.x, frame.y].iter().all(|number| number.is_finite()) {
        return None;
    }
    // Finite with non-negative sides is what a rectangle takes.
    ScreenRect::new(frame.x, frame.y, frame.width.max(0.0), frame.height.max(0.0)).ok()
}

fn non_empty(text: &str) -> Option<String> {
    (!text.is_empty()).then(|| text.to_owned())
}
