//! Language and region of a physical iPhone, over lockdown (`com.apple.international`), no tunnel;
//! its time zone is read (`TimeZone`) and never written. Like a physical Android device it asks
//! nothing and keeps no ledger: the change is the user's to make and to undo.
//!
//! - Language: the device takes one (`Language`); more is refused. It restarts SpringBoard about 5 s
//!   later, which ends the apps; the call waits for it and the toolbox reopens the app under test.
//! - Region (`Locale`): applied at once, no restart. A language change leaves it where it was.
//! - Time zone: read only. Lockdown answers a `TimeZone` write with success and iOS 27 ignores it in
//!   every case (zone automatic on, off, or already manual), so a change of it is refused before any
//!   write and the person changes it on the device. Trail never switches that setting.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_device_contracts::{
    IosDeviceCallKind, IosDeviceRegionalServices, IosDeviceRegionalValues, IosDeviceServiceFailure,
    IosDeviceStateToolsConnection,
};
use trail_ios_device_diagnostics::{IosDeviceCallError, IosDeviceMissingService, IosDeviceToolCall};
use trail_logging::LogValue;
use trail_tools::{
    RegionalCapabilities, RegionalChanges, RegionalClock, RegionalLanguageRegions, RegionalProviderOutcome,
    RegionalSettings, RegionalSupport, RegionalTimeZone, RegionalToolProvider, RegionalValidation, ToolCapabilityId,
    ToolSessionContext,
};

use crate::tool_provider::{IosDeviceToolsProvider, REGIONAL_LOG};

/// How long a physical iPhone's regional change is waited for. The number comes from an iPhone 17
/// Pro (iOS 27.3): SpringBoard restarted about 5 s after a language write.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct IosDeviceRegionalPacing {
    /// After a language write: SpringBoard restarts and settles.
    pub spring_board_settle: Duration,
}

impl IosDeviceRegionalPacing {
    pub const STANDARD: Self = Self { spring_board_settle: Duration::from_secs(8) };
}

#[async_trait]
impl RegionalToolProvider for IosDeviceToolsProvider {
    async fn regional_settings(&self, context: &ToolSessionContext) -> TrailResult<RegionalSettings> {
        self.require_ios_device(context)?;
        let now = self.now.clone();
        IosDeviceToolCall::state(
            context,
            ToolCapabilityId::Regional,
            "get",
            IosDeviceMissingService::OsVersion,
            IosDeviceCallKind::Read,
            |connection: Arc<dyn IosDeviceStateToolsConnection>| async move {
                let services = connection.regional_services()?;
                Self::read_regional_settings(services.as_ref(), now()).await
            },
        )
        .await
    }

    fn validate_regional_changes(&self, changes: &RegionalChanges, current: &RegionalSettings) -> TrailResult<()> {
        Self::validate_regional(changes, current, current.capabilities.supported.as_ref()).map(drop)
    }

    async fn apply_regional_changes(
        &self,
        changes: &RegionalChanges,
        current: &RegionalSettings,
        context: &ToolSessionContext,
    ) -> TrailResult<RegionalProviderOutcome> {
        self.require_ios_device(context)?;
        Self::check_regional_changes(changes)?;
        IosDeviceToolCall::state(
            context,
            ToolCapabilityId::Regional,
            "set",
            IosDeviceMissingService::OsVersion,
            IosDeviceCallKind::Change,
            |connection: Arc<dyn IosDeviceStateToolsConnection>| async move {
                let services = connection.regional_services()?;
                Self::apply_regional(changes, current, services.as_ref(), IosDeviceRegionalPacing::STANDARD).await
            },
        )
        .await
    }
}

/// The steps take the services, not the Session, so they are tested with fakes.
impl IosDeviceToolsProvider {
    pub(crate) async fn read_regional_settings(
        services: &dyn IosDeviceRegionalServices,
        now: SystemTime,
    ) -> Result<RegionalSettings, IosDeviceCallError> {
        let values = services.read_regional().await?;
        let Some(time_zone) = values.time_zone.clone() else {
            return Err(
                TrailError::new(TrailErrorCode::ProtocolMismatch, "The iPhone did not report its time zone.").into()
            );
        };
        let mut language = "en".to_owned();
        match &values.language {
            Some(reported) => match RegionalValidation::normalized_language(reported) {
                Ok(normalized) => language = normalized,
                Err(error) => REGIONAL_LOG.debug(
                    "The iPhone's language is not one Trail takes; reporting English",
                    &[("cause", LogValue::error(&error))],
                ),
            },
            None => REGIONAL_LOG.debug("The iPhone did not report a language; reporting English", &[]),
        }
        let region = values
            .locale
            .as_deref()
            .and_then(RegionalValidation::region_from_apple_locale)
            .or_else(|| region_of_language(&language));
        Ok(RegionalSettings {
            languages: vec![language],
            region,
            // Lockdown reports the zone in effect, not whether the device sets it itself: always the
            // identifier.
            time_zone: RegionalTimeZone::Identifier(time_zone.clone()),
            effective_time_zone: time_zone,
            clock: RegionalClock::AUTOMATIC,
            device_time: now,
            capabilities: RegionalCapabilities::ios_device().with(Self::regional_support(&values)),
        })
    }

