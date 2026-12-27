//! A live finger belongs to its control connection. Keep that stream independent of reads
//! and end the contact by closing it if a phase loses its acknowledgment.
use serde_json::json;
use trail_base::TrailResult;
use trail_instance::{disconnected, unavailable, uncertain};
use trail_logging::LogValue;
use trail_runtime::{InteractivePointerEvent, InteractivePointerPhase as Phase, ScreenGeometry};

use super::{Bridge, Inner, LOG, lifecycle, negotiate, surface};

pub(super) struct Pointer {
    bridge: Bridge,
    contact: Option<Contact>,
}

struct Contact {
    id: String,
    gesture: String,
    geometry: ScreenGeometry,
    revision: u64,
}

impl Inner {
    pub(super) fn supports(&self, cmd: &str) -> bool {
        self.hello["commands"].as_array().is_some_and(|list| list.iter().any(|v| v == cmd))
    }

    pub(super) async fn pointer(&self, event: InteractivePointerEvent) -> TrailResult<()> {
        let _action = self.action.lock().await;
        let mut slot = self.pointer.lock().await;
        if self.ended.is_cancelled() {
            return Err(disconnected());
        }
        let phase = event.phase();
        let mut pointer = match slot.take() {
            Some(pointer) if phase != Phase::Began || pointer.contact.is_none() => pointer,
            _ if phase == Phase::Began => {
                Pointer { bridge: negotiate(&self.lease, &self.driver).await?.0, contact: None }
            }
            _ if phase == Phase::Cancelled => return Ok(()),
            _ => return Err(unavailable("instance_contact_ended")),
        };
        let target = &self.lease.target;
        if phase == Phase::Began {
            let response = pointer.bridge.control(&self.driver, target, "geometry", "", json!({})).await?;
            let (geometry, revision) = surface::geometry(&response.value, None)?;
            pointer.contact = Some(Contact {
                id: uuid::Uuid::new_v4().simple().to_string(),
                gesture: event.gesture_id.clone(),
                geometry,
                revision,
            });
        }
        let Some(contact) = pointer.contact.as_ref().filter(|c| c.gesture == event.gesture_id) else {
            *slot = Some(pointer);
            return if phase == Phase::Cancelled { Ok(()) } else { Err(unavailable("instance_contact_ended")) };
        };
        let verb = match phase {
            Phase::Began => "begin",
            Phase::Moved => "move",
            Phase::Ended => "end",
            Phase::Cancelled => "cancel",
        };
        let viewport = contact.geometry.viewport_in_screen_points;
        let point = event.contacts[0].point;
        let mut args = json!({"pointer_id":contact.id,"revision":contact.revision,"phase":verb,
            "x":(point.x*viewport.width).min(viewport.width.next_down()),
            "y":(point.y*viewport.height).min(viewport.height.next_down())});
        if phase == Phase::Began {
            args["tap_count"] = json!(1);
        }
        let ticket = self.lease.engine.reserve(&self.driver).await?;
        self.lease.journal.save_action(ticket.clone())?;
        let receipt = match pointer.bridge.control(&self.driver, target, "pointer", &ticket, args).await {
            Ok(reply) => reply.value,
            Err(error) => {
                LOG.debug("Resolving a missing pointer receipt", &[("error.code", LogValue::public(error.code))]);
                let receipt = lifecycle::resolve_ticket(&self.lease.engine, &self.driver, target, &ticket).await?;
                // A live contact cannot be continued on a replacement stream.
                if !event.is_final() || receipt["dispatched"] != true || !receipt["sequence"].is_u64() {
                    return Err(uncertain());
                }
                return Ok(());
            }
        };
        if receipt["dispatched"] != true || !receipt["sequence"].is_u64() {
            return Err(uncertain());
        }
        if event.is_final() {
            pointer.contact = None;
        }
        *slot = Some(pointer);
        Ok(())
    }
}
