//! The heartbeat of one phone: opening it, what it reports, retrying and giving it up.

use std::sync::Arc;
use std::time::Duration;

use trail_base::{Buffering, EventSender, OwnedTask, event_stream, run_to_completion};
use trail_logging::LogValue;

use super::{Inner, LOG, State};
use crate::bonjour_browsing::IosBonjourAdvertisement;
use crate::direct_network_transport::{IosPresenceEvent, IosPresenceHandle};
use crate::locked;
use crate::network_heartbeat_lease::IosNetworkHeartbeatHold;
use crate::usbmuxd_client::IosPairRecord;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Phase {
    Connecting,
    Alive,
    Waiting,
    /// Advertised on Bonjour, but another Trail on this Mac holds the device: no heartbeat opened.
    Deferred,
}

/// Short connections in a row after which a new advertisement no longer jumps the wait: one may be
/// a phone that fell asleep and woke up, more is a phone that comes and goes.
pub(super) const SHORT_CONNECTIONS_BEFORE_WAITING: u32 = 2;

/// Why a phone's heartbeat ended or never started, as the log says it. The first five are the
/// library's; the next three are this side's, before the library had a heartbeat.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum LossReason {
    Timeout,
    Sleepy,
    Connection,
    Refused,
    Unreachable,
    Unresolved,
    Endpoint,
    Open,
    /// A reason this build does not know.
    Other,
}

impl LossReason {
    const NAMED: [Self; 8] = [
        Self::Timeout,
        Self::Sleepy,
        Self::Connection,
        Self::Refused,
        Self::Unreachable,
        Self::Unresolved,
        Self::Endpoint,
        Self::Open,
    ];

    pub(crate) fn from_library(reason: &str) -> Self {
        Self::NAMED.into_iter().find(|known| known.as_str() == reason).unwrap_or(Self::Other)
    }

    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Timeout => "timeout",
            Self::Sleepy => "sleepy",
            Self::Connection => "connection",
            Self::Refused => "refused",
            Self::Unreachable => "unreachable",
            Self::Unresolved => "unresolved",
            Self::Endpoint => "endpoint",
            Self::Open => "open",
            Self::Other => "other",
        }
    }
}

/// What a new try of a phone inherits from the ones before it.
#[derive(Debug, Clone, Copy, Default)]
pub(super) struct ConnectionHistory {
    /// Failed tries and short connections since the last stable one.
    failures: u32,
    /// Connections in a row that came up and died before they were stable.
    short_connections: u32,
}

pub(super) struct Device {
    pub token: u64,
    pub phase: Phase,
    pub advertisement: String,
    /// Failed tries and short connections since the last stable one.
    pub failures: u32,
    /// Connections in a row that came up and died before they were stable.
    pub short_connections: u32,
    /// When the phone answered the heartbeat, on the discovery's clock; `None` before it did.
    alive_since: Option<u64>,
    lease: Option<Arc<dyn IosNetworkHeartbeatHold>>,
    handle: Option<Arc<dyn IosPresenceHandle>>,
    events: Option<EventSender<IosPresenceEvent>>,
    consumer: Option<OwnedTask<()>>,
    pub retry: Option<OwnedTask<()>>,
}

impl Device {
    fn new(token: u64, phase: Phase, advertisement: &str, history: ConnectionHistory) -> Self {
        Self {
            token,
            phase,
            advertisement: advertisement.to_owned(),
            failures: history.failures,
            short_connections: history.short_connections,
            alive_since: None,
            lease: None,
            handle: None,
            events: None,
            consumer: None,
            retry: None,
        }
    }

    pub fn history(&self) -> ConnectionHistory {
        ConnectionHistory { failures: self.failures, short_connections: self.short_connections }
    }

