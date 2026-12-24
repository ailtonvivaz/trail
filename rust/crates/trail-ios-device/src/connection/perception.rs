//! What is on screen: the application's tree, a system surface or web content drawn over it, and
//! the poll that tells when it changed.

use std::collections::{HashMap, HashSet};
use std::hash::{DefaultHasher, Hash as _, Hasher as _};
use std::sync::Arc;
use std::time::{Duration, Instant};

use async_trait::async_trait;
use trail_base::{Buffering, EventStream, OwnedTask, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_device::{DeviceLockErrors, DeviceLockState, ScreenContentChangeObserving};
use trail_ios_device_accessibility::{
    AxpTranslationObject, IosDeviceAccessibilityPerceptionMapper, IosDeviceAccessibilityReader,
    IosDeviceApplicationProcessLookup, IosDeviceAxError, IosDeviceAxFrame, IosDeviceAxNode, IosDeviceAxReadError,
    IosDeviceAxWalk, IosDeviceAxWalkLimits, IosDeviceForeignAccessibilitySurface, IosDeviceRemoteAxSession,
};
use trail_ios_device_contracts::{
    IosDeviceCallKind, IosDeviceFailureContainment, IosDeviceFailureContext, IosDeviceServiceFailure,
};
use trail_ios_shared::IosAutomationElementType;
use trail_logging::LogValue;
use trail_runtime::{PerceptionOutputConnection, PerceptionRequest, PlatformPerceptionObservation, ScreenRect};

use super::{IosDeviceSessionConnection, LOG, locked};

const SCREEN_TREE_POLL_INTERVAL: Duration = Duration::from_secs(1);
/// How far apart, in points, a web page is read: less than a line of small text.
const WEB_CONTENT_STEP: f64 = 12.0;
const WEB_CONTENT_TIME_BUDGET: Duration = Duration::from_millis(1_500);

/// What holds what in the last tree read of an application.
#[derive(Default)]
pub(super) struct IosDeviceTreeOutline {
    application_id: String,
    elements: Vec<OutlinedElement>,
}

struct OutlinedElement {
    object: AxpTranslationObject,
    /// The position of the element that holds it.
    holder: Option<usize>,
    identifier: String,
}

impl IosDeviceTreeOutline {
    fn new(application_id: &str, walk: &IosDeviceAxWalk) -> Self {
        let outlined = |node: &IosDeviceAxNode| OutlinedElement {
            object: node.object,
            holder: node.parent_index,
            identifier: node.identifier.clone(),
        };
        Self { application_id: application_id.to_owned(), elements: walk.nodes.iter().map(outlined).collect() }
    }

    /// The application's own element.
    pub fn root(&self, application_id: &str) -> Option<AxpTranslationObject> {
        self.elements.first().filter(|_| self.application_id == application_id).map(|root| root.object)
    }

    /// The one element with that identifier; `None` when the tree had none, or several.
    pub fn named(&self, identifier: &str, application_id: &str) -> Option<AxpTranslationObject> {
        let mut named = self.elements.iter().filter(|element| element.identifier == identifier);
        let first = named.next().filter(|_| self.application_id == application_id)?;
        named.next().is_none().then_some(first.object)
    }

    /// The elements from the application's own down to `object`; empty when the tree had no such
    /// element.
    pub fn path_to(&self, object: AxpTranslationObject, application_id: &str) -> Vec<AxpTranslationObject> {
        let mut path = Vec::new();
        if self.application_id == application_id {
            let mut next = self.elements.iter().position(|element| element.object == object);
            while let Some(element) = next.and_then(|position| self.elements.get(position)) {
                path.push(element.object);
                next = element.holder;
            }
            path.reverse();
        }
        path
    }
}

#[async_trait]
impl PerceptionOutputConnection for IosDeviceSessionConnection {
    async fn capture_perception(&self, request: &PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        let reading = self.read_application(&request.application_id, IosDeviceAxWalkLimits::default(), true).await?;
        let geometry = self.tree_geometry(reading.walk.nodes.first().and_then(|root| root.frame)).await?;
        if let Some((overlay, owner)) = self.read_system_overlay(&reading, geometry.viewport_in_screen_points).await? {
            return IosDeviceAccessibilityPerceptionMapper::observation(
                &overlay,
                &request.application_id,
                geometry,
                owner,
            );
        }
        IosDeviceAccessibilityPerceptionMapper::observation(&reading.walk, &request.application_id, geometry, None)
    }
}

fn contains(frame: &IosDeviceAxFrame, x: f64, y: f64) -> bool {
    x >= frame.x && x < frame.x + frame.width && y >= frame.y && y < frame.y + frame.height
}

fn intersection(a: &IosDeviceAxFrame, b: &IosDeviceAxFrame) -> Option<IosDeviceAxFrame> {
    let x = a.x.max(b.x);
    let y = a.y.max(b.y);
    let width = (a.x + a.width).min(b.x + b.width) - x;
    let height = (a.y + a.height).min(b.y + b.height) - y;
    (width > 0.0 && height > 0.0).then_some(IosDeviceAxFrame { x, y, width, height })
}

fn center(frame: &IosDeviceAxFrame) -> (f64, f64) {
    (frame.x + frame.width / 2.0, frame.y + frame.height / 2.0)
}

type Point = (f64, f64);

/// An application's tree, and what a hit test answered at some points of its screen in the same go.
pub(super) struct IosDeviceApplicationReading {
    pub walk: IosDeviceAxWalk,
    hits: Vec<(Point, Option<AxpTranslationObject>)>,
}

/// Points spread over the application's screen.
fn grid(area: &IosDeviceAxFrame) -> Vec<Point> {
    [0.25, 0.75]
        .into_iter()
        .flat_map(|row| [0.2, 0.5, 0.8].map(|column| (area.x + area.width * column, area.y + area.height * row)))
        .collect()
}

/// Where to hit test for something drawn over the application: its middle, its web views, and a
/// grid over what its own elements leave uncovered.
fn overlay_probes(walk: &IosDeviceAxWalk, area: &IosDeviceAxFrame, web_frames: &[IosDeviceAxFrame]) -> Vec<(f64, f64)> {
    let native: Vec<_> = walk
        .nodes
        .iter()
        .skip(1)
        .filter(|node| node.is_visible && node.is_element && node.child_count == 0)
        .filter_map(|node| node.frame)
        .collect();
    let mut probes = vec![center(area)];
    probes.extend(web_frames.iter().take(8).map(center));
    probes.extend(grid(area).into_iter().filter(|(x, y)| !native.iter().any(|frame| contains(frame, *x, *y))));
    let mut seen = HashSet::new();
    probes.retain(|(x, y)| seen.insert((x.to_bits(), y.to_bits())));
    probes
}

impl IosDeviceSessionConnection {
    /// The walk to report instead of `walk`, and the system application that owns it; `None` when
    /// `walk` stands (no root, or SpringBoard drew nothing readable).
    async fn read_system_overlay(
        &self,
        reading: &IosDeviceApplicationReading,
        viewport: ScreenRect,
    ) -> TrailResult<Option<(IosDeviceAxWalk, Option<&'static str>)>> {
        let walk = &reading.walk;
        let Some(app_root) = walk.nodes.first() else { return Ok(None) };
        let app_pids: HashSet<i64> = walk
            .nodes
            .iter()
            .map(|node| node.object.pid)
            .chain(walk.nodes.iter().filter(|node| node.is_remote && node.remote_pid > 0).map(|node| node.remote_pid))
            .collect();
        let area = app_root.frame.filter(|frame| frame.width > 0.0 && frame.height > 0.0).unwrap_or(IosDeviceAxFrame {
            x: viewport.x,
            y: viewport.y,
            width: viewport.width,
            height: viewport.height,
        });
        let (remote_ax, process_lookup) = self.require_readable_accessibility().await?;
        let web_frames: Vec<_> = walk
            .nodes
            .iter()
            .filter(|node| {
                IosAutomationElementType::from_raw_value(node.automation_type)
                    == Some(IosAutomationElementType::WebView)
            })
            .filter_map(|node| intersection(&node.frame?, &area))
            .collect();

        let mut result = walk.clone();
        let mut seen: HashSet<AxpTranslationObject> = walk.nodes.iter().map(|node| node.object).collect();
        let mut surfaces: Option<HashMap<i64, IosDeviceForeignAccessibilitySurface>> = None;
        let probes = overlay_probes(walk, &area, &web_frames);
        let known = |point: &Point| reading.hits.iter().find(|(asked, _)| asked == point);
        let unknown: Vec<_> = probes.iter().copied().filter(|point| known(point).is_none()).collect();
        let points = &unknown;
        let answers = remote_ax
            .with_reader(|reader| async move { reader.hit_objects(points).await })
            .await
            .map_err(|error| self.accessibility_error(error))?;
        let mut answers = answers.into_iter();
        for (index, (x, y)) in probes.into_iter().enumerate() {
            let object = match known(&(x, y)) {
                Some((_, object)) => *object,
                None => answers.next().flatten(),
            };
            let Some(object) = object.filter(|object| object.pid != app_root.object.pid) else { continue };
            if !seen.insert(object) {
                continue;
            }
            if app_pids.contains(&object.pid) {
                let hit = remote_ax
                    .with_reader(|reader| async move { reader.node(object, None, 0).await })
                    .await
                    .map_err(|error| self.accessibility_error(error))?;
                if let Some(hit) = hit {
                    result = result.including_visible_hit(&hit.node);
                }
                continue;
            }
            let surfaces = match &surfaces {
                Some(surfaces) => surfaces,
                None => surfaces.insert(
                    process_lookup
                        .foreign_accessibility_surfaces()
                        .await
                        .map_err(|failure| self.read_failure(&failure))?,
                ),
            };
            match surfaces.get(&object.pid) {
                Some(IosDeviceForeignAccessibilitySurface::WebContent) => {
                    let region = web_frames.iter().find(|frame| contains(frame, x, y)).copied().unwrap_or(area);
                    let initial = &result;
                    let sampled = remote_ax
                        .with_reader(|reader| sample_web_content(reader, initial.clone(), object, x, region))
                        .await
                        .map_err(|error| self.accessibility_error(error))?;
                    return Ok(Some((sampled, None)));
                }
                Some(IosDeviceForeignAccessibilitySurface::SpringBoard) if index == 0 => {
                    let surface = remote_ax
                        .with_reader(|reader| async move {
                            let root = reader.application_root(object.pid).await?;
                            let allowed = HashSet::from([object.pid]);
                            reader.walk(root, &allowed, IosDeviceAxWalkLimits::default(), None).await
                        })
                        .await
                        .map_err(|error| self.accessibility_error(error))?;
                    if surface.nodes.len() <= 1 {
                        return Ok(None);
                    }
                    LOG.debug(
                        "SpringBoard surface over the application",
                        &[("nodes", LogValue::public(surface.nodes.len()))],
                    );
                    return Ok(Some((surface, Some(IosDeviceApplicationProcessLookup::SPRING_BOARD))));
                }
                _ => {}
            }
        }
        Ok(Some((result, None)))
    }

    fn read_failure(&self, failure: &IosDeviceServiceFailure) -> TrailError {
        IosDeviceFailureContainment::trail_error(
            failure,
            IosDeviceCallKind::Read,
            &self.device_id,
            self.generation.is_alive(),
            IosDeviceFailureContext::Other,
            trail_device::PhysicalDeviceDiagnostic::OsVersionUnsupported,
            &[],
            None,
        )
    }

    fn no_tree(&self) -> TrailError {
        TrailError::new(TrailErrorCode::CapabilityUnavailable, "This physical device offers no accessibility tree.")
            .retryable(false)
            .detail("deviceId", self.device_id.as_str())
    }

    pub(super) async fn require_readable_accessibility(
        &self,
    ) -> TrailResult<(Arc<IosDeviceRemoteAxSession>, Arc<IosDeviceApplicationProcessLookup>)> {
        self.require_open()?;
        let (Some(remote_ax), Some(process_lookup)) = (&self.remote_ax, &self.process_lookup) else {
            return Err(self.no_tree());
        };
        match self.lock_state() {
            DeviceLockState::Locked => Err(TrailError::device_locked("perception")),
            DeviceLockState::Unlocked => Ok((remote_ax.clone(), process_lookup.clone())),
            DeviceLockState::Unlocking => {
                Err(self.not_ready("The device is still preparing; retry shortly.", "device_preparing"))
            }
        }
    }

    pub(super) async fn read_application_tree(&self, application_id: &str) -> TrailResult<IosDeviceAxWalk> {
        Ok(self.read_application(application_id, IosDeviceAxWalkLimits::default(), false).await?.walk)
    }

    /// `probing` also hit tests the application's screen, for something drawn over it.
    pub(super) async fn read_application(
        &self,
        application_id: &str,
        limits: IosDeviceAxWalkLimits,
        probing: bool,
    ) -> TrailResult<IosDeviceApplicationReading> {
        let (remote_ax, process_lookup) = self.require_readable_accessibility().await?;
        let pid = i64::from(self.resolve_pid(application_id, &process_lookup).await?);
        let last_root = locked(&self.tree_outline).root(application_id);
        let application = |reader| walk_application(reader, pid, application_id.to_owned(), last_root, limits, probing);
        let reading = remote_ax.with_reader(application).await.map_err(|error| self.accessibility_error(error));
        match &reading {
            Ok(reading) => *locked(&self.tree_outline) = IosDeviceTreeOutline::new(application_id, &reading.walk),
            // The process the kept pid named is gone: read the list again next time.
            Err(error) if error.code == TrailErrorCode::ApplicationNotRunning => process_lookup.forget(application_id),
            Err(_) => {}
        }
        reading
    }

    pub(super) async fn resolve_pid(
        &self,
        application_id: &str,
        lookup: &IosDeviceApplicationProcessLookup,
    ) -> TrailResult<u32> {
        match lookup.process_id(application_id).await {
            Ok(Some(pid)) => Ok(pid),
            Ok(None) => Err(application_not_running(application_id)),
            Err(failure) => Err(self.read_failure(&failure)),
        }
    }
}

fn application_not_running(application_id: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::ApplicationNotRunning,
        "The application is not running on the device. Launch it first.",
    )
    .retryable(true)
    .detail("applicationId", application_id)
}

