//! The CoreDevice surface a foldable Session drives from the host: hinge and display readings, and
//! the virtual-machine controls Device Hub's hinge slider and orientation picker send.

use async_trait::async_trait;
use trail_base::stream::ThrowingEventStream;
use trail_base::{TrailError, TrailResult};

use crate::client::{IosCoreDeviceClient, IosCoreDeviceClientTiming};
use crate::display_report::IosCoreDeviceDisplayReport;
use crate::motion::{IosCoreDeviceMotionCapabilities, IosDeviceMotionStateSample, IosHingeAngleSample};
use crate::screen_map::IosCoreDeviceScreenMap;
use crate::virtual_machine_control::{
    IosVirtualMachineControl, IosVirtualMachineControlTiming, IosVirtualMachineControlWriter,
};

/// Injectable so the fold orchestration is testable without a guest.
#[async_trait]
pub trait IosFoldHardware: Send + Sync {
    async fn motion_capabilities(&self) -> TrailResult<IosCoreDeviceMotionCapabilities>;
    /// The current report first, then one per display change.
    fn display_reports(&self) -> ThrowingEventStream<IosCoreDeviceDisplayReport, TrailError>;
    /// The last known angle first, then every change.
    fn hinge_angles(&self) -> ThrowingEventStream<IosHingeAngleSample, TrailError>;
    /// The physical orientation, current first, then every change.
    fn device_motion_states(&self) -> ThrowingEventStream<IosDeviceMotionStateSample, TrailError>;
    /// Returns once the guest dispatched the report; its effect is read back, not assumed.
    async fn apply(&self, control: IosVirtualMachineControl) -> TrailResult<()>;
    /// The device type's display list: each integrated panel's native shape.
    fn screen_map(&self) -> Option<&IosCoreDeviceScreenMap>;
    fn close(&self);
}

/// Live hardware of one booted simulator: a CoreDevice client for readings and a kept `dtuhidd`
/// vendor-defined connection for the controls.
pub struct IosCoreDeviceFoldHardware {
    client: IosCoreDeviceClient,
    writer: IosVirtualMachineControlWriter,
}

impl IosCoreDeviceFoldHardware {
    pub fn new(client: IosCoreDeviceClient) -> Self {
        let writer = client.virtual_machine_control_writer(IosVirtualMachineControlTiming::default());
        Self { client, writer }
    }

    /// It blocks on CoreSimulator.
    pub fn live(udid: &str) -> TrailResult<Self> {
        Ok(Self::new(IosCoreDeviceClient::live(udid, IosCoreDeviceClientTiming::default())?))
    }
}

#[async_trait]
impl IosFoldHardware for IosCoreDeviceFoldHardware {
    async fn motion_capabilities(&self) -> TrailResult<IosCoreDeviceMotionCapabilities> {
        self.client.motion_capabilities().await
    }

    fn display_reports(&self) -> ThrowingEventStream<IosCoreDeviceDisplayReport, TrailError> {
        self.client.display_reports()
    }

    fn hinge_angles(&self) -> ThrowingEventStream<IosHingeAngleSample, TrailError> {
        self.client.hinge_angles()
    }

    fn device_motion_states(&self) -> ThrowingEventStream<IosDeviceMotionStateSample, TrailError> {
        self.client.device_motion_states()
    }

    async fn apply(&self, control: IosVirtualMachineControl) -> TrailResult<()> {
        self.writer.apply(control).await
    }

    fn screen_map(&self) -> Option<&IosCoreDeviceScreenMap> {
        self.client.screen_map()
    }

    fn close(&self) {
        self.writer.close();
        self.client.close();
    }
}
