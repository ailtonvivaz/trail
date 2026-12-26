//! The opaque source tokens a Session was given, and what each stands for.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, LazyLock, Mutex, PoisonError};

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{AppDataSource, AppDataSourceKind, AppDataSourceListPayload, DiagnosticsContext};

use super::android_app_data_parsers::{AndroidAppDataSourceReference, AndroidAppDataSourceToken};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidAppDataSourceScope {
    pub device_id: String,
    pub session_id: String,
    pub generation: u64,
    pub boot_identity: String,
    pub application_id: String,
}

impl AndroidAppDataSourceScope {
    pub fn new(context: &dyn DiagnosticsContext, application_id: impl Into<String>) -> Self {
        Self {
            device_id: context.device_id().as_str().to_owned(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            boot_identity: context.boot_identity().to_lowercase(),
            application_id: application_id.into(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidAppDataIssuedReference {
    pub kind: AppDataSourceKind,
    pub relative_path: String,
}

struct Entry {
    token_by_reference: HashMap<AndroidAppDataIssuedReference, String>,
    reference_by_token: HashMap<String, AndroidAppDataIssuedReference>,
    last_access: u64,
}

#[derive(Default)]
struct State {
    entries: HashMap<AndroidAppDataSourceScope, Entry>,
    access_clock: u64,
}

const MAXIMUM_SCOPES: usize = 128;
const TOKEN_PREFIX: &str = "android-app-data-";

#[derive(Default)]
pub struct AndroidAppDataSourceRegistry {
    state: Mutex<State>,
}

impl AndroidAppDataSourceRegistry {
    pub fn shared() -> Arc<Self> {
        static SHARED: LazyLock<Arc<AndroidAppDataSourceRegistry>> = LazyLock::new(Arc::default);
        SHARED.clone()
    }

    pub fn publish(
        &self,
        payload: AppDataSourceListPayload,
        scope: &AndroidAppDataSourceScope,
    ) -> TrailResult<AppDataSourceListPayload> {
        // Every entry is replaced whole at the end, so a poisoned lock holds a usable state.
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let previous = state.entries.get(scope);
        let mut token_by_reference = HashMap::new();
        let mut reference_by_token = HashMap::new();
        let mut reserved: HashSet<String> =
            previous.map(|entry| entry.reference_by_token.keys().cloned().collect()).unwrap_or_default();
        let mut published = Vec::with_capacity(payload.sources.len());
        for source in payload.sources {
            AndroidAppDataSourceToken::validate(&source.source_id)?;
            AndroidAppDataSourceReference::parse(&source.source_id)?;
            let reference =
                AndroidAppDataIssuedReference { kind: source.kind, relative_path: source.source_id.clone() };
            let token = previous
                .and_then(|entry| entry.token_by_reference.get(&reference).cloned())
                .unwrap_or_else(|| Self::make_token(&reserved));
            reserved.insert(token.clone());
            token_by_reference.insert(reference.clone(), token.clone());
            reference_by_token.insert(token.clone(), reference);
            published.push(AppDataSource { kind: source.kind, name: source.name, source_id: token });
        }
        state.access_clock = state.access_clock.wrapping_add(1);
        let last_access = state.access_clock;
        state.entries.insert(scope.clone(), Entry { token_by_reference, reference_by_token, last_access });
        while state.entries.len() > MAXIMUM_SCOPES {
            let Some(oldest) = state.entries.iter().min_by_key(|(_, entry)| entry.last_access) else { break };
            let oldest = oldest.0.clone();
            state.entries.remove(&oldest);
        }
        Ok(AppDataSourceListPayload { sources: published, note: payload.note, truncated: payload.truncated })
    }

    pub fn resolve(
        &self,
        source_id: &str,
        scope: &AndroidAppDataSourceScope,
    ) -> TrailResult<AndroidAppDataIssuedReference> {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        state.access_clock = state.access_clock.wrapping_add(1);
        let now = state.access_clock;
        let found = state.entries.get_mut(scope).and_then(|entry| {
            let reference = entry.reference_by_token.get(source_id).cloned()?;
            entry.last_access = now;
            Some(reference)
        });
        found.ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The Android App Data source token was not issued for this Session.",
            )
            .detail("field", "sourceId")
            .detail("reason", "provider_token")
        })
    }

    fn make_token(existing: &HashSet<String>) -> String {
        loop {
            let token = format!("{TOKEN_PREFIX}{}", uuid::Uuid::new_v4());
            if !existing.contains(&token) {
                return token;
            }
        }
    }
}
