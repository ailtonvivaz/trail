use crate::react_native_models::{MetroTarget, ReactNativeDeviceIdentity, ReactNativePlatform};
use std::collections::HashMap;

/// Picks the Metro target that belongs to one app on one device.
///
/// One Metro serves every device and app pointed at it (an iOS simulator and an Android emulator
/// on the same `127.0.0.1:8081`), so the target is chosen by application id first and device
/// identity second. The name only narrows the candidates of a physical device; which one is this
/// device's is proven by its log (`ReactNativeTargetOwnership`). When identity cannot tell devices
/// apart the answer is `Ambiguous`; Trail never guesses.
pub struct ReactNativeTargetMatcher;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ReactNativeTargetMatch {
    Matched(MetroTarget),
    NotFound,
    Ambiguous(Vec<MetroTarget>),
}

impl ReactNativeTargetMatcher {
    pub fn match_target(
        targets: &[MetroTarget],
        application_id: &str,
        identity: &ReactNativeDeviceIdentity,
    ) -> ReactNativeTargetMatch {
        let mut distinct = Self::candidates(targets, application_id, identity);
        match distinct.len() {
            0 => ReactNativeTargetMatch::NotFound,
            1 => ReactNativeTargetMatch::Matched(distinct.remove(0)),
            _ => ReactNativeTargetMatch::Ambiguous(distinct),
        }
    }

    /// This app's targets whose reported device may be this one, one per app instance (the newest
    /// page), in a stable order.
    pub fn candidates(
        targets: &[MetroTarget],
        application_id: &str,
        identity: &ReactNativeDeviceIdentity,
    ) -> Vec<MetroTarget> {
        let mut newest: HashMap<&str, &MetroTarget> = HashMap::new();
        for target in targets {
            if target.app_id.as_deref() != Some(application_id) || !Self::belongs(target, identity) {
                continue;
            }
            let key = target.instance_key();
            if newest.get(key).is_some_and(|current| current.page_number() >= target.page_number()) {
                continue;
            }
            newest.insert(key, target);
        }
        let mut candidates: Vec<MetroTarget> = newest.into_values().cloned().collect();
        candidates.sort_by(|a, b| a.id.cmp(&b.id));
        candidates
    }

    fn belongs(target: &MetroTarget, identity: &ReactNativeDeviceIdentity) -> bool {
        match identity.platform {
            // RN reports `UIDevice.name`: a Simulator's name, a physical iPhone's own name with the
            // user-assigned-name entitlement, else the generic "iPhone" (iOS 16+). The title ends
            // with the same name in parentheses; either may carry it.
            ReactNativePlatform::Ios => [target.device_name.as_deref(), parenthesized_suffix(&target.title)]
                .into_iter()
                .flatten()
                .any(|reported| {
                    if reported == identity.name {
                        // A device named like the generic name another physical iPhone's app
                        // reports cannot tell the two apart by name; only its log can.
                        return identity.requires_ownership_proof || !identity.contested_names.contains(reported);
                    }
                    identity.alternative_names.iter().any(|name| name == reported)
                        && !identity.excluded_names.contains(reported)
                }),
            // RN reports e.g. "sdk_gphone64_arm64 - 16 - API 36" and a title of
            // "Google sdk_gphone64_arm64"; a physical device "moto g54 5G - 15 - API 35" and
            // "com.example.app (motorola moto g54 5G)". The model appears as whole words in either,
            // and a physical device's model may have several.
            ReactNativePlatform::Android => {
                contains_words(&identity.name, target.device_name.as_deref().unwrap_or(""))
                    || contains_words(&identity.name, &target.title)
            }
        }
    }
}

/// "com.example.app (iPhone 17 Pro (rn-devtools))" → "iPhone 17 Pro (rn-devtools)".
fn parenthesized_suffix(title: &str) -> Option<&str> {
    let inner = title.strip_suffix(')')?;
    inner.split_once('(').map(|(_, suffix)| suffix)
}

/// Whether `phrase`'s words appear contiguous among `text`'s words (spaces and parentheses
/// separate words): "moto g54 5G" is in "motorola moto g54 5G", "moto g5" is not.
fn contains_words(phrase: &str, text: &str) -> bool {
    let words = |value: &'_ str| -> Vec<String> {
        value.split([' ', '(', ')']).filter(|word| !word.is_empty()).map(str::to_owned).collect()
    };
    let needle = words(phrase);
    !needle.is_empty() && words(text).windows(needle.len()).any(|window| window == needle)
}
