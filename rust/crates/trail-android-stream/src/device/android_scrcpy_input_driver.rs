//! Touch and keyboard input through the scrcpy control socket, for a Session whose Runner cannot
//! start yet (a locked device): the user, or an agent the user gave the PIN to, unlocks the device
//! through Trail's mirror. The Runner remains the input path once it is ready.
//!
//! Every operation asks the stream hub for the control channel, starting the scrcpy producer when
//! no mirror started it (an agent driving the CLI or MCP), so input never depends on a viewer.
//! Points are normalized to the screen as shown; they land in the pixels of the frame scrcpy
//! encodes now, the only size its server accepts.

use std::collections::HashSet;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use trail_android::log::INPUT;
use trail_base::{OnDrop, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_runtime::{
    InputKey, InputKeyModifier, InputKeyModifierExt as _, InteractivePointerContact, InteractivePointerEvent,
    InteractivePointerPhase, MultiTouchGesture, MultiTouchPhase, MultiTouchSink, NormalizedPoint, PerformedTouch,
    PhysicalInputAction, ScreenDisplay, ScreenPixelSize,
};

use super::android_scrcpy_protocol::{
    AndroidScrcpyControlMessage, AndroidScrcpyKeyAction, AndroidScrcpyKeycode, AndroidScrcpyMetaState,
    AndroidScrcpyTouchAction,
};
use super::android_scrcpy_uhid_keyboard::{AndroidScrcpyUhidChannels, AndroidScrcpyUhidKeyboard};
use super::android_scrcpy_uhid_touch_screen::{AndroidScrcpyUhidFinger, AndroidScrcpyUhidTouchScreen};
use crate::shared::{AndroidGeometryResolver, AndroidScreenStreamHubbing, AndroidStreamControlTarget};

#[derive(Clone)]
pub struct AndroidScrcpyInputTouchScreen {
    pub channels: AndroidScrcpyUhidChannels,
    /// The display the fingers land on: its turn maps the picture to the panel.
    pub display: Option<ScreenDisplay>,
}

/// One finger of a frame, in the picture's normalized space.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AndroidScrcpyInputFinger {
    pub action: AndroidScrcpyTouchAction,
    pub pointer_id: u64,
    pub point: NormalizedPoint,
}

impl AndroidScrcpyInputFinger {
    pub fn new(action: AndroidScrcpyTouchAction, point: NormalizedPoint) -> Self {
        Self { action, pointer_id: AndroidScrcpyControlMessage::GENERIC_FINGER_POINTER_ID, point }
    }
}

#[derive(Clone)]
pub struct AndroidScrcpyInputDriver {
    pub stream_hub: Arc<dyn AndroidScreenStreamHubbing>,
    pub geometry: AndroidGeometryResolver,
    pub clock: SharedClock,
    /// Set while TalkBack explores by touch: fingers go through Trail's UHID touch screen, which
    /// TalkBack sees, instead of being injected past it.
    pub touch_screen: Option<AndroidScrcpyInputTouchScreen>,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Runs `lift` in its own task: the fingers have to come up although the caller stopped waiting.
fn lift_detached(lift: impl Future<Output = TrailResult<()>> + Send + 'static) {
    let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
    runtime.spawn(async move {
        if let Err(error) = lift.await {
            INPUT.debug("scrcpy_finger_lift_failed", &[("error", LogValue::private(error))]);
        }
    });
}

impl AndroidScrcpyInputDriver {
    /// One swipe/drag step, close to a 60 Hz finger.
    pub const MOVE_STEP_NANOSECONDS: u64 = 16_000_000;
    pub const DOUBLE_TAP_GAP_NANOSECONDS: u64 = 100_000_000;

