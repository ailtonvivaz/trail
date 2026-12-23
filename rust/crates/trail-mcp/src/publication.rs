//! The tools a server publishes right now: the catalog filtered by the session's toolsets, plus the
//! selection's explicit tools. `tools/list` and `tools/call` read it, so a change of toolsets takes
//! effect without restarting the server.
//!
//! Two things change them, and the latest one wins for the toolset it touched: the session itself
//! (`set_toolsets`) and the saved setting, from any surface.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use serde_json::{Map, Value};

use crate::catalog;
use crate::result::{CallToolResult, ToolFailure};
use crate::selection::TrailMcpToolSelection;
use crate::tool::Tool;
use crate::toolsets::{self, Toolsets, TrailMcpSessionToolsets};
use crate::values::TrailToolset;

/// Runs one tool.
#[async_trait]
pub trait ToolHandler: Send + Sync {
    async fn call(&self, arguments: Map<String, Value>) -> Result<CallToolResult, ToolFailure>;

    /// The arguments as every attempt of one call sends them: a tool that reads a file for a call
    /// reads it once, before anybody is asked about it.
    fn pin_arguments(&self, arguments: Map<String, Value>) -> Result<Map<String, Value>, ToolFailure> {
        Ok(arguments)
    }
}

#[derive(Clone)]
pub struct ToolDefinition {
    pub tool: Tool,
    pub handler: Arc<dyn ToolHandler>,
}

pub struct Publication {
    catalog: Vec<ToolDefinition>,
    selection: TrailMcpToolSelection,
    enabled: Toolsets,
    /// The saved setting as the daemon last told it: only what changes in it reaches the session.
    saved: Toolsets,
    published: Vec<ToolDefinition>,
    published_by_name: HashMap<String, usize>,
    catalog_names: HashSet<String>,
}

impl Publication {
    pub fn new(catalog: Vec<ToolDefinition>, selection: TrailMcpToolSelection, mut enabled: Toolsets) -> Self {
        enabled.insert(TrailToolset::Basic);
        let catalog_names = catalog.iter().map(|definition| definition.tool.name.clone()).collect();
        let mut publication = Self {
            catalog,
            selection,
            saved: enabled.clone(),
            enabled,
            published: Vec::new(),
            published_by_name: HashMap::new(),
            catalog_names,
        };
        publication.recompute();
        publication
    }

    /// Publishes exactly `definitions`, whatever the toolsets say (a server built around fixed
    /// tools).
    pub fn fixed(definitions: Vec<ToolDefinition>) -> Self {
        Self::new(
            definitions,
            TrailMcpToolSelection::new(None, true, Vec::new()),
            TrailToolset::ALL.iter().copied().collect(),
        )
    }

    pub fn tools(&self) -> Vec<&Tool> {
        self.published.iter().map(|definition| &definition.tool).collect()
    }

    pub fn session(&self) -> TrailMcpSessionToolsets {
        TrailMcpSessionToolsets { enabled: self.enabled.clone(), pinned: self.selection.is_pinned() }
    }

    pub fn definition(&self, name: &str) -> Option<&ToolDefinition> {
        self.published_by_name.get(name).and_then(|index| self.published.get(*index))
    }

    /// The off toolset of a tool that exists but is not published, to tell the caller how to get it.
    pub fn disabled_toolset(&self, name: &str) -> Option<TrailToolset> {
        if !self.catalog_names.contains(name) || self.published_by_name.contains_key(name) {
            return None;
        }
        toolsets::toolset_containing(name)
    }

    /// Applies what changed in the saved setting; the rest of what the session turned on or off
    /// stays. Whether that changed what is published.
    pub fn follow(&mut self, saved: Toolsets) -> bool {
        let mut enabled = &self.enabled | &(&saved - &self.saved);
        enabled.retain(|toolset| saved.contains(toolset) || !self.saved.contains(toolset));
        self.saved = saved;
        self.publish(enabled)
    }

    /// Whether `enabled` changed what is published.
    fn publish(&mut self, mut enabled: Toolsets) -> bool {
        enabled.insert(TrailToolset::Basic);
        if enabled == self.enabled {
            return false;
        }
        self.enabled = enabled;
        self.recompute();
        true
    }

    fn recompute(&mut self) {
        let names = catalog::published_names(&self.selection, &self.enabled);
        self.published = self
            .catalog
            .iter()
            .filter(|definition| names.as_ref().is_none_or(|names| names.contains(&definition.tool.name)))
            .cloned()
            .collect();
        self.published_by_name = self
            .published
            .iter()
            .enumerate()
            .map(|(index, definition)| (definition.tool.name.clone(), index))
            .collect();
    }
}

tokio::task_local! {
    static CURRENT: Arc<SessionPublication>;
}

/// The publication of a running session, which `set_toolsets` and the saved setting both change.
pub struct SessionPublication {
    state: Mutex<SessionState>,
    /// Tells the client that the tool list changed.
    announce: Box<dyn Fn() + Send + Sync>,
}

struct SessionState {
    publication: Publication,
    client_initialized: bool,
}

impl SessionPublication {
    /// `announce` runs after every change, once the client has initialized: no notification goes out
    /// before that.
    pub fn new(publication: Publication, announce: impl Fn() + Send + Sync + 'static) -> Arc<Self> {
        let state = Mutex::new(SessionState { publication, client_initialized: false });
        Arc::new(Self { state, announce: Box::new(announce) })
    }

    /// The session of the tool call that is running, so the toolset tools read and change that
    /// session. `None` outside a server, where there is only the saved setting.
    pub fn current() -> Option<Arc<Self>> {
        CURRENT.try_with(Clone::clone).ok()
    }

    /// Runs a tool call of this session.
    pub async fn during<F: Future>(self: Arc<Self>, call: F) -> F::Output {
        CURRENT.scope(self, call).await
    }

    pub fn read<T>(&self, read: impl FnOnce(&Publication) -> T) -> T {
        read(&self.lock().publication)
    }

    pub fn session(&self) -> TrailMcpSessionToolsets {
        self.read(Publication::session)
    }

    pub fn mark_client_initialized(&self) {
        self.lock().client_initialized = true;
    }

    /// Applies what changed in the saved setting.
    pub fn follow(&self, saved: Toolsets) {
        let announces = {
            let mut state = self.lock();
            state.publication.follow(saved) && state.client_initialized
        };
        if announces {
            (self.announce)();
        }
    }

    /// Changes the toolsets of this session, until it ends; whether that changed anything. `change`
    /// is given the current ones here, so calls that run side by side do not undo each other.
    pub fn apply(&self, change: impl FnOnce(&Toolsets) -> Result<Toolsets, ToolFailure>) -> Result<bool, ToolFailure> {
        let (changed, client_initialized) = {
            let mut state = self.lock();
            let toolsets = change(&state.publication.enabled)?;
            (state.publication.publish(toolsets), state.client_initialized)
        };
        if changed && client_initialized {
            (self.announce)();
        }
        Ok(changed)
    }

    fn lock(&self) -> MutexGuard<'_, SessionState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }
}
