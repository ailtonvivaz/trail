use crate::environment::CommandEnvironment;
use crate::*;
use async_trait::async_trait;
use trail_api as api;
use trail_args::{Arg, arg_enum, arguments};
use trail_client::{TrailClientError, TrailClientErrorCode};

const ACCESS_KEY_VARIABLE: &str = "TRAIL_APPIUM_ACCESS_KEY";

arg_enum! {
    pub enum AppiumPlatformValue {
        Ios = "ios",
        Android = "android",
    }
}

arg_enum! {
    pub enum AppiumKindValue {
        Physical = "physical",
        Simulator = "simulator",
        Emulator = "emulator",
    }
}

pub struct AppiumCommand;

impl AppiumCommand {
    pub fn command() -> Command {
        Command::new("appium")
            .about("Save the devices an Appium server provides, then use them like any other device.")
            .subcommand(
                Command::new("server")
                    .about("Saved Appium servers.")
                    .subcommand(
                        Command::new("add")
                            .about("Save a server. The access key is typed, or read from TRAIL_APPIUM_ACCESS_KEY.")
                            .parses::<AppiumServerAdd>(),
                    )
                    .subcommand(Command::new("list").about("List saved servers.").parses::<AppiumServerList>())
                    .subcommand(
                        Command::new("remove")
                            .about("Remove a server that no saved device uses.")
                            .parses::<AppiumServerRemove>(),
                    )
                    .subcommand(
                        Command::new("check")
                            .about("Check that a saved server answers. Opens no session.")
                            .parses::<AppiumServerCheckCommand>(),
                    ),
            )
            .subcommand(
                Command::new("device")
                    .about("Saved devices of those servers. Start one with `trail devices start`.")
                    .subcommand(
                        Command::new("add")
                            .about("Save a device of a saved server. Opens no session.")
                            .parses::<AppiumDeviceAdd>(),
                    )
                    .subcommand(
                        Command::new("list")
                            .about("List saved devices and their open sessions.")
                            .parses::<AppiumDeviceList>(),
                    )
                    .subcommand(
                        Command::new("remove").about("Remove a device that is off.").parses::<AppiumDeviceRemove>(),
                    ),
            )
    }
}