    pub async fn perform(&self, action: &PhysicalInputAction) -> TrailResult<()> {
        match action {
            PhysicalInputAction::Tap { point } => self.tap(*point).await,
            PhysicalInputAction::DoubleTap { point } => {
                self.tap(*point).await?;
                self.sleep(Self::DOUBLE_TAP_GAP_NANOSECONDS).await?;
                self.tap(*point).await
            }
            PhysicalInputAction::LongPress { point, duration } => {
                self.stroke(*point, duration.milliseconds * 1_000_000, *point, 0).await
            }
            PhysicalInputAction::Swipe { from, to, duration } => {
                self.stroke(*from, 0, *to, duration.milliseconds * 1_000_000).await
            }
            PhysicalInputAction::Drag { from, to, hold_duration, move_duration } => {
                self.stroke(
                    *from,
                    hold_duration.milliseconds * 1_000_000,
                    *to,
                    move_duration.milliseconds * 1_000_000,
                )
                .await
            }
            PhysicalInputAction::TypeFocused { text } => {
                let messages = AndroidScrcpyControlMessage::text_messages(text);
                if messages.is_empty() {
                    return Ok(());
                }
                self.send_messages(&messages).await
            }
            PhysicalInputAction::PressKey { key, modifiers } => {
                let Err(error) = self.send_messages(&Self::key_messages(*key, modifiers)).await else {
                    return Ok(());
                };
                // The chord went out as one batch: a failure part-way may have left modifiers
                // held, so release them (best effort) before surfacing the original error.
                let releases = Self::modifier_release_messages(modifiers);
                if !releases.is_empty()
                    && let Err(release_error) = self.send_messages(&releases).await
                {
                    INPUT.debug(
                        "scrcpy_modifier_release_failed",
                        &[
                            ("modifiers", LogValue::public(modifiers.len())),
                            ("error", LogValue::private(release_error)),
                        ],
                    );
                }
                Err(error)
            }
            PhysicalInputAction::Home => self.press(AndroidScrcpyKeycode::Home).await,
            PhysicalInputAction::Back { .. } => self.press(AndroidScrcpyKeycode::Back).await,
            PhysicalInputAction::AppSwitcher => self.press(AndroidScrcpyKeycode::AppSwitch).await,
            PhysicalInputAction::MultiTouch(gesture) => self.multi_touch(gesture).await.map(drop),
            // A physical device has no sensor or button Trail can drive (`physical_unsupported`
            // is decided by the Session before input gets here).
            PhysicalInputAction::Shake | PhysicalInputAction::PressButton { .. } => Err(TrailError::new(
                TrailErrorCode::Internal,
                "Shake and hardware buttons never reach the scrcpy control socket.",
            )),
        }
    }

    /// One finger: down at `from`, held for `hold_nanoseconds`, moved to `to` over
    /// `move_nanoseconds`, up. A caller that stops waiting lifts it: nothing else would, and the
    /// device would read it as held.
    async fn stroke(
        &self,
        from: NormalizedPoint,
        hold_nanoseconds: u64,
        to: NormalizedPoint,
        move_nanoseconds: u64,
    ) -> TrailResult<()> {
        self.touch(AndroidScrcpyTouchAction::Down, from).await?;
        let last = Arc::new(Mutex::new(from));
        let lift = OnDrop::new({
            let driver = self.clone();
            let last = last.clone();
            move || {
                let point = *lock(&last);
                lift_detached(async move { driver.touch(AndroidScrcpyTouchAction::Up, point).await });
            }
        });
        let result = async {
            if hold_nanoseconds > 0 {
                self.sleep(hold_nanoseconds).await?;
            }
            if move_nanoseconds > 0 || from != to {
                self.move_finger(from, to, move_nanoseconds, &last).await?;
            }
            self.touch(AndroidScrcpyTouchAction::Up, to).await
        }
        .await;
        lift.disarm();
        result
    }

    /// Several fingers over scrcpy's control socket, one pointer id per finger: the server turns
    /// the first down into ACTION_DOWN and the later ones into ACTION_POINTER_DOWN (and the lifts
    /// likewise), so TalkBack sees fingers on the glass. Returns the touches made, for the mirrors
    /// and the video.
    pub async fn multi_touch(&self, gesture: &MultiTouchGesture) -> TrailResult<Vec<PerformedTouch>> {
        let target = self.touch_target().await?;
        let size = target.video_pixel_size;
        let plan = gesture.plan(size.width as f64 / size.height as f64)?;
        let sink = FingerSink { driver: self.clone(), target, reached: Mutex::new(Vec::new()) };
        let sink = Arc::new(sink);
        let lift = OnDrop::new({
            let sink = sink.clone();
            move || {
                let points = lock(&sink.reached).clone();
                if !points.is_empty() {
                    lift_detached(async move { sink.send(&points, MultiTouchPhase::Up).await });
                }
            }
        });
        let played = plan
            .play(
                |milliseconds| self.sleep(milliseconds.wrapping_mul(1_000_000)),
                sink.as_ref(),
                |error| INPUT.debug("scrcpy_finger_lift_failed", &[("error", LogValue::private(error))]),
            )
            .await;
        lift.disarm();
        played?;
        Ok(gesture.performed_touches(&plan, 0))
    }

