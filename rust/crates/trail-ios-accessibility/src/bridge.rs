//! The host-side bridge to AccessibilityPlatformTranslation.
//!
//! The process has one translator with one synchronous token delegate, so reads use it in turns: one
//! gives its turn away only while its Simulator prepares an answer. Each read has a token and an
//! element cache of its own, and a device is read by one at a time.

use std::collections::HashMap;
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
use crate::inspecting::{IosSimulatorAccessibilityInspecting, IosSimulatorAccessibilityTreeReport, PerceptionHit};
use crate::native::{
    BridgedElements, ClientTypes, TokenRegistration, TranslationDelegate, Translator, app_own_role_description,
    resolve_booted_device,
};
use crate::traversal::Traversal;
use crate::tree_view::IosAccessibilityTreeView;
use crate::turn::{Line, Turn};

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
struct Host {
    frameworks: Option<IosSimulatorPrivateFrameworks>,
    translator: Option<Translator>,
}

static HOST: LazyLock<Mutex<Host>> = LazyLock::new(Mutex::default);

/// Locked only to load them or to take what is loaded, never through a read.
fn lock_host() -> MutexGuard<'static, Host> {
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

/// The booted device with this UDID.
pub(crate) fn booted_device(udid: &str, resolver: &IosSimulatorToolchainResolver) -> TrailResult<PlatformObject> {
    let directory = lock_host().frameworks(resolver)?.toolchain.developer_directory.clone();
    resolve_booted_device(udid, &directory)
}

/// The line of one device. Two reads of it at once would only make the first one slower: they ask
/// the same application.
pub(crate) fn device_line(udid: &str) -> Arc<Line> {
    static LINES: LazyLock<Mutex<HashMap<String, Arc<Line>>>> = LazyLock::new(Mutex::default);
    let mut lines = LINES.lock().unwrap_or_else(PoisonError::into_inner);
    lines.entry(udid.to_ascii_uppercase()).or_default().clone()
}

/// The line of the process's one translator.
static TRANSLATOR_LINE: LazyLock<Arc<Line>> = LazyLock::new(Arc::default);

/// A device being read: nothing else reads it meanwhile, and the translator is this read's in its
/// turns. Whoever has one drops the elements it read first, while the turn is still taken.
struct Reading {
    device: PlatformObject,
    translator: Translator,
    line: Arc<Line>,
    /// The translator's, given back first, and the device's.
    turns: Option<(Turn, Turn)>,
}

impl Reading {
    fn start(resolver: &IosSimulatorToolchainResolver, udid: &str, cancelled: &AtomicBool) -> TrailResult<Self> {
        let line = device_line(udid);
        let device_turn = line.take_unless(cancelled).ok_or_else(read_cancelled)?;
        // Before the translator's turn: CoreSimulator may take long to answer.
        let device = booted_device(udid, resolver)?;
        let translator = lock_host().translator(resolver)?;
        let turn = TRANSLATOR_LINE.take_unless(cancelled).ok_or_else(read_cancelled)?;
        let turns = Some((with_an_empty_cache(turn, &translator), device_turn));
        Ok(Self { device, translator, line, turns })
    }

    /// Lets every other read go on for `interval`, this device's too, and goes on with an empty
    /// element cache. The turns are taken back even when the caller gave up meanwhile: the elements
    /// this read already has are let go in its turn.
    fn pause(&mut self, interval: Duration) {
        drop(self.turns.take());
        std::thread::sleep(interval);
        let device_turn = self.line.take();
        self.turns = Some((with_an_empty_cache(TRANSLATOR_LINE.take(), &self.translator), device_turn));
    }
}