    /// What the iPhone lists (`SupportedLanguages`, `SupportedLocales`): its languages, and for each
    /// language the regions of its locales (`pt_BR`, `pt_PT` → `pt`: `BR`, `PT`). No time zone list:
    /// the zone is not settable.
    pub(crate) fn regional_support(values: &IosDeviceRegionalValues) -> Option<RegionalSupport> {
        let mut by_language: BTreeMap<String, Vec<String>> = BTreeMap::new();
        for locale in values.supported_locales.iter().flatten() {
            let base = locale.split('@').find(|part| !part.is_empty()).unwrap_or(locale);
            let Some((language, region)) = base.rsplit_once('_') else { continue };
            // `zh_Hans_CN` keys as `zh-Hans`, the way a language is written everywhere else.
            let language = language.replace('_', "-");
            if language.is_empty() || region.is_empty() {
                continue;
            }
            let regions = by_language.entry(language).or_default();
            if !regions.iter().any(|existing| existing == region) {
                regions.push(region.to_owned());
            }
        }
        let regions: BTreeSet<&String> = by_language.values().flatten().collect();
        let regions: Vec<String> = regions.into_iter().cloned().collect();
        let support = RegionalSupport {
            languages: values.supported_languages.clone(),
            regions: (!regions.is_empty()).then_some(regions),
            language_regions: (!by_language.is_empty()).then(|| {
                by_language
                    .into_iter()
                    .map(|(language, regions)| RegionalLanguageRegions { language, regions })
                    .collect()
            }),
            ..RegionalSupport::default()
        };
        (!support.is_empty()).then_some(support)
    }

    /// What this device cannot do, told before anything is written.
    pub(crate) fn check_regional_changes(changes: &RegionalChanges) -> TrailResult<()> {
        if changes.languages.as_ref().is_some_and(|languages| languages.len() > 1) {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "A physical iPhone takes one language through Trail; pass a single language.",
            )
            .detail("capability", ToolCapabilityId::Regional.as_str())
            .detail("reason", "ios_device_single_language"));
        }
        if changes.time_zone.is_some() {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "iOS does not let Trail change the time zone of a physical device. Change it on the device: \
                 Settings › General › Date & Time.",
            )
            .detail("capability", ToolCapabilityId::Regional.as_str())
            .detail("reason", "ios_device_time_zone_not_settable"));
        }
        Ok(())
    }

    /// The rules the device applies to a change, from what it lists (`support`): one language it
    /// offers (resolved the way it lists it) and a region it lists for the language. Returns the
    /// language and `Locale` to write. Shared by the apply (the device's own lists, read just now)
    /// and the preview (the lists in the settings read).
    pub(crate) fn validate_regional(
        changes: &RegionalChanges,
        current: &RegionalSettings,
        support: Option<&RegionalSupport>,
    ) -> TrailResult<(Option<String>, Option<String>)> {
        Self::check_regional_changes(changes)?;
        let language = changes
            .languages
            .as_ref()
            .and_then(|languages| languages.first())
            .map(|requested| resolve_language(requested, support.and_then(|support| support.languages.as_deref())))
            .transpose()?;
        // `Locale` carries language and region; a language change alone leaves it as the device has
        // it.
        let locale = changes.region.as_deref().map(|region| {
            let language =
                language.as_deref().or_else(|| current.languages.first().map(String::as_str)).unwrap_or("en");
            RegionalValidation::apple_locale(language, Some(region))
        });
        if let (Some(locale), Some(language_regions)) =
            (&locale, support.and_then(|support| support.language_regions.as_ref()))
        {
            let offered: HashSet<String> = language_regions
                .iter()
                .flat_map(|entry| {
                    entry.regions.iter().map(|region| RegionalValidation::apple_locale(&entry.language, Some(region)))
                })
                .collect();
            if !offered.contains(locale) {
                return Err(unsupported(
                    "This iPhone does not offer that region with this language; pick a region it lists for the \
                     language or change the language too.",
                    "ios_device_region_unsupported_for_language",
                    "locale",
                    locale,
                ));
            }
        }
        Ok((language, locale))
    }

    pub(crate) async fn apply_regional(
        changes: &RegionalChanges,
        current: &RegionalSettings,
        services: &dyn IosDeviceRegionalServices,
        pacing: IosDeviceRegionalPacing,
    ) -> Result<RegionalProviderOutcome, IosDeviceCallError> {
        Self::check_regional_changes(changes)?;
        // The device takes only the languages and locales it lists: both are checked before the
        // first write (the same rules as the preview's).
        let offered = if changes.languages.is_some() || changes.region.is_some() {
            Some(services.read_regional().await?)
        } else {
            None
        };
        let support = offered.as_ref().and_then(Self::regional_support);
        let (language, locale) = Self::validate_regional(changes, current, support.as_ref())?;
        if (language.is_some() || locale.is_some())
            && let Err(error) = write(services, language.as_deref(), locale.as_deref()).await
        {
            // Language and region are two keys on the device: the language may have gone in
            // before the region failed, and SpringBoard then restarts under a caller that was
            // told "failed".
            if let Some(language) = &language
                && locale.is_some()
                && language_went_in(language, services).await
            {
                REGIONAL_LOG
                    .notice("The language was written before the region failed", &[("cause", LogValue::error(&error))]);
                return Err(TrailError::new(
                    TrailErrorCode::ActionOutcomeUnknown,
                    "The iPhone took the language but not the region; its home screen restarts. Read the \
                         settings again.",
                )
                .detail("capability", ToolCapabilityId::Regional.as_str())
                .into());
            }
            return Err(error);
        }
        let Some(language) = language else { return Ok(RegionalProviderOutcome::IMMEDIATE) };
        tokio::time::sleep(pacing.spring_board_settle).await;
        let reported = services
            .read_regional()
            .await?
            .language
            .and_then(|reported| RegionalValidation::normalized_language(&reported).ok());
        if reported.as_deref() != Some(language.as_str()) {
            REGIONAL_LOG.notice(
                "The iPhone reports another language after the change",
                &[
                    ("asked", LogValue::private(language.as_str())),
                    ("reported", LogValue::private(reported.as_deref().unwrap_or("none"))),
                ],
            );
            return Err(TrailError::new(
                TrailErrorCode::ActionOutcomeUnknown,
                "The iPhone accepted the language but still reports another one; read the settings again.",
            )
            .detail("capability", ToolCapabilityId::Regional.as_str())
            .into());
        }
        Ok(RegionalProviderOutcome { restarted_home_screen: true, ..RegionalProviderOutcome::IMMEDIATE })
    }
}