    /// One frame of a live pointer gesture over scrcpy's control socket: one touch message per
    /// finger, the contact's `id` as the pointer id. The server turns the first finger down into
    /// ACTION_DOWN, later ones into ACTION_POINTER_DOWN, and the lifts likewise (POINTER_UP, then
    /// UP).
    pub async fn perform_pointer(&self, event: &InteractivePointerEvent) -> TrailResult<()> {
        let target = self.touch_target().await?;
        if self.touch_screen.is_some() {
            // A touch screen has no cancel: a cancelled finger lifts.
            let fingers: Vec<_> = event
                .contacts
                .iter()
                .map(|contact| {
                    let is_down =
                        matches!(contact.phase, InteractivePointerPhase::Began | InteractivePointerPhase::Moved);
                    AndroidScrcpyInputFinger {
                        action: if is_down { AndroidScrcpyTouchAction::Move } else { AndroidScrcpyTouchAction::Up },
                        pointer_id: u64::from(contact.id),
                        point: contact.point,
                    }
                })
                .collect();
            return self.send_fingers(&fingers, &target).await;
        }
        let messages = Self::pointer_messages(event, target.video_pixel_size)?;
        (target.send)(Self::encoded(&messages)?).await
    }

    /// The touch messages of an interactive frame. scrcpy cancels the whole stroke, not one
    /// pointer: a frame that lifts every finger with any cancelled is one ACTION_CANCEL; a finger
    /// cancelled while others stay down is lifted (UP) instead. Moves go first so a finger that
    /// moves is reported before another comes down or goes up in the same frame.
    pub fn pointer_messages(
        event: &InteractivePointerEvent,
        size: ScreenPixelSize,
    ) -> TrailResult<Vec<AndroidScrcpyControlMessage>> {
        if event.is_final()
            && event.phase() == InteractivePointerPhase::Cancelled
            && let Some(first) = event.contacts.first()
        {
            return Ok(vec![Self::touch_message(
                AndroidScrcpyTouchAction::Cancel,
                u64::from(first.id),
                first.point,
                size,
            )?]);
        }
        let action = |contact: &InteractivePointerContact| match contact.phase {
            InteractivePointerPhase::Began => AndroidScrcpyTouchAction::Down,
            InteractivePointerPhase::Moved => AndroidScrcpyTouchAction::Move,
            InteractivePointerPhase::Ended | InteractivePointerPhase::Cancelled => AndroidScrcpyTouchAction::Up,
        };
        let moved = |contact: &&InteractivePointerContact| contact.phase == InteractivePointerPhase::Moved;
        event
            .contacts
            .iter()
            .filter(moved)
            .chain(event.contacts.iter().filter(|contact| !moved(contact)))
            .map(|contact| Self::touch_message(action(contact), u64::from(contact.id), contact.point, size))
            .collect()
    }

    pub fn keycode(key: InputKey) -> AndroidScrcpyKeycode {
        match key {
            InputKey::Return => AndroidScrcpyKeycode::Enter,
            InputKey::DeleteBackward => AndroidScrcpyKeycode::Delete,
            InputKey::Tab => AndroidScrcpyKeycode::Tab,
            InputKey::Escape => AndroidScrcpyKeycode::Escape,
            InputKey::Space => AndroidScrcpyKeycode::Space,
            InputKey::ArrowUp => AndroidScrcpyKeycode::DpadUp,
            InputKey::ArrowDown => AndroidScrcpyKeycode::DpadDown,
            InputKey::ArrowLeft => AndroidScrcpyKeycode::DpadLeft,
            InputKey::ArrowRight => AndroidScrcpyKeycode::DpadRight,
        }
    }

    /// The modifier's key code and meta state bits.
    pub fn modifier_key(modifier: InputKeyModifier) -> (AndroidScrcpyKeycode, i32) {
        match modifier {
            InputKeyModifier::Shift => (AndroidScrcpyKeycode::ShiftLeft, AndroidScrcpyMetaState::SHIFT),
            InputKeyModifier::Control => (AndroidScrcpyKeycode::CtrlLeft, AndroidScrcpyMetaState::CONTROL),
            InputKeyModifier::Option => (AndroidScrcpyKeycode::AltLeft, AndroidScrcpyMetaState::ALT),
            InputKeyModifier::Command => (AndroidScrcpyKeycode::MetaLeft, AndroidScrcpyMetaState::META),
        }
    }