    /// Ends the heartbeat and releases its lease once the socket closed. The close blocks until the
    /// library's thread ended: on a blocking thread.
    pub fn tear_down(&mut self) {
        self.retry = None;
        if let Some(events) = self.events.take() {
            events.finish();
        }
        self.consumer = None;
        let lease = self.lease.take();
        let release = move || {
            if let Some(lease) = lease {
                lease.release();
            }
        };
        match self.handle.take() {
            Some(handle) => {
                tokio::task::spawn_blocking(move || {
                    handle.close();
                    release();
                });
            }
            None => release(),
        }
    }
}

/// A connection started under the lock, to be finished outside it.
pub(super) struct ConnectJob {
    udid: String,
    token: u64,
    record: IosPairRecord,
    advertisement: IosBonjourAdvertisement,
}

impl Inner {
    /// Takes the lease and marks `udid` as connecting. `None` when there is nothing to finish.
    pub(super) fn begin_connect(
        self: &Arc<Self>,
        state: &mut State,
        udid: &str,
        advertisement: &str,
        history: ConnectionHistory,
    ) -> Option<ConnectJob> {
        if !state.running {
            return None;
        }
        state.next_token += 1;
        let token = state.next_token;
        let Some(lease) = self.dependencies.heartbeat_lease.acquire(udid) else {
            let was_deferred = state.devices.get(udid).is_some_and(|device| device.phase == Phase::Deferred);
            state.devices.insert(
                udid.to_owned(),
                Device::new(token, Phase::Deferred, advertisement, ConnectionHistory::default()),
            );
            self.set_deferred(state, udid, true);
            if !was_deferred {
                LOG.debug("heartbeat deferred: another Trail holds the device", &[("device", LogValue::id(udid))]);
            }
            return None;
        };
        // Keep a deferred phone in the catalog while the new heartbeat connects. Only the
        // first answer makes the direct route usable by the Session that asked for it.
        let mut device = Device::new(token, Phase::Connecting, advertisement, history);
        device.lease = Some(lease);
        state.devices.insert(udid.to_owned(), device);
        let (Some(record), Some(advertisement)) = (state.records.get(udid), state.advertisements.get(advertisement))
        else {
            self.fail(state, udid, token, LossReason::Unresolved, "pair record or advertisement gone");
            return None;
        };
        Some(ConnectJob { udid: udid.to_owned(), token, record: record.clone(), advertisement: advertisement.clone() })
    }

    pub(super) async fn finish_connect(self: &Arc<Self>, job: Option<ConnectJob>) {
        let Some(ConnectJob { udid, token, record, advertisement }) = job else { return };
        let address = self.dependencies.resolver.resolve_ipv4(&advertisement).await;
        let mut state = self.state();
        if !state.running || state.devices.get(&udid).is_none_or(|device| device.token != token) {
            return;
        }
        let Some(address) = address else {
            self.fail(&mut state, &udid, token, LossReason::Unresolved, "service did not resolve to an IPv4 address");
            return;
        };
        let transport = &self.dependencies.transport;
        if let Err(error) = transport.set_endpoint(&udid, &address, &record.data) {
            self.fail(&mut state, &udid, token, LossReason::Endpoint, &error.message);
            return;
        }
        let (sender, mut events) = event_stream(Buffering::Unbounded);
        let producer = sender.clone();
        let handle = match transport.open_presence(
            &udid,
            Arc::new(move |event| {
                producer.send(event);
            }),
        ) {
            Ok(handle) => handle,
            Err(error) => {
                sender.finish();
                self.fail(&mut state, &udid, token, LossReason::Open, &error.message);
                return;
            }
        };
        let weak = Arc::downgrade(self);
        let (phone, ip) = (udid.clone(), address.clone());
        let consumer = OwnedTask::spawn(async move {
            while let Some(event) = events.next().await {
                let Some(inner) = weak.upgrade() else { break };
                inner.presence(event, &phone, token, &ip);
            }
        });
        if let Some(device) = state.devices.get_mut(&udid) {
            device.handle = Some(handle);
            device.events = Some(sender);
            device.consumer = Some(consumer);
        }
        LOG.debug("heartbeat opened", &[("device", LogValue::id(&udid)), ("address", LogValue::private(&address))]);
    }

