use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_base::this_host;

use crate::environment::CommandEnvironment;
use crate::*;

arguments! {
    /// "Use over Wi-Fi" for a device on a USB cable.
    pub struct DeviceWifiCommand {
        device: String = Arg::argument().help("Device ID, short reference or exact name of a physical device on a USB cable."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DeviceWifiCommand {
    pub fn command() -> Command {
        Command::new("wifi")
            .about("Use a physical device over Wi-Fi: turn its wireless connection on through the USB cable.")
            .discussion(concat!("Android: turns wireless debugging on through the cable and waits for the device's network route; no QR code and no code to type. iPhone and iPad: turns on the switches that let ", this_host!(), " reach the device over Wi-Fi (Finder's \"Show this iPhone when on Wi-Fi\" and Xcode's \"Connect via network\") and returns once they are on; the route appears when the device announces itself on the network. The setting stays on afterwards."))
            .parses::<Self>()
    }
}

arguments! {
    pub struct DeviceConnectCommand {
        address: String = Arg::argument().help("ipv4:port or [ipv6]:port from the device's Wireless debugging screen."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DeviceConnectCommand {
    pub fn command() -> Command {
        Command::new("connect")
            .about("Connect a paired physical Android device over Wi-Fi at its IP address and port.")
            .discussion("Use the \"IP address & Port\" its Wireless debugging screen shows (ipv4:port or [ipv6]:port); the port changes every time wireless debugging is turned on. If macOS refuses (adb_local_network_denied), allow Local Network for Trail in System Settings.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct DeviceDisconnectCommand {
        address: Option<String> = Arg::argument().help("ipv4:port or [ipv6]:port of the route to drop."),
        device: Option<String> = Arg::option().help("Device ID, short reference or exact name: drop every Wi-Fi route of that device."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DeviceDisconnectCommand {
    pub fn command() -> Command {
        Command::new("disconnect")
            .about("Drop the Wi-Fi route of a physical Android device.")
            .discussion("Give either the route's <ip:port> or --device <id> to drop every Wi-Fi route of that device. The device stays paired and a USB route stays; connect again with `trail devices connect <ip:port>` or `trail devices wifi <device>`.")
            .parses::<Self>()
    }
}

#[async_trait]
impl TrailRun for DeviceWifiCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result = with_progress(
                environment,
                self.json,
                "Turning on Wi-Fi…",
                environment.pairing().use_over_wifi(&self.device),
            )
            .await?;
            let human = result.device_id.as_ref().map_or_else(
                || "The device's Wi-Fi is on. The setting stays on in the device.".to_owned(),
                |device| format!("{device} is set up for Wi-Fi. The setting stays on in the device."),
            );
            output.success("devices.wifi", &result, self.json, &human)
        }
        .await;
        output.finish("devices.wifi", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DeviceConnectCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result = with_progress(
                environment,
                self.json,
                "Connecting over Wi-Fi…",
                environment.pairing().connect(&self.address),
            )
            .await?;
            let human = result.device_id.as_ref().map_or_else(
                || "Connected over Wi-Fi.".to_owned(),
                |device| format!("{device} is connected over Wi-Fi."),
            );
            output.success("devices.connect", &result, self.json, &human)
        }
        .await;
        output.finish("devices.connect", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DeviceDisconnectCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        if self.address.is_none() == self.device.is_none() {
            return Err(CommandFailure::Usage("Give either <ip:port> or --device <id>.".to_owned()));
        }
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            if let Some(address) = &self.address {
                let result = environment.pairing().disconnect(address).await?;
                let human = format!("Wi-Fi route {address} dropped.");
                return output.success("devices.disconnect", &result, self.json, &human);
            }
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.pairing().disconnect_device(&selected).await?;
            let human = format!("Wi-Fi of {} disconnected.", result.device_id.as_deref().unwrap_or(&selected));
            output.success("devices.disconnect", &result, self.json, &human)
        }
        .await;
        output.finish("devices.disconnect", self.json, outcome)
    }
}
