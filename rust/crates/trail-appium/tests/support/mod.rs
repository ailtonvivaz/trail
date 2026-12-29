//! An Appium server inside the test process: it records each request and answers like the drivers.

use std::sync::{Arc, Mutex, PoisonError};

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Notify;
use trail_appium::{AppiumDevice, AppiumHost, AppiumRegistry, NewAppiumDevice, NewAppiumServer, Secret};
use trail_base::{DeviceEnvironment, DevicePlatform, SharedClock};

pub const APP: &str = "com.example.app";
pub const KEY: &str = "not-a-real-key";

#[derive(Debug, Clone)]
pub struct Request {
    pub method: String,
    pub path: String,
    pub authorization: Option<String>,
    pub body: Value,
}

pub enum Reply {
    Value(Value),
    Error(u16, &'static str, String),
    /// The request is read and never answered.
    Silence,
    /// The connection closes without an answer.
    Hangup,
    /// An answer from something in front of the server, with no WebDriver body.
    Gateway(u16),
}

type Answer = Box<dyn Fn(&Request) -> Option<Reply> + Send>;

#[derive(Default)]
pub struct Behavior {
    pub ios: bool,
    pub source: String,
    pub front: String,
    pub alert: bool,
    /// Where the focused element is, in driver units: left, top, width, height.
    pub focused: (f64, f64, f64, f64),
    /// What the field shows after each write; then, the text as it was written.
    pub shown: std::collections::VecDeque<&'static str>,
    pub written: String,
    /// Answers given before the default ones, by method and the end of the path.
    pub overrides: Vec<(&'static str, &'static str, Answer)>,
}

#[derive(Clone)]
pub struct FakeAppium {
    pub url: String,
    pub behavior: Arc<Mutex<Behavior>>,
    requests: Arc<Mutex<Vec<Request>>>,
    received: Arc<Notify>,
}

fn locked<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl FakeAppium {
    pub async fn start(ios: bool) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let behavior = Behavior {
            ios,
            source: if ios { IOS_SOURCE.to_owned() } else { ANDROID_SOURCE.to_owned() },
            front: APP.to_owned(),
            ..Behavior::default()
        };
        let server = Self {
            url,
            behavior: Arc::new(Mutex::new(behavior)),
            requests: Arc::default(),
            received: Arc::new(Notify::new()),
        };
        let accepting = server.clone();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(accepting.clone().serve(stream));
            }
        });
        server
    }

    pub fn requests(&self) -> Vec<Request> {
        locked(&self.requests).clone()
    }

    pub fn count(&self, method: &str, path_end: &str) -> usize {
        locked(&self.requests).iter().filter(|r| r.method == method && r.path.ends_with(path_end)).count()
    }

    pub async fn wait_for(&self, method: &str, path_end: &str, count: usize) {
        loop {
            let received = self.received.notified();
            if self.count(method, path_end) >= count {
                return;
            }
            received.await;
        }
    }

    pub fn answer(
        &self,
        method: &'static str,
        path_end: &'static str,
        answer: impl Fn(&Request) -> Option<Reply> + Send + 'static,
    ) {
        locked(&self.behavior).overrides.push((method, path_end, Box::new(answer)));
    }

    async fn serve(self, mut stream: TcpStream) {
        let mut buffer = Vec::new();
        loop {
            let Some(request) = read_request(&mut stream, &mut buffer).await else { return };
            let reply = self.reply(&request);
            locked(&self.requests).push(request);
            self.received.notify_waiters();
            let (status, body) = match reply {
                Reply::Value(value) => (200, json!({ "value": value })),
                Reply::Error(status, error, message) => {
                    (status, json!({ "value": { "error": error, "message": message } }))
                }
                Reply::Silence => std::future::pending().await,
                Reply::Hangup => return,
                Reply::Gateway(status) => (status, Value::Null),
            };
            let body = body.to_string();
            let head = format!(
                "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n",
                body.len()
            );
            if stream.write_all(format!("{head}{body}").as_bytes()).await.is_err() {
                return;
            }
        }
    }

    fn reply(&self, request: &Request) -> Reply {
        let mut behavior = locked(&self.behavior);
        for (method, end, answer) in &behavior.overrides {
            if request.method == *method
                && request.path.ends_with(end)
                && let Some(reply) = answer(request)
            {
                return reply;
            }
        }
        // Appium 4 refuses a POST without a JSON object.
        if request.method == "POST" && !request.body.is_object() {
            return Reply::Error(400, "invalid argument", "no body".into());
        }
        let ios = behavior.ios;
        let path = request.path.as_str();
        match request.method.as_str() {
            "POST" if path == "/session" => Reply::Value(json!({ "sessionId": "session-1" })),
            "DELETE" => Reply::Value(Value::Null),
            "GET" if path == "/status" => Reply::Value(json!({ "ready": true })),
            "GET" if path.ends_with("/screenshot") => {
                let (width, height) = if ios { (1170, 2532) } else { (1080, 2400) };
                Reply::Value(STANDARD.encode(png(width, height)).into())
            }
            "GET" if path.ends_with("/window/rect") => {
                Reply::Value(json!({ "x": 0, "y": 0, "width": 390, "height": 844 }))
            }
            "GET" if path.ends_with("/source") => Reply::Value(behavior.source.clone().into()),
            "GET" if path.ends_with("/alert/text") => {
                if behavior.alert {
                    Reply::Value("Allow?".into())
                } else {
                    Reply::Error(404, "no such alert", "none".into())
                }
            }
            "GET" if path.ends_with("/element/active") => {
                Reply::Value(json!({ "element-6066-11e4-a52e-4f735466cecf": "field-1" }))
            }
            "GET" if path.ends_with("/element/field-1/text") => {
                let written = behavior.written.clone();
                Reply::Value(behavior.shown.pop_front().map_or(written, str::to_owned).into())
            }
            "POST" if path.ends_with("/element/field-1/value") => {
                behavior.written = request.body["text"].as_str().unwrap_or_default().to_owned();
                Reply::Value(Value::Null)
            }
            "GET" if path.ends_with("/rect") => {
                let (x, y, width, height) = behavior.focused;
                Reply::Value(json!({ "x": x, "y": y, "width": width, "height": height }))
            }
            "POST" if path.ends_with("/execute/sync") => match request.body["script"].as_str() {
                Some("mobile: activeAppInfo") => Reply::Value(json!({ "bundleId": behavior.front })),
                Some("mobile: getCurrentPackage") => Reply::Value(behavior.front.clone().into()),
                Some("mobile: isAppInstalled") => Reply::Value(true.into()),
                Some("mobile: getDisplayDensity") => Reply::Value(420.into()),
                _ => Reply::Value(Value::Null),
            },
            "POST" => Reply::Value(Value::Null),
            _ => Reply::Error(404, "unknown command", "not served".into()),
        }
    }
}

