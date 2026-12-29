//! The host-side bridge to AccessibilityPlatformTranslation.
//!
//! The translator owns one synchronous token delegate for the whole process. Resolving, registering
//! a token and walking the tree all happen under one process-wide lock, so two requests never
//! replace or interleave that state.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};
use trail_ios_input::{IosAccessibilityFieldWriting, IosSimulatorProcessIdentity};
use trail_ios_toolchain::native::{DynamicLibrary, IosSimulatorPrivateFrameworks, PlatformObject, pooled};
use trail_ios_toolchain::{IosSimulatorToolchainError, IosSimulatorToolchainResolver};
use trail_logging::LogValue;
use trail_runtime::{ScreenGeometry, ScreenPoint};
use trail_tools::AccessibilityNode;
use uuid::Uuid;

use crate::elements::{AccessibilityElements as _, CapturedElement, Captures, TREE_LOG};
use crate::errors::unavailable;
use crate::hit_geometry::{hit_test_display_id, hit_test_point};
use crate::hit_test_batch;
use crate::inspecting::{IosSimulatorAccessibilityInspecting, IosSimulatorAccessibilityTreeReport};
use crate::native::{
    BridgedElements, TokenRegistration, TranslationDelegate, Translator, app_own_role_description,
    resolve_booted_device,
};
use crate::traversal::Traversal;
use crate::tree_view::IosAccessibilityTreeView;

/// How long a stale root is read again before the read gives up (launch settles within it).
const STALE_ROOT_GRACE: Duration = Duration::from_secs(3);
const STALE_ROOT_RETRY_INTERVAL: Duration = Duration::from_millis(250);

const ACCESSIBILITY_FRAMEWORK_PATH: &str =
    "/System/Library/PrivateFrameworks/AccessibilityPlatformTranslation.framework/AccessibilityPlatformTranslation";

/// The view the Perception reads. `TRAIL_AX_PERCEPTION_VIEW=assistive` in the daemon's environment
/// reads the assistive tree with grid probes instead: the A side of a measurement. Never set in
/// product use.
pub(crate) static PERCEPTION_VIEW: LazyLock<IosAccessibilityTreeView> = LazyLock::new(|| {
    if std::env::var("TRAIL_AX_PERCEPTION_VIEW").is_ok_and(|value| value == "assistive") {
        IosAccessibilityTreeView::Assistive
    } else {
        IosAccessibilityTreeView::Automation
    }
});

/// Hit-test probes one read may spend recovering children vended by index.
/// `TRAIL_AX_PROBE_BUDGET` overrides it in the daemon's environment, for measuring what the probes
/// cost (`0` reads only what the tree vends). Never set in product use.
static PROBE_BUDGET: LazyLock<usize> = LazyLock::new(|| {
    std::env::var("TRAIL_AX_PROBE_BUDGET")
        .ok()
        .and_then(|value| value.parse::<i64>().ok())
        .map_or(900, |value| usize::try_from(value).unwrap_or(0))
});

static NAVIGATION_PROBE: LazyLock<bool> =
    LazyLock::new(|| std::env::var("TRAIL_AX_NAVIGATION_PROBE").is_ok_and(|value| value == "1"));

/// What the process loaded from Apple, once.
#[derive(Default)]
pub(crate) struct Host {
    frameworks: Option<IosSimulatorPrivateFrameworks>,
    translator: Option<Translator>,
}

static HOST: LazyLock<Mutex<Host>> = LazyLock::new(Mutex::default);

