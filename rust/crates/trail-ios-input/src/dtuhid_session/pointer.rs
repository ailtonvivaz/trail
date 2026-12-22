//! The live pointer gesture and the multi-finger reports of a `dtuhidd` Session.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::Mutex;
use tokio::time::Instant;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::{
    InteractivePointerEvent, InteractivePointerPhase, MultiTouchPhase, MultiTouchPlan, MultiTouchSink, NormalizedPoint,
    ScreenDisplay, ScreenGeometry,
};

use super::{ActivePointer, DtuhidSession, MINIMUM_CONTACT_DURATION, TouchPhase};
use crate::dtuhid_wire::Edge;
use crate::input_plan::IosSimulatorInputPlan;
use crate::touch_tracker::{Contact, IosSimulatorInteractiveTouchTracker, Stage, Step};
use crate::touchscreens::{ReportContact, contacts_report, touchscreen_service_id};

fn invalid(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message)
}

fn stale_phase() -> TrailError {
    invalid("The interactive pointer phase is stale or out of order.")
}

struct PlanSink<'a> {
    session: Mutex<&'a mut DtuhidSession>,
    display: Option<ScreenDisplay>,
    target: u64,
    delivered: AtomicBool,
}

#[async_trait]
impl MultiTouchSink for PlanSink<'_> {
    async fn send(&self, points: &[NormalizedPoint], phase: MultiTouchPhase) -> TrailResult<()> {
        let contacts: Vec<Contact> = points
            .iter()
            .enumerate()
            .map(|(id, &point)| Contact { id: id as u8, point, touching: phase != MultiTouchPhase::Up })
            .collect();
        self.session.lock().await.send_contacts(&contacts, self.display, self.target).await?;
        self.delivered.store(true, Ordering::Relaxed);
        Ok(())
    }
}

impl DtuhidSession {
    pub(crate) async fn interactive_pointer(
        &mut self,
        event: &InteractivePointerEvent,
        panel: Option<ScreenDisplay>,
        voice_over_reads_touch: bool,
    ) -> TrailResult<()> {
        let Some(mut active) = self.active_pointer.take() else {
            return self.begin_pointer(event, panel, voice_over_reads_touch).await;
        };
        if active.gesture_id != event.gesture_id {
            self.active_pointer = Some(active);
            return Err(TrailError::new(
                TrailErrorCode::ClaimConflict,
                "An interactive pointer gesture is already active.",
            ));
        }
        if active.sequence.checked_add(1) != Some(event.sequence) {
            self.active_pointer = Some(active);
            return Err(stale_phase());
        }
        let before = active.tracker.clone();
        let played = self.play(&mut active, event).await;
        match played {
            Ok(()) => {
                active.sequence = event.sequence;
                self.active_pointer = (!event.is_final()).then_some(active);
                Ok(())
            }
            Err(error) => {
                // A failed final frame still ends the gesture: keeping it would refuse every next
                // touch. A failed frame in between leaves the fingers as they were before it.
                active.tracker = before;
                self.active_pointer = (!event.is_final()).then_some(active);
                Err(IosSimulatorInputPlan::unknown_outcome(error))
            }
        }
    }

    async fn begin_pointer(
        &mut self,
        event: &InteractivePointerEvent,
        panel: Option<ScreenDisplay>,
        voice_over_reads_touch: bool,
    ) -> TrailResult<()> {
        if event.phase() != InteractivePointerPhase::Began {
            return Err(stale_phase());
        }
        if event.sequence != 1 {
            return Err(invalid("An interactive pointer must begin at sequence one."));
        }
        self.ready_dtu().await?;
        let target = self.touch_target(panel).await?;
        let starts_on_edge = Arc::new(move |point| {
            let point = IosSimulatorInputPlan::digitizer_point(point, panel.as_ref());
            !Edge::starting_at(point.x, point.y).is_empty()
        });
        let mut started = ActivePointer {
            gesture_id: event.gesture_id.clone(),
            target,
            display: panel,
            sequence: event.sequence,
            tracker: IosSimulatorInteractiveTouchTracker::new(voice_over_reads_touch, starts_on_edge),
        };
        if let Err(error) = self.play(&mut started, event).await {
            // The first frame may have reached the guest before it failed, and the daemon keeps no
            // gesture after a failed start (no frame of it follows): lift what may be down now, or
            // every next gesture is refused as a conflict.
            self.release_failed_start(&started).await;
            return Err(IosSimulatorInputPlan::unknown_outcome(error));
        }
        self.active_pointer = (!event.is_final()).then_some(started);
        Ok(())
    }

