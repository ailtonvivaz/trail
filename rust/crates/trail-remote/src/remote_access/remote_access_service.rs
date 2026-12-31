//! Remote access to this daemon: off by default; when on, a TLS listener on the local
//! network that paired iPhones and iPads reach with their client certificate. The loopback listener
//! and its policy never change.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::SystemTime;

use async_trait::async_trait;
use futures_util::future::BoxFuture;
use serde::{Deserialize, Serialize};
use thiserror::Error;
use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_host::{DaemonInfrastructureError, DaemonSecureFile};
use trail_logging::{Area, LogValue, Logger};

use crate::random::random_hex;
use crate::remote_access::daemon_remote_identity::{DaemonRemoteIdentity, DaemonRemoteIdentityError};
use crate::remote_access::local_network_device_name::LocalNetworkDeviceName;
use crate::remote_access::remote_client_store::{RemoteClientRecord, RemoteClientStore};
use crate::remote_access::remote_pairing_coordinator::{
    RemoteNearbyPairingState, RemotePairingCoordinator, RemotePairingKind, RemotePairingRequest,
    RemotePairingSecretKind, RemotePairingSession,
};
use crate::support::dates::{WallClock, system_wall_clock};
use crate::support::swift_json;
use crate::trail_remote_pairing::trail_pairing_link_format::{PairingLinkItem, TrailPairingLinkFormat};
use crate::trail_remote_pairing::trail_remote_pairing_sas::TrailRemotePairingSAS;

static LOG: Logger = Logger::new(Area::Daemon, "remote-access");

/// The start error's `reason` when another process (a second Trail on this Mac) holds the port.
pub const REMOTE_LISTENER_PORT_IN_USE_REASON: &str = "port_in_use";

/// Starts and stops the remote listener with the daemon identity.
#[async_trait]
pub trait RemoteListenerControlling: Send + Sync {
    async fn start(&self, identity: DaemonRemoteIdentity, port: i64) -> TrailResult<()>;
    async fn stop(&self);
    async fn is_listening(&self) -> bool;
    /// The local-network addresses it is listening on now; empty while it waits for a network.
    async fn bound_addresses(&self) -> Vec<String>;
    /// Closes the open connections of a client that was just revoked.
    async fn disconnect(&self, client_id: &str);
    /// Whether nearby pairing is accepted now; the listener announces it (Bonjour `np`).
    async fn set_nearby_pairing_available(&self, available: bool);
    /// Whether macOS refuses the listener's Bonjour announcement for lack of Local Network
    /// permission: Trail Mobile cannot find this Mac until the person allows it again.
    async fn local_network_denied(&self) -> bool;
}

/// The remote access state as the local API, the Desktop, the CLI and the MCP see it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteAccessSnapshot {
    pub enabled: bool,
    pub listening: bool,
    /// macOS denies Trail the Local Network while remote access is on (see
    /// `RemoteListenerControlling`).
    pub local_network_denied: bool,
    pub port: i64,
    pub addresses: Vec<String>,
    pub daemon_id: String,
    pub fingerprint: String,
    pub pairing_session: Option<RemotePairingSession>,
    pub pairing_url: Option<String>,
    pub pending_requests: Vec<RemotePairingRequest>,
    /// Devices that paired by QR in the last ten minutes and are still paired.
    pub recent_direct_pairings: Vec<RemotePairingRequest>,
    pub nearby_pairing: RemoteNearbyPairingState,
    pub clients: Vec<RemoteClientRecord>,
}

/// Whether remote access is on, and on which port: `settings.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteAccessSettings {
    pub enabled: bool,
    pub port: i64,
}

/// A window opened for pairing and the link that carries its secret.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemotePairingWindow {
    pub session: RemotePairingSession,
    pub url: String,
}

/// A nearby request filed, with who the device is pairing with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteNearbyPairingSubmission {
    pub request: RemotePairingRequest,
    pub daemon_id: String,
    pub mac_name: String,
}

/// A paired device's renewed certificate.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RenewedRemoteClientCertificate {
    pub der: Vec<u8>,
    pub expires_at: SystemTime,
}