pub(crate) fn lock_host() -> MutexGuard<'static, Host> {
    HOST.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Host {
    fn frameworks(&mut self, resolver: &IosSimulatorToolchainResolver) -> TrailResult<&IosSimulatorPrivateFrameworks> {
        if self.frameworks.is_none() {
            let loaded = IosSimulatorPrivateFrameworks::load_active(false, resolver).map_err(|error| {
                let code = if matches!(error, IosSimulatorToolchainError::FrameworkLoadFailed { .. }) {
                    "ios_accessibility_framework_unavailable"
                } else {
                    "ios_accessibility_xcode_unavailable"
                };
                unavailable(error.message(), code, error.details())
            })?;
            if DynamicLibrary::open(ACCESSIBILITY_FRAMEWORK_PATH.as_ref()).is_none() {
                return Err(unavailable(
                    "The private AccessibilityPlatformTranslation framework could not be loaded.",
                    "ios_accessibility_framework_unavailable",
                    vec![TrailErrorDetail::new("path", ACCESSIBILITY_FRAMEWORK_PATH)],
                ));
            }
            self.frameworks = Some(loaded);
        }
        self.frameworks.as_ref().ok_or_else(|| {
            unavailable(
                "The active Xcode developer directory could not be resolved.",
                "ios_accessibility_xcode_unavailable",
                Vec::new(),
            )
        })
    }

    pub fn booted_device(
        &mut self,
        udid: &str,
        resolver: &IosSimulatorToolchainResolver,
    ) -> TrailResult<PlatformObject> {
        let directory = self.frameworks(resolver)?.toolchain.developer_directory.clone();
        resolve_booted_device(udid, &directory)
    }

    fn translator(&mut self, resolver: &IosSimulatorToolchainResolver) -> TrailResult<Translator> {
        if let Some(translator) = &self.translator {
            return Ok(translator.clone());
        }
        self.frameworks(resolver)?;
        let translator = Translator::shared()?;
        self.translator = Some(translator.clone());
        Ok(translator)
    }
}

/// Set when the future that waits for blocking work is dropped, so the work stops between two
/// requests to the guest.
struct CancelOnDrop(Arc<AtomicBool>);

impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Relaxed);
    }
}

/// Runs `work` on a blocking thread.
pub(crate) async fn blocking<T: Send + 'static>(
    work: impl FnOnce(Arc<AtomicBool>) -> TrailResult<T> + Send + 'static,
) -> TrailResult<T> {
    let cancel = CancelOnDrop(Arc::default());
    let cancelled = cancel.0.clone();
    tokio::task::spawn_blocking(move || work(cancelled)).await.unwrap_or_else(|error| {
        Err(TrailError::new(TrailErrorCode::Internal, "The accessibility work stopped unexpectedly.")
            .detail("cause", error.to_string()))
    })
}

fn new_token() -> String {
    Uuid::new_v4().to_string()
}

fn clear_translator_cache(translator: &Translator) {
    if translator.clear_cache().is_none() {
        TREE_LOG.debug("AXPTranslator fakeElementCache was absent or immutable; continuing without clearing.", &[]);
    }
}

pub(crate) type Element = <BridgedElements<'static> as crate::elements::AccessibilityElements>::Element;

/// A token registered for the frontmost application, and that application's element.
struct Root {
    element: Element,
    token: String,
    _registration: TokenRegistration,
}

fn resolve_root(
    translator: &Translator,
    device: &PlatformObject,
    view: IosAccessibilityTreeView,
    cancelled: &Arc<AtomicBool>,
) -> TrailResult<Option<Root>> {
    pooled(|| {
        let token = new_token();
        let registration =
            TranslationDelegate::register(&translator.delegate, &token, device, view.client_type(), cancelled);
        let Some(translation) = translator.frontmost_translation(&token)? else { return Ok(None) };
        let element = translator.element(&translation, &token)?;
        Ok(element.map(|element| Root { element, token, _registration: registration }))
    })
}

/// What the root answers about being readable.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RootState {
    Ready,
    /// A frame and no children: nothing on screen to read yet.
    Empty,
    Stale,
}

fn root_state(
    root: &Root,
    translator: &Translator,
    captures: &mut Captures<Element>,
    cancelled: &Arc<AtomicBool>,
) -> TrailResult<RootState> {
    let mut source = BridgedElements { translator, token: &root.token, cancelled };
    let captured = captures.captured(&mut source, &root.element)?;
    Ok(match captured.frame {
        Some(frame) if frame.width > 0.0 && frame.height > 0.0 => {
            if captured.children.is_empty() {
                RootState::Empty
            } else {
                RootState::Ready
            }
        }
        _ => RootState::Stale,
    })
}

