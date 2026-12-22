//! An `EmulatorController` on an ephemeral loopback port that records what it is asked.

use std::collections::BTreeMap;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use futures_util::{Stream, StreamExt, stream};
use tokio::net::TcpListener;
use tokio_stream::wrappers::TcpListenerStream;
use tonic::transport::Server;
use tonic::{Request, Response, Status};
use trail_base::OwnedTask;

use crate::AndroidEmulatorControlEndpoint;
use crate::proto::emulator_controller_server::{EmulatorController, EmulatorControllerServer};
use crate::proto::*;

pub const TOKEN: &str = "test-token";

/// What the fake answers and what it was asked.
#[derive(Default)]
pub struct Script {
    /// Every call, as `method request`.
    pub calls: Mutex<Vec<String>>,
    /// `getGps` never answers.
    pub hang_gps: AtomicBool,
    /// The status of every sensor and physical model value.
    pub value_status: Mutex<i32>,
    pub values: Mutex<Vec<f32>>,
    /// The messages of each stream; the stream then stays open unless `end_streams_with` is set.
    pub images: Mutex<Vec<Image>>,
    pub notifications: Mutex<Vec<Notification>>,
    pub log_lines: Mutex<Vec<String>>,
    pub audio: Mutex<Vec<AudioPacket>>,
    pub end_streams_with: Mutex<Option<tonic::Code>>,
    pub connections: AtomicUsize,
}

pub struct FakeEmulator {
    pub script: Arc<Script>,
    pub port: u16,
    _server: OwnedTask<()>,
}

impl FakeEmulator {
    pub async fn start() -> Self {
        let script = Arc::new(Script::default());
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("loopback has a free port");
        let port = listener.local_addr().expect("a bound listener has an address").port();
        let accepted = script.clone();
        let incoming = TcpListenerStream::new(listener).inspect(move |_| {
            accepted.connections.fetch_add(1, Ordering::SeqCst);
        });
        let service = EmulatorControllerServer::new(Controller(script.clone()));
        let server = OwnedTask::spawn(async move {
            Server::builder().add_service(service).serve_with_incoming(incoming).await.expect("the fake serves");
        });
        Self { script, port, _server: server }
    }

    pub fn endpoint(&self) -> AndroidEmulatorControlEndpoint {
        endpoint(self.port, Some(TOKEN))
    }

    pub fn calls(&self) -> Vec<String> {
        self.script.calls.lock().unwrap().clone()
    }
}

pub fn endpoint(port: u16, token: Option<&str>) -> AndroidEmulatorControlEndpoint {
    let text = format!(
        "avd.id=Example_AVD\ngrpc.port={port}\ngrpc.token={}\n",
        token.unwrap_or_default()
    );
    trail_android::emulator::endpoint::parse_discovery_file(&text, "pid_1.ini").expect("a complete discovery file")
}

struct Controller(Arc<Script>);

type Streamed<T> = Pin<Box<dyn Stream<Item = Result<T, Status>> + Send>>;

impl Controller {
    fn record<T: std::fmt::Debug>(&self, method: &str, request: &Request<T>) -> Result<(), Status> {
        let authorization = request.metadata().get("authorization").and_then(|value| value.to_str().ok());
        if authorization != Some(&format!("Bearer {TOKEN}")) {
            return Err(Status::unauthenticated("missing token"));
        }
        self.0.calls.lock().unwrap().push(format!("{method} {:?}", request.get_ref()));
        Ok(())
    }

    fn streamed<T: Send + 'static>(&self, messages: Vec<T>) -> Response<Streamed<T>> {
        let messages = stream::iter(messages.into_iter().map(Ok));
        Response::new(match *self.0.end_streams_with.lock().unwrap() {
            Some(code) => Box::pin(messages.chain(stream::iter([Err(Status::new(code, "gone"))]))),
            None => Box::pin(messages.chain(stream::pending())),
        })
    }
}

#[tonic::async_trait]
impl EmulatorController for Controller {
    async fn set_environment(&self, request: Request<Environment>) -> Result<Response<()>, Status> {
        self.record("setEnvironment", &request)?;
        Ok(Response::new(()))
    }

    async fn get_environment(&self, request: Request<()>) -> Result<Response<Environment>, Status> {
        self.record("getEnvironment", &request)?;
        let environment = BTreeMap::from([("scene".to_owned(), "room".to_owned())]);
        Ok(Response::new(Environment { environment }))
    }

    async fn get_host_cameras(&self, request: Request<()>) -> Result<Response<CameraList>, Status> {
        self.record("getHostCameras", &request)?;
        let camera = Camera { display_name: "Example Camera".into(), id: "camera-1".into() };
        Ok(Response::new(CameraList { cameras: vec![camera] }))
    }

    async fn get_gps(&self, request: Request<()>) -> Result<Response<GpsState>, Status> {
        self.record("getGps", &request)?;
        if self.0.hang_gps.load(Ordering::SeqCst) {
            std::future::pending::<()>().await;
        }
        Ok(Response::new(GpsState { latitude: 1.5, longitude: -2.5, ..Default::default() }))
    }