async fn walk_application(
    reader: IosDeviceAccessibilityReader,
    pid: i64,
    application_id: String,
    last_root: Option<AxpTranslationObject>,
    limits: IosDeviceAxWalkLimits,
    probing: bool,
) -> Result<IosDeviceApplicationReading, IosDeviceAxError> {
    let (root, root_node) = match reader.application_element(pid, last_root).await {
        Err(IosDeviceAxError::Read(IosDeviceAxReadError::NoApplicationObject { .. })) => {
            return Err(application_not_running(&application_id).into());
        }
        root => root?,
    };
    // A background app answers its root with no `isVisible` and no children: that is "not in
    // front".
    let Some(root_node) = root_node.filter(|read| read.node.is_visible && read.node.child_count > 0) else {
        return Err(TrailError::new(
            TrailErrorCode::ApplicationNotForeground,
            "The application is not in front of the device.",
        )
        .retryable(true)
        .detail("applicationId", application_id)
        .into());
    };
    let area = root_node.node.frame.filter(|frame| probing && frame.width > 0.0 && frame.height > 0.0);
    let points = area.map_or_else(Vec::new, |area| [vec![center(&area)], grid(&area)].concat());
    let (walk, hits) = reader.walk_and_hit(root, &HashSet::from([pid]), limits, Some(root_node), &points).await?;
    Ok(IosDeviceApplicationReading { walk, hits: points.into_iter().zip(hits).collect() })
}

