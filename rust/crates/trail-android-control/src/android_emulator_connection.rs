//! The one long-lived gRPC connection to a Trail-started Emulator.

use std::collections::{BTreeMap, HashMap};
use std::error::Error as _;
use std::future::Future;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use tokio::sync::RwLock;
use tonic::metadata::{Ascii, MetadataValue};
use tonic::transport::{Channel, Endpoint};
use tonic::{Code, Request, Response, Status};
use trail_base::{
    Buffering, ContinuousRuntimeClock, OwnedTask, SharedClock, TrailError, TrailErrorCode,
    Termination, ThrowingEventSender, ThrowingEventStream, TrailResult,
    throwing_event_stream,
};
use trail_logging::LogValue;

use crate::AndroidEmulatorControlEndpoint;
use crate::android_emulator_control::*;
use crate::android_emulator_control_log::LOG;
use crate::android_emulator_fold_control::*;
use crate::proto;
use crate::proto::emulator_controller_client::EmulatorControllerClient;

/// What bounds a unary call unless the owner says otherwise.
pub const DEFAULT_CALL_TIMEOUT: Duration = Duration::from_secs(5);

/// A raw 1080×2400 RGBA frame is ~10 MB, past gRPC's 4 MiB default.
const MAXIMUM_FRAME_MESSAGE_BYTES: usize = 64 * 1024 * 1024;

/// HTTP/2 flow-control window: large enough that a streamed frame is not stalled waiting for
/// window updates.
const WINDOW_BYTES: u32 = 8 * 1024 * 1024;

type Client = EmulatorControllerClient<Channel>;

/// The one long-lived gRPC connection to a Trail-started Emulator. Every call Trail makes on the
/// Emulator shares its HTTP/2 connection: the screen stream, screenshots, the fold and sensors,
/// the camera scene and the GPS. A hinge sweep sends tens of calls a second and the screen stream
/// lives for the whole Session, which a connection per call cannot sustain.
///
/// The owner (the device Session) closes it; the capability traits it implements do not own its
/// lifetime.
pub struct AndroidEmulatorConnection {
    /// Read-held by every unary call, so `close` waits for those in flight.
    channel: RwLock<Option<Channel>>,
    authorization: MetadataValue<Ascii>,
    timeout: Option<Duration>,
    clock: SharedClock,
    avd_name: String,
    /// `send_touch`'s coordinate space ([`AndroidEmulatorTouchPanel`]), read once at open.
    touch_panel: Option<AndroidEmulatorTouchPanel>,
    /// False when the running Emulator has no audio output ([`AndroidEmulatorAudioOutput`]), read
    /// once at open.
    has_audio_output: bool,
    /// False when the running Emulator has no hardware keyboard
    /// ([`AndroidEmulatorHardwareKeyboard`]), read once at open.
    has_hardware_keyboard: bool,
    closed: AtomicBool,
    /// Open server streams (screen frames, notifications). They never end on their own, so
    /// `close` cancels them first.
    streams: Arc<Mutex<OpenStreams>>,
}

#[derive(Default)]
struct OpenStreams {
    next: u64,
    tasks: HashMap<u64, OwnedTask<()>>,
    closed: bool,
}

fn lock(streams: &Mutex<OpenStreams>) -> MutexGuard<'_, OpenStreams> {
    // Every change under this lock is a single insert, remove or flag.
    streams.lock().unwrap_or_else(PoisonError::into_inner)
}

impl AndroidEmulatorConnection {
    /// Opens the connection (lazily: the first call connects). Unary calls are bounded by
    /// [`DEFAULT_CALL_TIMEOUT`]; streams have no bound. Fails with `capability_unavailable` for an
    /// Emulator Trail did not start: it has no token, and its endpoint expects a signed JWT Trail
    /// does not mint. Must be called inside a Tokio runtime.
    pub fn new(endpoint: &AndroidEmulatorControlEndpoint) -> TrailResult<Self> {
        Self::with_timeout(endpoint, Some(DEFAULT_CALL_TIMEOUT), ContinuousRuntimeClock::shared())
    }