/// The bridge. Every value of it shares the process's one translator.
#[derive(Clone, Default)]
pub struct IosSimulatorAccessibilityBridge {
    pub(crate) resolver: IosSimulatorToolchainResolver,
}

impl IosSimulatorAccessibilityBridge {
    pub fn new() -> Self {
        Self::default()
    }

    /// Reads the tree and hands it to `use_tree` while the bridge token is still valid for the
    /// read's elements.
    pub(crate) async fn with_tree<R: Send + 'static>(
        &self,
        device_udid: &str,
        geometry: ScreenGeometry,
        view: IosAccessibilityTreeView,
        use_tree: impl FnOnce(IosSimulatorAccessibilityTreeReport, &Captures<Element>) -> TrailResult<R> + Send + 'static,
    ) -> TrailResult<R> {
        let (resolver, udid) = (self.resolver.clone(), device_udid.to_owned());
        blocking(move |cancelled| read_tree(&resolver, &udid, geometry, view, &cancelled, use_tree)).await
    }

    /// Hit-tests every point in `view`; `inspect` says what else to keep of each element found.
    pub(crate) async fn hit_test_view<T: Send + 'static>(
        &self,
        device_udid: &str,
        points: &[ScreenPoint],
        geometry: ScreenGeometry,
        view: IosAccessibilityTreeView,
        mut inspect: impl FnMut(&CapturedElement<Element>) -> TrailResult<T> + Send + 'static,
    ) -> TrailResult<Vec<Option<(AccessibilityNode, T)>>> {
        let (resolver, udid, points) = (self.resolver.clone(), device_udid.to_owned(), points.to_vec());
        blocking(move |cancelled| {
            let display_id = hit_test_display_id(&geometry);
            // Declared first so the elements are released while the lock is still held.
            let mut host = lock_host();
            let mut captures = Captures::new(IosAccessibilityTreeView::Assistive, geometry, app_own_role_description);
            captures.navigation_probe = *NAVIGATION_PROBE;
            hit_test_batch::perform(
                &points,
                || check_cancelled(&cancelled),
                || {
                    let device = host.booted_device(&udid, &resolver)?;
                    let translator = host.translator(&resolver)?;
                    clear_translator_cache(&translator);
                    let token = new_token();
                    let registration = TranslationDelegate::register(
                        &translator.delegate,
                        &token,
                        &device,
                        view.client_type(),
                        &cancelled,
                    );
                    Ok((translator, token, registration))
                },
                |_| {},
                |(translator, token, _), point| {
                    pooled(|| {
                        let mut source = BridgedElements { translator, token, cancelled: &cancelled };
                        let Some(element) = source.element_at(hit_test_point(point, &geometry), display_id)? else {
                            return Ok(None);
                        };
                        let captured = captures.captured(&mut source, &element)?;
                        let kept = inspect(captured)?;
                        Ok(Some((captured.node(0, None, 0)?, kept)))
                    })
                },
            )
        })
        .await
    }

    async fn hit_test_nodes(
        &self,
        device_udid: &str,
        points: &[ScreenPoint],
        geometry: ScreenGeometry,
        view: IosAccessibilityTreeView,
    ) -> TrailResult<Vec<Option<AccessibilityNode>>> {
        let results = self.hit_test_view(device_udid, points, geometry, view, |_| Ok(())).await?;
        Ok(results.into_iter().map(|result| result.map(|(node, ())| node)).collect())
    }
}

fn check_cancelled(cancelled: &AtomicBool) -> TrailResult<()> {
    if cancelled.load(Ordering::Relaxed) {
        return Err(TrailError::new(TrailErrorCode::Internal, "The accessibility read was cancelled."));
    }
    Ok(())
}

