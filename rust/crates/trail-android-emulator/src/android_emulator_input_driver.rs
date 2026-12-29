//! Touch and keyboard input injected by the Emulator itself, below the guest.

use std::collections::HashSet;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use trail_android::log::INPUT as LOG;
use trail_android_control::{
    AndroidEmulatorInputting, AndroidEmulatorKey, AndroidEmulatorTouch, AndroidEmulatorTouchPanel,
};
use trail_base::{SharedClock, TrailError, TrailErrorCode, TrailResult, run_to_completion};
use trail_logging::LogValue;
use trail_runtime::{
    HardwareButton, HardwareButtonPhase, InputKey, InputKeyModifier, InputKeyModifierExt, InteractivePointerEvent,
    InteractivePointerPhase, MultiTouchGesture, MultiTouchPhase, MultiTouchSink, NormalizedPoint, PerformedTouch,
    PhysicalInputAction, ScreenGeometry,
};

/// The Session's Emulator input, opened on first use.
pub type AndroidEmulatorInputFactory = Arc<dyn Fn() -> TrailResult<Arc<dyn AndroidEmulatorInputting>> + Send + Sync>;

/// Reads the layout input is placed with.
pub type AndroidEmulatorInputLayoutReader =
    Arc<dyn Fn() -> Pin<Box<dyn Future<Output = TrailResult<AndroidEmulatorInputLayout>> + Send>> + Send + Sync>;

/// Where the Emulator's touch injection lands: the native panel buffer (the digitizer), whatever
/// the interface or the device is turned to (measured on Emulator 37.2: a tap on the native pixel
/// of the search bar opens search with the interface at ROTATION_90 and with the device turned).
/// The coordinates sent are in the Emulator's own touch space (`AndroidEmulatorTouchPanel`), which
/// the guest stretches over the lit panel: the cover of a folded foldable is not that space.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidEmulatorInputLayout {
    /// The lit panel's native size (portrait on a phone): the screen's shape.
    pub native_width: i64,
    pub native_height: i64,
    /// The interface's `Surface.ROTATION_*`.
    pub surface_rotation: i64,
    /// The span of `send_touch`'s coordinates over the native panel; the native size when the
    /// Emulator's panel is unknown.
    pub touch_width: i64,
    pub touch_height: i64,
}

impl AndroidEmulatorInputLayout {
    /// From the upright geometry (`dumpsys display`, turned with the interface), its rotation and
    /// the Emulator's touch space.
    pub fn from_upright(
        upright_geometry: &ScreenGeometry,
        surface_rotation: i64,
        touch_panel: Option<AndroidEmulatorTouchPanel>,
    ) -> TrailResult<Self> {
        let Some(upright) = upright_geometry.pixel_size else {
            return Err(TrailError::new(TrailErrorCode::DeviceNotReady, "The Android display has no pixel size yet."));
        };
        let turned = surface_rotation % 2 == 1;
        Ok(Self::new(
            if turned { upright.height } else { upright.width },
            if turned { upright.width } else { upright.height },
            surface_rotation,
            touch_panel,
        ))
    }

    pub fn new(
        native_width: i64,
        native_height: i64,
        surface_rotation: i64,
        touch_panel: Option<AndroidEmulatorTouchPanel>,
    ) -> Self {
        Self {
            native_width,
            native_height,
            surface_rotation,
            touch_width: touch_panel.map_or(native_width, |panel| panel.width),
            touch_height: touch_panel.map_or(native_height, |panel| panel.height),
        }
    }

    /// The `send_touch` coordinate of a point normalized in the upright interface. The interface
    /// is the native buffer turned `(4 - rotation)` quarter turns clockwise; each is undone
    /// counter-clockwise, then the native point is put in the Emulator's touch space.
    pub fn touch_coordinate(&self, point: NormalizedPoint) -> (i64, i64) {
        let (mut x, mut y) = (point.x, point.y);
        let content_rotation = (4 - self.surface_rotation % 4) % 4;
        for _ in 0..content_rotation {
            (x, y) = (y, 1.0 - x);
        }
        let touch_x = ((x * self.touch_width as f64).floor() as i64).max(0).min(self.touch_width - 1);
        let touch_y = ((y * self.touch_height as f64).floor() as i64).max(0).min(self.touch_height - 1);
        (touch_x, touch_y)
    }
}