/// Web content answers no walk: it is read by hit testing down the web view.
async fn sample_web_content(
    reader: IosDeviceAccessibilityReader,
    initial: IosDeviceAxWalk,
    initial_hit: AxpTranslationObject,
    x: f64,
    region: IosDeviceAxFrame,
) -> Result<IosDeviceAxWalk, IosDeviceAxError> {
    let mut seen: HashSet<AxpTranslationObject> = initial.nodes.iter().map(|node| node.object).collect();
    let mut result = initial;
    if seen.insert(initial_hit)
        && let Some(hit) = reader.node(initial_hit, None, 0).await?
    {
        result = result.including_visible_hit(&hit.node);
    }
    let deadline = Instant::now() + WEB_CONTENT_TIME_BUDGET;
    let mut y = region.y + WEB_CONTENT_STEP / 2.0;
    while y < region.y + region.height && Instant::now() < deadline {
        let mut next = y + WEB_CONTENT_STEP;
        if let Some(object) = reader.hit_object(x, y).await?.filter(|object| object.pid == initial_hit.pid)
            && seen.insert(object)
            && let Some(hit) = reader.node(object, None, 0).await?
        {
            // Nothing else is in this column until the element ends.
            if let Some(frame) = hit.node.frame.filter(|frame| hit.node.child_count == 0 && contains(frame, x, y)) {
                next = next.max(frame.y + frame.height);
            }
            result = result.including_visible_hit(&hit.node);
        }
        y = next;
    }
    Ok(result)
}