    /// A key as a hardware keyboard sends it: each modifier down (the meta state grows), the key
    /// down and up carrying the whole meta state, then the modifiers up in reverse. Without
    /// modifiers it is the bare down and up.
    pub fn key_messages(key: InputKey, modifiers: &HashSet<InputKeyModifier>) -> Vec<AndroidScrcpyControlMessage> {
        use AndroidScrcpyKeyAction::{Down, Up};
        let held: Vec<_> = InputKeyModifier::ordered(modifiers).into_iter().map(Self::modifier_key).collect();
        let mut messages = Vec::new();
        let mut meta = 0;
        for &(keycode, bits) in &held {
            meta |= bits;
            messages.push(AndroidScrcpyControlMessage::key(Down, keycode, meta));
        }
        let code = Self::keycode(key);
        messages.push(AndroidScrcpyControlMessage::key(Down, code, meta));
        messages.push(AndroidScrcpyControlMessage::key(Up, code, meta));
        for &(keycode, bits) in held.iter().rev() {
            meta &= !bits;
            messages.push(AndroidScrcpyControlMessage::key(Up, keycode, meta));
        }
        messages
    }

    /// The modifier-up messages of a chord, in reverse order, for releasing what a failed send may
    /// have left held. Empty without modifiers.
    pub fn modifier_release_messages(modifiers: &HashSet<InputKeyModifier>) -> Vec<AndroidScrcpyControlMessage> {
        let held: Vec<_> = InputKeyModifier::ordered(modifiers).into_iter().map(Self::modifier_key).collect();
        let mut meta = held.iter().fold(0, |meta, (_, bits)| meta | bits);
        held.iter()
            .rev()
            .map(|&(keycode, bits)| {
                meta &= !bits;
                AndroidScrcpyControlMessage::key(AndroidScrcpyKeyAction::Up, keycode, meta)
            })
            .collect()
    }

    /// The pixel of `point` in a frame of `size`, clamped inside it.
    pub fn pixel(point: NormalizedPoint, size: ScreenPixelSize) -> (i32, i32) {
        let x = ((point.x * size.width as f64).floor() as i64).max(0).min(size.width - 1);
        let y = ((point.y * size.height as f64).floor() as i64).max(0).min(size.height - 1);
        (x as i32, y as i32)
    }

    async fn tap(&self, point: NormalizedPoint) -> TrailResult<()> {
        if self.touch_screen.is_some() {
            self.touch(AndroidScrcpyTouchAction::Down, point).await?;
            let driver = self.clone();
            let lift = OnDrop::new(move || {
                lift_detached(async move { driver.touch(AndroidScrcpyTouchAction::Up, point).await });
            });
            let held = self.sleep(AndroidScrcpyUhidTouchScreen::TAP_NANOSECONDS).await;
            lift.disarm();
            held?;
            return self.touch(AndroidScrcpyTouchAction::Up, point).await;
        }
        let target = self.control_target().await?;
        let finger = AndroidScrcpyControlMessage::GENERIC_FINGER_POINTER_ID;
        let messages = [
            Self::touch_message(AndroidScrcpyTouchAction::Down, finger, point, target.video_pixel_size)?,
            Self::touch_message(AndroidScrcpyTouchAction::Up, finger, point, target.video_pixel_size)?,
        ];
        (target.send)(Self::encoded(&messages)?).await
    }

    /// The control connection a finger goes to, with the touch screen plugged when it needs one.
    async fn touch_target(&self) -> TrailResult<AndroidStreamControlTarget> {
        let Some(touch_screen) = &self.touch_screen else { return self.control_target().await };
        self.plug(
            AndroidScrcpyUhidTouchScreen::create(),
            AndroidScrcpyUhidTouchScreen::SETTLE_NANOSECONDS,
            &touch_screen.channels,
        )
        .await
    }

