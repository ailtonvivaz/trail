use async_trait::async_trait;
use trail_base::{DeviceNamespace, EventStream};
use trail_session::SessionGenerationEvent;

/// A passive background companion bound to the Session generations of one device namespace.
///
/// While a device in `namespace` is started, the daemon runs `run_companion` with the Runtime's
/// passive `session_generations` stream. Companions must never open, keep, or extend a Session:
/// they act only through the `PassiveSessionAccess` handed out on `Ready` and end when `Ending`
/// arrives or their future is dropped.
#[async_trait]
pub trait SessionGenerationCompanion: Send + Sync {
    fn namespace(&self) -> DeviceNamespace;

    async fn run_companion(&self, generations: EventStream<SessionGenerationEvent>);
}
