//! `/v0/session-holds` on one connection: `session.acquire` opens one Session, held until
//! `session.release`, the end of the connection or the daemon's shutdown.

use std::sync::{Arc, Mutex};

use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use trail_api::{self as api, ProtocolVersion};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::DaemonApplication;
use trail_daemon_services::{SessionHoldController, SessionHoldRelease, SessionHoldReleaseReason};
use trail_device::DeviceSelectionScope;
use trail_logging::{LogValue, Logger};
use trail_runtime::SessionOwnerRequest;

use super::wire_json;
use crate::locking::locked;

/// One text message for the connection; `terminal` ends it once written.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonSessionHoldWireResponse {
    pub text: String,
    pub terminal: bool,
}

#[derive(Deserialize)]
struct Discriminator {
    r#type: String,
}

#[derive(Clone)]
enum Phase {
    AwaitingAcquire,
    Acquiring,
    Held(Arc<SessionHoldController>),
    Closing,
    Terminal,
}

struct HoldState {
    phase: Phase,
    sequence: i64,
    last_correlation_id: String,
    pending_acquire_termination: Option<SessionHoldReleaseReason>,
}

/// The settings of one connection's hold.
pub struct DaemonSessionHoldWireSessionOptions {
    pub application: Arc<DaemonApplication>,
    pub connection_id: String,
    pub selected_version: ProtocolVersion,
    /// `X-Trail-Client-Name` of the upgrade; the hold's owner carries it.
    pub client_name: Option<String>,
    /// Whether the connection came through the remote listener, which names the client itself.
    pub through_remote: bool,
    pub maximum_message_bytes: usize,
    pub logger: Logger,
}

/// The connection-scoped Session hold protocol, apart from the socket that carries it.
///
/// Messages are answered one at a time, each to its end. [`disconnect`](Self::disconnect) and
/// [`cancel`](Self::cancel) may come while an acquire is running: that acquire then closes the
/// Session it got and answers nothing.
pub struct DaemonSessionHoldWireSession {
    application: Arc<DaemonApplication>,
    connection_id: String,
    selected_version: ProtocolVersion,
    client_name: Option<String>,
    through_remote: bool,
    maximum_message_bytes: usize,
    logger: Logger,
    state: Mutex<HoldState>,
}