/// The turn of a read that has no elements yet, lent from now on while its Simulator prepares an
/// answer. A translator with one element cache for every read stays with this one to the end.
fn with_an_empty_cache(mut turn: Turn, translator: &Translator) -> Turn {
    match translator.start_own_cache() {
        Some(cache) => turn.lend_while_waiting(move || cache.put_back()),
        None => {
            TREE_LOG.debug("AXPTranslator takes no element cache; devices are read one after the other.", &[]);
            clear_translator_cache(translator);
        }
    }
    turn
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
    Reading { device, translator, .. }: &Reading,
    view: IosAccessibilityTreeView,
    cancelled: &Arc<AtomicBool>,
) -> TrailResult<Option<Root>> {
    pooled(|| {
        let token = new_token();
        let client_types = ClientTypes { requests: view.client_type(), hit_tests: None };
        let registration = TranslationDelegate::register(&translator.delegate, &token, device, client_types, cancelled);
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

/// How long the guest has to say who takes a touch at a point. It usually takes 2 to 3 ms.
const TOUCH_RECIPIENT_LIMIT: Duration = Duration::from_millis(250);

/// What a hit-test asks the guest for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HitTestQuestion {
    /// The accessibility element at the point.
    Element,
    /// What UIKit gives a touch at the point to.
    TouchRecipient,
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
        inspect: impl FnMut(&CapturedElement<Element>) -> TrailResult<T> + Send + 'static,
    ) -> TrailResult<Vec<Option<(AccessibilityNode, T)>>> {
        let questions = points.iter().map(|&point| (point, HitTestQuestion::Element)).collect();
        self.hit_test_questions(device_udid, questions, geometry, view, inspect).await
    }

    async fn hit_test_questions<T: Send + 'static>(
        &self,
        device_udid: &str,
        questions: Vec<(ScreenPoint, HitTestQuestion)>,
        geometry: ScreenGeometry,
        view: IosAccessibilityTreeView,
        mut inspect: impl FnMut(&CapturedElement<Element>) -> TrailResult<T> + Send + 'static,
    ) -> TrailResult<Vec<Option<(AccessibilityNode, T)>>> {
        let (resolver, udid) = (self.resolver.clone(), device_udid.to_owned());
        blocking(move |cancelled| {
            let display_id = hit_test_display_id(&geometry);
            // Declared first so the elements are released in this read's turn.
            let mut reading = None;
            let mut captures = Captures::new(IosAccessibilityTreeView::Assistive, geometry, app_own_role_description);
            captures.navigation_probe = *NAVIGATION_PROBE;
            hit_test_batch::perform(
                &questions,
                || check_cancelled(&cancelled),
                || {
                    let reading: &Reading = reading.insert(Reading::start(&resolver, &udid, &cancelled)?);
                    let register = |hit_tests| {
                        let token = new_token();
                        let client_types = ClientTypes { requests: view.client_type(), hit_tests };
                        let registration = TranslationDelegate::register(
                            &reading.translator.delegate,
                            &token,
                            &reading.device,
                            client_types,
                            &cancelled,
                        );
                        (token, registration)
                    };
                    let (element, touch) =
                        (register(None), register(IosAccessibilityTreeView::Automation.client_type()));
                    Ok((&reading.translator, element, touch))
                },
                |_| {},
                |(translator, element, touch), (point, question)| {
                    let token = match question {
                        HitTestQuestion::Element => &element.0,
                        HitTestQuestion::TouchRecipient => &touch.0,
                    };
                    let mut ask = || {
                        pooled(|| {
                            let mut source = BridgedElements { translator, token, cancelled: &cancelled };
                            let Some(element) = source.element_at(hit_test_point(point, &geometry), display_id)? else {
                                return Ok(None);
                            };
                            let captured = captures.captured(&mut source, &element)?;
                            let kept = inspect(captured)?;
                            Ok(Some((captured.node(0, None, 0)?, kept)))
                        })
                    };
                    if question == HitTestQuestion::Element {
                        return ask();
                    }
                    // Extra evidence, never a reason to fail or to hold the read: an app too busy to
                    // say who takes the touch is judged by its accessibility element alone.
                    let budget = translator.delegate.request_budget(token);
                    let _limit = budget.as_ref().map(|budget| budget.limit(TOUCH_RECIPIENT_LIMIT));
                    Ok(ask().unwrap_or_else(|error| {
                        TREE_LOG.debug(
                            "The touch recipient at a point was not read",
                            &[("error", LogValue::error(&error))],
                        );
                        None
                    }))
                },
            )
        })
        .await
    }
}

fn read_cancelled() -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "The accessibility read was cancelled.")
}