    /// [`Self::new`] with the caller's deadline for unary calls and the clock that measures it.
    pub fn with_timeout(
        endpoint: &AndroidEmulatorControlEndpoint,
        timeout: Option<Duration>,
        clock: SharedClock,
    ) -> TrailResult<Self> {
        let avd = endpoint.avd_name.as_str();
        let Some(token) = endpoint.token.as_deref() else {
            return Err(Self::token_unavailable(avd));
        };
        let mut authorization = MetadataValue::try_from(format!("Bearer {token}")).map_err(|error| {
            LOG.debug("android_emulator_token_unusable", &[("cause", LogValue::error(&error))]);
            Self::token_unavailable(avd)
        })?;
        authorization.set_sensitive(true);
        let channel = Endpoint::from_shared(format!("http://127.0.0.1:{}", endpoint.port))
            .map_err(|error| {
                TrailError::new(TrailErrorCode::HostTransportUnavailable, "The Android Emulator control call failed.")
                    .retryable(true)
                    .detail("operation", "connect")
                    .detail("causeType", error.to_string())
                    .detail("avd", avd)
            })?
            .initial_stream_window_size(WINDOW_BYTES)
            .initial_connection_window_size(WINDOW_BYTES)
            .connect_lazy();
        let directory = endpoint.avd_directory.as_deref();
        let touch_panel = directory.and_then(AndroidEmulatorTouchPanel::read);
        if touch_panel.is_none() {
            // Input then uses the lit panel's own pixels: right on a single-panel device, off on a
            // folded one.
            LOG.debug(
                "android_emulator_touch_panel_unavailable",
                &[
                    ("avd", LogValue::private(avd)),
                    ("hasAVDDirectory", LogValue::private(directory.is_some())),
                ],
            );
        }
        Ok(Self {
            channel: RwLock::new(Some(channel)),
            authorization,
            timeout,
            clock,
            avd_name: avd.to_owned(),
            touch_panel,
            has_audio_output: directory.and_then(AndroidEmulatorAudioOutput::is_on).unwrap_or(true),
            has_hardware_keyboard: directory.and_then(AndroidEmulatorHardwareKeyboard::is_on).unwrap_or(true),
            closed: AtomicBool::new(false),
            streams: Arc::default(),
        })
    }

    /// Opens a connection for `body` alone and closes it after. For callers that hold no Session
    /// (a tool resolving the Emulator by AVD name); a Session reuses its own connection instead.
    pub async fn with_connection<T, F>(
        endpoint: &AndroidEmulatorControlEndpoint,
        timeout: Option<Duration>,
        body: F,
    ) -> TrailResult<T>
    where
        F: AsyncFnOnce(&Self) -> TrailResult<T>,
    {
        let connection = Self::with_timeout(endpoint, timeout, ContinuousRuntimeClock::shared())?;
        let result = body(&connection).await;
        connection.close().await;
        result
    }

    pub fn avd_name(&self) -> &str {
        &self.avd_name
    }

