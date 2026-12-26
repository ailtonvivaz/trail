use crate::biometrics::{
    BiometricEnrollmentResult, BiometricMatchOutcome, BiometricMatchResult, BiometricModality,
    BiometricPromptProviderPayload, BiometricPromptResult,
};
use crate::toolbox::{ToolProvider, ToolSessionContext, TrailToolbox, ordered};
use async_trait::async_trait;
use std::sync::Arc;
use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult, capability_of};
use trail_session::DeviceSessionAccess;

#[async_trait]
pub trait BiometricsToolProvider: ToolProvider {
    async fn detect_biometric_prompt(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<BiometricPromptProviderPayload>;

    async fn biometric_enrollment(&self, context: &ToolSessionContext) -> TrailResult<bool>;

    /// The device's biometric sensor, or `None` when the provider cannot tell.
    async fn biometric_sensor(&self, _context: &ToolSessionContext) -> Option<BiometricModality> {
        None
    }

    async fn set_biometric_enrollment(&self, enrolled: bool, context: &ToolSessionContext) -> TrailResult<bool>;

    async fn respond_to_biometric_prompt(
        &self,
        outcome: BiometricMatchOutcome,
        context: &ToolSessionContext,
    ) -> TrailResult<()>;

    /// True when setting the enrollment walks the device's own screens through Session input (each
    /// tap is ordered on its own, and an observation inside one ordered mutation reads as stale).
    /// False keeps the whole change one ordered Session mutation.
    fn sets_enrollment_through_session_input(&self) -> bool {
        false
    }
}

/// A biometrics provider that can tell when the device's biometric enrollment may have changed
/// outside Trail (enrolled from the device's own Settings, by another tool), so an observer re-reads
/// on a platform signal instead of on a timer.
///
/// Optional: a provider without it is observed on its other signals and the safety interval. A
/// signal carries no value, only "read again". It watches host state and needs no Session.
#[async_trait]
pub trait BiometricEnrollmentChangeObserving: BiometricsToolProvider {
    /// Signals until the stream is dropped. A signal must not cost a device round trip.
    async fn biometric_enrollment_changes(&self, device_id: &DeviceId) -> TrailResult<EventStream<()>>;
}

impl TrailToolbox {
    /// Opens the provider's biometric enrollment change signal; `capability_unavailable` when the
    /// provider has none.
    pub async fn biometric_enrollment_changes(&self, device_id: &DeviceId) -> TrailResult<EventStream<()>> {
        let observing = self
            .provider_in(device_id.namespace())
            .and_then(capability_of::<dyn BiometricEnrollmentChangeObserving, _>)
            .ok_or_else(|| {
                TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "The Tool provider does not signal biometric enrollment changes.",
                )
                .detail("namespace", device_id.namespace().as_str())
                .detail("capability", "biometrics")
                .detail("operation", "observe")
            })?;
        observing.biometric_enrollment_changes(device_id).await
    }

    pub async fn detect_biometric_prompt(&self, access: &DeviceSessionAccess) -> TrailResult<BiometricPromptResult> {
        let context = ToolSessionContext::new(access);
        let payload = self.biometrics_provider(&context)?.detect_biometric_prompt(&context).await?;
        if payload.active != (payload.modality != BiometricModality::None)
            || (!payload.active && payload.anchor.is_some())
        {
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                "Biometrics provider returned an incoherent prompt state.",
            ));
        }
        Ok(BiometricPromptResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            active: payload.active,
            modality: payload.modality,
            anchor: payload.anchor,
            purpose: payload.purpose,
        })
    }

    pub async fn biometric_enrollment(&self, access: &DeviceSessionAccess) -> TrailResult<BiometricEnrollmentResult> {
        let context = ToolSessionContext::new(access);
        let provider = self.biometrics_provider(&context)?;
        let enrolled = provider.biometric_enrollment(&context).await?;
        Ok(enrollment_result(enrolled, provider.biometric_sensor(&context).await, &context))
    }

    pub async fn set_biometric_enrollment(
        &self,
        enrolled: bool,
        access: &DeviceSessionAccess,
    ) -> TrailResult<BiometricEnrollmentResult> {
        let context = ToolSessionContext::new(access);
        let provider = self.biometrics_provider(&context)?;
        let confirmed = if provider.sets_enrollment_through_session_input() {
            Some(provider.set_biometric_enrollment(enrolled, &context).await?)
        } else {
            let (tool, session) = (provider.clone(), context.clone());
            ordered(access, "tools.biometrics.set-enrollment", move || async move {
                tool.set_biometric_enrollment(enrolled, &session).await
            })
            .await?
        };
        if confirmed != Some(enrolled) {
            return Err(TrailError::new(
                TrailErrorCode::ActionOutcomeUnknown,
                "The requested biometric enrollment state could not be confirmed.",
            ));
        }
        Ok(enrollment_result(enrolled, provider.biometric_sensor(&context).await, &context))
    }

    pub async fn respond_to_biometric_prompt(
        &self,
        outcome: BiometricMatchOutcome,
        access: &DeviceSessionAccess,
    ) -> TrailResult<BiometricMatchResult> {
        let context = ToolSessionContext::new(access);
        let provider = self.biometrics_provider(&context)?;
        let session = context.clone();
        ordered(access, &format!("tools.biometrics.{}", outcome.as_str()), move || async move {
            provider.respond_to_biometric_prompt(outcome, &session).await
        })
        .await?;
        Ok(BiometricMatchResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            outcome,
        })
    }

    fn biometrics_provider(&self, context: &ToolSessionContext) -> TrailResult<Arc<dyn BiometricsToolProvider>> {
        let (_, provider) = self.tool::<dyn BiometricsToolProvider>(context, |base| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, "The Tool provider does not implement biometrics.")
                .detail("providerId", base.provider_id())
                .detail("capability", "biometrics")
        })?;
        Ok(provider)
    }
}

fn enrollment_result(
    enrolled: bool,
    sensor: Option<BiometricModality>,
    context: &ToolSessionContext,
) -> BiometricEnrollmentResult {
    BiometricEnrollmentResult {
        device_id: context.device_id().clone(),
        session_id: context.session_id().to_owned(),
        generation: context.generation(),
        enrolled,
        sensor,
    }
}