fn read_tree<R>(
    resolver: &IosSimulatorToolchainResolver,
    udid: &str,
    geometry: ScreenGeometry,
    view: IosAccessibilityTreeView,
    cancelled: &Arc<AtomicBool>,
    use_tree: impl FnOnce(IosSimulatorAccessibilityTreeReport, &Captures<Element>) -> TrailResult<R>,
) -> TrailResult<R> {
    check_cancelled(cancelled)?;
    let mut host = lock_host();
    let device = host.booted_device(udid, resolver)?;
    let translator = host.translator(resolver)?;
    clear_translator_cache(&translator);
    // The view decides the attributes read, the walk and the filtering.
    let mut captures = Captures::new(view, geometry, app_own_role_description);
    captures.navigation_probe = *NAVIGATION_PROBE;

    let mut root = resolve_root(&translator, &device, view, cancelled)?.ok_or_else(|| {
        unavailable(
            "The iOS Simulator has no frontmost accessibility application.",
            "ios_accessibility_app_unavailable",
            Vec::new(),
        )
    })?;

    // Right after a launch the root comes without a frame for a while (measured, a React Native
    // app relaunched: two reads 0.6 s apart both stale, the third fine), so a stale root is read
    // again until `STALE_ROOT_GRACE` runs out. A stuck service never recovers: only it pays the
    // whole grace before the error below.
    let stale_deadline = Instant::now() + STALE_ROOT_GRACE;
    let is_stale = |state: RootState| state != RootState::Ready;
    let mut attempt = 0;
    while is_stale(root_state(&root, &translator, &mut captures, cancelled)?) {
        if Instant::now() >= stale_deadline {
            break;
        }
        if attempt > 0 {
            // Another device's read may use the translator while this one waits.
            drop(host);
            std::thread::sleep(STALE_ROOT_RETRY_INTERVAL);
            host = lock_host();
        }
        attempt += 1;
        check_cancelled(cancelled)?;
        clear_translator_cache(&translator);
        if let Some(retry) = resolve_root(&translator, &device, view, cancelled)? {
            root = retry;
            captures.elements.clear();
        }
    }
    if attempt > 0 {
        TREE_LOG.debug("Accessibility root was stale and was read again", &[("times", LogValue::public(attempt))]);
    }

    // A root with its frame but no children is an empty screen, not a stuck service: a launch
    // splash, React Native's "Loading from Metro…", or a sheet another process draws over the app
    // (PassKit's "Add pass", while the hit-test answered its buttons). The read returns that root
    // alone, so a wait keeps waiting; only a root without a frame is the stuck service.
    match root_state(&root, &translator, &mut captures, cancelled)? {
        RootState::Empty => {
            TREE_LOG.debug("Accessibility root has a frame and no children; reading an empty screen.", &[]);
        }
        RootState::Ready => {}
        RootState::Stale => {
            // Seen on a Simulator up for hours: every read stale, a fresh daemon too, until the
            // Simulator restarted. The guest's accessibility server is stuck.
            return Err(unavailable(
                "The iOS Simulator's accessibility tree stays stale, so the screen cannot be read. If it keeps \
                 failing, the Simulator's accessibility service is stuck: restart the device (trail devices \
                 restart) and read again.",
                "ios_accessibility_root_stale",
                Vec::new(),
            ));
        }
    }

    // Before the validation below: its hit-tests and its frame comparison are this read's cost.
    let traversal_started = Instant::now();
    let requests_before = translator.delegate.statistics();
    captures.requests = Default::default();
    let mut source = BridgedElements { translator: &translator, token: &root.token, cancelled };
    let mut traversal = Traversal::new(&mut source, &mut captures, geometry, *PROBE_BUDGET);
    pooled(|| traversal.read(&root.element))?;
    let Traversal { nodes, process_ids, truncation, recovery, remaining_probes, .. } = traversal;
    if nodes.is_empty() {
        return Err(unavailable(
            "The iOS Simulator returned an empty accessibility tree.",
            "ios_accessibility_tree_empty",
            Vec::new(),
        ));
    }
    // What a read cost and where: the recovery probes are the expensive part. Every request is one
    // round trip to the guest's accessibility server; the traversal's time is those round trips.
    let requests = translator.delegate.statistics().since(requests_before);
    let steps = captures.requests;
    TREE_LOG.debug(
        "AX tree read",
        &[
            ("nodes", LogValue::public(nodes.len())),
            ("probes", LogValue::public(*PROBE_BUDGET - remaining_probes)),
            ("ms", LogValue::public(traversal_started.elapsed().as_millis() as u64)),
            ("requests", LogValue::public(requests.count)),
            ("requestMs", LogValue::public(requests.waited.as_millis() as u64)),
            ("truncation", LogValue::private(truncation.unwrap_or("none"))),
            ("recovered", LogValue::public(recovery.recovered)),
            ("captures", LogValue::public(steps.captures)),
            ("bindRequests", LogValue::public(steps.bind)),
            ("batchRequests", LogValue::public(steps.batch)),
            ("valueRequests", LogValue::public(steps.value)),
            ("byRole", LogValue::private(recovery.summary())),
        ],
    );
    let report = IosSimulatorAccessibilityTreeReport {
        root_process_id: process_ids.first().copied().flatten(),
        nodes,
        process_ids,
        truncation_reason: truncation.map(str::to_owned),
    };
    use_tree(report, &captures)
}