    /// Cancels the open streams, lets unary calls in flight finish, and closes the connection.
    /// Idempotent; calls after it fail.
    pub async fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        let open: Vec<OwnedTask<()>> = {
            let mut streams = lock(&self.streams);
            streams.closed = true;
            streams.tasks.drain().map(|(_, task)| task).collect()
        };
        for task in &open {
            task.cancel();
        }
        for task in open {
            task.value().await;
        }
        self.channel.write().await.take();
    }

    /// One frame within the caller's own deadline (a screenshot spends what remains of its budget).
    pub async fn screenshot_within(
        &self,
        format: AndroidEmulatorScreenPixelFormat,
        maximum_width: i64,
        maximum_height: i64,
        display: i64,
        timeout: Option<Duration>,
    ) -> TrailResult<AndroidEmulatorScreenFrame> {
        let request = self.request(Self::image_format(format, maximum_width, maximum_height, display), timeout);
        let image = self
            .invoke("getScreenshot", timeout, |client| async move {
                let mut client = allowing_frames(client);
                client.get_screenshot(request).await
            })
            .await?;
        Ok(Self::frame(image, SystemTime::now()))
    }

    // Mapping (pure, unit-tested)

    pub(crate) fn posture_from_number(number: i32) -> Option<AndroidEmulatorPosture> {
        use proto::posture::PostureValue;
        match PostureValue::try_from(number).ok()? {
            PostureValue::PostureClosed => Some(AndroidEmulatorPosture::Closed),
            PostureValue::PostureHalfOpened => Some(AndroidEmulatorPosture::HalfOpened),
            PostureValue::PostureOpened => Some(AndroidEmulatorPosture::Opened),
            PostureValue::PostureFlipped => Some(AndroidEmulatorPosture::Flipped),
            PostureValue::PostureTent => Some(AndroidEmulatorPosture::Tent),
            PostureValue::PostureUnknown | PostureValue::PostureMax => None,
        }
    }

    pub(crate) fn posture_value(posture: AndroidEmulatorPosture) -> proto::posture::PostureValue {
        use proto::posture::PostureValue;
        match posture {
            AndroidEmulatorPosture::Closed => PostureValue::PostureClosed,
            AndroidEmulatorPosture::HalfOpened => PostureValue::PostureHalfOpened,
            AndroidEmulatorPosture::Opened => PostureValue::PostureOpened,
            AndroidEmulatorPosture::Flipped => PostureValue::PostureFlipped,
            AndroidEmulatorPosture::Tent => PostureValue::PostureTent,
        }
    }

    pub(crate) fn rotation_from(data: &[f32], avd: &str) -> TrailResult<AndroidEmulatorRotation> {
        let [x, y, z, ..] = *data else {
            return Err(Self::unexpected("getPhysicalModel.rotation", avd, "rotation_value_incomplete"));
        };
        // The model reports -0.0 and angles past ±180 as it accumulated them; Trail keeps them as
        // read.
        Ok(AndroidEmulatorRotation { x: x.into(), y: y.into(), z: z.into() })
    }

    pub(crate) fn image_format(
        format: AndroidEmulatorScreenPixelFormat,
        maximum_width: i64,
        maximum_height: i64,
        display: i64,
    ) -> proto::ImageFormat {
        use proto::image_format::ImgFormat;
        let format = match format {
            AndroidEmulatorScreenPixelFormat::Rgb888 => ImgFormat::Rgb888,
            AndroidEmulatorScreenPixelFormat::Rgba8888 => ImgFormat::Rgba8888,
            AndroidEmulatorScreenPixelFormat::Png => ImgFormat::Png,
        };
        proto::ImageFormat {
            format: format.into(),
            width: clamped_u32(maximum_width),
            height: clamped_u32(maximum_height),
            display: clamped_u32(display),
            ..Default::default()
        }
    }

    pub(crate) fn frame(image: proto::Image, received_at: SystemTime) -> AndroidEmulatorScreenFrame {
        use proto::image_format::ImgFormat;
        use proto::rotation::SkinRotation;
        let described = image.format.unwrap_or_default();
        let format = match ImgFormat::try_from(described.format) {
            Ok(ImgFormat::Rgba8888) => AndroidEmulatorScreenPixelFormat::Rgba8888,
            Ok(ImgFormat::Png) => AndroidEmulatorScreenPixelFormat::Png,
            _ => AndroidEmulatorScreenPixelFormat::Rgb888,
        };
        let rotation = match SkinRotation::try_from(described.rotation.unwrap_or_default().rotation) {
            Ok(SkinRotation::Landscape) => AndroidEmulatorScreenRotation::Landscape,
            Ok(SkinRotation::ReversePortrait) => AndroidEmulatorScreenRotation::ReversePortrait,
            Ok(SkinRotation::ReverseLandscape) => AndroidEmulatorScreenRotation::ReverseLandscape,
            _ => AndroidEmulatorScreenRotation::Portrait,
        };
        AndroidEmulatorScreenFrame {
            format,
            width: described.width,
            height: described.height,
            pixels: image.image,
            sequence: image.seq,
            produced_at_microseconds: image.timestamp_us,
            rotation,
            received_at,
        }
    }

    pub(crate) fn token_unavailable(avd: &str) -> TrailError {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The Android Emulator was not started by Trail, so its control endpoint is not reachable. Turn the \
             device off and on from Trail (a reboot keeps the same Emulator).",
        )
        .detail("reason", "emulator_control_token_unavailable")
        .detail("avd", avd)
    }

    fn audio_output_off(avd: &str) -> TrailError {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The Android Emulator runs without audio output (hw.audioOutput=no in the AVD's configuration), so it \
             has no sound to record.",
        )
        .detail("reason", "emulator_audio_output_off")
        .detail("avd", avd)
    }

    // Calls

    /// `message` with the bearer token and, for a bounded call, the deadline the Emulator is told.
    fn request<M>(&self, message: M, timeout: Option<Duration>) -> Request<M> {
        let mut request = Request::new(message);
        request.metadata_mut().insert("authorization", self.authorization.clone());
        if let Some(timeout) = timeout {
            request.set_timeout(timeout);
        }
        request
    }

    async fn physical_model(&self, target: PhysicalType, operation: &str) -> TrailResult<proto::PhysicalModelValue> {
        let request = self.request(
            proto::PhysicalModelValue { target: target.into(), ..Default::default() },
            self.timeout,
        );
        let value = self
            .invoke(operation, self.timeout, |mut client| async move { client.get_physical_model(request).await })
            .await?;
        if value.status != i32::from(proto::physical_model_value::State::Ok) {
            use proto::physical_model_value::State;
            let status = State::try_from(value.status).ok().map(|state| match state {
                State::Ok => "ok",
                State::NoService => "noService",
                State::Disabled => "disabled",
                State::Unknown => "unknown",
            });
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Android Emulator does not model this device property.",
            )
            .detail("operation", operation)
            .detail("status", status_text(status, value.status))
            .detail("avd", &self.avd_name));
        }
        Ok(value)
    }

    async fn set_physical_model(&self, target: PhysicalType, data: Vec<f32>, operation: &str) -> TrailResult<()> {
        let request = self.request(
            proto::PhysicalModelValue {
                target: target.into(),
                value: Some(proto::ParameterValue { data }),
                interpolation: proto::physical_model_value::Interpolation::Step.into(),
                ..Default::default()
            },
            self.timeout,
        );
        self.invoke(operation, self.timeout, |mut client| async move { client.set_physical_model(request).await })
            .await
    }

    async fn invoke<T, F, Fut>(&self, operation: &str, timeout: Option<Duration>, body: F) -> TrailResult<T>
    where
        F: FnOnce(Client) -> Fut,
        Fut: Future<Output = Result<Response<T>, Status>>,
    {
        if self.closed.load(Ordering::SeqCst) {
            return Err(Self::closed_error(operation, &self.avd_name));
        }
        let channel = self.channel.read().await;
        let Some(open) = channel.as_ref() else {
            return Err(Self::closed_error(operation, &self.avd_name));
        };
        let call = body(EmulatorControllerClient::new(open.clone()));
        let answer = match timeout {
            None => call.await,
            Some(limit) => tokio::select! {
                biased;
                () = self.clock.sleep_for(limit) => Err(Status::deadline_exceeded("Deadline exceeded")),
                answer = call => answer,
            },
        };
        answer.map(Response::into_inner).map_err(|status| Self::mapped(&status, operation, &self.avd_name))
    }

    /// Runs one server stream as a task the connection tracks, so `close` can end it.
    fn server_stream<T, F, Fut>(&self, operation: &'static str, buffering: Buffering, body: F) -> ThrowingEventStream<T, TrailError>
    where
        T: Send + 'static,
        F: FnOnce(Client, ThrowingEventSender<T, TrailError>) -> Fut + Send + 'static,
        Fut: Future<Output = Result<(), Status>> + Send + 'static,
    {
        let (sender, stream) = throwing_event_stream(buffering);
        let avd = self.avd_name.clone();
        // `close` holds the write lock only after it marked the streams closed, so a failure to
        // read here means closed as well.
        let channel = self.channel.try_read().ok().and_then(|channel| channel.clone());
        let mut open = lock(&self.streams);
        let Some(channel) = channel.filter(|_| !open.closed) else {
            sender.fail(Self::closed_error(operation, &avd));
            return stream;
        };
        open.next += 1;
        let id = open.next;
        let streams = self.streams.clone();
        let (started, registered) = tokio::sync::oneshot::channel::<()>();
        let (values, consumer) = (sender.clone(), sender.clone());
        let task = OwnedTask::spawn(async move {
            let call = body(EmulatorControllerClient::new(channel), values);
            if let Err(status) = call.await {
                sender.fail(Self::mapped(&status, operation, &avd));
            }
            sender.finish();
            // The entry exists once `registered` resolves.
            if registered.await.is_ok() {
                lock(&streams).tasks.remove(&id);
            }
        });
        let abort = task.abort_handle();
        // The consumer dropping the stream cancels the call.
        consumer.on_termination(move |termination| {
            if termination == Termination::Cancelled {
                abort.abort();
            }
        });
        open.tasks.insert(id, task);
        drop(open);
        // The receiver is gone only if the task was cancelled, which needs no registration.
        let _ = started.send(());
        stream
    }

    fn closed_error(operation: &str, avd: &str) -> TrailError {
        TrailError::new(TrailErrorCode::RunnerUnavailable, "The Android Emulator connection is closed.")
            .detail("operation", operation)
            .detail("avd", avd)
    }

    pub(crate) fn mapped(status: &Status, operation: &str, avd: &str) -> TrailError {
        let expired = status.source().is_some_and(|source| source.is::<tonic::TimeoutExpired>());
        let code = if expired { Code::DeadlineExceeded } else { status.code() };
        TrailError::new(
            if code == Code::DeadlineExceeded {
                TrailErrorCode::Timeout
            } else {
                TrailErrorCode::HostTransportUnavailable
            },
            "The Android Emulator control call failed.",
        )
        .retryable(true)
        .detail("operation", operation)
        .detail("rpcCode", rpc_code(code))
        .detail("rpcMessage", status.message().chars().take(512).collect::<String>())
        .detail("avd", avd)
    }

    fn unexpected(operation: &str, avd: &str, reason: &str) -> TrailError {
        TrailError::new(
            TrailErrorCode::ProtocolMismatch,
            "The Android Emulator answered with an incomplete physical model value.",
        )
        .retryable(true)
        .detail("operation", operation)
        .detail("reason", reason)
        .detail("avd", avd)
    }
}

