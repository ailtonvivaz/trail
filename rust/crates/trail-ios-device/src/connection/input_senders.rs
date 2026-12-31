//! The two ways contacts and controls go down and up again, releasing what an action left down
//! when it failed or its caller gave up.

use std::sync::Arc;
use std::time::Duration;

use trail_base::{TrailError, TrailErrorDetail, TrailResult};
use trail_ios_device_contracts::{
    IosDeviceButtonUsage, IosDeviceDigitizerPhase, IosDeviceGeneration, IosDeviceInputEdge, IosDeviceInputFailure,
    IosDevicePanelPoint, IosDeviceScreenEdge, IosDeviceTouchPhase,
};
use trail_logging::LogValue;
use trail_runtime::{NormalizedPoint, ScreenEdges};

use super::{IosDeviceSessionConnection, LOG};

/// One finger of a gesture: what was delivered, and where the finger is while it is down.
pub(super) struct IosDeviceTouchSender<'a> {
    connection: &'a IosDeviceSessionConnection,
    context: Vec<TrailErrorDetail>,
    delivered: usize,
    finger_down: bool,
    last_point: Option<IosDevicePanelPoint>,
    edge: IosDeviceScreenEdge,
}

impl<'a> IosDeviceTouchSender<'a> {
    pub fn new(connection: &'a IosDeviceSessionConnection, context: Vec<TrailErrorDetail>) -> Self {
        Self {
            connection,
            context,
            delivered: 0,
            finger_down: false,
            last_point: None,
            edge: IosDeviceScreenEdge::None,
        }
    }

    pub async fn send(&mut self, phase: IosDeviceTouchPhase, point: NormalizedPoint) -> TrailResult<Duration> {
        let panel = IosDevicePanelPoint::normalized(point);
        if phase == IosDeviceTouchPhase::Down {
            self.edge = IosDeviceScreenEdge::new(ScreenEdges::starting_at(point));
        }
        let elapsed = self
            .attempt(phase, panel)
            .await
            .map_err(|failure| self.connection.input_failure(failure, self.delivered, &self.context))?;
        self.delivered += 1;
        self.last_point = Some(panel);
        self.finger_down = matches!(phase, IosDeviceTouchPhase::Down | IosDeviceTouchPhase::Move);
        Ok(elapsed)
    }

    async fn attempt(
        &self,
        phase: IosDeviceTouchPhase,
        panel: IosDevicePanelPoint,
    ) -> Result<Duration, IosDeviceInputFailure> {
        let generation = &self.connection.generation;
        if self.edge != IosDeviceScreenEdge::None {
            let phase = match phase {
                IosDeviceTouchPhase::Down => IosDeviceDigitizerPhase::Start,
                IosDeviceTouchPhase::Move => IosDeviceDigitizerPhase::Move,
                IosDeviceTouchPhase::Up | IosDeviceTouchPhase::Cancel => IosDeviceDigitizerPhase::End,
            };
            return generation.digitizer(phase, panel, self.edge).await;
        }
        match generation.touch(phase, panel).await {
            Err(IosDeviceInputFailure::Rejected(message))
                if phase == IosDeviceTouchPhase::Down && self.delivered == 0 =>
            {
                LOG.debug(
                    "physical device touch down refused; releasing a stale contact",
                    &[("device", LogValue::id(&self.connection.udid)), ("detail", LogValue::private(&message))],
                );
                if let Err(error) = generation.touch(IosDeviceTouchPhase::Cancel, panel).await {
                    // The second down answers for the contact.
                    LOG.debug(
                        "physical device stale contact release failed",
                        &[("device", LogValue::id(&self.connection.udid)), ("error", LogValue::error(&error))],
                    );
                }
                generation.touch(phase, panel).await
            }
            sent => sent,
        }
    }

    /// Releases the finger a cut gesture left down, best effort.
    pub async fn release_if_down(&mut self) {
        let Some(release) = self.take_release() else { return };
        release.await;
    }