    fn presence(self: &Arc<Self>, event: IosPresenceEvent, udid: &str, token: u64, address: &str) {
        let mut state = self.state();
        if !state.running {
            return;
        }
        let Some(device) = state.devices.get_mut(udid).filter(|device| device.token == token) else { return };
        match event {
            IosPresenceEvent::Alive { interval_seconds } => {
                device.phase = Phase::Alive;
                device.alive_since.get_or_insert_with(|| self.dependencies.clock.now());
                locked(&self.losses).remove(udid);
                LOG.info(
                    "iPhone on the network",
                    &[("device", LogValue::id(udid)), ("interval", LogValue::public(interval_seconds))],
                );
                if let Some(on_change) = &state.on_change {
                    on_change(udid, Some(address.to_owned()));
                }
                self.set_deferred(&state, udid, false);
            }
            IosPresenceEvent::Lost { reason, message } => {
                let why = LossReason::from_library(&reason);
                let lived = device
                    .alive_since
                    .take()
                    .map(|since| Duration::from_nanos(self.dependencies.clock.now().saturating_sub(since)));
                LOG.info(
                    "iPhone left the network",
                    &[
                        ("device", LogValue::id(udid)),
                        ("reason", LogValue::public(why.as_str())),
                        ("lived", LogValue::public(lived)),
                        ("message", LogValue::private(&message)),
                    ],
                );
                match lived {
                    Some(lived) if lived >= self.dependencies.stable_connection => {
                        device.failures = 0;
                        device.short_connections = 0;
                    }
                    Some(_) => device.short_connections += 1,
                    None => {}
                }
                let was_alive = device.phase == Phase::Alive;
                device.tear_down();
                device.phase = Phase::Waiting;
                self.dependencies.transport.clear_endpoint(udid);
                locked(&self.losses).insert(udid.to_owned(), reason);
                self.set_deferred(&state, udid, false);
                if was_alive && let Some(on_change) = &state.on_change {
                    on_change(udid, None);
                }
                // Measured: Local Network turned off ends a live heartbeat as `timeout`, and a new
                // socket as `unreachable`. A phone going to sleep says so; anything else may be the
                // permission: look once.
                if why != LossReason::Sleepy {
                    self.start_path_watch(&mut state);
                }
                self.schedule_retry(&mut state, udid);
            }
        }
    }

    fn fail(self: &Arc<Self>, state: &mut State, udid: &str, token: u64, reason: LossReason, detail: &str) {
        let Some(device) = state.devices.get_mut(udid).filter(|device| device.token == token) else { return };
        LOG.debug(
            "direct connection not started",
            &[
                ("device", LogValue::id(udid)),
                ("reason", LogValue::public(reason.as_str())),
                ("detail", LogValue::private(detail)),
            ],
        );
        device.tear_down();
        device.phase = Phase::Waiting;
        self.dependencies.transport.clear_endpoint(udid);
        locked(&self.losses).insert(udid.to_owned(), reason.as_str().to_owned());
        self.set_deferred(state, udid, false);
        // A denied Local Network fails the Bonjour resolve too (`unresolved`).
        self.start_path_watch(state);
        self.schedule_retry(state, udid);
    }

    fn schedule_retry(self: &Arc<Self>, state: &mut State, udid: &str) {
        // Denied: retrying cannot help; `reconnect_waiting` runs when the permission is granted.
        if state.path_denied {
            return;
        }
        let Some(device) = state.devices.get_mut(udid) else { return };
        device.failures += 1;
        let token = device.token;
        let delay = (self.dependencies.retry_delay)(device.failures);
        let weak = Arc::downgrade(self);
        let udid = udid.to_owned();
        let clock = self.dependencies.clock.clone();
        device.retry = Some(OwnedTask::spawn(async move {
            clock.sleep_for(delay).await;
            let Some(inner) = weak.upgrade() else { return };
            // Once the wait is over, dropping the timer must not cut the connection halfway.
            run_to_completion(async move { inner.retry(&udid, token).await }).await;
        }));
    }