type PhysicalType = proto::physical_model_value::PhysicalType;

fn allowing_frames(client: Client) -> Client {
    client.max_decoding_message_size(MAXIMUM_FRAME_MESSAGE_BYTES).max_encoding_message_size(MAXIMUM_FRAME_MESSAGE_BYTES)
}

fn clamped_u32(value: i64) -> u32 {
    value.clamp(0, i64::from(u32::MAX)) as u32
}

fn clamped_i32(value: i64) -> i32 {
    value.clamp(i64::from(i32::MIN), i64::from(i32::MAX)) as i32
}

fn status_text(name: Option<&str>, number: i32) -> String {
    name.map_or_else(|| format!("UNRECOGNIZED({number})"), str::to_owned)
}

/// The gRPC status code as it is spelled in an error's details.
fn rpc_code(code: Code) -> &'static str {
    match code {
        Code::Ok => "ok",
        Code::Cancelled => "cancelled",
        Code::Unknown => "unknown",
        Code::InvalidArgument => "invalidArgument",
        Code::DeadlineExceeded => "deadlineExceeded",
        Code::NotFound => "notFound",
        Code::AlreadyExists => "alreadyExists",
        Code::PermissionDenied => "permissionDenied",
        Code::ResourceExhausted => "resourceExhausted",
        Code::FailedPrecondition => "failedPrecondition",
        Code::Aborted => "aborted",
        Code::OutOfRange => "outOfRange",
        Code::Unimplemented => "unimplemented",
        Code::Internal => "internalError",
        Code::Unavailable => "unavailable",
        Code::DataLoss => "dataLoss",
        Code::Unauthenticated => "unauthenticated",
    }
}