fn check_cancelled(cancelled: &AtomicBool) -> TrailResult<()> {
    if cancelled.load(Ordering::Relaxed) { Err(read_cancelled()) } else { Ok(()) }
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
    // Declared first so the elements are released in this read's turn.
    let mut reading = Reading::start(resolver, udid, cancelled)?;
    // The view decides the attributes read, the walk and the filtering.
    let mut captures = Captures::new(view, geometry, app_own_role_description);
    captures.navigation_probe = *NAVIGATION_PROBE;

    let mut root = resolve_root(&reading, view, cancelled)?.ok_or_else(|| {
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
    while is_stale(root_state(&root, &reading.translator, &mut captures, cancelled)?) {
        if Instant::now() >= stale_deadline {
            break;
        }
        if attempt > 0 {
            reading.pause(STALE_ROOT_RETRY_INTERVAL);
        }
        attempt += 1;
        check_cancelled(cancelled)?;
        clear_translator_cache(&reading.translator);
        if let Some(retry) = resolve_root(&reading, view, cancelled)? {
            root = retry;
            captures.elements.clear();
        }
    }
    if attempt > 0 {
        TREE_LOG.debug("Accessibility root was stale and was read again", &[("times", LogValue::public(attempt))]);
    }

    let translator = &reading.translator;
    // A splash, a loading screen and a remote sheet can all leave a childless root with a
    // frame. The automation traversal checks for a foreign control before reporting it as blank.
    match root_state(&root, translator, &mut captures, cancelled)? {
        RootState::Empty => {
            TREE_LOG.debug("Accessibility root has a frame and no children.", &[]);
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
    let requests_before = translator.delegate.statistics(&root.token);
    captures.requests = Default::default();
    let mut source = BridgedElements { translator, token: &root.token, cancelled };
    let mut traversal = Traversal::new(&mut source, &mut captures, geometry, *PROBE_BUDGET);
    pooled(|| traversal.read(&root.element))?;
    if traversal.nodes.is_empty() {
        return Err(unavailable(
            "The iOS Simulator returned an empty accessibility tree.",
            "ios_accessibility_tree_empty",
            Vec::new(),
        ));
    }
    // What a read cost and where: the recovery probes are the expensive part. Every request is one
    // round trip to the guest's accessibility server; the traversal's time is those round trips and,
    // with other devices being read, the waits for the translator after them.
    let requests = translator.delegate.statistics(&root.token).since(requests_before);
    let steps = traversal.captures.requests;
    TREE_LOG.debug(
        "AX tree read",
        &[
            ("nodes", LogValue::public(traversal.nodes.len())),
            ("probes", LogValue::public(*PROBE_BUDGET - traversal.remaining_probes)),
            ("ms", LogValue::public(traversal_started.elapsed().as_millis() as u64)),
            ("requests", LogValue::public(requests.count)),
            ("requestMs", LogValue::public(requests.waited.as_millis() as u64)),
            ("turnMs", LogValue::public(requests.in_line.as_millis() as u64)),
            ("truncation", LogValue::private(traversal.truncation.unwrap_or("none"))),
            ("recovered", LogValue::public(traversal.recovery.recovered)),
            ("captures", LogValue::public(steps.captures)),
            ("bindRequests", LogValue::public(steps.bind)),
            ("batchRequests", LogValue::public(steps.batch)),
            ("valueRequests", LogValue::public(steps.value)),
            ("byRole", LogValue::private(traversal.recovery.summary())),
        ],
    );
    use_tree(traversal.into_report(), &captures)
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
        // Resolve each guest process once, after the read gave its turn back.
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
    ) -> TrailResult<PerceptionHit> {
        let questions = [HitTestQuestion::Element, HitTestQuestion::TouchRecipient]
            .map(|question| (point_in_screen_points, question))
            .to_vec();
        let results = self.hit_test_questions(device_udid, questions, geometry, *PERCEPTION_VIEW, |_| Ok(())).await?;
        let mut nodes = results.into_iter().map(|result| result.map(|(node, ())| node));
        Ok(PerceptionHit { element: nodes.next().flatten(), touch_recipient: nodes.next().flatten() })
    }
}
