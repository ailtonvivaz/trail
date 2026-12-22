//! A touch on the device's screen, published live to every mirror of the device: an action with its
//! whole path (sent by the CLI, MCP, a script or the desktop through the API), or one phase of a
//! mirror's live pointer. A mirror draws it as it draws its own touch; it never receives a touch
//! that it sent itself.

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use tokio::sync::Notify;

use crate::input::{
    InputAction, InteractivePointerContact, NormalizedPoint, PerformedTouch, PhysicalInputAction,
};
use crate::screen::ScreenVideoDriver;
use crate::session::SessionClientKind;

#[derive(Debug, Clone, PartialEq)]
pub enum ScreenTouchEvent {
    Gesture(ScreenTouchGesture),
    Pointer(ScreenTouchPointer),
}

/// Who made a touch: the client behind the lease that dispatched it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreenTouchAuthor {
    pub kind: SessionClientKind,
    pub instance_id: String,
    /// The client's display name (data); `None` when it sent none.
    pub name: Option<String>,
}

/// Where a touch comes from: whether a person or an agent drives, and which client.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreenTouchOrigin {
    pub driver: ScreenVideoDriver,
    pub author: ScreenTouchAuthor,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ScreenTouchKind {
    Tap,
    DoubleTap,
    LongPress,
    Swipe,
    Drag,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ScreenTouchGesturePoint {
    pub x: f64,
    pub y: f64,
    pub ms: u64,
}

/// The path a physical action draws.
#[derive(Debug, Clone, PartialEq)]
pub struct ScreenTouchPath {
    pub kind: ScreenTouchKind,
    pub points: Vec<ScreenTouchGesturePoint>,
    pub duration_milliseconds: u64,
}

/// The touch a physical action makes, or `None` for one without a point on the screen (typing,
/// keys, Home, buttons).
pub(crate) fn gesture_path(action: &PhysicalInputAction) -> Option<ScreenTouchPath> {
    use PhysicalInputAction as Action;
    use ScreenTouchKind as Kind;
    let at = |point: &NormalizedPoint, ms| ScreenTouchGesturePoint {
        x: point.x,
        y: point.y,
        ms,
    };
    let path = |kind, points, duration_milliseconds| {
        Some(ScreenTouchPath {
            kind,
            points,
            duration_milliseconds,
        })
    };
    match action {
        Action::Tap { point } => path(Kind::Tap, vec![at(point, 0)], 0),
        Action::DoubleTap { point } => path(Kind::DoubleTap, vec![at(point, 0)], 0),
        Action::LongPress { point, duration } => path(
            Kind::LongPress,
            vec![at(point, 0), at(point, duration.milliseconds)],
            duration.milliseconds,
        ),
        Action::Swipe { from, to, duration } => path(
            Kind::Swipe,
            vec![at(from, 0), at(to, duration.milliseconds)],
            duration.milliseconds,
        ),
        Action::Drag {
            from,
            to,
            hold_duration,
            move_duration,
        } => {
            let total = hold_duration
                .milliseconds
                .wrapping_add(move_duration.milliseconds);
            let points = vec![
                at(from, 0),
                at(from, hold_duration.milliseconds),
                at(to, total),
            ];
            path(Kind::Drag, points, total)
        }
        // Where several fingers land depends on the screen's shape, which the platform knows: it
        // reports one touch per finger once played.
        Action::TypeFocused { .. }
        | Action::PressKey { .. }
        | Action::Home
        | Action::Back { .. }
        | Action::AppSwitcher
        | Action::Shake
        | Action::PressButton { .. }
        | Action::MultiTouch(_) => None,
    }
}

/// An action whose whole path is known when it is dispatched. Points are upright and normalized,
/// each at milliseconds from the finger going down; the finger lifts at
/// `max(duration_milliseconds, last point)`.
#[derive(Debug, Clone, PartialEq)]
pub struct ScreenTouchGesture {
    /// The action's id (`InputActionRequest::action_id`).
    pub touch_id: String,
    pub kind: ScreenTouchKind,
    pub driver: ScreenVideoDriver,
    pub points: Vec<ScreenTouchGesturePoint>,
    pub duration_milliseconds: u64,
    /// The client that made the touch; `None` only for a touch built without one (tests).
    pub author: Option<ScreenTouchAuthor>,
}

impl ScreenTouchGesture {
    /// A touch the platform reports it made (`PlatformActionResult::touches`).
    pub fn performed(
        touch: &PerformedTouch,
        touch_id: impl Into<String>,
        origin: &ScreenTouchOrigin,
    ) -> Self {
        Self {
            touch_id: touch_id.into(),
            kind: touch.kind,
            driver: origin.driver,
            points: touch
                .points
                .iter()
                .map(|p| ScreenTouchGesturePoint {
                    x: p.x,
                    y: p.y,
                    ms: p.ms,
                })
                .collect(),
            duration_milliseconds: touch.duration_milliseconds,
            author: Some(origin.author.clone()),
        }
    }

    /// Whether the action's touch is already known before it is dispatched, and so published then:
    /// a physical action with its points. Everything else (an element action, the focus tap of
    /// typing, Back's edge swipe) is published from what the platform reports it touched.
    pub fn is_known_before_dispatch(action: &InputAction) -> bool {
        matches!(action, InputAction::Physical(physical) if gesture_path(physical).is_some())
    }
}

/// One frame of a mirror's live pointer, as that mirror sent it: every finger of the frame with its
/// own phase, so a watcher draws one trail per finger and sees one lift while the other holds.
#[derive(Debug, Clone, PartialEq)]
pub struct ScreenTouchPointer {
    pub gesture_id: String,
    /// Every finger of the frame, in the sender's order.
    pub contacts: Vec<InteractivePointerContact>,
    pub driver: ScreenVideoDriver,
    /// The mirror's client; `None` only for a pointer built without one (tests).
    pub author: Option<ScreenTouchAuthor>,
}

#[derive(Default)]
struct Queue {
    events: VecDeque<ScreenTouchEvent>,
    closed: bool,
}

#[derive(Default)]
struct Mailbox {
    queue: Mutex<Queue>,
    ready: Notify,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

struct Subscriber {
    lease_id: String,
    mailbox: Arc<Mailbox>,
}

/// The device's open screen streams, each with its own bounded queue of touches. Publishing never
/// waits: a queue that is full drops its oldest touch, so a slow mirror never holds the input back.
#[derive(Default)]
pub struct ScreenTouchHub {
    subscribers: Mutex<HashMap<String, Subscriber>>,
}

/// The touches one stream receives. `next` answers `None` once the stream is unsubscribed.
pub struct ScreenTouchSubscription {
    mailbox: Arc<Mailbox>,
}

impl ScreenTouchSubscription {
    pub async fn next(&mut self) -> Option<ScreenTouchEvent> {
        loop {
            let ready = self.mailbox.ready.notified();
            {
                let mut queue = lock(&self.mailbox.queue);
                if let Some(event) = queue.events.pop_front() {
                    return Some(event);
                }
                if queue.closed {
                    return None;
                }
            }
            ready.await;
        }
    }
}

impl ScreenTouchHub {
    /// Touches a mirror may lag behind by before the oldest go.
    pub const CAPACITY: usize = 64;

    pub fn new() -> Self {
        Self::default()
    }

    /// The touches for the stream `stream_id`, opened under `lease_id`: everything published after
    /// this call, except what that lease itself sent.
    pub fn subscribe(
        &self,
        stream_id: impl Into<String>,
        lease_id: impl Into<String>,
    ) -> ScreenTouchSubscription {
        let mailbox = Arc::new(Mailbox::default());
        let subscriber = Subscriber {
            lease_id: lease_id.into(),
            mailbox: mailbox.clone(),
        };
        if let Some(previous) = lock(&self.subscribers).insert(stream_id.into(), subscriber) {
            close(&previous.mailbox);
        }
        ScreenTouchSubscription { mailbox }
    }

    pub fn unsubscribe(&self, stream_id: &str) {
        if let Some(subscriber) = lock(&self.subscribers).remove(stream_id) {
            close(&subscriber.mailbox);
        }
    }

    /// Hands `event` to every stream but those of the lease that sent it. Returns how many streams
    /// had a full queue and lost their oldest touch, for the caller's log.
    pub fn publish(&self, event: &ScreenTouchEvent, origin_lease_id: &str) -> usize {
        let mut subscribers = lock(&self.subscribers);
        // A dropped subscription leaves only the hub's handle on its queue.
        subscribers.retain(|_, s| Arc::strong_count(&s.mailbox) > 1);
        let targets: Vec<Arc<Mailbox>> = subscribers
            .values()
            .filter(|s| s.lease_id != origin_lease_id)
            .map(|s| s.mailbox.clone())
            .collect();
        drop(subscribers);
        let mut dropped = 0;
        for mailbox in targets {
            {
                let mut queue = lock(&mailbox.queue);
                if queue.events.len() >= Self::CAPACITY {
                    queue.events.pop_front();
                    dropped += 1;
                }
                queue.events.push_back(event.clone());
            }
            mailbox.ready.notify_one();
        }
        dropped
    }
}

fn close(mailbox: &Mailbox) {
    lock(&mailbox.queue).closed = true;
    mailbox.ready.notify_one();
}