async fn read_request(stream: &mut TcpStream, buffer: &mut Vec<u8>) -> Option<Request> {
    loop {
        if let Some(head_end) = buffer.windows(4).position(|w| w == b"\r\n\r\n") {
            let head = String::from_utf8_lossy(&buffer[..head_end]).into_owned();
            let header = |name: &str| {
                head.lines().find_map(|line| {
                    let (key, value) = line.split_once(':')?;
                    key.eq_ignore_ascii_case(name).then(|| value.trim().to_owned())
                })
            };
            let length: usize = header("content-length").and_then(|v| v.parse().ok()).unwrap_or(0);
            if buffer.len() >= head_end + 4 + length {
                let mut words = head.split_whitespace();
                let method = words.next()?.to_owned();
                let path = words.next()?.to_owned();
                let body = serde_json::from_slice(&buffer[head_end + 4..head_end + 4 + length]).unwrap_or(Value::Null);
                let authorization = header("authorization");
                buffer.drain(..head_end + 4 + length);
                return Some(Request { method, path, authorization, body });
            }
        }
        let mut chunk = [0; 4096];
        let read = stream.read(&mut chunk).await.ok()?;
        if read == 0 {
            return None;
        }
        buffer.extend_from_slice(&chunk[..read]);
    }
}

/// A PNG header of this size, which is all the connector reads of a picture.
fn png(width: u32, height: u32) -> Vec<u8> {
    let mut bytes = vec![137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13];
    bytes.extend_from_slice(b"IHDR");
    bytes.extend_from_slice(&width.to_be_bytes());
    bytes.extend_from_slice(&height.to_be_bytes());
    bytes
}

/// A data folder with one server, pointing at `server`, and one virtual device of `platform`.
pub struct Fixture {
    /// Removed when the fixture goes.
    pub _directory: tempfile::TempDir,
    pub registry: Arc<AppiumRegistry>,
    pub device: AppiumDevice,
}

