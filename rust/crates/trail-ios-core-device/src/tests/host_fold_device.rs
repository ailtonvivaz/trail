//! An iPhone Duo in-process: the hinge follows each report, the cover lights at or below 45° and
//! the inner panel at or above 90° (hysteresis in between), and every change is pushed.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::stream::{ThrowingEventSender, ThrowingEventStream, throwing_event_stream};
use trail_base::{Buffering, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{DevicePhysicalOrientation, ScreenPixelSize, ScreenRect};

use crate::*;

type Senders<T> = Vec<ThrowingEventSender<T, TrailError>>;

fn subscribe<T>(senders: &mut Senders<T>) -> (ThrowingEventSender<T, TrailError>, ThrowingEventStream<T, TrailError>) {
    let (sender, stream) = throwing_event_stream(Buffering::Unbounded);
    senders.push(sender.clone());
    (sender, stream)
}

fn push<T: Clone>(senders: &Senders<T>, value: T) {
    for sender in senders {
        sender.send(value.clone());
    }
}

fn end<T>(senders: Senders<T>, error: Option<&TrailError>) {
    for sender in senders {
        match error {
            Some(error) => sender.fail(error.clone()),
            None => sender.finish(),
        }
    }
}

struct State {
    angle: f64,
    lit: IosFoldPanel,
    hinge_writes: Vec<f64>,
    orientation_writes: Vec<IosVirtualMachineOrientation>,
    hinge: Senders<IosHingeAngleSample>,
    reports: Senders<IosCoreDeviceDisplayReport>,
    motion: Senders<IosDeviceMotionStateSample>,
    /// `None`: the motion provider reports nothing.
    physical: Option<DevicePhysicalOrientation>,
    rotation: IosCoreDeviceDisplayRotation,
    subscriptions: usize,
    closed: bool,
}

pub struct FakeConfig {
    pub angle: f64,
    pub has_hinge: bool,
    pub hinge_follows: bool,
    pub inner_lights: bool,
    pub drops_streams_on_hinge: bool,
    pub rotation: IosCoreDeviceDisplayRotation,
    pub physical: Option<DevicePhysicalOrientation>,
    /// False: the motion state does not follow an orientation set (the guest lags).
    pub motion_follows: bool,
    /// False: a new display subscription gets no current report (right after boot).
    pub reports_on_subscribe: bool,
    /// How long the capability query takes, so a close can land during it.
    pub capabilities_delay: Duration,
}

impl Default for FakeConfig {
    fn default() -> Self {
        Self {
            angle: 0.0,
            has_hinge: true,
            hinge_follows: true,
            inner_lights: true,
            drops_streams_on_hinge: false,
            rotation: IosCoreDeviceDisplayRotation::Rot0,
            physical: None,
            motion_follows: true,
            reports_on_subscribe: true,
            capabilities_delay: Duration::ZERO,
        }
    }
}

pub fn angle(angle: f64) -> FakeConfig {
    FakeConfig { angle, ..Default::default() }
}

pub struct FakeFoldDevice {
    /// Times the capability query.
    clock: SharedClock,
    /// Stamps every sample; the controller compares them with its own `now`.
    uptime: IosUptime,
    config: FakeConfig,
    screen_map: IosCoreDeviceScreenMap,
    state: Mutex<State>,
}

fn spec(screen_id: i64, width: i64, height: i64, turns: i64) -> IosIntegratedPanelSpec {
    IosIntegratedPanelSpec {
        screen_id,
        native_pixel_size: ScreenPixelSize::new(width, height).unwrap(),
        scale: 3.0,
        native_quarter_turns: turns,
    }
}

impl FakeFoldDevice {
    pub fn new(clock: SharedClock, uptime: IosUptime, config: FakeConfig) -> Arc<Self> {
        let lit = if config.angle >= 90.0 && config.inner_lights { IosFoldPanel::Inner } else { IosFoldPanel::Cover };
        let state = State {
            angle: config.angle,
            lit,
            hinge_writes: Vec::new(),
            orientation_writes: Vec::new(),
            hinge: Vec::new(),
            reports: Vec::new(),
            motion: Vec::new(),
            physical: config.physical,
            rotation: config.rotation,
            subscriptions: 0,
            closed: false,
        };
        Arc::new(Self {
            clock,
            uptime,
            config,
            screen_map: IosCoreDeviceScreenMap::new(
                [("LCD", 1), ("LCD-1", 3)],
                [spec(1, 1398, 2034, 0), spec(3, 2007, 2853, 1)],
            ),
            state: Mutex::new(state),
        })
    }

    pub fn hinge_writes(&self) -> Vec<f64> {
        self.state.lock().unwrap().hinge_writes.clone()
    }

    pub fn orientation_writes(&self) -> Vec<IosVirtualMachineOrientation> {
        self.state.lock().unwrap().orientation_writes.clone()
    }

    pub fn subscriptions(&self) -> usize {
        self.state.lock().unwrap().subscriptions
    }

    pub fn is_closed(&self) -> bool {
        self.state.lock().unwrap().closed
    }

    fn sample(&self, degrees: f64) -> IosHingeAngleSample {
        IosHingeAngleSample { degrees, uptime: (self.uptime)() }
    }

    fn motion_sample(&self, orientation: DevicePhysicalOrientation) -> IosDeviceMotionStateSample {
        IosDeviceMotionStateSample {
            orientation,
            non_flat_orientation: orientation,
            orientation_locked: false,
            uptime: (self.uptime)(),
        }
    }

    fn report(lit: IosFoldPanel, rotation: IosCoreDeviceDisplayRotation) -> IosCoreDeviceDisplayReport {
        let displays = [IosFoldPanel::Cover, IosFoldPanel::Inner]
            .map(|role| IosCoreDeviceDisplay {
                unique_id: role.as_str().to_owned(),
                name: if role == IosFoldPanel::Cover { "LCD" } else { "LCD-1" }.to_owned(),
                screen_id: Some(IosFoldPanelLayout::IPHONE_DUO.screen_id(role)),
                is_active: Some(role == lit),
                backlight: Some(IosCoreDeviceBacklight::ActiveOn),
                is_primary: role == IosFoldPanel::Cover,
                is_integrated: true,
                bounds: ScreenRect::new(0.0, 0.0, 1398.0, 2034.0).unwrap(),
                point_scale: 3,
                rotation,
            })
            .to_vec();
        IosCoreDeviceDisplayReport { displays }
    }

    /// The guest's first display report, late.
    pub fn publish_report(&self) {
        let state = self.state.lock().unwrap();
        push(&state.reports, Self::report(state.lit, state.rotation));
    }

    /// Device Hub's orientation picker: the motion provider pushes the new orientation.
    pub fn turn_physically(&self, orientation: DevicePhysicalOrientation) {
        let mut state = self.state.lock().unwrap();
        state.physical = Some(orientation);
        push(&state.motion, self.motion_sample(orientation));
    }

    /// The interface turns on the lit panel; the guest pushes a new report.
    pub fn rotate(&self, rotation: IosCoreDeviceDisplayRotation) {
        self.state.lock().unwrap().rotation = rotation;
        self.publish_report();
    }

    pub fn drop_streams(&self, error: Option<&TrailError>) {
        let (hinge, reports, motion) = {
            let mut state = self.state.lock().unwrap();
            (std::mem::take(&mut state.hinge), std::mem::take(&mut state.reports), std::mem::take(&mut state.motion))
        };
        end(hinge, error);
        end(reports, error);
        end(motion, error);
    }

    /// Ends only the hinge reading: the controller sees exactly one stream end.
    pub fn drop_hinge_stream(&self) {
        let hinge = std::mem::take(&mut self.state.lock().unwrap().hinge);
        end(hinge, None);
    }
}

#[async_trait]
impl IosFoldHardware for FakeFoldDevice {
    async fn motion_capabilities(&self) -> TrailResult<IosCoreDeviceMotionCapabilities> {
        if !self.config.capabilities_delay.is_zero() {
            self.clock.sleep_for(self.config.capabilities_delay).await;
        }
        Ok(IosCoreDeviceMotionCapabilities { hinge_angle: self.config.has_hinge, device_motion_state: true })
    }

    fn hinge_angles(&self) -> ThrowingEventStream<IosHingeAngleSample, TrailError> {
        let mut state = self.state.lock().unwrap();
        state.subscriptions += 1;
        let (sender, stream) = subscribe(&mut state.hinge);
        sender.send(self.sample(state.angle));
        stream
    }

    fn display_reports(&self) -> ThrowingEventStream<IosCoreDeviceDisplayReport, TrailError> {
        let mut state = self.state.lock().unwrap();
        state.subscriptions += 1;
        let (sender, stream) = subscribe(&mut state.reports);
        if self.config.reports_on_subscribe {
            sender.send(Self::report(state.lit, state.rotation));
        }
        stream
    }

    fn device_motion_states(&self) -> ThrowingEventStream<IosDeviceMotionStateSample, TrailError> {
        let mut state = self.state.lock().unwrap();
        let (sender, stream) = subscribe(&mut state.motion);
        if let Some(physical) = state.physical {
            sender.send(self.motion_sample(physical));
        }
        stream
    }

    async fn apply(&self, control: IosVirtualMachineControl) -> TrailResult<()> {
        match control {
            IosVirtualMachineControl::Hinge { degrees } => {
                if self.config.drops_streams_on_hinge {
                    let error = TrailError::new(
                        TrailErrorCode::DeviceNotReady,
                        "The iOS Simulator CoreDevice stream ended unexpectedly.",
                    )
                    .retryable(true);
                    self.drop_streams(Some(&error));
                    return Ok(());
                }
                let mut state = self.state.lock().unwrap();
                state.hinge_writes.push(degrees);
                if !self.config.hinge_follows {
                    return Ok(());
                }
                state.angle = degrees;
                let changed = if degrees <= 45.0 && state.lit != IosFoldPanel::Cover {
                    Some(IosFoldPanel::Cover)
                } else if degrees >= 90.0 && self.config.inner_lights && state.lit != IosFoldPanel::Inner {
                    Some(IosFoldPanel::Inner)
                } else {
                    None
                };
                push(&state.hinge, self.sample(degrees));
                if let Some(lit) = changed {
                    state.lit = lit;
                    push(&state.reports, Self::report(lit, state.rotation));
                }
            }
            IosVirtualMachineControl::Orientation(orientation) => {
                let mut state = self.state.lock().unwrap();
                state.orientation_writes.push(orientation);
                if state.physical.is_none() || !self.config.motion_follows {
                    return Ok(());
                }
                let physical = match orientation {
                    IosVirtualMachineOrientation::Portrait => DevicePhysicalOrientation::Portrait,
                    IosVirtualMachineOrientation::PortraitUpsideDown => DevicePhysicalOrientation::PortraitUpsideDown,
                    IosVirtualMachineOrientation::LandscapeLeft => DevicePhysicalOrientation::LandscapeLeft,
                    IosVirtualMachineOrientation::LandscapeRight => DevicePhysicalOrientation::LandscapeRight,
                };
                state.physical = Some(physical);
                push(&state.motion, self.motion_sample(physical));
            }
        }
        Ok(())
    }

    fn screen_map(&self) -> Option<&IosCoreDeviceScreenMap> {
        Some(&self.screen_map)
    }

    fn close(&self) {
        self.state.lock().unwrap().closed = true;
        self.drop_streams(None);
    }
}
