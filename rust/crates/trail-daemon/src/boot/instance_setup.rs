//! App instances use their own installer even when there is no SDK, emulator or simulator.
use async_trait::async_trait;
use std::sync::Arc;
use trail_android_instance::AndroidInstanceEngine;
use trail_base::{DevicePlatform, EventStream, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    PlatformComponentFact, PlatformSetupEntry, PlatformSetupLicense, PlatformSetupProgressSink, PlatformSetupProvider,
    PlatformSetupRunFailure, PlatformSetupRunInput, PlatformSetupStatus, PlatformSetupStep, PlatformSetupStepKind,
};
use trail_ios_instance::IosInstanceEngine;

const COMPONENT: &str = "app-instance";

pub(super) enum InstanceSetup {
    Android(Arc<AndroidInstanceEngine>, SharedClock),
    Ios(Arc<IosInstanceEngine>, SharedClock),
}

impl InstanceSetup {
    async fn fact(&self) -> PlatformComponentFact {
        match self {
            Self::Android(engine, _) => engine.setup_component().await,
            Self::Ios(engine, _) => engine.setup_component().await,
        }
    }
}

#[async_trait]
impl PlatformSetupProvider for InstanceSetup {
    fn platform(&self) -> DevicePlatform {
        match self {
            Self::Android(..) => DevicePlatform::Android,
            Self::Ios(..) => DevicePlatform::Ios,
        }
    }

    fn optional_component(&self) -> Option<&'static str> {
        Some(COMPONENT)
    }

    fn supported_components(&self) -> Vec<String> {
        match self {
            Self::Android(engine, _) if engine.license_id().is_some() => vec![COMPONENT.into()],
            _ => Vec::new(),
        }
    }

    fn changes(&self) -> EventStream<()> {
        let (folders, clock) = match self {
            Self::Android(engine, clock) => (engine.package_folders(), clock),
            Self::Ios(engine, clock) => (engine.package_directory().into_iter().collect(), clock),
        };
        trail_android_setup::watch_names(folders, clock.clone())
    }

    async fn detect(&self) -> PlatformSetupEntry {
        let fact = self.fact().await;
        let status = if fact.installed { PlatformSetupStatus::Ready } else { PlatformSetupStatus::NeedsAction };
        let mut entry = PlatformSetupEntry::new(self.platform(), status);
        entry.components.push(fact);
        entry
    }

    async fn detect_requested(&self, requested: &PlatformSetupRunInput) -> TrailResult<PlatformSetupEntry> {
        let mut entry = self.detect().await;
        let Self::Android(engine, _) = self else { return Ok(entry) };
        let fact = &entry.components[0];
        let Some(package) = &fact.distribution else { return Ok(entry) };
        if requested.components != [COMPONENT] {
            return Ok(entry);
        }
        let mut step = if requested.remove {
            if !package.managed {
                return Ok(entry);
            }
            PlatformSetupStep::new(PlatformSetupStepKind::Remove)
        } else {
            if package.managed {
                return Ok(entry);
            }
            entry.licenses.push(PlatformSetupLicense { id: package.license_id.clone(), accepted: false });
            let mut step = PlatformSetupStep::new(PlatformSetupStepKind::Download);
            step.download_bytes = Some(package.download_bytes);
            step.peak_disk_bytes = Some(engine.peak_bytes());
            step
        };
        step.component = Some(COMPONENT.into());
        entry.plan.push(step);
        Ok(entry)
    }

    async fn run(
        &self,
        step: PlatformSetupStepKind,
        input: PlatformSetupRunInput,
        progress: PlatformSetupProgressSink,
    ) -> Result<(), PlatformSetupRunFailure> {
        if let Self::Android(engine, _) = self
            && input.component.as_deref() == Some(COMPONENT)
            && input.components == [COMPONENT]
        {
            match (step, input.remove) {
                (PlatformSetupStepKind::Download, false) => {
                    return engine.install(&input.accepted_licenses, progress).await;
                }
                (PlatformSetupStepKind::Remove, true) => return engine.remove().await,
                _ => {}
            }
        }
        Err(TrailError::new(TrailErrorCode::InvalidArgument, "Invalid app instance setup step.").into())
    }

    fn provides_license(&self, id: &str) -> bool {
        matches!(self, Self::Android(engine, _) if engine.license_id() == Some(id))
    }

    async fn license_text(&self, id: &str) -> TrailResult<String> {
        match self {
            Self::Android(engine, _) if self.provides_license(id) => Ok(engine.license_text()),
            _ => Err(TrailError::new(TrailErrorCode::TargetNotFound, "Unknown app instance license.")),
        }
    }
}