fn sensor_type(sensor: AndroidEmulatorSensor) -> proto::sensor_value::SensorType {
    use proto::sensor_value::SensorType;
    match sensor {
        AndroidEmulatorSensor::Acceleration => SensorType::Acceleration,
        AndroidEmulatorSensor::Gyroscope => SensorType::Gyroscope,
        AndroidEmulatorSensor::MagneticField => SensorType::MagneticField,
        AndroidEmulatorSensor::Orientation => SensorType::Orientation,
        AndroidEmulatorSensor::Temperature => SensorType::Temperature,
        AndroidEmulatorSensor::Proximity => SensorType::Proximity,
        AndroidEmulatorSensor::Light => SensorType::Light,
        AndroidEmulatorSensor::Pressure => SensorType::Pressure,
        AndroidEmulatorSensor::Humidity => SensorType::Humidity,
        AndroidEmulatorSensor::HeartRate => SensorType::HeartRate,
    }
}

#[async_trait]
impl AndroidEmulatorControlling for AndroidEmulatorConnection {
    async fn environment(&self) -> TrailResult<BTreeMap<String, String>> {
        let request = self.request((), self.timeout);
        let answer = self
            .invoke("getEnvironment", self.timeout, |mut client| async move { client.get_environment(request).await })
            .await?;
        Ok(answer.environment)
    }