#[async_trait]
impl IosSimulatorAccessibilityInspecting for IosSimulatorAccessibilityBridge {
    async fn capture_tree(&self, device_udid: &str, geometry: ScreenGeometry) -> TrailResult<Vec<AccessibilityNode>> {
        Ok(self.capture_tree_report(device_udid, geometry).await?.nodes)
    }

    async fn capture_tree_report(
        &self,
        device_udid: &str,
        geometry: ScreenGeometry,
    ) -> TrailResult<IosSimulatorAccessibilityTreeReport> {
        self.with_tree(device_udid, geometry, IosAccessibilityTreeView::Assistive, |report, _| Ok(report)).await
    }

    async fn capture_perception_tree_report(
        &self,
        device_udid: &str,
        geometry: ScreenGeometry,
    ) -> TrailResult<IosSimulatorAccessibilityTreeReport> {
        self.with_tree(device_udid, geometry, *PERCEPTION_VIEW, |report, _| Ok(report)).await
    }

    fn field_writer(&self) -> Option<&dyn IosAccessibilityFieldWriting> {
        Some(self)
    }

    async fn hit_test_batch(
        &self,
        device_udid: &str,
        points_in_screen_points: &[ScreenPoint],
        geometry: ScreenGeometry,
    ) -> TrailResult<Vec<Option<AccessibilityNode>>> {
        // Resolve each guest process once, after releasing the host translation lock.
        // Misses occupy a slot just like hits, so each result still matches its scan point.
        let hits = self
            .hit_test_view(
                device_udid,
                points_in_screen_points,
                geometry,
                IosAccessibilityTreeView::Assistive,
                |element| Ok(element.process_id),
            )
            .await?;
        let processes: Vec<_> = hits.iter().map(|hit| hit.as_ref().and_then(|(_, pid)| *pid)).collect();
        let owners =
            IosSimulatorProcessIdentity::application_ids(&processes, IosSimulatorProcessIdentity::bundle_identifier);
        Ok(hits
            .into_iter()
            .zip(owners)
            .map(|(hit, owner)| {
                hit.map(|(mut node, _)| {
                    node.application_id = owner;
                    node
                })
            })
            .collect())
    }

    async fn perception_hit_test(
        &self,
        device_udid: &str,
        point_in_screen_points: ScreenPoint,
        geometry: ScreenGeometry,
    ) -> TrailResult<Option<AccessibilityNode>> {
        let results = self.hit_test_nodes(device_udid, &[point_in_screen_points], geometry, *PERCEPTION_VIEW).await?;
        Ok(results.into_iter().next().flatten())
    }
}