arguments! {
    pub struct AppiumServerAdd {
        name: String = Arg::argument().help("Name you give the server."),
        url: String = Arg::option().help("Server address, without a user name or key in it."),
        username: Option<String> = Arg::option().help("User name, when the server asks for one. The access key is typed next."),
        allow_plain_http: bool = Arg::flag().help("Accept http to an address outside this computer and its network."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

/// The key never comes from an argument, which the shell and the process list would keep.
fn access_key(environment: &dyn CommandEnvironment) -> Result<String, TrailClientError> {
    if let Some(key) = environment.variable(ACCESS_KEY_VARIABLE).filter(|key| !key.is_empty()) {
        return Ok(key);
    }
    environment.pairing().read_secret("Access key: ")?.filter(|key| !key.is_empty()).ok_or_else(|| {
        TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            "No access key. Type it at the prompt, or set TRAIL_APPIUM_ACCESS_KEY.",
        )
    })
}

#[async_trait]
impl TrailRun for AppiumServerAdd {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "appium.server.add";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let access_key = match self.username {
                Some(_) => Some(access_key(environment)?),
                None => None,
            };
            let request = api::AddAppiumServerRequest {
                name: self.name.clone(),
                url: self.url.clone(),
                username: self.username.clone(),
                access_key,
                allow_plain_http: self.allow_plain_http.then_some(true),
            };
            let result = environment.add_appium_server(request).await?;
            output.success(COMMAND, &result, self.json, &format!("Saved {}.", self.name))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

arguments! {
    pub struct AppiumServerList {
        json: bool = Arg::flag().help(help::JSON),
    }
}

#[async_trait]
impl TrailRun for AppiumServerList {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "appium.server.list";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result = environment.appium_servers().await?;
            output.success(COMMAND, &result, self.json, &trail_client_models::appium_servers_summary(&result))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

arguments! {
    pub struct AppiumServerRemove {
        name: String = Arg::argument().help("Saved server name."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

#[async_trait]
impl TrailRun for AppiumServerRemove {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "appium.server.remove";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result = environment.remove_appium_server(&self.name).await?;
            output.success(COMMAND, &result, self.json, &format!("Removed {}.", self.name))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

arguments! {
    pub struct AppiumServerCheckCommand {
        name: String = Arg::argument().help("Saved server name."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

#[async_trait]
impl TrailRun for AppiumServerCheckCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "appium.server.check";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result = environment.check_appium_server(&self.name).await?;
            let text = trail_client_models::appium_server_check_summary(&self.name, &result);
            output.success(COMMAND, &result, self.json, &text)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

arguments! {
    pub struct AppiumDeviceAdd {
        name: String = Arg::argument().help("Name you give the device; select it by this name."),
        server: String = Arg::option().help("Saved server name."),
        platform: AppiumPlatformValue = Arg::option().help("ios or android."),
        kind: AppiumKindValue = Arg::option().help("physical, simulator or emulator."),
        model: Option<String> = Arg::option().help("Model name the server knows."),
        os_version: Option<String> = Arg::option().help("System version."),
        app: Option<String> = Arg::option().help("App to install, as the server takes it (an address or an identifier)."),
        capabilities: Option<String> = Arg::option().help("Extra capabilities as a JSON object, sent as they are."),
        idle_limit: Option<i64> = Arg::option().help("Seconds without a command before the session ends (30 to 3600, default 300)."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

fn extra_capabilities(
    text: Option<&str>,
) -> Result<Option<std::collections::BTreeMap<String, serde_json::Value>>, TrailClientError> {
    text.map(|text| {
        serde_json::from_str(text).map_err(|_| {
            // The text may hold something private, so the error does not repeat it.
            TrailClientError::new(TrailClientErrorCode::InvalidArgument, "--capabilities must be a JSON object.")
        })
    })
    .transpose()
}

#[async_trait]
impl TrailRun for AppiumDeviceAdd {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "appium.device.add";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let request = api::AddAppiumDeviceRequest {
                name: self.name.clone(),
                server: self.server.clone(),
                platform: match self.platform {
                    AppiumPlatformValue::Ios => api::DevicePlatform::Ios,
                    AppiumPlatformValue::Android => api::DevicePlatform::Android,
                },
                environment: match self.kind {
                    AppiumKindValue::Physical => api::DeviceEnvironment::Physical,
                    AppiumKindValue::Simulator => api::DeviceEnvironment::Simulator,
                    AppiumKindValue::Emulator => api::DeviceEnvironment::Emulator,
                },
                model: self.model.clone(),
                os_version: self.os_version.clone(),
                app: self.app.clone(),
                capabilities: extra_capabilities(self.capabilities.as_deref())?,
                idle_limit_seconds: self.idle_limit,
            };
            let result = environment.add_appium_device(request).await?;
            output.success(COMMAND, &result, self.json, &format!("Saved {}.", self.name))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

arguments! {
    pub struct AppiumDeviceList {
        json: bool = Arg::flag().help(help::JSON),
    }
}

#[async_trait]
impl TrailRun for AppiumDeviceList {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "appium.device.list";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result = environment.appium_devices().await?;
            output.success(COMMAND, &result, self.json, &trail_client_models::appium_devices_summary(&result))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

arguments! {
    pub struct AppiumDeviceRemove {
        device: String = Arg::argument().help(help::DEVICE_SELECTOR),
        json: bool = Arg::flag().help(help::JSON),
    }
}

#[async_trait]
impl TrailRun for AppiumDeviceRemove {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "appium.device.remove";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result = environment.remove_appium_device(&self.device).await?;
            output.success(COMMAND, &result, self.json, &format!("Removed {}.", self.device))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}
