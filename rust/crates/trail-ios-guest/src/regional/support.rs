use serde_json::Value;

/// What a Simulator's runtime offers for language, region and time zone; a list is `None` when the
/// runtime did not give it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IosSimulatorRegionalSupport {
    /// BCP 47, as Settings offers them for the device language.
    pub languages: Option<Vec<String>>,
    /// ISO 3166 region codes.
    pub regions: Option<Vec<String>>,
    /// IANA identifiers.
    pub time_zones: Option<Vec<String>>,
}

impl IosSimulatorRegionalSupport {
    /// From the guest tool's one JSON object; `None` when it is not one, or lists nothing at all.
    pub fn from_json(json: &str) -> Option<Self> {
        let object: serde_json::Map<String, Value> = serde_json::from_str(json).ok()?;
        let list = |key: &str| {
            let values: Option<Vec<String>> =
                object.get(key)?.as_array()?.iter().map(|value| value.as_str().map(str::to_owned)).collect();
            values.filter(|values| !values.is_empty())
        };
        let support = Self { languages: list("languages"), regions: list("regions"), time_zones: list("timeZones") };
        (support.languages.is_some() || support.regions.is_some() || support.time_zones.is_some()).then_some(support)
    }
}
