use super::{Feature, Provider, REGIONAL};
use async_trait::async_trait;
use std::sync::Arc;
use trail_base::TrailResult;
use trail_location::{LocationCoordinates, LocationSessionAccess, LocationToolProvider};
use trail_tools::{
    RegionalChanges, RegionalProviderOutcome, RegionalSettings, RegionalToolProvider, ToolProvider, ToolSessionContext,
};

#[async_trait]
impl LocationToolProvider for Provider {
    fn provider_id(&self) -> &str {
        ToolProvider::provider_id(self)
    }

    async fn set_location(
        &self,
        coordinates: LocationCoordinates,
        access: &Arc<dyn LocationSessionAccess>,
    ) -> TrailResult<()> {
        let context = ToolSessionContext::of(access)?;
        self.with(&context, |connection| async move {
            connection.service(Feature::Location)?.location(Some(coordinates)).await?;
            connection.events.location.notify_all();
            connection.events.screen.notify_all();
            Ok(())
        })
        .await
    }

    async fn clear_location(&self, access: &Arc<dyn LocationSessionAccess>) -> TrailResult<()> {
        let context = ToolSessionContext::of(access)?;
        self.with(&context, |connection| async move {
            connection.service(Feature::Location)?.location(None).await?;
            connection.events.location.notify_all();
            connection.events.screen.notify_all();
            Ok(())
        })
        .await
    }
}

#[async_trait]
impl RegionalToolProvider for Provider {
    async fn regional_settings(&self, context: &ToolSessionContext) -> TrailResult<RegionalSettings> {
        self.with(context, |connection| async move { connection.service_for(REGIONAL)?.regional().await }).await
    }
    fn validate_regional_changes(&self, changes: &RegionalChanges, current: &RegionalSettings) -> TrailResult<()> {
        let capabilities = &current.capabilities;
        if changes.fields(current).iter().any(|field| capabilities.read_only_fields.contains(field)) {
            return Err(crate::unavailable("read_only_regional_field"));
        }
        if changes.languages.as_ref().is_some_and(|languages| languages.len() != 1) {
            return Err(crate::unavailable("multiple_languages"));
        }
        if let Some(languages) = &changes.languages
            && let Some(supported) = capabilities.supported.as_ref().and_then(|s| s.languages.as_ref())
            && languages.iter().any(|language| !supported.contains(language))
        {
            return Err(crate::unavailable("instance_language"));
        }
        if let Some(time) = changes.clock.and_then(|clock| clock.custom_time) {
            let date = time.duration_since(std::time::UNIX_EPOCH).ok();
            if date.is_none_or(|date| date.as_millis() > 7_258_118_399_999) {
                return Err(trail_base::TrailError::new(
                    trail_base::TrailErrorCode::InvalidArgument,
                    "Use a date between 1970 and 2199 for an app instance.",
                ));
            }
        }
        Ok(())
    }

    async fn apply_regional_changes(
        &self,
        changes: &RegionalChanges,
        current: &RegionalSettings,
        context: &ToolSessionContext,
    ) -> TrailResult<RegionalProviderOutcome> {
        self.validate_regional_changes(changes, current)?;
        self.with(context, |connection| async move {
            connection.service_for(REGIONAL)?.change_regional(changes, current).await?;
            let relaunched_application = changes.languages.is_some();
            if relaunched_application {
                // A launch locale is already applied by the iOS handover. On Android
                // recreate the activity stack once, after all settings are in effect.
                if current.capabilities.platform == trail_tools::RegionalPlatform::AndroidInstance {
                    connection.control.relaunch().await?;
                }
                connection.events.did_relaunch();
            }
            connection.events.regional.notify_all();
            connection.events.screen.notify_all();
            Ok(RegionalProviderOutcome { relaunched_application, ..RegionalProviderOutcome::IMMEDIATE })
        })
        .await
    }
}