/// Touch and keyboard input injected by the Emulator over the Session's gRPC connection, for a
/// Session whose Runner cannot start yet (a locked device, the boot): the user, or an agent the
/// user gave the PIN to, unlocks the device through Trail's mirror. The Runner remains the input
/// path once it is ready. Nothing runs in the guest, and no mirror needs to be open.
///
/// A gesture that has begun always ends: every multi-step input runs in a task of its own, so a
/// caller that goes away mid-gesture never leaves a finger or a key down.
#[derive(Clone)]
pub struct AndroidEmulatorInputDriver {
    pub input: AndroidEmulatorInputFactory,
    pub layout: AndroidEmulatorInputLayoutReader,
    pub clock: SharedClock,
}

impl AndroidEmulatorInputDriver {
    /// One swipe/drag step, close to a 60 Hz finger.
    pub const MOVE_STEP_NANOSECONDS: u64 = 16_000_000;
    pub const DOUBLE_TAP_GAP_NANOSECONDS: u64 = 100_000_000;
    /// How long a shortcut keeps its key down: pressed and released at once, one of two
    /// shortcuts in a row was lost about one time in eight (measured with Shift and an arrow).
    pub const CHORD_HOLD_NANOSECONDS: u64 = 30_000_000;

    pub async fn perform(&self, action: PhysicalInputAction) -> TrailResult<()> {
        let driver = self.clone();
        run_to_completion(async move { driver.perform_steps(action).await }).await
    }

    async fn perform_steps(&self, action: PhysicalInputAction) -> TrailResult<()> {
        match action {
            PhysicalInputAction::Tap { point } => self.tap(point).await,
            PhysicalInputAction::DoubleTap { point } => {
                self.tap(point).await?;
                self.sleep(Self::DOUBLE_TAP_GAP_NANOSECONDS).await;
                self.tap(point).await
            }
            PhysicalInputAction::LongPress { point, duration } => {
                let layout = self.current_layout().await?;
                self.touch(point, true, &layout).await?;
                self.sleep(duration.milliseconds.saturating_mul(1_000_000)).await;
                self.touch(point, false, &layout).await
            }
            PhysicalInputAction::Swipe { from, to, duration } => {
                let layout = self.current_layout().await?;
                self.touch(from, true, &layout).await?;
                self.move_finger(from, to, duration.milliseconds.saturating_mul(1_000_000), &layout).await?;
                self.touch(to, false, &layout).await
            }
            PhysicalInputAction::Drag { from, to, hold_duration, move_duration } => {
                let layout = self.current_layout().await?;
                self.touch(from, true, &layout).await?;
                self.sleep(hold_duration.milliseconds.saturating_mul(1_000_000)).await;
                self.move_finger(from, to, move_duration.milliseconds.saturating_mul(1_000_000), &layout).await?;
                self.touch(to, false, &layout).await
            }
            PhysicalInputAction::TypeFocused { text } => {
                if text.is_empty() {
                    return Ok(());
                }
                Self::require_translatable(&text)?;
                (self.input)()?.send_key(AndroidEmulatorKey::Text(text)).await
            }
            PhysicalInputAction::PressKey { key, modifiers } => {
                if modifiers.is_empty() {
                    (self.input)()?.send_key(AndroidEmulatorKey::Press(Self::key_name(key).to_owned())).await
                } else {
                    self.chord_steps(&Self::modifier_names(&modifiers), Self::key_name(key)).await
                }
            }
            PhysicalInputAction::Home => (self.input)()?.send_key(AndroidEmulatorKey::Press("GoHome".into())).await,
            PhysicalInputAction::Back { .. } => {
                (self.input)()?.send_key(AndroidEmulatorKey::Press("GoBack".into())).await
            }
            PhysicalInputAction::AppSwitcher => {
                (self.input)()?.send_key(AndroidEmulatorKey::Press("AppSwitch".into())).await
            }
            PhysicalInputAction::Shake => Err(TrailError::new(
                TrailErrorCode::Internal,
                "Shake is dispatched through the emulator sensor, not touch input.",
            )),
            PhysicalInputAction::MultiTouch(gesture) => self.multi_touch_steps(&gesture).await.map(|_| ()),
            PhysicalInputAction::PressButton { button, hold } => {
                let key = Self::button_key_name(button)?;
                let input = (self.input)()?;
                input.send_key(AndroidEmulatorKey::Down(key.to_owned())).await?;
                self.sleep(hold.milliseconds.saturating_mul(1_000_000)).await;
                if let Err(error) = input.send_key(AndroidEmulatorKey::Up(key.to_owned())).await {
                    // Never leave the key held: one more release before the failure is returned.
                    if let Err(release) = input.send_key(AndroidEmulatorKey::Up(key.to_owned())).await {
                        LOG.debug("android_hardware_button_release_failed", &[("error", LogValue::private(release))]);
                    }
                    return Err(error);
                }
                Ok(())
            }
        }
    }