    async fn set_environment(&self, environment: BTreeMap<String, String>) -> TrailResult<()> {
        let request = self.request(proto::Environment { environment }, self.timeout);
        self.invoke("setEnvironment", self.timeout, |mut client| async move { client.set_environment(request).await })
            .await
    }

    async fn host_cameras(&self) -> TrailResult<Vec<AndroidEmulatorHostCamera>> {
        let request = self.request((), self.timeout);
        let answer = self
            .invoke("getHostCameras", self.timeout, |mut client| async move { client.get_host_cameras(request).await })
            .await?;
        Ok(answer
            .cameras
            .into_iter()
            .map(|camera| AndroidEmulatorHostCamera { id: camera.id, name: camera.display_name })
            .collect())
    }

    async fn gps_fix(&self) -> TrailResult<(f64, f64)> {
        let request = self.request((), self.timeout);
        let state = self
            .invoke("getGps", self.timeout, |mut client| async move { client.get_gps(request).await })
            .await?;
        Ok((state.latitude, state.longitude))
    }

    async fn set_gps_fix(&self, latitude: f64, longitude: f64) -> TrailResult<()> {
        // Without `passive_update` the Emulator's location UI keeps overriding the fix at 1 Hz.
        let state = proto::GpsState { passive_update: true, latitude, longitude, ..Default::default() };
        let request = self.request(state, self.timeout);
        self.invoke("setGps", self.timeout, |mut client| async move { client.set_gps(request).await }).await
    }

    async fn send_fingerprint(&self, finger_id: i64, touching: bool) -> TrailResult<()> {
        let fingerprint = proto::Fingerprint { is_touching: touching, touch_id: clamped_i32(finger_id) };
        let request = self.request(fingerprint, self.timeout);
        self.invoke("sendFingerprint", self.timeout, |mut client| async move { client.send_fingerprint(request).await })
            .await
    }

    async fn set_sensor(&self, sensor: AndroidEmulatorSensor, values: Vec<f32>) -> TrailResult<()> {
        let value = proto::SensorValue {
            target: sensor_type(sensor).into(),
            value: Some(proto::ParameterValue { data: values }),
            ..Default::default()
        };
        let request = self.request(value, self.timeout);
        self.invoke("setSensor", self.timeout, |mut client| async move { client.set_sensor(request).await }).await
    }