    async fn send_key(&self, request: Request<KeyboardEvent>) -> Result<Response<()>, Status> {
        self.record("sendKey", &request)?;
        Ok(Response::new(()))
    }

    async fn send_touch(&self, request: Request<TouchEvent>) -> Result<Response<()>, Status> {
        self.record("sendTouch", &request)?;
        Ok(Response::new(()))
    }

    async fn get_screenshot(&self, request: Request<ImageFormat>) -> Result<Response<Image>, Status> {
        self.record("getScreenshot", &request)?;
        let image = self.0.images.lock().unwrap().first().cloned();
        image.map(Response::new).ok_or_else(|| Status::internal("no image scripted"))
    }

    type streamScreenshotStream = Streamed<Image>;

    async fn stream_screenshot(
        &self,
        request: Request<ImageFormat>,
    ) -> Result<Response<Self::streamScreenshotStream>, Status> {
        self.record("streamScreenshot", &request)?;
        Ok(self.streamed(self.0.images.lock().unwrap().clone()))
    }

    async fn set_physical_model(&self, request: Request<PhysicalModelValue>) -> Result<Response<()>, Status> {
        self.record("setPhysicalModel", &request)?;
        Ok(Response::new(()))
    }

    async fn get_physical_model(
        &self,
        request: Request<PhysicalModelValue>,
    ) -> Result<Response<PhysicalModelValue>, Status> {
        self.record("getPhysicalModel", &request)?;
        Ok(Response::new(PhysicalModelValue {
            status: *self.0.value_status.lock().unwrap(),
            value: Some(ParameterValue { data: self.0.values.lock().unwrap().clone() }),
            ..request.into_inner()
        }))
    }

    type streamNotificationStream = Streamed<Notification>;

    async fn stream_notification(
        &self,
        request: Request<()>,
    ) -> Result<Response<Self::streamNotificationStream>, Status> {
        self.record("streamNotification", &request)?;
        Ok(self.streamed(self.0.notifications.lock().unwrap().clone()))
    }

    async fn set_posture(&self, request: Request<Posture>) -> Result<Response<()>, Status> {
        self.record("setPosture", &request)?;
        Ok(Response::new(()))
    }

    async fn set_gps(&self, request: Request<GpsState>) -> Result<Response<()>, Status> {
        self.record("setGps", &request)?;
        Ok(Response::new(()))
    }

    async fn send_fingerprint(&self, request: Request<Fingerprint>) -> Result<Response<()>, Status> {
        self.record("sendFingerprint", &request)?;
        Ok(Response::new(()))
    }

    async fn get_sensor(&self, request: Request<SensorValue>) -> Result<Response<SensorValue>, Status> {
        self.record("getSensor", &request)?;
        Ok(Response::new(SensorValue {
            status: *self.0.value_status.lock().unwrap(),
            value: Some(ParameterValue { data: self.0.values.lock().unwrap().clone() }),
            ..request.into_inner()
        }))
    }

    async fn set_sensor(&self, request: Request<SensorValue>) -> Result<Response<()>, Status> {
        self.record("setSensor", &request)?;
        Ok(Response::new(()))
    }

    type streamSensorStream = Streamed<SensorValue>;

    async fn stream_sensor(&self, _: Request<SensorValue>) -> Result<Response<Self::streamSensorStream>, Status> {
        Err(Status::unimplemented("streamSensor"))
    }

    type streamPhysicalModelStream = Streamed<PhysicalModelValue>;

    async fn stream_physical_model(
        &self,
        _: Request<PhysicalModelValue>,
    ) -> Result<Response<Self::streamPhysicalModelStream>, Status> {
        Err(Status::unimplemented("streamPhysicalModel"))
    }

    type streamLogcatStream = Streamed<LogMessage>;

    async fn stream_logcat(&self, request: Request<LogMessage>) -> Result<Response<Self::streamLogcatStream>, Status> {
        self.record("streamLogcat", &request)?;
        let lines = self.0.log_lines.lock().unwrap().clone();
        let messages = lines.into_iter().map(|contents| LogMessage { contents, ..Default::default() }).collect();
        Ok(self.streamed(messages))
    }

    type streamAudioStream = Streamed<AudioPacket>;

    async fn stream_audio(&self, request: Request<AudioFormat>) -> Result<Response<Self::streamAudioStream>, Status> {
        self.record("streamAudio", &request)?;
        Ok(self.streamed(self.0.audio.lock().unwrap().clone()))
    }

    async fn get_status(&self, request: Request<()>) -> Result<Response<EmulatorStatus>, Status> {
        self.record("getStatus", &request)?;
        Ok(Response::new(EmulatorStatus {
            version: "37.2".into(),
            uptime: 1_000,
            booted: true,
            heartbeat: 7,
            ..Default::default()
        }))
    }
}