    fn take_release(&mut self) -> Option<impl Future<Output = ()> + Send + use<>> {
        let point = self.last_point.filter(|_| self.finger_down)?;
        self.finger_down = false;
        let generation = self.connection.generation.clone();
        let udid = self.connection.udid.clone();
        let edge = self.edge;
        Some(async move {
            let released = if edge == IosDeviceScreenEdge::None {
                generation.touch(IosDeviceTouchPhase::Cancel, point).await
            } else {
                generation.digitizer(IosDeviceDigitizerPhase::End, point, edge).await
            };
            if let Err(error) = released {
                LOG.debug(
                    "physical device touch release after a cut gesture failed",
                    &[
                        ("device", LogValue::id(&udid)),
                        ("error.type", LogValue::error_type(&error)),
                        ("error", LogValue::error(&error)),
                    ],
                );
            }
        })
    }
}

impl Drop for IosDeviceTouchSender<'_> {
    fn drop(&mut self) {
        // Only an abandoned gesture gets here with the finger down.
        if let Some(release) = self.take_release() {
            tokio::spawn(release);
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum IosDeviceControl {
    Button(IosDeviceButtonUsage),
    Key(u16),
}

async fn dispatch(
    generation: &Arc<dyn IosDeviceGeneration>,
    control: IosDeviceControl,
    edge: IosDeviceInputEdge,
) -> Result<(), IosDeviceInputFailure> {
    match control {
        IosDeviceControl::Button(usage) => generation.button(usage, edge).await,
        IosDeviceControl::Key(usage) => generation.key(usage, edge).await,
    }
}

/// Buttons and keys: what was delivered and what is still held.
pub(super) struct IosDeviceEdgeSender<'a> {
    connection: &'a IosDeviceSessionConnection,
    context: Vec<TrailErrorDetail>,
    delivered: usize,
    held: Vec<IosDeviceControl>,
}

impl<'a> IosDeviceEdgeSender<'a> {
    pub fn new(connection: &'a IosDeviceSessionConnection, context: Vec<TrailErrorDetail>) -> Self {
        Self { connection, context, delivered: 0, held: Vec::new() }
    }

    pub async fn send(&mut self, control: IosDeviceControl, edge: IosDeviceInputEdge) -> TrailResult<()> {
        dispatch(&self.connection.generation, control, edge)
            .await
            .map_err(|failure| self.connection.input_failure(failure, self.delivered, &self.context))?;
        self.delivered += 1;
        if edge == IosDeviceInputEdge::Down {
            self.held.push(control);
        } else {
            self.held.retain(|held| *held != control);
        }
        Ok(())
    }

    pub async fn press(&mut self, control: IosDeviceControl, hold: Duration) -> Result<(), TrailError> {
        self.send(control, IosDeviceInputEdge::Down).await?;
        self.connection.sleep_input(hold).await;
        self.send(control, IosDeviceInputEdge::Up).await
    }

    /// A button pressed with no release of its own to follow: it stays down.
    pub fn leave_held(&mut self) {
        self.held.clear();
    }

    pub async fn release_held(&mut self) {
        let Some(release) = self.take_release() else { return };
        release.await;
    }

    fn take_release(&mut self) -> Option<impl Future<Output = ()> + Send + use<>> {
        if self.held.is_empty() {
            return None;
        }
        let held = std::mem::take(&mut self.held);
        let generation = self.connection.generation.clone();
        let udid = self.connection.udid.clone();
        Some(async move {
            for control in held.into_iter().rev() {
                if let Err(error) = dispatch(&generation, control, IosDeviceInputEdge::Cancel).await {
                    LOG.debug(
                        "physical device input release after a cut action failed",
                        &[
                            ("device", LogValue::id(&udid)),
                            ("error.type", LogValue::error_type(&error)),
                            ("error", LogValue::error(&error)),
                        ],
                    );
                }
            }
        })
    }
}

impl Drop for IosDeviceEdgeSender<'_> {
    fn drop(&mut self) {
        // Only an abandoned action gets here with a control held.
        if let Some(release) = self.take_release() {
            tokio::spawn(release);
        }
    }
}