/// A digest of what a change of the screen would alter.
fn signature(walk: &IosDeviceAxWalk) -> u64 {
    let mut hasher = DefaultHasher::new();
    for node in &walk.nodes {
        node.automation_type.hash(&mut hasher);
        node.label.hash(&mut hasher);
        node.value.hash(&mut hasher);
        node.identifier.hash(&mut hasher);
        node.is_enabled.hash(&mut hasher);
        node.is_selected.hash(&mut hasher);
        node.frame.map(|frame| [frame.x, frame.y, frame.width, frame.height].map(f64::to_bits)).hash(&mut hasher);
    }
    hasher.finish()
}

#[async_trait]
impl ScreenContentChangeObserving for IosDeviceSessionConnection {
    async fn screen_content_changes(&self) -> TrailResult<EventStream<()>> {
        if self.remote_ax.is_none() || self.process_lookup.is_none() {
            return Err(self.no_tree());
        }
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let connection = self.this.clone();
        let clock = self.clock.clone();
        let changes = sender.clone();
        let task = OwnedTask::spawn(async move {
            let mut last = None;
            // The loop runs about once a second: a failure is logged when it changes.
            let mut last_failure = None;
            while let Some(connection) = connection.upgrade() {
                if let Some(application_id) = connection.session_binding.selected_application_id().await {
                    match connection.read_application_tree(&application_id).await {
                        Ok(walk) => {
                            let signature = signature(&walk);
                            if last.is_some_and(|last| last != signature) {
                                changes.send(());
                            }
                            last = Some(signature);
                            last_failure = None;
                        }
                        // The read can fail while the app restarts or the phone is busy; the
                        // next tick retries.
                        Err(error) => {
                            let failure = error.to_string();
                            if last_failure.as_ref() != Some(&failure) {
                                last_failure = Some(failure);
                                LOG.debug(
                                    "screen tree poll could not read the application tree",
                                    &[("error.type", LogValue::error_type(&error)), ("error", LogValue::error(&error))],
                                );
                            }
                        }
                    }
                }
                drop(connection);
                clock.sleep_for(SCREEN_TREE_POLL_INTERVAL).await;
            }
            changes.finish();
        });
        sender.on_termination(move |_| drop(task));
        Ok(stream)
    }
}