    async fn sensor_values(&self, sensor: AndroidEmulatorSensor) -> TrailResult<Vec<f32>> {
        use proto::sensor_value::State;
        let value = proto::SensorValue { target: sensor_type(sensor).into(), ..Default::default() };
        let request = self.request(value, self.timeout);
        let value = self
            .invoke("getSensor", self.timeout, |mut client| async move { client.get_sensor(request).await })
            .await?;
        if value.status != i32::from(State::Ok) {
            let status = State::try_from(value.status).ok().map(|state| match state {
                State::Ok => "ok",
                State::NoService => "noService",
                State::Disabled => "disabled",
                State::Unknown => "unknown",
            });
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Android Emulator does not report this sensor.",
            )
            .detail("operation", "getSensor")
            .detail("status", status_text(status, value.status))
            .detail("avd", &self.avd_name));
        }
        Ok(value.value.unwrap_or_default().data)
    }

    async fn status(&self) -> TrailResult<AndroidEmulatorStatus> {
        let request = self.request((), self.timeout);
        let status = self
            .invoke("getStatus", self.timeout, |mut client| async move { client.get_status(request).await })
            .await?;
        Ok(AndroidEmulatorStatus {
            version: status.version,
            uptime_milliseconds: status.uptime,
            booted: status.booted,
            heartbeat: status.heartbeat,
        })
    }

    fn logcat(&self) -> ThrowingEventStream<AndroidEmulatorLogcatEntry, TrailError> {
        let message = proto::LogMessage { sort: proto::log_message::LogType::Text.into(), ..Default::default() };
        let request = self.request(message, None);
        self.server_stream("streamLogcat", Buffering::Unbounded, |mut client, sender| async move {
            let mut messages = client.stream_logcat(request).await?.into_inner();
            while let Some(message) = messages.message().await? {
                // The Emulator's `Parsed` sort returns no entries on 37.2 (measured); the text form
                // carries one `threadtime` line per message.
                let line = message.contents.trim_matches(is_newline);
                if !line.is_empty() {
                    sender.send(AndroidEmulatorLogcatEntry::from_threadtime_line(line));
                }
            }
            Ok(())
        })
    }

    /// Packets can be absent while the guest is quiet. An Emulator running without audio output
    /// fails at once with `capability_unavailable`: it has no sound to send.
    fn audio_packets(&self) -> ThrowingEventStream<AndroidEmulatorAudioPacket, TrailError> {
        if !self.has_audio_output {
            let (sender, stream) = throwing_event_stream(Buffering::Unbounded);
            sender.fail(Self::audio_output_off(&self.avd_name));
            return stream;
        }
        use proto::audio_format::{Channels, DeliveryMode, SampleFormat};
        let format = proto::AudioFormat {
            sampling_rate: 48_000,
            channels: Channels::Stereo.into(),
            format: SampleFormat::AudFmtS16.into(),
            mode: DeliveryMode::ModeRealTime.into(),
        };
        let request = self.request(format, None);
        self.server_stream("streamAudio", Buffering::Unbounded, |mut client, sender| async move {
            let mut packets = client.stream_audio(request).await?.into_inner();
            while let Some(packet) = packets.message().await? {
                if !packet.audio.is_empty() {
                    sender.send(AndroidEmulatorAudioPacket {
                        pcm: packet.audio,
                        timestamp_microseconds: packet.timestamp,
                    });
                }
            }
            Ok(())
        })
    }
}

#[async_trait]
impl AndroidEmulatorScreenCapturing for AndroidEmulatorConnection {
    async fn screenshot(
        &self,
        format: AndroidEmulatorScreenPixelFormat,
        maximum_width: i64,
        maximum_height: i64,
        display: i64,
    ) -> TrailResult<AndroidEmulatorScreenFrame> {
        self.screenshot_within(format, maximum_width, maximum_height, display, self.timeout).await
    }

    fn screen_frames(
        &self,
        format: AndroidEmulatorScreenPixelFormat,
        maximum_width: i64,
        maximum_height: i64,
        display: i64,
        shared_memory_handle: Option<&str>,
        buffering: Buffering,
    ) -> ThrowingEventStream<AndroidEmulatorScreenFrame, TrailError> {
        let mut format = Self::image_format(format, maximum_width, maximum_height, display);
        if let Some(handle) = shared_memory_handle {
            format.transport = Some(proto::ImageTransport {
                channel: proto::image_transport::TransportChannel::Mmap.into(),
                handle: handle.to_owned(),
            });
        }
        let request = self.request(format, None);
        self.server_stream("streamScreenshot", buffering, |client, sender| async move {
            let mut images = allowing_frames(client).stream_screenshot(request).await?.into_inner();
            while let Some(image) = images.message().await? {
                sender.send(Self::frame(image, SystemTime::now()));
            }
            Ok(())
        })
    }
}

#[async_trait]
impl AndroidEmulatorInputting for AndroidEmulatorConnection {
    fn touch_panel(&self) -> Option<AndroidEmulatorTouchPanel> {
        self.touch_panel
    }

