//! Face ID and Touch ID of an iOS Simulator: its enrollment, its match signals and the system
//! prompt on screen.

use async_trait::async_trait;
use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_ios_guest::IosSimulatorDarwinNotificationWatcher;
use trail_ios_toolchain::{IosSimulatorBiometricHardware, IosSimulatorHostScreenGeometry, SimulatorCommandResult};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ScreenPoint, ScreenRect};
use trail_tools::{
    AccessibilityNode, BiometricEnrollmentChangeObserving, BiometricMatchOutcome, BiometricModality,
    BiometricPromptProviderPayload, BiometricPromptPurpose, BiometricsToolProvider, NormalizedRect, ToolSessionContext,
};

use crate::provider::IosSimulatorToolsProvider;

static LOG: Logger = Logger::new(Area::Ios, "biometrics");

/// The Simulator's enrollment state, read and set through notifyd (and posted on change).
const ENROLLMENT_KEY: &str = "com.apple.BiometricKit.enrollmentChanged";

const NAMESPACE_MESSAGE: &str = "The iOS Simulator biometrics provider cannot serve this device namespace.";

/// The sheet sits centred on a phone; on an open foldable it is off centre (its glyph at about
/// 0.36, 0.33 on the iPhone Duo in landscape), so the scan spreads sideways too.
const SCAN_POINTS: [(f64, f64); 17] = [
    (0.5, 0.55),
    (0.5, 0.5),
    (0.5, 0.45),
    (0.5, 0.6),
    (0.5, 0.4),
    (0.5, 0.35),
    (0.5, 0.65),
    (0.4, 0.5),
    (0.6, 0.5),
    (0.4, 0.55),
    (0.6, 0.55),
    (0.36, 0.33),
    (0.36, 0.53),
    (0.4, 0.62),
    (0.64, 0.33),
    (0.64, 0.53),
    (0.5, 0.3),
];

/// The biometric sensor a Simulator's device type declares.
#[async_trait]
pub trait IosSimulatorBiometricSensorReading: Send + Sync {
    async fn biometric_hardware(&self, udid: &str) -> TrailResult<IosSimulatorBiometricHardware>;
}

/// Read from the device type through the in-process CoreSimulator service; booting is not
/// required, the device type is static.
#[derive(Debug, Clone, Copy, Default)]
pub struct IosSimulatorHostBiometricSensor;

#[async_trait]
impl IosSimulatorBiometricSensorReading for IosSimulatorHostBiometricSensor {
    async fn biometric_hardware(&self, udid: &str) -> TrailResult<IosSimulatorBiometricHardware> {
        IosSimulatorHostScreenGeometry::of_device_type(udid).biometric_hardware().await
    }
}

#[async_trait]
impl BiometricsToolProvider for IosSimulatorToolsProvider {
    async fn detect_biometric_prompt(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<BiometricPromptProviderPayload> {
        self.require_context(context, NAMESPACE_MESSAGE)?;
        let geometry = context.access.screen_geometry().await?.geometry;
        let viewport = geometry.viewport_in_screen_points;
        let points = SCAN_POINTS
            .iter()
            .map(|(x, y)| ScreenPoint::new(viewport.x + viewport.width * x, viewport.y + viewport.height * y))
            .collect::<TrailResult<Vec<_>>>()?;
        let nodes = self
            .accessibility
            .inspector
            .hit_test_batch(context.device_id().native_identifier(), &points, geometry)
            .await?;
        if nodes.len() != points.len() {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The biometric accessibility scan changed result cardinality.",
            ));
        }
        let nodes: Vec<AccessibilityNode> = nodes.into_iter().flatten().collect();
        let Some((modality, anchor)) = biometric_prompt(&nodes) else {
            return Ok(BiometricPromptProviderPayload {
                active: false,
                modality: BiometricModality::None,
                anchor: None,
                purpose: BiometricPromptPurpose::default(),
            });
        };
        Ok(BiometricPromptProviderPayload {
            active: true,
            modality,
            anchor: anchor.frame_in_screen_points.map(|frame| normalized(frame, viewport)).transpose()?,
            purpose: BiometricPromptPurpose::default(),
        })
    }

    async fn biometric_enrollment(&self, context: &ToolSessionContext) -> TrailResult<bool> {
        self.require_context(context, NAMESPACE_MESSAGE)?;
        let udid = context.device_id().native_identifier();
        let result = self
            .run_biometrics_command(&["spawn", udid, "notifyutil", "-g", ENROLLMENT_KEY], "get-enrollment", context)
            .await?;
        Ok(result.standard_output.split_whitespace().last() == Some("1"))
    }

    async fn biometric_sensor(&self, context: &ToolSessionContext) -> Option<BiometricModality> {
        match self.biometric_sensor.biometric_hardware(context.device_id().native_identifier()).await {
            Ok(IosSimulatorBiometricHardware::FaceId) => Some(BiometricModality::Face),
            Ok(IosSimulatorBiometricHardware::TouchId) => Some(BiometricModality::Fingerprint),
            Ok(IosSimulatorBiometricHardware::None) => Some(BiometricModality::None),
            Err(error) => {
                LOG.debug("Biometric sensor unknown", &[("cause", LogValue::error(&error))]);
                None
            }
        }
    }

    async fn set_biometric_enrollment(&self, enrolled: bool, context: &ToolSessionContext) -> TrailResult<bool> {
        self.require_context(context, NAMESPACE_MESSAGE)?;
        let udid = context.device_id().native_identifier();
        let value = if enrolled { "1" } else { "0" };
        self.run_biometrics_command(
            &["spawn", udid, "notifyutil", "-s", ENROLLMENT_KEY, value],
            "set-enrollment",
            context,
        )
        .await?;
        self.run_biometrics_command(
            &["spawn", udid, "notifyutil", "-p", ENROLLMENT_KEY],
            "publish-enrollment",
            context,
        )
        .await?;
        self.biometric_enrollment(context).await
    }

    async fn respond_to_biometric_prompt(
        &self,
        outcome: BiometricMatchOutcome,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        self.require_context(context, NAMESPACE_MESSAGE)?;
        let udid = context.device_id().native_identifier();
        let suffix = if outcome == BiometricMatchOutcome::Match { "match" } else { "nomatch" };
        for domain in ["pearl", "fingerTouch"] {
            let name = format!("com.apple.BiometricKit_Sim.{domain}.{suffix}");
            self.run_biometrics_command(&["spawn", udid, "notifyutil", "-p", &name], outcome.as_str(), context).await?;
        }
        Ok(())
    }
}