/// The region a language tag names (`pt-BR`: `BR`), for a device whose locale has none.
fn region_of_language(language: &str) -> Option<String> {
    language
        .split('-')
        .skip(1)
        .find(|part| {
            (part.len() == 2 && part.bytes().all(|byte| byte.is_ascii_alphabetic()))
                || (part.len() == 3 && part.bytes().all(|byte| byte.is_ascii_digit()))
        })
        .map(str::to_uppercase)
}

/// Whether the device now reports `language` (after a write that failed part of the way).
async fn language_went_in(language: &str, services: &dyn IosDeviceRegionalServices) -> bool {
    match services.read_regional().await {
        Ok(values) => values.language.as_deref() == Some(language),
        Err(error) => {
            REGIONAL_LOG
                .debug("Could not read the language back after a failed change", &[("cause", LogValue::error(&error))]);
            false
        }
    }
}

/// The language the device lists for `requested`: itself, or with the region dropped (`it-IT` is
/// `it` on the iPhone, `zh-Hans-CN` is `zh-Hans`). `supported` is `None` when the device did not say:
/// the request goes as asked.
pub(crate) fn resolve_language(requested: &str, supported: Option<&[String]>) -> TrailResult<String> {
    let Some(supported) = supported else { return Ok(requested.to_owned()) };
    let mut parts: Vec<&str> = requested.split('-').filter(|part| !part.is_empty()).collect();
    let mut candidate = requested.to_owned();
    loop {
        if supported.contains(&candidate) {
            return Ok(candidate);
        }
        if parts.len() <= 1 {
            break;
        }
        parts.pop();
        candidate = parts.join("-");
    }
    Err(unsupported(
        "This iPhone does not offer that language.",
        "ios_device_language_unsupported",
        "language",
        requested,
    ))
}

fn unsupported(message: &str, reason: &str, key: &str, value: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
        .detail("capability", ToolCapabilityId::Regional.as_str())
        .detail("reason", reason)
        .detail(key, value)
}

/// One write; the device's own refusal is told as such (not as a lost link).
async fn write(
    services: &dyn IosDeviceRegionalServices,
    language: Option<&str>,
    locale: Option<&str>,
) -> Result<(), IosDeviceCallError> {
    match services.write_regional(language, locale).await {
        Ok(()) => Ok(()),
        Err(IosDeviceServiceFailure::Refused(detail)) => Err(unsupported(
            &format!("The iPhone refused the change: {detail}"),
            "ios_device_change_refused",
            "detail",
            &detail,
        )
        .into()),
        Err(failure) => Err(failure.into()),
    }
}