    /// One edge of a hardware button press, for a hold a person drives live.
    pub async fn perform_button(&self, button: HardwareButton, phase: HardwareButtonPhase) -> TrailResult<()> {
        let key = Self::button_key_name(button)?.to_owned();
        (self.input)()?
            .send_key(if phase == HardwareButtonPhase::Down {
                AndroidEmulatorKey::Down(key)
            } else {
                AndroidEmulatorKey::Up(key)
            })
            .await
    }

    /// The w3c `KeyboardEvent.key` value the Emulator maps to the Android hardware key
    /// (`KEYCODE_VOLUME_UP` 24, `VOLUME_DOWN` 25, `POWER` 26, `CAMERA` 27). Android has no Action
    /// button.
    pub fn button_key_name(button: HardwareButton) -> TrailResult<&'static str> {
        match button {
            HardwareButton::VolumeUp => Ok("AudioVolumeUp"),
            HardwareButton::VolumeDown => Ok("AudioVolumeDown"),
            HardwareButton::Power => Ok("Power"),
            HardwareButton::CameraControl => Ok("Camera"),
            HardwareButton::Action => {
                Err(TrailError::new(TrailErrorCode::InputUnsupported, "This device has no such hardware button.")
                    .detail("button", button.as_str()))
            }
        }
    }

    /// One frame of a live pointer gesture in one `send_touch`: every finger of the frame with its
    /// contact `id` as the identifier. A finger that ends or is cancelled goes out with pressure 0
    /// in that frame and is absent from the next. Always through the Emulator, below the guest.
    pub async fn perform_pointer(&self, event: &InteractivePointerEvent) -> TrailResult<()> {
        let layout = self.current_layout().await?;
        (self.input)()?.send_touch(&Self::touches(event, &layout), 0).await
    }

    pub fn touches(event: &InteractivePointerEvent, layout: &AndroidEmulatorInputLayout) -> Vec<AndroidEmulatorTouch> {
        event
            .contacts
            .iter()
            .map(|contact| {
                let (x, y) = layout.touch_coordinate(contact.point);
                let down = matches!(contact.phase, InteractivePointerPhase::Began | InteractivePointerPhase::Moved);
                AndroidEmulatorTouch { x, y, identifier: i64::from(contact.id), pressure: i64::from(down) }
            })
            .collect()
    }

    /// The w3c `KeyboardEvent.key` value the Emulator translates to the Android key.
    pub fn key_name(key: InputKey) -> &'static str {
        match key {
            InputKey::Return => "Enter",
            InputKey::DeleteBackward => "Backspace",
            InputKey::Tab => "Tab",
            InputKey::Escape => "Escape",
            InputKey::Space => " ",
            InputKey::ArrowUp => "ArrowUp",
            InputKey::ArrowDown => "ArrowDown",
            InputKey::ArrowLeft => "ArrowLeft",
            InputKey::ArrowRight => "ArrowRight",
        }
    }

    /// The w3c `KeyboardEvent.key` names of the modifiers, in the stable modifier order. Option is
    /// Android's Alt and Command is Meta (the Android meta key).
    pub fn modifier_names(modifiers: &HashSet<InputKeyModifier>) -> Vec<String> {
        InputKeyModifier::ordered(modifiers)
            .into_iter()
            .map(|modifier| {
                match modifier {
                    InputKeyModifier::Shift => "Shift",
                    InputKeyModifier::Control => "Control",
                    InputKeyModifier::Option => "Alt",
                    InputKeyModifier::Command => "Meta",
                }
                .to_owned()
            })
            .collect()
    }

    /// The Emulator translates printable ASCII to keys and drops anything else silently; refuse it
    /// instead of typing part of the text (the Runner, once ready, types any text).
    pub fn require_translatable(text: &str) -> TrailResult<()> {
        let Some(untranslatable) = text.chars().find(|character| !(0x20..0x7F).contains(&u32::from(*character))) else {
            return Ok(());
        };
        Err(TrailError::new(
            TrailErrorCode::InputUnsupported,
            "Before the Android Runner is ready, only printable ASCII can be typed.",
        )
        .detail("character", format!("U+{:04X}", u32::from(untranslatable))))
    }

    async fn current_layout(&self) -> TrailResult<AndroidEmulatorInputLayout> {
        (self.layout)().await
    }

    async fn tap(&self, point: NormalizedPoint) -> TrailResult<()> {
        let layout = self.current_layout().await?;
        self.touch(point, true, &layout).await?;
        self.touch(point, false, &layout).await
    }

    async fn touch(
        &self,
        point: NormalizedPoint,
        pressed: bool,
        layout: &AndroidEmulatorInputLayout,
    ) -> TrailResult<()> {
        let (x, y) = layout.touch_coordinate(point);
        (self.input)()?
            .send_touch(&[AndroidEmulatorTouch { x, y, identifier: 0, pressure: i64::from(pressed) }], 0)
            .await
    }

    /// The guest may discard stationary touches. Move the last few pixels slowly so
    /// velocity tracking sees the stop before the lift, including in a nested list.
    pub(crate) async fn pan(&self, gesture: trail_runtime::ScrollGesture) -> TrailResult<()> {
        let layout = self.current_layout().await?;
        let slow = interpolated(gesture.from, gesture.to, 996, 1000)?;
        self.touch(gesture.from, true, &layout).await?;
        let result = async {
            self.move_finger(gesture.from, slow, gesture.duration.milliseconds * 1_000_000, &layout).await?;
            self.sleep(64_000_000).await;
            self.move_finger(slow, gesture.to, 80_000_000, &layout).await
        }
        .await;
        let lift = self.touch(gesture.to, false, &layout).await;
        if let Err(error) = result {
            if let Err(lift) = lift {
                LOG.debug("emulator_pan_lift_failed", &[("error", LogValue::error(&lift))]);
            }
            return Err(error);
        }
        lift
    }

    async fn move_finger(
        &self,
        from: NormalizedPoint,
        to: NormalizedPoint,
        nanoseconds: u64,
        layout: &AndroidEmulatorInputLayout,
    ) -> TrailResult<()> {
        let steps = (nanoseconds / Self::MOVE_STEP_NANOSECONDS).max(1);
        let step_nanoseconds = nanoseconds / steps;
        for step in 1..=steps {
            self.sleep(step_nanoseconds).await;
            let point = interpolated(from, to, step, steps)?;
            self.touch(point, true, layout).await?;
        }
        Ok(())
    }

    pub async fn sleep(&self, nanoseconds: u64) {
        if nanoseconds == 0 {
            return;
        }
        self.clock.sleep_until(self.clock.now().saturating_add(nanoseconds)).await;
    }

    /// A keyboard shortcut as the AVD's hardware keyboard sends it: each modifier down, then the
    /// key, held for a moment, and all of them up in reverse. TalkBack reads its shortcuts this way.
    pub async fn chord(&self, modifiers: Vec<String>, key: String) -> TrailResult<()> {
        let driver = self.clone();
        run_to_completion(async move { driver.chord_steps(&modifiers, &key).await }).await
    }

    async fn chord_steps(&self, modifiers: &[String], key: &str) -> TrailResult<()> {
        let input = (self.input)()?;
        let mut pressed: Vec<&str> = Vec::new();
        let mut sent = Ok(());
        for name in modifiers.iter().map(String::as_str).chain([key]) {
            sent = input.send_key(AndroidEmulatorKey::Down(name.to_owned())).await;
            if sent.is_err() {
                break;
            }
            pressed.push(name);
        }
        if sent.is_ok() {
            self.sleep(Self::CHORD_HOLD_NANOSECONDS).await;
        }
        // Whatever failed, no key stays down.
        for name in pressed.into_iter().rev() {
            if let Err(error) = input.send_key(AndroidEmulatorKey::Up(name.to_owned())).await {
                LOG.debug("android_emulator_chord_release_failed", &[("error", LogValue::private(&error))]);
                sent = sent.and(Err(error));
            }
        }
        sent
    }

    /// Several fingers at once through `send_touch`, one touch per finger with its index as the
    /// identifier (measured: five reach the guest's multi-touch slots). Returns the touches it
    /// made, one per finger.
    pub async fn multi_touch(&self, gesture: MultiTouchGesture) -> TrailResult<Vec<PerformedTouch>> {
        let driver = self.clone();
        run_to_completion(async move { driver.multi_touch_steps(&gesture).await }).await
    }

    async fn multi_touch_steps(&self, gesture: &MultiTouchGesture) -> TrailResult<Vec<PerformedTouch>> {
        let layout = self.current_layout().await?;
        let turned = layout.surface_rotation % 2 == 1;
        let upright_width = if turned { layout.native_height } else { layout.native_width } as f64;
        let upright_height = if turned { layout.native_width } else { layout.native_height } as f64;
        let plan = gesture.plan(upright_width / upright_height)?;
        let sink = EmulatorTouchSink { input: (self.input)()?, layout };
        plan.play(
            |milliseconds| {
                let driver = self.clone();
                async move {
                    driver.sleep(milliseconds.wrapping_mul(1_000_000)).await;
                    Ok(())
                }
            },
            &sink,
            |error| LOG.debug("android_emulator_multi_touch_lift_failed", &[("error", LogValue::private(error))]),
        )
        .await?;
        Ok(gesture.performed_touches(&plan, 0))
    }

    /// Two fingers moved together, a finger's width apart: TalkBack scrolls a page with it.
    /// Internal to the reader's `scroll*` commands; no surface sends multi-finger input this way.
    pub async fn two_finger_swipe(
        &self,
        from: NormalizedPoint,
        to: NormalizedPoint,
        nanoseconds: u64,
    ) -> TrailResult<()> {
        let driver = self.clone();
        run_to_completion(async move { driver.two_finger_swipe_steps(from, to, nanoseconds).await }).await
    }

    async fn two_finger_swipe_steps(
        &self,
        from: NormalizedPoint,
        to: NormalizedPoint,
        nanoseconds: u64,
    ) -> TrailResult<()> {
        let layout = self.current_layout().await?;
        const GAP: f64 = 0.08;
        let fingers = |point: NormalizedPoint, pressed: bool| -> TrailResult<Vec<AndroidEmulatorTouch>> {
            let left = NormalizedPoint::new((point.x - GAP / 2.0).max(0.0), point.y)?;
            let right = NormalizedPoint::new((point.x + GAP / 2.0).min(1.0), point.y)?;
            Ok([left, right]
                .into_iter()
                .enumerate()
                .map(|(index, finger)| {
                    let (x, y) = layout.touch_coordinate(finger);
                    AndroidEmulatorTouch { x, y, identifier: index as i64, pressure: i64::from(pressed) }
                })
                .collect())
        };
        let input = (self.input)()?;
        input.send_touch(&fingers(from, true)?, 0).await?;
        let steps = (nanoseconds / Self::MOVE_STEP_NANOSECONDS).max(1);
        let step_nanoseconds = nanoseconds / steps;
        for step in 1..=steps {
            self.sleep(step_nanoseconds).await;
            let point = interpolated(from, to, step, steps)?;
            input.send_touch(&fingers(point, true)?, 0).await?;
        }
        input.send_touch(&fingers(to, false)?, 0).await
    }
}