    /// Writes the lifts of every finger still down.
    async fn lift(&mut self, pointer: &ActivePointer) -> TrailResult<()> {
        for step in pointer.tracker.release() {
            self.write(&step, pointer.display, pointer.target).await?;
        }
        Ok(())
    }

    /// Best-effort lift of the fingers a gesture's failed first frame may have put down.
    async fn release_failed_start(&mut self, started: &ActivePointer) {
        if let Err(error) = self.lift(started).await {
            LOG.debug(
                "Best-effort release after a failed pointer start failed",
                &[("udid", LogValue::id(&self.udid)), ("cause", LogValue::error(&error))],
            );
        }
        self.release_contacts();
    }

    /// Writes one frame's steps (`IosSimulatorInteractiveTouchTracker::advance`) to the guest.
    async fn play(&mut self, active: &mut ActivePointer, event: &InteractivePointerEvent) -> TrailResult<()> {
        let steps = active.tracker.advance(event);
        for (index, step) in steps.iter().enumerate() {
            let hands_over = index + 1 < steps.len();
            if hands_over
                && matches!(step, Step::Single(_, Stage::Up))
                && let Some(landed) = self.digitizer_landed_at
            {
                // The digitizer finger lifts and lands again on 0x09 at the same point: sent back to
                // back (or after a landing just as short), the guest kept the digitizer touch down
                // for good. The lift waits out a contact's minimum, and the 0x09 landing waits as
                // long again.
                tokio::time::sleep_until(landed + MINIMUM_CONTACT_DURATION).await;
                self.write(step, active.display, active.target).await?;
                tokio::time::sleep(MINIMUM_CONTACT_DURATION).await;
                continue;
            }
            self.write(step, active.display, active.target).await?;
        }
        Ok(())
    }

    async fn write(&mut self, step: &Step, display: Option<ScreenDisplay>, target: u64) -> TrailResult<()> {
        match step {
            Step::Single(point, stage) => {
                let phase = match stage {
                    Stage::Down => TouchPhase::Down,
                    Stage::Move => TouchPhase::Move,
                    Stage::Up => TouchPhase::Up,
                };
                let point = IosSimulatorInputPlan::digitizer_point(*point, display.as_ref());
                self.touch(point, phase, *stage == Stage::Down, target).await?;
                match stage {
                    Stage::Down => self.digitizer_landed_at = Some(Instant::now()),
                    Stage::Up => self.digitizer_landed_at = None,
                    Stage::Move => {}
                }
                Ok(())
            }
            Step::Contacts(contacts) => self.send_contacts(contacts, display, target).await,
        }
    }

    pub(crate) async fn close(&mut self) {
        if let Some(active) = self.active_pointer.take()
            && let Err(error) = self.lift(&active).await
        {
            LOG.debug(
                "Best-effort active pointer release failed",
                &[("udid", LogValue::id(&self.udid)), ("cause", LogValue::error(&error))],
            );
        }
        self.release_contacts();
        if let Some(dtu) = self.dtu.take() {
            // `dtuhidd` resets its services the instant the peer leaves; let the last events land.
            dtu.send_barrier().await;
            tokio::time::sleep(Duration::from_millis(80)).await;
            dtu.close();
        }
        if let Some(touchscreens) = self.touchscreens.take() {
            touchscreens.close();
        }
        if let Some(universal_hid) = self.universal_hid.take() {
            universal_hid.cancel();
        }
    }

