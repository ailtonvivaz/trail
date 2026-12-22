use async_trait::async_trait;
use serde_json::Value;
use trail_args::{Arg, arguments};
use trail_logging::{Area, LogValue, Logger};

use crate::environment::CommandEnvironment;
use crate::trail_command_output::encoded;
use crate::*;

static LOG: Logger = Logger::new(Area::Cli, "device-model");

arguments! {
    /// Describes the 3D model the daemon serves for a running foldable; with `--out`
    /// downloads it, checked against its size and sha256. The daemon finds the model on the Mac
    /// (Apple's iPhone Duo model in the active Xcode); the command never reads Xcode itself.
    pub struct DeviceModelCommand {
        device: String = Arg::argument().help("Device ID, short reference, exact name, or unique platform of a running device."),
        out: Option<String> = Arg::option().help("Write the model file to this path (USDZ for the iPhone Duo, the packed skin art for an Android fold)."),
        force: bool = Arg::flag().help("With --out: replace an existing destination file."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DeviceModelCommand {
    pub fn command() -> Command {
        Command::new("model")
            .about("Describe a foldable device's 3D model, or download it with --out.")
            .discussion("A device without a hinge fails capability_unavailable (reason device_not_foldable); a foldable whose model the Mac lacks fails capability_unavailable (reason model_unavailable).")
            .parses::<Self>()
    }
}

#[async_trait]
impl TrailRun for DeviceModelCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let destination = self
                .out
                .as_deref()
                .map(|path| absolute_output_path(path, &environment.current_directory()))
                .transpose()?;
            let model = with_progress(
                environment,
                self.json,
                "Resolving the device model…",
                environment.resolve_device_model(&self.device),
            )
            .await?;
            if let Some(destination) = &destination {
                let temporary = with_progress(
                    environment,
                    self.json,
                    "Downloading the device model…",
                    environment.download_device_model(&model),
                )
                .await?;
                let written: Operation = std::fs::read(&temporary)
                    .and_then(|data| environment.write_file(&data, destination, self.force))
                    .map_err(CommandError::from);
                if let Err(error) = std::fs::remove_file(&temporary) {
                    LOG.debug(
                        "Could not remove the downloaded device model staging file",
                        &[("path", LogValue::private(temporary.display())), ("error", LogValue::private(error))],
                    );
                }
                written?;
            }
            let written_to = destination.as_ref().map(|path| path.display().to_string());
            let mut result = encoded(&model)?;
            if let Value::Object(members) = &mut result {
                // The envelope names the device as the contract does.
                members.remove("deviceID");
                members.insert("deviceId".to_owned(), Value::from(model.device_id.as_str()));
                if let Some(path) = &written_to {
                    members.insert("outputPath".to_owned(), Value::from(path.as_str()));
                }
            }
            let mut lines = vec![
                format!("{} {} model for {}", raw(&model.kind), raw(&model.format), model.device_id),
                format!("Size: {} bytes", model.byte_count),
                format!("SHA-256: {}", model.sha256),
                format!("Source: {}", model.source_revision),
            ];
            if !model.variants.is_empty() {
                lines.push(format!("Variants: {}", model.variants.join(", ")));
            }
            if let Some(path) = &written_to {
                lines.push(format!("Written to {path}"));
            }
            output.success("devices.model", &result, self.json, &lines.join("\n"))
        }
        .await;
        output.finish("devices.model", self.json, outcome)
    }
}