pub fn new_device(name: &str, platform: DevicePlatform) -> NewAppiumDevice {
    NewAppiumDevice {
        name: name.to_owned(),
        server: "local".to_owned(),
        platform,
        environment: match platform {
            DevicePlatform::Ios => DeviceEnvironment::Simulator,
            DevicePlatform::Android => DeviceEnvironment::Emulator,
        },
        model: Some("Example Phone".to_owned()),
        os_version: Some("17".to_owned()),
        app: Some("https://example.com/app.zip".to_owned()),
        capabilities: serde_json::Map::new(),
        idle_limit_seconds: None,
    }
}

impl Fixture {
    pub fn new(server: &FakeAppium, platform: DevicePlatform) -> Self {
        let directory = tempfile::tempdir().unwrap();
        let registry = Arc::new(AppiumRegistry::new(directory.path()));
        registry
            .add_server(NewAppiumServer {
                name: "local".to_owned(),
                url: server.url.clone(),
                username: Some("ada".to_owned()),
                access_key: Some(Secret::new(KEY)),
                allow_plain_http: false,
            })
            .unwrap();
        let device = registry.add_device(new_device("Ada", platform)).unwrap();
        Self { _directory: directory, registry, device }
    }

    pub fn host(&self, clock: SharedClock) -> Arc<AppiumHost> {
        AppiumHost::new(self.registry.clone(), clock)
    }
}

pub const IOS_SOURCE: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<AppiumAUT>
  <XCUIElementTypeApplication type="XCUIElementTypeApplication" name="Example App" label="Example App" enabled="true" visible="true" x="0" y="0" width="390" height="844">
    <XCUIElementTypeWindow type="XCUIElementTypeWindow" enabled="true" visible="true" x="0" y="0" width="390" height="844">
      <XCUIElementTypeTextField type="XCUIElementTypeTextField" name="name-field" label="Name" value="Your name" placeholderValue="Your name" enabled="true" visible="true" x="20" y="100" width="350" height="44"/>
      <XCUIElementTypeButton type="XCUIElementTypeButton" name="continue-button" label="Continue" enabled="true" visible="true" x="20" y="200" width="350" height="44"/>
      <XCUIElementTypeButton type="XCUIElementTypeButton" name="hidden" label="Hidden" enabled="true" visible="false" x="20" y="900" width="350" height="44"/>
      <XCUIElementTypeButton type="XCUIElementTypeButton" name="unseen-button" label="Unseen" enabled="true" visible="false" x="20" y="300" width="350" height="44"/>
    </XCUIElementTypeWindow>
  </XCUIElementTypeApplication>
</AppiumAUT>"#;

pub const IOS_ALERT_SOURCE: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<AppiumAUT>
  <XCUIElementTypeApplication type="XCUIElementTypeApplication" name="SpringBoard" label=" " enabled="true" visible="true" x="0" y="0" width="390" height="844">
    <XCUIElementTypeWindow type="XCUIElementTypeWindow" enabled="true" visible="true" x="0" y="0" width="390" height="844">
      <XCUIElementTypeAlert type="XCUIElementTypeAlert" name="Allow?" label="Allow?" enabled="true" visible="true" x="60" y="300" width="270" height="200">
        <XCUIElementTypeButton type="XCUIElementTypeButton" name="Allow" label="Allow" enabled="true" visible="true" x="200" y="440" width="120" height="44"/>
      </XCUIElementTypeAlert>
    </XCUIElementTypeWindow>
  </XCUIElementTypeApplication>
</AppiumAUT>"#;

pub const ANDROID_SOURCE: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<hierarchy index="0" class="hierarchy" rotation="0" width="1080" height="2400">
  <android.widget.FrameLayout class="android.widget.FrameLayout" package="com.example.app" enabled="true" bounds="[0,0][1080,2400]">
    <android.widget.EditText class="android.widget.EditText" package="com.example.app" resource-id="com.example.app:id/name" text="Your name" hint="Your name" enabled="true" bounds="[53,263][1028,379]"/>
    <android.widget.Button class="android.widget.Button" package="com.example.app" resource-id="com.example.app:id/continue" text="Continue" enabled="true" bounds="[53,525][1028,641]"/>
  </android.widget.FrameLayout>
</hierarchy>"#;

pub const ANDROID_ALERT_SOURCE: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<hierarchy index="0" class="hierarchy" rotation="0" width="1080" height="2400">
  <android.widget.FrameLayout class="android.widget.FrameLayout" package="com.google.android.permissioncontroller" enabled="true" bounds="[0,0][1080,2400]">
    <android.widget.Button class="android.widget.Button" package="com.google.android.permissioncontroller" resource-id="com.android.permissioncontroller:id/permission_allow_button" text="Allow" enabled="true" bounds="[263,1313][815,1444]"/>
  </android.widget.FrameLayout>
</hierarchy>"#;