    async fn retry(self: Arc<Self>, udid: &str, token: u64) {
        let job = {
            let mut state = self.state();
            let Some(device) = state
                .devices
                .get(udid)
                .filter(|device| state.running && device.token == token && device.phase == Phase::Waiting)
            else {
                return;
            };
            let history = device.history();
            let Some(name) = state.service_of(udid, &device.advertisement) else {
                state.devices.remove(udid);
                return;
            };
            self.begin_connect(&mut state, udid, &name, history)
        };
        self.finish_connect(job).await;
    }

    pub(super) fn begin_reconnect(self: &Arc<Self>, udid: &str, phase: Phase) -> Option<ConnectJob> {
        let mut state = self.state();
        if !state.running {
            return None;
        }
        let device = state.devices.get_mut(udid).filter(|device| device.phase == phase)?;
        device.retry = None;
        let preferred = device.advertisement.clone();
        let Some(name) = state.service_of(udid, &preferred) else {
            state.devices.remove(udid);
            if phase == Phase::Deferred {
                self.set_deferred(&state, udid, false);
            }
            return None;
        };
        self.begin_connect(&mut state, udid, &name, ConnectionHistory::default())
    }

    /// Re-tries, in UDID order and with the failures reset, every phone in `phase` that is still
    /// advertised.
    async fn reconnect(self: &Arc<Self>, phase: Phase) {
        let pending: Vec<String> = self
            .state()
            .devices
            .iter()
            .filter(|(_, device)| device.phase == phase)
            .map(|(udid, _)| udid.clone())
            .collect();
        for udid in pending {
            let job = self.begin_reconnect(&udid, phase);
            self.finish_connect(job).await;
        }
    }

    /// Reconnects at once every waiting phone that is still advertised (the cause is gone).
    pub(super) async fn reconnect_waiting(self: &Arc<Self>) {
        self.reconnect(Phase::Waiting).await;
    }

    /// Re-tries every advertised device that was deferred when another Trail held it.
    pub(super) async fn reevaluate_deferred(self: &Arc<Self>) {
        self.reconnect(Phase::Deferred).await;
    }

    /// Revalidate after taking the connection lock: an automatic request can end before delivery.
    pub(super) fn surrender(&self, udid: &str, requested: &dyn Fn() -> bool) {
        let mut state = self.state();
        if !state.running {
            return;
        }
        let Some(device) = state.devices.get_mut(udid) else { return };
        if !matches!(device.phase, Phase::Connecting | Phase::Alive) || !requested() {
            return;
        }
        let was_alive = device.phase == Phase::Alive;
        let preferred = device.advertisement.clone();
        LOG.info("surrendering Wi-Fi heartbeat to another Trail", &[("device", LogValue::id(udid))]);
        device.tear_down();
        self.dependencies.transport.clear_endpoint(udid);
        match state.service_of(udid, &preferred) {
            Some(name) => {
                state.next_token += 1;
                let device = Device::new(state.next_token, Phase::Deferred, &name, ConnectionHistory::default());
                state.devices.insert(udid.to_owned(), device);
                self.set_deferred(&state, udid, true);
            }
            None => {
                state.devices.remove(udid);
                self.set_deferred(&state, udid, false);
            }
        }
        if was_alive && let Some(on_change) = &state.on_change {
            on_change(udid, None);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::LossReason;

    #[test]
    fn every_reason_of_the_library_has_a_name_and_an_unknown_one_is_not_passed_on() {
        for reason in ["timeout", "sleepy", "connection", "refused", "unreachable"] {
            assert_eq!(LossReason::from_library(reason).as_str(), reason);
        }
        assert_eq!(LossReason::from_library("Ada's iPhone"), LossReason::Other);
    }
}