#[async_trait]
impl BiometricEnrollmentChangeObserving for IosSimulatorToolsProvider {
    /// The Darwin notification the Simulator posts when its enrollment changes (Features › Face
    /// ID/Touch ID › Enrolled, `simctl`, Trail itself), heard by a resident `notifyutil -w`.
    async fn biometric_enrollment_changes(&self, device_id: &DeviceId) -> TrailResult<EventStream<()>> {
        self.require_device(device_id, "The iOS Simulator Tools provider cannot serve this device namespace.")?;
        Ok(IosSimulatorDarwinNotificationWatcher::changes(device_id.native_identifier(), &[ENROLLMENT_KEY]))
    }
}

impl IosSimulatorToolsProvider {
    async fn run_biometrics_command(
        &self,
        simctl_arguments: &[&str],
        operation: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<SimulatorCommandResult> {
        let command = self.xcrun(std::iter::once("simctl").chain(simctl_arguments.iter().copied()));
        let result = match self.command_executor.run(command, self.mutation_timeout()).await {
            Ok(result) => result,
            Err(error) => {
                LOG.debug(
                    "A biometrics command failed",
                    &[
                        ("operation", LogValue::private(operation)),
                        ("deviceId", LogValue::id(context.device_id().as_str())),
                        ("cause", LogValue::error(&error)),
                    ],
                );
                return Err(error);
            }
        };
        if !result.termination.succeeded() {
            LOG.debug(
                "A biometrics command returned a native failure",
                &[
                    ("operation", LogValue::private(operation)),
                    ("deviceId", LogValue::id(context.device_id().as_str())),
                    ("stderr", LogValue::private(&result.standard_error)),
                ],
            );
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The iOS Simulator biometric operation failed.",
            )
            .retryable(true));
        }
        Ok(result)
    }
}

fn normalized(frame: ScreenRect, viewport: ScreenRect) -> TrailResult<NormalizedRect> {
    let x = |value: f64| value.max(viewport.x).min(viewport.x + viewport.width);
    let y = |value: f64| value.max(viewport.y).min(viewport.y + viewport.height);
    let (min_x, min_y) = (x(frame.x), y(frame.y));
    let (max_x, max_y) = (x(frame.x + frame.width), y(frame.y + frame.height));
    NormalizedRect::new(
        (min_x - viewport.x) / viewport.width,
        (min_y - viewport.y) / viewport.height,
        (max_x - min_x).max(0.0) / viewport.width,
        (max_y - min_y).max(0.0) / viewport.height,
    )
}

/// The system biometric sheet among the scanned nodes, by identifier only. Its glyph names the
/// modality (`touchid`, measured on iOS 27.2 with the label "Touch Id"); any LocalAuthentication
/// element alone still means a prompt is up, of a modality the scan did not reach. The brand inside
/// the sheet's localized text ("Use o Touch ID para continuar…") is never read: text is the
/// device's language, not a signal. A scan that lands only on the sheet's text, missing both the
/// glyph and every LocalAuthentication identifier, reports no prompt.
pub(crate) fn biometric_prompt(nodes: &[AccessibilityNode]) -> Option<(BiometricModality, &AccessibilityNode)> {
    nodes.iter().find_map(|node| biometric_modality(node).map(|modality| (modality, node))).or_else(|| {
        let authentication = |node: &&AccessibilityNode| {
            node.identifier.as_deref().is_some_and(|id| id.starts_with("com.apple.localauthentication."))
        };
        nodes.iter().find(authentication).map(|node| (BiometricModality::Unknown, node))
    })
}

fn biometric_modality(node: &AccessibilityNode) -> Option<BiometricModality> {
    match node.identifier.as_deref()?.to_lowercase().as_str() {
        "faceid" => Some(BiometricModality::Face),
        "touchid" => Some(BiometricModality::Fingerprint),
        "opticid" => Some(BiometricModality::Iris),
        _ => None,
    }
}