    /// One frame of fingers: a report of Trail's touch screen, or one injected touch per finger.
    async fn send_fingers(
        &self,
        fingers: &[AndroidScrcpyInputFinger],
        target: &AndroidStreamControlTarget,
    ) -> TrailResult<()> {
        let Some(touch_screen) = &self.touch_screen else {
            let messages: TrailResult<Vec<_>> = fingers
                .iter()
                .map(|finger| {
                    Self::touch_message(finger.action, finger.pointer_id, finger.point, target.video_pixel_size)
                })
                .collect();
            return (target.send)(Self::encoded(&messages?)?).await;
        };
        let reported: Vec<_> = fingers
            .iter()
            .map(|finger| {
                let (x, y) = touch_screen
                    .display
                    .map_or((finger.point.x, finger.point.y), |display| {
                        display.native_normalized(finger.point.x, finger.point.y)
                    });
                AndroidScrcpyUhidFinger {
                    id: u8::try_from(finger.pointer_id).unwrap_or(0),
                    is_down: matches!(finger.action, AndroidScrcpyTouchAction::Down | AndroidScrcpyTouchAction::Move),
                    x,
                    y,
                }
            })
            .collect();
        let report = AndroidScrcpyUhidTouchScreen::report(&reported)?;
        let message = AndroidScrcpyControlMessage::UhidInput { id: AndroidScrcpyUhidTouchScreen::ID, report };
        (target.send)(Self::encoded(&[message])?).await
    }

    async fn touch(&self, action: AndroidScrcpyTouchAction, point: NormalizedPoint) -> TrailResult<()> {
        let target = self.touch_target().await?;
        self.send_fingers(&[AndroidScrcpyInputFinger::new(action, point)], &target).await
    }

    async fn move_finger(
        &self,
        from: NormalizedPoint,
        to: NormalizedPoint,
        nanoseconds: u64,
        last: &Mutex<NormalizedPoint>,
    ) -> TrailResult<()> {
        let steps = (nanoseconds / Self::MOVE_STEP_NANOSECONDS).max(1);
        let step_nanoseconds = nanoseconds / steps;
        for step in 1..=steps {
            self.sleep(step_nanoseconds).await?;
            let progress = step as f64 / steps as f64;
            let point =
                NormalizedPoint::new(from.x + (to.x - from.x) * progress, from.y + (to.y - from.y) * progress)?;
            *lock(last) = point;
            self.touch(AndroidScrcpyTouchAction::Move, point).await?;
        }
        Ok(())
    }

    async fn press(&self, keycode: AndroidScrcpyKeycode) -> TrailResult<()> {
        self.send_messages(&[
            AndroidScrcpyControlMessage::key(AndroidScrcpyKeyAction::Down, keycode, 0),
            AndroidScrcpyControlMessage::key(AndroidScrcpyKeyAction::Up, keycode, 0),
        ])
        .await
    }

    async fn send_messages(&self, messages: &[AndroidScrcpyControlMessage]) -> TrailResult<()> {
        (self.control_target().await?.send)(Self::encoded(messages)?).await
    }

    fn encoded(messages: &[AndroidScrcpyControlMessage]) -> TrailResult<Vec<Bytes>> {
        messages.iter().map(AndroidScrcpyControlMessage::encoded).collect()
    }

    async fn control_target(&self) -> TrailResult<AndroidStreamControlTarget> {
        self.stream_hub.control_target(self.geometry.clone()).await
    }

    async fn sleep(&self, nanoseconds: u64) -> TrailResult<()> {
        if nanoseconds > 0 {
            self.clock.sleep_for(Duration::from_nanos(nanoseconds)).await;
        }
        Ok(())
    }