/// The point `step` of `steps` along the straight line from `from` to `to`.
fn interpolated(from: NormalizedPoint, to: NormalizedPoint, step: u64, steps: u64) -> TrailResult<NormalizedPoint> {
    let progress = step as f64 / steps as f64;
    NormalizedPoint::new(from.x + (to.x - from.x) * progress, from.y + (to.y - from.y) * progress)
}

/// The multi-finger plan's reports, as Emulator touches: finger `i` keeps identifier `i`.
struct EmulatorTouchSink {
    input: Arc<dyn AndroidEmulatorInputting>,
    layout: AndroidEmulatorInputLayout,
}

#[async_trait::async_trait]
impl MultiTouchSink for EmulatorTouchSink {
    async fn send(&self, points: &[NormalizedPoint], phase: MultiTouchPhase) -> TrailResult<()> {
        let touches: Vec<AndroidEmulatorTouch> = points
            .iter()
            .enumerate()
            .map(|(index, point)| {
                let (x, y) = self.layout.touch_coordinate(*point);
                AndroidEmulatorTouch {
                    x,
                    y,
                    identifier: index as i64,
                    pressure: i64::from(phase != MultiTouchPhase::Up),
                }
            })
            .collect();
        self.input.send_touch(&touches, 0).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use trail_runtime::{ScreenPixelSize, ScreenRect};

    fn point(x: f64, y: f64) -> NormalizedPoint {
        NormalizedPoint::new(x, y).unwrap()
    }

    #[test]
    fn upright_points_land_on_the_native_panel_whatever_the_interface_rotation() {
        let upright = AndroidEmulatorInputLayout::new(1_080, 2_400, 0, None);
        assert_eq!(upright.touch_coordinate(point(0.5, 0.15)), (540, 360));
        // Measured live (Emulator 37.2, ROTATION_90): the search bar at upright (1200, 162) of a
        // 2400×1080 interface is native (918, 1200).
        let turned = AndroidEmulatorInputLayout::new(1_080, 2_400, 1, None);
        let measured = turned.touch_coordinate(point(1_200.0 / 2_400.0, 162.0 / 1_080.0));
        assert!((measured.0 - 918).abs() <= 1 && (measured.1 - 1_200).abs() <= 1, "{measured:?}");
        // ROTATION_90 draws the interface's top-left at the panel's top-right (the status-bar clock
        // in the raw frame); ROTATION_270 at its bottom-left.
        assert_eq!(turned.touch_coordinate(point(0.0, 0.0)), (1_079, 0));
        let opposite = AndroidEmulatorInputLayout::new(1_080, 2_400, 3, None);
        assert_eq!(opposite.touch_coordinate(point(0.0, 0.0)), (0, 2_399));
        let upside_down = AndroidEmulatorInputLayout::new(1_080, 2_400, 2, None);
        assert_eq!(upside_down.touch_coordinate(point(0.0, 0.0)), (1_079, 2_399));
    }

    #[test]
    fn a_folded_foldables_cover_is_put_in_the_emulators_touch_space() {
        // Measured live (Emulator 37.2, Pixel 10 Pro Fold folded, ROTATION_90): a two-finger tap at
        // upright (0.8, 0.31) must reach raw (22609, 26214) of 32768; sent in the cover's own pixels
        // it reached (11758, 28792), the Emulator scaling by `hw.lcd` 2076 x 2152.
        let panel = AndroidEmulatorTouchPanel::new(2_076, 2_152).unwrap();
        let cover = AndroidEmulatorInputLayout::new(1_080, 2_364, 1, Some(panel));
        let touch = cover.touch_coordinate(point(0.8, 0.31));
        let raw = (touch.0 as f64 / 2_076.0 * 32_768.0, touch.1 as f64 / 2_152.0 * 32_768.0);
        assert!((raw.0 - 22_609.0).abs() < 20.0 && (raw.1 - 26_214.0).abs() < 20.0, "{raw:?}");
        // The screen's shape stays the cover's.
        assert_eq!((cover.native_width, cover.native_height), (1_080, 2_364));
    }

    #[test]
    fn the_touch_space_is_read_from_the_running_emulators_ini() {
        let ini =
            "hw.lcd.density = 390\nhw.lcd.width = 2076\nhw.lcd.height = 2152\nhw.displayRegion.0.1.width = 1080\n";
        assert_eq!(AndroidEmulatorTouchPanel::parse(ini), AndroidEmulatorTouchPanel::new(2_076, 2_152));
        assert_eq!(
            AndroidEmulatorTouchPanel::parse("hw.lcd.width=1080\nhw.lcd.height=2400"),
            AndroidEmulatorTouchPanel::new(1_080, 2_400)
        );
        assert_eq!(AndroidEmulatorTouchPanel::parse("hw.lcd.width = 1080\n"), None);
    }

    #[test]
    fn the_native_panel_is_the_upright_geometry_turned_back() {
        let landscape = ScreenGeometry::new(
            ScreenRect::new(0.0, 0.0, 914.3, 411.4).unwrap(),
            Some(ScreenPixelSize::new(2_400, 1_080).unwrap()),
            2.625,
            None,
            None,
            None,
        )
        .unwrap();
        let layout = AndroidEmulatorInputLayout::from_upright(&landscape, 1, None).unwrap();
        assert_eq!((layout.native_width, layout.native_height), (1_080, 2_400));
    }

    #[test]
    fn text_the_emulator_cannot_translate_is_refused_not_half_typed() {
        AndroidEmulatorInputDriver::require_translatable("1111 abc!~").unwrap();
        let refused = AndroidEmulatorInputDriver::require_translatable("senha ç").unwrap_err();
        assert_eq!(refused.code, TrailErrorCode::InputUnsupported);
        assert_eq!(refused.detail_value("character"), Some("U+00E7"));
        assert!(AndroidEmulatorInputDriver::require_translatable("line\n").is_err());
    }

    #[test]
    fn modifiers_map_to_w3c_names_in_stable_order() {
        use InputKeyModifier::*;
        assert!(AndroidEmulatorInputDriver::modifier_names(&HashSet::new()).is_empty());
        assert_eq!(AndroidEmulatorInputDriver::modifier_names(&HashSet::from([Shift])), ["Shift"]);
        assert_eq!(
            AndroidEmulatorInputDriver::modifier_names(&HashSet::from([Command, Option, Control, Shift])),
            ["Shift", "Control", "Alt", "Meta"]
        );
    }

    #[test]
    fn keys_map_to_the_w3c_names_the_emulator_translates() {
        assert_eq!(AndroidEmulatorInputDriver::key_name(InputKey::Return), "Enter");
        assert_eq!(AndroidEmulatorInputDriver::key_name(InputKey::DeleteBackward), "Backspace");
        assert_eq!(AndroidEmulatorInputDriver::key_name(InputKey::Space), " ");
        assert_eq!(AndroidEmulatorInputDriver::key_name(InputKey::ArrowLeft), "ArrowLeft");
    }
}