impl DaemonSessionHoldWireSession {
    pub fn new(options: DaemonSessionHoldWireSessionOptions) -> TrailResult<Self> {
        if options.connection_id.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The WebSocket connection ID must not be empty.",
            ));
        }
        if options.maximum_message_bytes == 0 {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The WebSocket message limit must be positive.",
            ));
        }
        if options.selected_version != ProtocolVersion::CURRENT {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The selected WebSocket protocol version is not supported.",
            ));
        }
        let state = HoldState {
            phase: Phase::AwaitingAcquire,
            sequence: 0,
            last_correlation_id: options.connection_id.clone(),
            pending_acquire_termination: None,
        };
        Ok(Self {
            application: options.application,
            connection_id: options.connection_id,
            selected_version: options.selected_version,
            client_name: options.client_name,
            through_remote: options.through_remote,
            maximum_message_bytes: options.maximum_message_bytes,
            logger: options.logger,
            state: Mutex::new(state),
        })
    }

    /// Answers one text message; `None` when the connection has nothing more to say.
    pub async fn receive_text(&self, text: &str) -> TrailResult<Option<DaemonSessionHoldWireResponse>> {
        if text.len() > self.maximum_message_bytes {
            let error =
                TrailError::new(TrailErrorCode::InvalidArgument, "The WebSocket message exceeds the allowed size.")
                    .detail("field", "frame_size");
            return self.fail(&error).await;
        }
        match self.answer(text).await {
            Ok(response) => Ok(response),
            Err(error) => self.fail(&error).await,
        }
    }

    pub async fn receive_binary(&self) -> TrailResult<Option<DaemonSessionHoldWireResponse>> {
        let error = TrailError::new(TrailErrorCode::InvalidArgument, "Binary WebSocket messages are not supported.")
            .detail("field", "frame_type");
        self.fail(&error).await
    }

    /// The client went away.
    pub async fn disconnect(&self) -> Option<SessionHoldRelease> {
        self.close_for_transport(SessionHoldReleaseReason::Disconnected).await
    }

    /// The daemon ended the connection.
    pub async fn cancel(&self) -> Option<SessionHoldRelease> {
        self.close_for_transport(SessionHoldReleaseReason::Cancelled).await
    }

    async fn answer(&self, text: &str) -> TrailResult<Option<DaemonSessionHoldWireResponse>> {
        let message: Discriminator = decode(text)?;
        let phase = locked(&self.state).phase.clone();
        match phase {
            Phase::AwaitingAcquire => {
                if message.r#type != "session.acquire" {
                    return Err(invalid_message("first_message"));
                }
                self.acquire(text).await
            }
            Phase::Held(hold) => {
                if message.r#type != "session.release" {
                    return Err(invalid_message("message_type"));
                }
                self.release(text, &hold).await.map(Some)
            }
            Phase::Acquiring | Phase::Closing | Phase::Terminal => Err(invalid_message("connection_state")),
        }
    }

    async fn acquire(&self, text: &str) -> TrailResult<Option<DaemonSessionHoldWireResponse>> {
        let request: api::SessionHoldAcquire = decode(text)?;
        require_nonempty(&request.request_id, "requestId")?;
        require_nonempty(&request.device_id, "deviceId")?;
        require_nonempty(&request.client_instance_id, "clientInstanceId")?;
        {
            let mut state = locked(&self.state);
            state.phase = Phase::Acquiring;
            state.last_correlation_id.clone_from(&request.request_id);
        }

        let mut opened = None;
        match self.open(&request, &mut opened).await {
            Ok(response) => Ok(response),
            Err(error) => {
                if let Some(hold) = opened {
                    self.enter(Phase::Closing);
                    let release = hold.close(SessionHoldReleaseReason::Invalidated).await;
                    self.log_release(&release);
                }
                self.enter(Phase::Terminal);
                self.error_response(&error, &request.request_id).map(Some)
            }
        }
    }

    /// Opens the Session and proves it with a ping; `opened` is the hold a failure must close.
    async fn open(
        &self,
        request: &api::SessionHoldAcquire,
        opened: &mut Option<Arc<SessionHoldController>>,
    ) -> TrailResult<Option<DaemonSessionHoldWireResponse>> {
        if self.through_remote
            && let Ok(id) = trail_base::DeviceId::parse(&request.device_id)
        {
            id.check_access(true)?;
        }
        let device_id =
            self.application.resolve_device_selector(&request.device_id, DeviceSelectionScope::Started).await?;
        device_id.check_access(self.through_remote)?;
        let owner = SessionOwnerRequest::new(
            trail_wire::session_client_kind(request.client_kind, self.through_remote)?,
            request.client_instance_id.as_str(),
            "session.hold",
            request.request_id.as_str(),
            self.client_name.as_deref(),
        )?;
        let hold = self.application.open_session_hold(&self.connection_id, &device_id, &owner).await?;
        *opened = Some(hold.clone());
        hold.ping().await?;

        let terminated = {
            let mut state = locked(&self.state);
            state.phase = match state.pending_acquire_termination {
                Some(_) => Phase::Closing,
                None => Phase::Held(hold.clone()),
            };
            state.pending_acquire_termination
        };
        if let Some(reason) = terminated {
            let release = hold.close(reason).await;
            self.enter(Phase::Terminal);
            self.log_release(&release);
            return Ok(None);
        }

        let event = api::SessionAcquiredEvent {
            version: trail_wire::protocol_version(self.selected_version),
            sequence: self.next_sequence(),
            r#type: "session.acquired".to_owned(),
            correlation_id: request.request_id.clone(),
            session: trail_wire::session(&hold.snapshot),
        };
        self.logger.debug(
            "Session hold acquired after a functional ping",
            &[
                ("connection", LogValue::id(&self.connection_id)),
                ("cid", LogValue::id(&request.request_id)),
                ("device", LogValue::public(hold.snapshot.device_id.clone())),
                ("session", LogValue::id(&hold.snapshot.session_id)),
                ("generation", LogValue::public(hold.snapshot.generation)),
            ],
        );
        encode(&event, false).map(Some)
    }

    async fn release(&self, text: &str, hold: &SessionHoldController) -> TrailResult<DaemonSessionHoldWireResponse> {
        let request: api::SessionHoldRelease = decode(text)?;
        require_nonempty(&request.request_id, "requestId")?;
        {
            let mut state = locked(&self.state);
            state.phase = Phase::Closing;
            state.last_correlation_id.clone_from(&request.request_id);
        }
        let release = hold.close(SessionHoldReleaseReason::ClientRequest).await;
        self.enter(Phase::Terminal);
        self.log_release(&release);
        let event = api::SessionReleasedEvent {
            version: trail_wire::protocol_version(self.selected_version),
            sequence: self.next_sequence(),
            r#type: "session.released".to_owned(),
            correlation_id: request.request_id,
            device_id: release.device_id.as_str().to_owned(),
            session_id: release.session_id,
            reason: trail_wire::release_reason(release.reason),
        };
        encode(&event, true)
    }

    /// Ends the connection with `error`, closing the Session it holds; `None` when it had already
    /// ended.
    async fn fail(&self, error: &TrailError) -> TrailResult<Option<DaemonSessionHoldWireResponse>> {
        let (hold, correlation_id) = {
            let mut state = locked(&self.state);
            let hold = match &state.phase {
                Phase::Held(hold) => Some(hold.clone()),
                Phase::AwaitingAcquire | Phase::Acquiring => None,
                Phase::Closing | Phase::Terminal => return Ok(None),
            };
            state.phase = if hold.is_some() { Phase::Closing } else { Phase::Terminal };
            (hold, state.last_correlation_id.clone())
        };
        if let Some(hold) = hold {
            let reason = if error.code == TrailErrorCode::Cancelled {
                SessionHoldReleaseReason::Cancelled
            } else {
                SessionHoldReleaseReason::Invalidated
            };
            let release = hold.close(reason).await;
            self.log_release(&release);
            self.enter(Phase::Terminal);
        }
        self.error_response(error, &correlation_id).map(Some)
    }

    fn error_response(&self, error: &TrailError, correlation_id: &str) -> TrailResult<DaemonSessionHoldWireResponse> {
        self.logger.debug(
            "Session hold terminated with a protocol error",
            &[
                ("connection", LogValue::id(&self.connection_id)),
                ("cid", LogValue::id(correlation_id)),
                ("error.code", LogValue::public(error.code)),
                ("error.type", LogValue::error_type(error)),
            ],
        );
        let event = api::SessionErrorEvent {
            version: trail_wire::protocol_version(self.selected_version),
            sequence: self.next_sequence(),
            r#type: "error".to_owned(),
            correlation_id: correlation_id.to_owned(),
            error: trail_wire::error_model(error, correlation_id),
        };
        encode(&event, true)
    }

    async fn close_for_transport(&self, reason: SessionHoldReleaseReason) -> Option<SessionHoldRelease> {
        let hold = {
            let mut state = locked(&self.state);
            match &state.phase {
                Phase::Held(hold) => {
                    let hold = hold.clone();
                    state.phase = Phase::Closing;
                    hold
                }
                Phase::Acquiring => {
                    state.pending_acquire_termination.get_or_insert(reason);
                    return None;
                }
                Phase::AwaitingAcquire => {
                    state.phase = Phase::Terminal;
                    return None;
                }
                Phase::Closing | Phase::Terminal => return None,
            }
        };
        let release = hold.close(reason).await;
        self.enter(Phase::Terminal);
        self.log_release(&release);
        Some(release)
    }

    fn enter(&self, phase: Phase) {
        locked(&self.state).phase = phase;
    }

    fn next_sequence(&self) -> i64 {
        let mut state = locked(&self.state);
        state.sequence += 1;
        state.sequence
    }

    fn log_release(&self, release: &SessionHoldRelease) {
        self.logger.debug(
            "Session hold released",
            &[
                ("connection", LogValue::id(&release.connection_id)),
                ("device", LogValue::public(release.device_id.clone())),
                ("session", LogValue::id(&release.session_id)),
                ("reason", LogValue::private(release.reason.as_str())),
            ],
        );
    }
}

fn decode<T: DeserializeOwned>(text: &str) -> TrailResult<T> {
    serde_json::from_str(text).map_err(|_| {
        TrailError::new(TrailErrorCode::InvalidArgument, "The WebSocket message did not match the Trail protocol.")
    })
}

fn encode<T: Serialize>(event: &T, terminal: bool) -> TrailResult<DaemonSessionHoldWireResponse> {
    let text = wire_json(event)
        .map_err(|_| TrailError::new(TrailErrorCode::Internal, "The daemon could not encode a WebSocket event."))?;
    Ok(DaemonSessionHoldWireResponse { text, terminal })
}

fn require_nonempty(value: &str, field: &str) -> TrailResult<()> {
    if value.is_empty() {
        return Err(invalid_message(field));
    }
    Ok(())
}

fn invalid_message(field: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "The WebSocket message did not match the Trail protocol.")
        .detail("field", field)
}