/// Asks the local network for the name a pairing device announces, from its address and the name
/// it sent.
pub type RemoteDeviceNameResolver =
    Arc<dyn Fn(Option<String>, String) -> BoxFuture<'static, Option<String>> + Send + Sync>;

/// What the service is made of.
pub struct RemoteAccessServiceOptions {
    /// `<data>/runtime/remote-access`.
    pub directory: PathBuf,
    pub mac_name: String,
    pub port: i64,
    pub listener: Option<Arc<dyn RemoteListenerControlling>>,
    pub name_resolver: RemoteDeviceNameResolver,
    pub pairing: Arc<RemotePairingCoordinator>,
    pub wall_clock: WallClock,
}

impl RemoteAccessServiceOptions {
    /// The defaults: the computer's name, the default port, the system's clocks and the local network
    /// asked for device names.
    pub fn new(directory: impl Into<PathBuf>, listener: Option<Arc<dyn RemoteListenerControlling>>) -> Self {
        Self {
            directory: directory.into(),
            mac_name: trail_host::computer_name().unwrap_or_else(|| "Trail Desktop".to_owned()),
            port: RemoteAccessService::DEFAULT_PORT,
            listener,
            name_resolver: Arc::new(|origin, sent_name| {
                Box::pin(async move {
                    LocalNetworkDeviceName::resolve(
                        origin.as_deref(),
                        &sent_name,
                        LocalNetworkDeviceName::DEFAULT_TIMEOUT,
                    )
                    .await
                })
            }),
            pairing: RemotePairingCoordinator::new(),
            wall_clock: system_wall_clock(),
        }
    }
}

