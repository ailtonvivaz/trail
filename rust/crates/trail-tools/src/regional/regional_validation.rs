//! Validation and normalization of regional values, the same for every client: a value the
//! device would not understand is rejected before Trail touches the device.

use trail_base::{TrailError, TrailErrorCode, TrailResult};

use super::regional_tables::{LANGUAGE_CODES, REGION_CODES, TIME_ZONES};
use super::{RegionalCapabilities, RegionalChanges, RegionalTimeZone};

/// The language, script and region at the start of an identifier, in canonical case. What follows
/// them (variants, extensions) is left unread.
struct LanguageParts {
    code: Option<String>,
    script: Option<String>,
    region: Option<String>,
}

fn language_parts(identifier: &str) -> LanguageParts {
    let mut subtags = identifier.split(['-', '_']).peekable();
    let letters = |text: &str| !text.is_empty() && text.chars().all(|c| c.is_ascii_alphabetic());
    let code = subtags
        .next()
        .filter(|tag| (2..=3).contains(&tag.len()) && letters(tag))
        .map(str::to_ascii_lowercase);
    let mut parts = LanguageParts {
        code,
        script: None,
        region: None,
    };
    if parts.code.is_none() {
        return parts;
    }
    if let Some(tag) = subtags.next_if(|tag| tag.len() == 4 && letters(tag)) {
        let (first, rest) = tag.split_at(1);
        parts.script = Some(first.to_ascii_uppercase() + &rest.to_ascii_lowercase());
    }
    parts.region = subtags
        .next_if(|tag| {
            (tag.len() == 2 && letters(tag))
                || (tag.len() == 3 && tag.chars().all(|c| c.is_ascii_digit()))
        })
        .map(str::to_ascii_uppercase);
    parts
}

fn listed(table: &[&str], value: &str) -> bool {
    table
        .iter()
        .any(|line| line.split_ascii_whitespace().any(|name| name == value))
}

/// Without the horizontal white space around it.
fn trimmed(raw: &str) -> &str {
    raw.trim_matches(|c: char| {
        c == '\t'
            || c == '\u{200B}'
            || (c.is_whitespace()
                && !matches!(c, '\n' | '\r' | '\u{B}' | '\u{C}' | '\u{85}' | '\u{2028}' | '\u{2029}'))
    })
}

fn invalid(message: &str, key: &str, value: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message).detail(key, value)
}

pub struct RegionalValidation;

impl RegionalValidation {
    /// Canonical BCP 47 ("pt_br" → "pt-BR", "zh-hans-cn" → "zh-Hans-CN"). Rejects a language code
    /// outside ISO 639, a script not in ISO 15924 form and a region outside ISO 3166 / UN M49.
    pub fn normalized_language(raw: &str) -> TrailResult<String> {
        let identifier = trimmed(raw).replace('_', "-");
        let components = language_parts(&identifier);
        let Some(code) = components
            .code
            .filter(|code| !identifier.is_empty() && listed(LANGUAGE_CODES, code))
        else {
            return Err(invalid(
                "The language is not a known BCP 47 language.",
                "language",
                raw,
            ));
        };
        let mut parts = vec![code];
        parts.extend(components.script);
        if let Some(region) = components.region {
            parts.push(Self::normalized_region(&region)?);
        }
        let canonical = parts.join("-");
        // Anything past language-script-region (variants, extensions) is not a device language.
        if !canonical.eq_ignore_ascii_case(&identifier) {
            return Err(invalid(
                "Only language, script and region are accepted.",
                "language",
                raw,
            ));
        }
        Ok(canonical)
    }

    /// ISO 3166-1 alpha-2 ("br" → "BR") or a UN M49 area ("419").
    pub fn normalized_region(raw: &str) -> TrailResult<String> {
        let candidate = trimmed(raw).to_uppercase();
        if !listed(REGION_CODES, &candidate) {
            return Err(invalid(
                "The region is not a known ISO 3166 region.",
                "region",
                raw,
            ));
        }
        Ok(candidate)
    }