    /// Plays a multi-finger plan as 0x09 contact reports on the target panel's touchscreen (MT0).
    /// Points map through the same upright-to-digitizer conversion as a single touch, so a turned or
    /// folded panel behaves alike.
    pub(crate) async fn play_multi_touch(
        &mut self,
        plan: &MultiTouchPlan,
        geometry: ScreenGeometry,
        target: u64,
    ) -> TrailResult<()> {
        self.ready_dtu().await?;
        let sink = PlanSink {
            session: Mutex::new(&mut *self),
            display: geometry.display,
            target,
            delivered: AtomicBool::new(false),
        };
        let played = plan
            .play(
                |milliseconds| async move {
                    tokio::time::sleep(Duration::from_millis(milliseconds)).await;
                    Ok(())
                },
                &sink,
                |error| LOG.debug("Lifting a cut multi-finger gesture failed", &[("cause", LogValue::error(&error))]),
            )
            .await;
        let delivered = sink.delivered.load(Ordering::Relaxed);
        drop(sink);
        played.map_err(|error| {
            // A plan cut short may not have sent its lift: its fingers' identifiers rest as if they
            // had just lifted.
            self.release_contacts();
            if delivered { IosSimulatorInputPlan::unknown_outcome(error) } else { error }
        })
    }

    /// One 0x09 contact report of every finger of a frame on the target panel's touchscreen, shared
    /// by the finite plan and the live pointer so both reach the device the same way. Each finger
    /// carries its own touch state and a contact identifier of its own (`contact_identifiers`, from
    /// the frame's finger id).
    async fn send_contacts(
        &mut self,
        contacts: &[Contact],
        display: Option<ScreenDisplay>,
        target: u64,
    ) -> TrailResult<()> {
        let channel = self.ready_universal_hid().await?;
        let last_landing = contacts
            .iter()
            .filter(|contact| !contact.touching)
            .filter_map(|contact| self.contact_landed_at.get(&contact.id))
            .max();
        if let Some(&last_landing) = last_landing
            && last_landing.elapsed() < MINIMUM_CONTACT_DURATION
        {
            tokio::time::sleep_until(last_landing + MINIMUM_CONTACT_DURATION).await;
        }
        // After the wait, so a lifted identifier rests from the moment its lift is sent.
        let now = Instant::now();
        let clock = self.contact_clock();
        let report: Vec<ReportContact> = contacts
            .iter()
            .map(|contact| {
                let point = IosSimulatorInputPlan::digitizer_point(contact.point, display.as_ref());
                ReportContact {
                    id: self.contact_identifiers.identifier(contact.id, contact.touching, clock),
                    x: point.x,
                    y: point.y,
                    touching: contact.touching,
                }
            })
            .collect();
        let mut changed = false;
        for contact in contacts {
            if contact.touching {
                self.contact_landed_at.entry(contact.id).or_insert_with(|| {
                    changed = true;
                    now
                });
            } else {
                self.contact_landed_at.remove(&contact.id);
                changed = true;
            }
        }
        // Diagnostic on each landing and lift (never on a move): each contact's identifier and state
        // (a finger left down sticks in the guest).
        if changed {
            let ids = |touching: bool| {
                report.iter().filter(|c| c.touching == touching).map(|c| c.id.to_string()).collect::<Vec<_>>()
            };
            let (down, up) = (ids(true), ids(false));
            LOG.debug(
                "0x09 contacts report",
                &[
                    ("down", LogValue::public(down.len())),
                    ("up", LogValue::public(up.len())),
                    ("downIds", LogValue::private(down.join(","))),
                    ("upIds", LogValue::private(up.join(","))),
                ],
            );
        }
        channel.send(&contacts_report(&report, touchscreen_service_id(target)))?;
        channel.send_barrier().await;
        Ok(())
    }
}