    fn touch_message(
        action: AndroidScrcpyTouchAction,
        pointer_id: u64,
        point: NormalizedPoint,
        size: ScreenPixelSize,
    ) -> TrailResult<AndroidScrcpyControlMessage> {
        let (Ok(screen_width), Ok(screen_height)) = (u16::try_from(size.width), u16::try_from(size.height)) else {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The scrcpy video frame exceeds the touch event's 16-bit size.",
            ));
        };
        let (x, y) = Self::pixel(point, size);
        Ok(AndroidScrcpyControlMessage::Touch {
            action,
            pointer_id,
            x,
            y,
            screen_width,
            screen_height,
            pressure: if action == AndroidScrcpyTouchAction::Up { 0.0 } else { 1.0 },
        })
    }

    /// A TalkBack keyboard shortcut typed on Trail's UHID keyboard: injected keys never reach
    /// TalkBack on a physical device. `reports` are the shortcut's keyboard reports
    /// (`trail_android::uhid_keyboard::reports`). The keyboard is plugged on the first shortcut of
    /// each control connection.
    pub async fn send_talk_back_shortcut(
        &self,
        reports: &[[u8; 8]],
        keyboards: &AndroidScrcpyUhidChannels,
    ) -> TrailResult<()> {
        let target = self.plug_keyboard(keyboards).await?;
        for (index, report) in reports.iter().enumerate() {
            if index > 0 {
                self.sleep(AndroidScrcpyUhidKeyboard::REPORT_GAP_NANOSECONDS).await?;
            }
            let message = AndroidScrcpyControlMessage::UhidInput {
                id: AndroidScrcpyUhidKeyboard::ID,
                report: Bytes::copy_from_slice(report),
            };
            (target.send)(Self::encoded(&[message])?).await?;
        }
        Ok(())
    }

    pub async fn plug_keyboard(
        &self,
        keyboards: &AndroidScrcpyUhidChannels,
    ) -> TrailResult<AndroidStreamControlTarget> {
        self.plug(AndroidScrcpyUhidKeyboard::create(), AndroidScrcpyUhidKeyboard::SETTLE_NANOSECONDS, keyboards)
            .await
    }

    /// Plugs one of Trail's UHID devices into the current control connection if it has none, and
    /// answers that connection. Its input goes to the connection that has the device: a mirror that
    /// reconnects while the device settles gets its own before any input.
    async fn plug(
        &self,
        create: AndroidScrcpyControlMessage,
        settle_nanoseconds: u64,
        channels: &AndroidScrcpyUhidChannels,
    ) -> TrailResult<AndroidStreamControlTarget> {
        let mut target = self.control_target().await?;
        loop {
            let plugged = target.clone();
            let clock = self.clock.clone();
            let message = Self::encoded(std::slice::from_ref(&create))?;
            let send = plugged.send.clone();
            channels
                .ensure_device(plugged.channel, async move {
                    send(message).await?;
                    clock.sleep_for(Duration::from_nanos(settle_nanoseconds)).await;
                    Ok(())
                })
                .await?;
            target = self.control_target().await?;
            if target.channel == plugged.channel {
                return Ok(target);
            }
        }
    }

    /// Two fingers moved together over scrcpy's control socket: TalkBack scrolls a page with it
    /// (internal to the screen reader's `scroll*` commands). Always injected: a scroll past the
    /// reader is for the app.
    pub async fn two_finger_swipe(
        &self,
        from: NormalizedPoint,
        to: NormalizedPoint,
        nanoseconds: u64,
    ) -> TrailResult<()> {
        let target = self.control_target().await?;
        let gap = 0.08;
        let size = target.video_pixel_size;
        let fingers = |action, point: NormalizedPoint| -> TrailResult<Vec<Bytes>> {
            let left = NormalizedPoint::new((point.x - gap / 2.0).max(0.0), point.y)?;
            let right = NormalizedPoint::new((point.x + gap / 2.0).min(1.0), point.y)?;
            Self::encoded(&[
                Self::touch_message(action, 0, left, size)?,
                Self::touch_message(action, 1, right, size)?,
            ])
        };
        (target.send)(fingers(AndroidScrcpyTouchAction::Down, from)?).await?;
        let steps = (nanoseconds / Self::MOVE_STEP_NANOSECONDS).max(1);
        let step_nanoseconds = nanoseconds / steps;
        for step in 1..=steps {
            self.sleep(step_nanoseconds).await?;
            let progress = step as f64 / steps as f64;
            let point =
                NormalizedPoint::new(from.x + (to.x - from.x) * progress, from.y + (to.y - from.y) * progress)?;
            (target.send)(fingers(AndroidScrcpyTouchAction::Move, point)?).await?;
        }
        (target.send)(fingers(AndroidScrcpyTouchAction::Up, to)?).await
    }
}

/// The transport of a multi-finger plan: one pointer per finger.
struct FingerSink {
    driver: AndroidScrcpyInputDriver,
    target: AndroidStreamControlTarget,
    /// Where the fingers are while they are down; empty once lifted.
    reached: Mutex<Vec<NormalizedPoint>>,
}

#[async_trait]
impl MultiTouchSink for FingerSink {
    async fn send(&self, points: &[NormalizedPoint], phase: MultiTouchPhase) -> TrailResult<()> {
        let action = match phase {
            MultiTouchPhase::Down => AndroidScrcpyTouchAction::Down,
            MultiTouchPhase::Move => AndroidScrcpyTouchAction::Move,
            MultiTouchPhase::Up => AndroidScrcpyTouchAction::Up,
        };
        *lock(&self.reached) = if phase == MultiTouchPhase::Up { Vec::new() } else { points.to_vec() };
        let fingers: Vec<_> = points
            .iter()
            .enumerate()
            .map(|(index, point)| AndroidScrcpyInputFinger { action, pointer_id: index as u64, point: *point })
            .collect();
        self.driver.send_fingers(&fingers, &self.target).await
    }
}
