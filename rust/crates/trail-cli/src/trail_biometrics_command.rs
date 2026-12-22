use async_trait::async_trait;
use serde::Serialize;
use trail_api as api;
use trail_args::{Arg, arguments};
use trail_client_models::{
    BiometricEnrollmentResult, BiometricModality, BiometricPromptPurpose, BiometricPromptResult,
};

use crate::environment::CommandEnvironment;
use crate::*;

pub struct BiometricsCommand;

impl BiometricsCommand {
    pub fn command() -> Command {
        Command::new("biometrics")
            .about("Inspect or control device biometrics.")
            .subcommand(BiometricsCommandPrompt::command())
            .subcommand(BiometricsCommandEnrollment::command())
            .subcommand(BiometricsCommandEnroll::command())
            .subcommand(BiometricsCommandUnenroll::command())
            .subcommand(BiometricsCommandMatch::command())
            .subcommand(BiometricsCommandNonMatch::command())
    }
}

arguments! {
    pub struct BiometricsCommandPrompt {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BiometricsCommandPrompt {
    pub fn command() -> Command {
        Command::new("prompt").about("Detect the active biometric prompt.").parses::<Self>()
    }
}

arguments! {
    pub struct BiometricsCommandEnrollment {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BiometricsCommandEnrollment {
    pub fn command() -> Command {
        Command::new("enrollment").about("Read biometric enrollment.").parses::<Self>()
    }
}

arguments! {
    pub struct BiometricsCommandEnroll {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BiometricsCommandEnroll {
    pub fn command() -> Command {
        Command::new("enroll").about("Enable biometric enrollment and confirm it.").parses::<Self>()
    }
}

arguments! {
    pub struct BiometricsCommandUnenroll {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BiometricsCommandUnenroll {
    pub fn command() -> Command {
        Command::new("unenroll").about("Disable biometric enrollment and confirm it.").parses::<Self>()
    }
}

arguments! {
    pub struct BiometricsCommandMatch {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BiometricsCommandMatch {
    pub fn command() -> Command {
        Command::new("match").about("Publish a matching biometric response.").parses::<Self>()
    }
}

arguments! {
    pub struct BiometricsCommandNonMatch {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BiometricsCommandNonMatch {
    pub fn command() -> Command {
        Command::new("non-match").about("Publish a non-matching biometric response.").parses::<Self>()
    }
}

/// "Touch ID enrolled." (or "Fingerprint enrolled." on Android) when the daemon names the sensor,
/// "Biometrics enrolled." otherwise.
fn enrollment_text(result: &BiometricEnrollmentResult) -> String {
    let name = match result.sensor {
        Some(BiometricModality::Face) => "Face ID",
        Some(BiometricModality::Fingerprint) if result.device_id.starts_with("android-") => "Fingerprint",
        Some(BiometricModality::Fingerprint) => "Touch ID",
        Some(BiometricModality::Iris) => "Optic ID",
        Some(BiometricModality::Unknown | BiometricModality::None) | None => "Biometrics",
    };
    let state = if result.enrolled { "enrolled" } else { "not enrolled" };
    format!("{name} {state}.")
}

fn prompt_text(result: &BiometricPromptResult) -> String {
    if !result.active {
        return "No biometric prompt active.".to_owned();
    }
    let modality = result.modality.as_str();
    if result.purpose == BiometricPromptPurpose::Enrollment {
        return format!(
            "Settings is enrolling a {modality} and waits for the sensor: `trail biometrics match` touches it once."
        );
    }
    let anchor = result
        .anchor
        .as_ref()
        .map(|rect| {
            let values = [rect.x, rect.y, rect.width, rect.height].map(swift_double);
            format!(" anchor={}", values.join(","))
        })
        .unwrap_or_default();
    format!("{modality} prompt active{anchor}")
}

fn publish<T: Serialize>(
    output: &TrailCommandOutput<'_>,
    command: &str,
    json: bool,
    (payload, human): (T, String),
) -> Operation {
    output.success(command, &payload, json, &human)
}

#[async_trait]
impl TrailRun for BiometricsCommandPrompt {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.detect_biometric_prompt(&selected).await?;
            let human = prompt_text(&result);
            publish(&output, "biometrics.prompt", self.json, (result, human))
        }
        .await;
        output.finish("biometrics.prompt", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for BiometricsCommandEnrollment {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.biometric_enrollment(&selected).await?;
            let human = enrollment_text(&result);
            publish(&output, "biometrics.enrollment", self.json, (result, human))
        }
        .await;
        output.finish("biometrics.enrollment", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for BiometricsCommandEnroll {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.set_biometric_enrollment(&selected, true).await?;
            let human = enrollment_text(&result);
            publish(&output, "biometrics.enroll", self.json, (result, human))
        }
        .await;
        output.finish("biometrics.enroll", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for BiometricsCommandUnenroll {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.set_biometric_enrollment(&selected, false).await?;
            let human = enrollment_text(&result);
            publish(&output, "biometrics.unenroll", self.json, (result, human))
        }
        .await;
        output.finish("biometrics.unenroll", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for BiometricsCommandMatch {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.respond_to_biometric_prompt(&selected, api::BiometricMatchOutcome::Match).await?;
            let human = "Published biometric match.".to_owned();
            publish(&output, "biometrics.match", self.json, (result, human))
        }
        .await;
        output.finish("biometrics.match", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for BiometricsCommandNonMatch {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result =
                environment.respond_to_biometric_prompt(&selected, api::BiometricMatchOutcome::NonMatch).await?;
            let human = "Published biometric non-match.".to_owned();
            publish(&output, "biometrics.non-match", self.json, (result, human))
        }
        .await;
        output.finish("biometrics.non-match", self.json, outcome)
    }
}