    fn has_hardware_keyboard(&self) -> bool {
        self.has_hardware_keyboard
    }

    async fn send_touch(&self, touches: &[AndroidEmulatorTouch], display: i64) -> TrailResult<()> {
        let event = proto::TouchEvent {
            display: clamped_i32(display),
            touches: touches
                .iter()
                .map(|touch| proto::Touch {
                    x: clamped_i32(touch.x),
                    y: clamped_i32(touch.y),
                    identifier: clamped_i32(touch.identifier),
                    pressure: clamped_i32(touch.pressure),
                    ..Default::default()
                })
                .collect(),
        };
        let request = self.request(event, self.timeout);
        self.invoke("sendTouch", self.timeout, |mut client| async move { client.send_touch(request).await }).await
    }

    async fn send_key(&self, key: AndroidEmulatorKey) -> TrailResult<()> {
        use proto::keyboard_event::KeyEventType;
        let mut event = proto::KeyboardEvent::default();
        match key {
            AndroidEmulatorKey::Press(name) => {
                event.event_type = KeyEventType::Keypress.into();
                event.key = name;
            }
            AndroidEmulatorKey::Down(name) => {
                event.event_type = KeyEventType::Keydown.into();
                event.key = name;
            }
            AndroidEmulatorKey::Up(name) => {
                event.event_type = KeyEventType::Keyup.into();
                event.key = name;
            }
            AndroidEmulatorKey::Text(text) => event.text = text,
        }
        let request = self.request(event, self.timeout);
        self.invoke("sendKey", self.timeout, |mut client| async move { client.send_key(request).await }).await
    }
}

#[async_trait]
impl AndroidEmulatorFoldControlling for AndroidEmulatorConnection {
    async fn hinge_angle(&self) -> TrailResult<f64> {
        let value = self.physical_model(PhysicalType::HingeAngle0, "getPhysicalModel.hinge").await?;
        value.value.unwrap_or_default().data.first().map(|angle| f64::from(*angle)).ok_or_else(|| {
            Self::unexpected("getPhysicalModel.hinge", &self.avd_name, "hinge_value_missing")
        })
    }

    async fn set_hinge_angle(&self, degrees: f64) -> TrailResult<()> {
        self.set_physical_model(PhysicalType::HingeAngle0, vec![degrees as f32], "setPhysicalModel.hinge").await
    }

    async fn posture(&self) -> TrailResult<Option<AndroidEmulatorPosture>> {
        let value = self.physical_model(PhysicalType::Posture, "getPhysicalModel.posture").await?;
        Ok(value
            .value
            .unwrap_or_default()
            .data
            .first()
            .and_then(|number| Self::posture_from_number(*number as i32)))
    }

    async fn set_posture(&self, posture: AndroidEmulatorPosture) -> TrailResult<()> {
        let posture = proto::Posture { value: Self::posture_value(posture).into() };
        let request = self.request(posture, self.timeout);
        self.invoke("setPosture", self.timeout, |mut client| async move { client.set_posture(request).await }).await
    }

    async fn rotation(&self) -> TrailResult<AndroidEmulatorRotation> {
        let value = self.physical_model(PhysicalType::Rotation, "getPhysicalModel.rotation").await?;
        Self::rotation_from(&value.value.unwrap_or_default().data, &self.avd_name)
    }

    async fn set_rotation(&self, rotation: AndroidEmulatorRotation) -> TrailResult<()> {
        let data = vec![rotation.x as f32, rotation.y as f32, rotation.z as f32];
        self.set_physical_model(PhysicalType::Rotation, data, "setPhysicalModel.rotation").await
    }

    fn posture_changes(&self) -> ThrowingEventStream<Option<AndroidEmulatorPosture>, TrailError> {
        let request = self.request((), None);
        self.server_stream("streamNotification", Buffering::Unbounded, |mut client, sender| async move {
            let mut notifications = client.stream_notification(request).await?.into_inner();
            while let Some(notification) = notifications.message().await? {
                let Some(proto::notification::Type::Posture(posture)) = notification.r#type else { continue };
                sender.send(Self::posture_from_number(posture.value));
            }
            Ok(())
        })
    }
}