/// What made an operation of the service fail: a Trail error, or one of its own storage.
#[derive(Debug, Error)]
enum RemoteAccessFailure {
    #[error(transparent)]
    Trail(#[from] TrailError),
    #[error(transparent)]
    Identity(#[from] DaemonRemoteIdentityError),
    #[error(transparent)]
    Storage(#[from] DaemonInfrastructureError),
    #[error("the remote access settings are not readable JSON")]
    SettingsDecoding,
    #[error("the remote access settings could not be written as JSON")]
    SettingsEncoding,
}

impl RemoteAccessFailure {
    /// The error a client sees: a Trail error as it is; anything else says nothing of itself.
    fn into_trail_error(self) -> TrailError {
        match self {
            Self::Trail(error) => error,
            _ => TrailError::new(TrailErrorCode::Internal, "The daemon could not complete the operation.")
                .cause(TrailErrorCode::Internal),
        }
    }
}

type FailureResult<T> = Result<T, RemoteAccessFailure>;

#[derive(Default)]
struct ServiceCache {
    identity: Option<DaemonRemoteIdentity>,
    settings: Option<RemoteAccessSettings>,
}

/// Remote access of this daemon: its settings, identity, pairing and paired clients.
pub struct RemoteAccessService {
    directory: PathBuf,
    mac_name: String,
    listener: Option<Arc<dyn RemoteListenerControlling>>,
    initial_port: i64,
    clients: RemoteClientStore,
    pairing: Arc<RemotePairingCoordinator>,
    cache: Mutex<ServiceCache>,
    name_resolver: RemoteDeviceNameResolver,
    wall_clock: WallClock,
}

impl RemoteAccessService {
    pub const DEFAULT_PORT: i64 = 7411;
    /// Ports tried from the configured one when another process (a second Trail on this Mac)
    /// holds it: the next ones up. Network sharing starts at the port after the default one, so
    /// with both taken each moves past the other.
    pub const PORT_ATTEMPTS: usize = 20;

    pub fn new(options: RemoteAccessServiceOptions) -> Self {
        let clients = RemoteClientStore::new(options.directory.join("clients"));
        Self {
            directory: options.directory,
            mac_name: options.mac_name,
            listener: options.listener,
            initial_port: options.port,
            clients,
            pairing: options.pairing,
            cache: Mutex::new(ServiceCache::default()),
            name_resolver: options.name_resolver,
            wall_clock: options.wall_clock,
        }
    }

    pub fn clients(&self) -> &RemoteClientStore {
        &self.clients
    }

    pub fn pairing(&self) -> &Arc<RemotePairingCoordinator> {
        &self.pairing
    }

    /// A wake-up only. Each subscriber reads the state its own listener may expose.
    pub fn changes(&self) -> EventStream<()> {
        self.pairing.signal.changes(None)
    }

    /// Listener addresses or local network permission changed.
    pub fn listener_changed(&self) {
        self.pairing.signal.notify_all();
    }

    /// The date now, on the service's wall clock.
    pub fn now(&self) -> SystemTime {
        (self.wall_clock)()
    }

    fn cache(&self) -> MutexGuard<'_, ServiceCache> {
        self.cache.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Restores the listener at boot when remote access was left on.
    pub async fn restore(&self) {
        let restored = async {
            if self.load_settings()?.enabled {
                self.start_listener().await?;
            }
            FailureResult::Ok(())
        };
        if let Err(error) = restored.await {
            LOG.error("Remote access could not be restored at boot", &[("error.type", LogValue::error(&error))]);
        }
    }

    pub async fn snapshot(&self, now: SystemTime) -> TrailResult<RemoteAccessSnapshot> {
        self.snapshot_at(now).await.map_err(RemoteAccessFailure::into_trail_error)
    }

    async fn snapshot_at(&self, now: SystemTime) -> FailureResult<RemoteAccessSnapshot> {
        let settings = self.load_settings()?;
        let identity = self.load_identity()?;
        let session = self.pairing.active_session(RemotePairingSecretKind::Qr, now);
        let addresses = match (&self.listener, settings.enabled) {
            (Some(listener), true) => listener.bound_addresses().await,
            _ => Vec::new(),
        };
        let registered = self.clients.list()?;
        let listening = match &self.listener {
            Some(listener) => listener.is_listening().await,
            None => false,
        };
        let local_network_denied = match (&self.listener, settings.enabled) {
            (Some(listener), true) => listener.local_network_denied().await,
            _ => false,
        };
        let pairing_url =
            session.as_ref().map(|session| self.pairing_url(session, &identity, settings.port, &addresses));
        let pending_requests = self.pairing.pending_requests(now);
        let recent_direct_pairings = self
            .pairing
            .recent_direct_pairings(now)
            .into_iter()
            .filter(|direct| registered.iter().any(|client| Some(&client.client_id) == direct.client_id.as_ref()))
            .collect();
        Ok(RemoteAccessSnapshot {
            enabled: settings.enabled,
            listening,
            local_network_denied,
            port: settings.port,
            addresses,
            daemon_id: identity.daemon_id().to_owned(),
            fingerprint: identity.fingerprint(),
            pairing_session: session,
            pairing_url,
            pending_requests,
            recent_direct_pairings,
            nearby_pairing: self.pairing.nearby_state(now),
            clients: registered,
        })
    }

    pub async fn set_enabled(&self, enabled: bool) -> TrailResult<RemoteAccessSnapshot> {
        let changed = async {
            let mut settings = self.load_settings()?;
            settings.enabled = enabled;
            self.save_settings(&settings)?;
            if enabled {
                self.pairing.signal.notify_all();
                self.start_listener().await?;
            } else {
                // Invalidate outstanding approvals before waiting for connections to close.
                self.pairing.reset();
                if let Some(listener) = &self.listener {
                    listener.stop().await;
                }
            }
            self.pairing.signal.notify_all();
            self.snapshot_at(self.now()).await
        };
        changed.await.map_err(RemoteAccessFailure::into_trail_error)
    }

    /// Opens the QR's window (the status carries its URL).
    pub async fn start_pairing(&self, now: SystemTime) -> TrailResult<RemoteAccessSnapshot> {
        self.open_pairing_session(RemotePairingSecretKind::Qr, now).await?;
        self.snapshot(now).await
    }

    /// Opens a window of `kind` and returns it with its pairing URL (`https://gettrail.dev/pair#…`).
    /// The `link` secret leaves the daemon only here, when the person clicks "Copy Link": the status
    /// never carries it, and the QR's secret cannot be told apart from the link's by the device that
    /// uses it.
    pub async fn open_pairing_session(
        &self,
        kind: RemotePairingSecretKind,
        now: SystemTime,
    ) -> TrailResult<RemotePairingWindow> {
        let opened = async {
            let settings = self.load_settings()?;
            if !settings.enabled {
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "Turn remote access on before pairing a device.",
                )
                .detail("reason", "remote_access_disabled")
                .into());
            }
            let session = self.pairing.start_session(kind, now)?;
            let addresses = match &self.listener {
                Some(listener) => listener.bound_addresses().await,
                None => Vec::new(),
            };
            let url = self.pairing_url(&session, &self.load_identity()?, settings.port, &addresses);
            FailureResult::Ok(RemotePairingWindow { session, url })
        };
        opened.await.map_err(RemoteAccessFailure::into_trail_error)
    }

    /// A device pairs with a window's secret. A `qr` secret is the person's act of presence, so its
    /// request is allowed here and then (certificate issued, client saved) only reported; a `link`
    /// request waits for the person.
    #[allow(clippy::too_many_arguments)]
    pub async fn submit_pairing(
        &self,
        session_id: &str,
        secret: &str,
        device_name: &str,
        device_model: &str,
        signing_request_der: &[u8],
        origin: Option<&str>,
        now: SystemTime,
    ) -> TrailResult<RemotePairingRequest> {
        let device_name = self.announced_name(device_name, origin).await;
        let request =
            self.pairing.submit(session_id, secret, &device_name, device_model, signing_request_der, origin, now)?;
        if request.kind != RemotePairingKind::Qr {
            return Ok(request);
        }
        if let Err(error) = self.allow(&request.request_id, now).await {
            // Nothing waits for a person on a QR: a failed direct pairing is a refused one.
            if let Err(refusal) = self.pairing.decide(&request.request_id, false, None, None, now) {
                LOG.debug(
                    "A failed QR pairing could not be marked refused",
                    &[("request", LogValue::id(&request.request_id)), ("error.code", LogValue::public(refusal.code))],
                );
            }
            LOG.error("A QR pairing could not be completed", &[("error.type", LogValue::error(&error))]);
            return Err(error.into_trail_error());
        }
        LOG.info(
            "Device paired by QR",
            &[("request", LogValue::id(&request.request_id)), ("origin", LogValue::private(origin.unwrap_or("")))],
        );
        Ok(self.pairing.request(&request.request_id, now).unwrap_or(request))
    }

    /// The name the device announces on the local network when it answers in time (iOS hides the
    /// person's own name from apps, so it sends only "iPhone"), else the one it sent. Resolved
    /// before the request is published so the first prompt already has it.
    async fn announced_name(&self, sent: &str, origin: Option<&str>) -> String {
        let Some(resolved) = (self.name_resolver)(origin.map(str::to_owned), sent.to_owned()).await else {
            LOG.debug(
                "Pairing device name: the one the device sent",
                &[("name", LogValue::private(sent)), ("origin", LogValue::private(origin.unwrap_or("")))],
            );
            return sent.to_owned();
        };
        LOG.debug(
            "Pairing device name: resolved from the local network",
            &[
                ("name", LogValue::private(&resolved)),
                ("sent", LogValue::private(sent)),
                ("origin", LogValue::private(origin.unwrap_or(""))),
            ],
        );
        resolved
    }

    /// Step 1 of nearby pairing. The daemon must be listening for it, and an approver present.
    pub async fn submit_nearby_pairing(
        &self,
        device_name: &str,
        device_model: &str,
        signing_request_der: &[u8],
        origin: Option<&str>,
        now: SystemTime,
    ) -> TrailResult<RemoteNearbyPairingSubmission> {
        let submitted = async {
            if !self.load_settings()?.enabled {
                return Err(Self::remote_access_off().into());
            }
            let identity = self.load_identity()?;
            let device_name = self.announced_name(device_name, origin).await;
            // Resolving a name may outlive the listener or the approver's presence.
            if !self.load_settings()?.enabled {
                return Err(Self::remote_access_off().into());
            }
            let request = self.pairing.submit_nearby(
                &device_name,
                device_model,
                signing_request_der,
                &Self::fingerprint_bytes(&identity)?,
                origin,
                self.now().max(now),
            )?;
            LOG.info(
                "Nearby pairing requested",
                &[("request", LogValue::id(&request.request_id)), ("origin", LogValue::private(origin.unwrap_or("")))],
            );
            FailureResult::Ok(RemoteNearbyPairingSubmission {
                request,
                daemon_id: identity.daemon_id().to_owned(),
                mac_name: self.mac_name.clone(),
            })
        };
        submitted.await.map_err(RemoteAccessFailure::into_trail_error)
    }

    /// The device sends its nonce. The Mac keeps its own private until code verification.
    pub async fn reveal_nearby_pairing(
        &self,
        request_id: &str,
        device_nonce: &[u8],
        now: SystemTime,
    ) -> TrailResult<()> {
        let revealed = async {
            if !self.load_settings()?.enabled {
                return Err(Self::remote_access_off().into());
            }
            let fingerprint = Self::fingerprint_bytes(&self.load_identity()?)?;
            self.pairing.reveal(request_id, device_nonce, &fingerprint, now)?;
            FailureResult::Ok(())
        };
        revealed.await.map_err(RemoteAccessFailure::into_trail_error)
    }

    /// An approver (the Desktop) is reading the status: nearby requests are accepted.
    pub async fn note_approver(&self, now: SystemTime) {
        self.pairing.mark_approver_present(now).await;
    }

    /// An approver put the pending request in front of the person at the Mac.
    pub async fn mark_pairing_shown(&self, request_id: &str, now: SystemTime) -> TrailResult<RemoteAccessSnapshot> {
        self.pairing.mark_shown(request_id, now)?;
        self.snapshot(now).await
    }

    /// Lifts the nearby pause.
    pub async fn resume_nearby_pairing(&self, now: SystemTime) -> TrailResult<RemoteAccessSnapshot> {
        self.pairing.resume_nearby(now).await;
        self.snapshot(now).await
    }

    /// A code supplied by a local caller is for link comparison only. Nearby verification is
    /// performed by the device separately, before the Mac can allow access.
    pub async fn decide(
        &self,
        request_id: &str,
        allow: bool,
        code: Option<&str>,
        now: SystemTime,
    ) -> TrailResult<RemoteAccessSnapshot> {
        if !allow {
            self.pairing.decide(request_id, false, None, None, now)?;
            return self.snapshot(now).await;
        }
        if let Some(code) = code {
            self.pairing.verify_code(code, request_id, now)?;
        }
        self.allow(request_id, now).await.map_err(RemoteAccessFailure::into_trail_error)?;
        self.snapshot(now).await
    }

    /// Issues the certificate, saves the client and marks the request allowed.
    async fn allow(&self, request_id: &str, now: SystemTime) -> FailureResult<RemotePairingRequest> {
        let request = self.pairing.begin_allowing(request_id, now)?;
        let allowed = async {
            let client_id = format!("client-{}", random_hex(8)?);
            let certificate =
                self.load_identity()?.issue_client_certificate(&request.signing_request_der, &client_id, now)?;
            let record = RemoteClientRecord {
                client_id: client_id.clone(),
                device_name: request.device_name,
                device_model: request.device_model,
                key_fingerprint: request.key_fingerprint,
                certificate_der: certificate.der.clone(),
                paired_at: now,
                last_seen_at: None,
            };
            let (decided, superseded) = self.pairing.decide_saving(
                request_id,
                true,
                Some(client_id),
                Some(certificate.der),
                self.now().max(now),
                || {
                    if !self.load_settings()?.enabled {
                        return Err(RemoteAccessFailure::Trail(Self::remote_access_off()));
                    }
                    FailureResult::Ok(self.clients.add(record)?)
                },
            )?;
            // The key's older pairing is gone: its open streams go with it.
            if let Some(listener) = &self.listener {
                for old_client_id in &superseded {
                    listener.disconnect(old_client_id).await;
                }
            }
            FailureResult::Ok(decided)
        };
        match allowed.await {
            Ok(request) => Ok(request),
            Err(error) => {
                self.pairing.abandon_decision(request_id);
                Err(error)
            }
        }
    }

    pub async fn revoke(&self, client_id: &str) -> TrailResult<RemoteAccessSnapshot> {
        let revoked =
            self.clients.revoke(client_id).map_err(|error| RemoteAccessFailure::from(error).into_trail_error())?;
        if !revoked {
            return Err(TrailError::new(TrailErrorCode::TargetNotFound, "No paired device has that ID.")
                .detail("reason", "not_listed")
                .detail("clientId", client_id));
        }
        self.pairing.signal.notify_all();
        if let Some(listener) = &self.listener {
            listener.disconnect(client_id).await;
        }
        self.snapshot(self.now()).await
    }

    /// Renews a paired client's certificate, for the key it already has. `client_id` is the caller
    /// the remote listener authenticated; a device revoked meanwhile gets nothing.
    pub async fn renew_certificate(
        &self,
        client_id: &str,
        now: SystemTime,
    ) -> TrailResult<RenewedRemoteClientCertificate> {
        let renewed = || -> FailureResult<RenewedRemoteClientCertificate> {
            let Some(record) = self.clients.list()?.into_iter().find(|record| record.client_id == client_id) else {
                return Err(Self::not_paired().into());
            };
            let certificate =
                self.load_identity()?.renew_client_certificate(&record.certificate_der, client_id, now)?;
            // Revoked between the two reads: the new certificate is thrown away, never handed out.
            if self.clients.replace_certificate(client_id, certificate.der.clone())?.is_none() {
                return Err(Self::not_paired().into());
            }
            self.pairing.signal.notify_all();
            LOG.info("Remote client certificate renewed", &[("client", LogValue::id(client_id))]);
            Ok(RenewedRemoteClientCertificate { der: certificate.der, expires_at: certificate.not_valid_after })
        };
        renewed().map_err(RemoteAccessFailure::into_trail_error)
    }

    fn not_paired() -> TrailError {
        TrailError::new(TrailErrorCode::Unauthenticated, "A paired client certificate is required.")
    }

    /// The paired client a connection's certificate belongs to; `None` when it is not (or no
    /// longer) paired. The certificate already passed TLS validation against this daemon's
    /// authority.
    pub fn paired_client(&self, subject_public_key_info_der: &[u8]) -> Option<RemoteClientRecord> {
        let fingerprint = RemoteClientStore::key_fingerprint(subject_public_key_info_der);
        match self.clients.client(&fingerprint) {
            Ok(Some(record)) => {
                if self.clients.touch(&record.client_id, self.now()) {
                    self.pairing.signal.notify_all();
                }
                Some(record)
            }
            Ok(None) => None,
            Err(error) => {
                LOG.debug("Paired-client lookup failed", &[("error.type", LogValue::error(&error))]);
                None
            }
        }
    }

    async fn start_listener(&self) -> FailureResult<()> {
        let Some(listener) = self.listener.clone() else { return Ok(()) };
        listener.stop().await;
        // The listener announces `np` from what the coordinator says, now and when it changes.
        let announcing = listener.clone();
        self.pairing.set_availability_observer(Some(Arc::new(move |accepting| {
            let listener = announcing.clone();
            Box::pin(async move { listener.set_nearby_pairing_available(accepting).await })
        })));
        listener.set_nearby_pairing_available(self.pairing.nearby_state(self.now()).accepting).await;
        let settings = self.load_settings()?;
        let identity = self.load_identity()?;
        let mut port = settings.port;
        let mut attempt = 1;
        loop {
            match listener.start(identity.clone(), port).await {
                Ok(()) => break,
                Err(error)
                    if Self::port_in_use(&error) && attempt < Self::PORT_ATTEMPTS && port < i64::from(u16::MAX) =>
                {
                    LOG.notice(
                        "Remote access port is in use; trying the next one",
                        &[("port", LogValue::public(port))],
                    );
                    port += 1;
                    attempt += 1;
                }
                Err(error) => return Err(error.into()),
            }
        }
        // The port that opened is kept: paired devices and typed addresses find it again next time.
        if port == settings.port {
            return Ok(());
        }
        let moved = RemoteAccessSettings { port, ..settings.clone() };
        // The listener is up on `port`: snapshot and QR follow it even if the file cannot be written.
        self.cache().settings = Some(moved.clone());
        LOG.notice(
            "Remote access moved to a free port",
            &[("port.previous", LogValue::public(settings.port)), ("port", LogValue::public(port))],
        );
        if let Err(error) = self.save_settings(&moved) {
            LOG.error(
                "Remote access port could not be saved; the next start tries the earlier one again",
                &[("port", LogValue::public(port)), ("error.type", LogValue::error(&error))],
            );
        }
        Ok(())
    }

    fn port_in_use(error: &TrailError) -> bool {
        error.details.iter().any(|detail| detail.key == "reason" && detail.value == REMOTE_LISTENER_PORT_IN_USE_REASON)
    }

    fn remote_access_off() -> TrailError {
        TrailError::new(TrailErrorCode::Forbidden, "Remote access is off.").detail("reason", "remote_access_off")
    }

    /// The 32 raw bytes of the authority fingerprint, which the pairing code binds.
    fn fingerprint_bytes(identity: &DaemonRemoteIdentity) -> TrailResult<Vec<u8>> {
        TrailRemotePairingSAS::bytes(&identity.fingerprint())
            .filter(|bytes| bytes.len() == TrailRemotePairingSAS::FINGERPRINT_LENGTH)
            .ok_or_else(|| TrailError::new(TrailErrorCode::Internal, "The daemon identity fingerprint is malformed."))
    }

    fn load_identity(&self) -> FailureResult<DaemonRemoteIdentity> {
        let mut cache = self.cache();
        if let Some(identity) = &cache.identity {
            return Ok(identity.clone());
        }
        let loaded = DaemonRemoteIdentity::load_or_create(
            &self.directory.join(DaemonRemoteIdentity::DIRECTORY_NAME),
            self.now(),
        )?;
        cache.identity = Some(loaded.clone());
        Ok(loaded)
    }

    fn settings_path(&self) -> PathBuf {
        self.directory.join("settings.json")
    }

    fn load_settings(&self) -> FailureResult<RemoteAccessSettings> {
        let mut cache = self.cache();
        if let Some(settings) = &cache.settings {
            return Ok(settings.clone());
        }
        DaemonSecureFile::prepare_directory(&self.directory)?;
        let path = self.settings_path();
        let loaded = if path.exists() {
            let data = DaemonSecureFile::read_user_only(&path, 4096)?;
            serde_json::from_slice(&data).map_err(|_| RemoteAccessFailure::SettingsDecoding)?
        } else {
            RemoteAccessSettings { enabled: false, port: self.initial_port }
        };
        cache.settings = Some(loaded.clone());
        Ok(loaded)
    }

    fn save_settings(&self, settings: &RemoteAccessSettings) -> FailureResult<()> {
        DaemonSecureFile::prepare_directory(&self.directory)?;
        let data = swift_json::to_vec(settings).map_err(|_| RemoteAccessFailure::SettingsEncoding)?;
        DaemonSecureFile::write_atomically(&data, &self.settings_path())?;
        self.cache().settings = Some(settings.clone());
        Ok(())
    }

    fn pairing_url(
        &self,
        session: &RemotePairingSession,
        identity: &DaemonRemoteIdentity,
        port: i64,
        addresses: &[String],
    ) -> String {
        // Universal link with every field in the fragment: the secret never reaches a server.
        TrailPairingLinkFormat::universal_url(&[
            PairingLinkItem::new("v", "1"),
            PairingLinkItem::new("id", identity.daemon_id()),
            PairingLinkItem::new("fp", identity.fingerprint()),
            PairingLinkItem::new("h", addresses.join(",")),
            PairingLinkItem::new("p", port.to_string()),
            PairingLinkItem::new("s", &session.session_id),
            PairingLinkItem::new("k", &session.secret),
            PairingLinkItem::new("n", &self.mac_name),
        ])
    }

    /// The folder the service keeps its files in.
    pub fn directory(&self) -> &Path {
        &self.directory
    }
}