    /// An IANA identifier ("America/Sao_Paulo"), kept as asked: an alias such as "UTC" stays
    /// "UTC", which both platforms take.
    pub fn validated_time_zone(raw: &str) -> TrailResult<String> {
        let candidate = trimmed(raw);
        if !listed(TIME_ZONES, candidate) {
            return Err(invalid(
                "The time zone is not a known IANA time zone.",
                "timeZone",
                raw,
            ));
        }
        Ok(candidate.to_owned())
    }

    /// Validates `changes` against what the device can do and returns them normalized.
    pub fn validated(
        changes: &RegionalChanges,
        capabilities: &RegionalCapabilities,
    ) -> TrailResult<RegionalChanges> {
        let refused =
            |message: &str| TrailError::new(TrailErrorCode::InvalidArgument, message);
        if changes.is_empty() {
            return Err(refused(
                "Nothing to change: no language, region, time zone or time.",
            ));
        }
        let mut result = RegionalChanges::default();
        if let Some(languages) = &changes.languages {
            if languages.is_empty() {
                return Err(refused("The language list is empty."));
            }
            let normalized = languages
                .iter()
                .map(|language| Self::normalized_language(language))
                .collect::<TrailResult<Vec<_>>>()?;
            let repeated = normalized
                .iter()
                .enumerate()
                .any(|(index, language)| normalized[..index].contains(language));
            if repeated {
                return Err(invalid(
                    "A language appears twice.",
                    "languages",
                    &normalized.join(","),
                ));
            }
            result.languages = Some(normalized);
        }
        if let Some(region) = &changes.region {
            if !capabilities.region_is_independent {
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "This platform takes the region from the first language; change the language \
                     instead.",
                )
                .detail("platform", capabilities.platform.as_str()));
            }
            result.region = Some(Self::normalized_region(region)?);
        }
        if let Some(time_zone) = &changes.time_zone {
            result.time_zone = Some(match time_zone {
                RegionalTimeZone::Automatic => RegionalTimeZone::Automatic,
                RegionalTimeZone::Identifier(identifier) => {
                    RegionalTimeZone::Identifier(Self::validated_time_zone(identifier)?)
                }
            });
        }
        if let Some(clock) = changes.clock {
            if !capabilities.time_modes.contains(&clock.mode) {
                let accepted: Vec<&str> = capabilities
                    .time_modes
                    .iter()
                    .map(|mode| mode.as_str())
                    .collect();
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "This device does not take that time mode.",
                )
                .detail("mode", clock.mode.as_str())
                .detail("acceptedModes", accepted.join(",")));
            }
            result.clock = Some(clock);
        }
        Ok(result)
    }

    /// The iOS `AppleLocale` for a language and region: language and script from the language,
    /// region from `region` ("pt-BR" + "PT" → "pt_PT"; "zh-Hans" + "CN" → "zh-Hans_CN").
    pub fn apple_locale(language: &str, region: Option<&str>) -> String {
        let components = language_parts(language);
        let mut base = components.code.unwrap_or_else(|| language.to_owned());
        if let Some(script) = components.script {
            base.push('-');
            base.push_str(&script);
        }
        match region.map(str::to_owned).or(components.region) {
            Some(region) => format!("{base}_{region}"),
            None => base,
        }
    }

    /// The region of an iOS `AppleLocale` ("pt_BR" → "BR", "en_US@rg=gbzzzz" → "US").
    pub fn region_from_apple_locale(apple_locale: &str) -> Option<String> {
        let without_keywords = apple_locale
            .split('@')
            .find(|part| !part.is_empty())
            .unwrap_or(apple_locale);
        let (_, region) = without_keywords.rsplit_once('_')?;
        (!region.is_empty()).then(|| region.to_uppercase())
    }
}
