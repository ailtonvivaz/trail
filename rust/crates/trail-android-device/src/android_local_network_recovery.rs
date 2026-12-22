//! The adapter's answer to a Local Network denial of the adb server.

use std::sync::{Arc, Mutex, PoisonError};

use async_trait::async_trait;
use tokio::sync::watch;
use trail_android::command::CommandRunner;
use trail_base::{EventStream, OwnedTask, TrailResult};
use trail_device::LocalNetworkIntent;
use trail_logging::{Area, Logger};

use crate::{AndroidADBServerStarter, AndroidADBServerSteward, AndroidLocalNetworkEvidence, AndroidWirelessPairing};

static LOG: Logger = Logger::new(Area::Android, "device.adb-server");

/// What the recovery reads and resets: the wireless pairing's Local Network evidence.
pub trait AndroidLocalNetworkEvidenceSource: Send + Sync {
    fn local_network_evidence(&self) -> AndroidLocalNetworkEvidence;
    fn changes(&self) -> EventStream<()>;
    fn reset_local_network_evidence(&self);
}

impl AndroidLocalNetworkEvidenceSource for AndroidWirelessPairing {
    fn local_network_evidence(&self) -> AndroidLocalNetworkEvidence {
        AndroidWirelessPairing::local_network_evidence(self)
    }

    fn changes(&self) -> EventStream<()> {
        AndroidWirelessPairing::changes(self)
    }

    fn reset_local_network_evidence(&self) {
        AndroidWirelessPairing::reset_local_network_evidence(self);
    }
}

/// What the recovery asks of the steward of the adb server.
#[async_trait]
pub trait AndroidADBServerRestarting: Send + Sync {
    async fn starter(&self) -> AndroidADBServerStarter;
    async fn restart(&self) -> TrailResult<()>;
    async fn restart_if_left_by_trail(&self) -> bool;
    async fn restart_for_local_network_intent(&self) -> bool;
}

#[async_trait]
impl<R: CommandRunner> AndroidADBServerRestarting for AndroidADBServerSteward<R> {
    async fn starter(&self) -> AndroidADBServerStarter {
        AndroidADBServerSteward::starter(self).await
    }

    async fn restart(&self) -> TrailResult<()> {
        AndroidADBServerSteward::restart(self, Self::MAX_RESTART_ATTEMPTS).await
    }

    async fn restart_if_left_by_trail(&self) -> bool {
        AndroidADBServerSteward::restart_if_left_by_trail(self).await
    }

    async fn restart_for_local_network_intent(&self) -> bool {
        AndroidADBServerSteward::restart_for_local_network_intent(self).await
    }
}

/// When the evidence turns `Denied` and the adb server was left by a Trail daemon that has quit, it
/// is restarted by itself; every other server waits for the person's consent
/// ([`Self::restart_now`]). One restart at a time: the loop handles one change before it reads the
/// next.
pub struct AndroidLocalNetworkRecovery {
    inner: Arc<Inner>,
    watch: Mutex<Option<OwnedTask<()>>>,
    intent_watch: Mutex<Option<IntentWatch>>,
}

struct Inner {
    steward: Arc<dyn AndroidADBServerRestarting>,
    evidence: Arc<dyn AndroidLocalNetworkEvidenceSource>,
    local_network: Arc<LocalNetworkIntent>,
}

/// The one restart the user's gesture may trigger; `over` closes when it is behind.
struct IntentWatch {
    over: watch::Receiver<()>,
    _task: OwnedTask<()>,
}

impl AndroidLocalNetworkRecovery {
    pub fn new(
        steward: Arc<dyn AndroidADBServerRestarting>,
        evidence: Arc<dyn AndroidLocalNetworkEvidenceSource>,
        local_network: Arc<LocalNetworkIntent>,
    ) -> Self {
        Self {
            inner: Arc::new(Inner { steward, evidence, local_network }),
            watch: Mutex::default(),
            intent_watch: Mutex::default(),
        }
    }

    /// Starts listening to evidence changes; a second call does nothing.
    pub fn start(&self) {
        self.start_intent_watch();
        let mut watch = self.watch.lock().unwrap_or_else(PoisonError::into_inner);
        watch.get_or_insert_with(|| {
            let inner = self.inner.clone();
            OwnedTask::spawn(async move {
                let mut changes = inner.evidence.changes();
                while changes.next().await.is_some() {
                    inner.evaluate().await;
                }
            })
        });
    }

    pub fn stop(&self) {
        *self.watch.lock().unwrap_or_else(PoisonError::into_inner) = None;
        *self.intent_watch.lock().unwrap_or_else(PoisonError::into_inner) = None;
    }

    /// Trail's adb servers start without mDNS until the user's Wi-Fi gesture: on it, restart the one
    /// Trail started so it browses (a server another program started keeps its own setting). Already
    /// granted at startup (a past gesture): the server Trail starts from now on has mDNS, nothing to
    /// restart.
    fn start_intent_watch(&self) {
        let mut watch = self.intent_watch.lock().unwrap_or_else(PoisonError::into_inner);
        if watch.is_some() || self.inner.local_network.is_granted() {
            return;
        }
        let inner = self.inner.clone();
        let (running, over) = watch::channel(());
        let task = OwnedTask::spawn(async move {
            let _running = running;
            inner.local_network.wait_until_granted().await;
            if inner.steward.restart_for_local_network_intent().await {
                inner.evidence.reset_local_network_evidence();
                LOG.notice("adb server restarted with mDNS after the user's Wi-Fi gesture", &[]);
            }
        });
        *watch = Some(IntentWatch { over, _task: task });
    }

    /// Returns once the restart the user's Wi-Fi gesture triggered (if any) is over: the gesture's
    /// own `adb pair`/`connect` must not race the server kill, and QR pairing needs the new server's
    /// mDNS.
    pub async fn settled(&self) {
        self.start_intent_watch();
        let over =
            self.intent_watch.lock().unwrap_or_else(PoisonError::into_inner).as_ref().map(|watch| watch.over.clone());
        if let Some(mut over) = over {
            // Nothing is ever sent: it answers when the task ends or is stopped.
            while over.changed().await.is_ok() {}
        }
    }

    /// One look at the evidence: restarts only a server a quit Trail left.
    pub async fn evaluate(&self) {
        self.inner.evaluate().await;
    }

    /// Whether a restart from Trail would help: a denial, and a server this Trail did not start.
    pub async fn is_restart_offered(&self) -> bool {
        self.inner.is_denied() && self.inner.steward.starter().await != AndroidADBServerStarter::ThisTrail
    }

    /// The restart the person agreed to: the old server's denial says nothing about the new one.
    pub async fn restart_now(&self) -> TrailResult<()> {
        self.inner.steward.restart().await?;
        self.inner.evidence.reset_local_network_evidence();
        Ok(())
    }
}

impl Inner {
    fn is_denied(&self) -> bool {
        matches!(self.evidence.local_network_evidence(), AndroidLocalNetworkEvidence::Denied(_))
    }

    async fn evaluate(&self) {
        if self.is_denied() && self.steward.restart_if_left_by_trail().await {
            self.evidence.reset_local_network_evidence();
            LOG.notice("adb server left by a quit Trail restarted after a Local Network denial", &[]);
        }
    }
}
