//! A silent reader over the same accessibility observations as inspection. It
//! never changes host accessibility, sends synthetic speech or changes input routing.
mod focus;
mod posts;
use crate::{
    Control, Inner,
    surface::{self, Tree},
};
use async_trait::async_trait;
use focus::Anchor;
use serde_json::json;
use std::sync::Arc;
use std::time::{Duration, SystemTime};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_instance::{
    reader::{Reader, Transcript, require_enabled},
    unavailable,
};
use trail_tools::{
    ApplicationAnnouncementsProviderPayload, ScreenReaderCommand as Command, ScreenReaderCommandEffect as Effect,
    ScreenReaderCommandPath as Path, ScreenReaderCommandProviderPayload as Receipt, ScreenReaderCursor as Cursor,
    ScreenReaderCursorTarget as Target, ScreenReaderSpeechMark, ScreenReaderSpeechProviderPayload,
};

#[derive(Default)]
pub(super) struct State {
    enabled: bool,
    generation: String,
    focus: Option<Anchor>,
    history: Transcript,
    posts: u64,
}

fn changed() -> TrailError {
    TrailError::new(
        TrailErrorCode::TargetNotActionable,
        "Focus a visible, enabled control with a unique identifier before activating it.",
    )
    .detail("reason", "reader_focus_changed")
}

impl State {
    fn synchronize(&mut self, inner: &Inner) {
        if self.generation != inner.lease.target.generation {
            self.generation.clone_from(&inner.lease.target.generation);
            self.history.clear();
            self.focus = None;
            self.posts = 0;
        }
    }

    fn current(&mut self, tree: &Tree) -> Option<usize> {
        let index = self.focus.as_ref()?.resolve(tree);
        if index.is_none() {
            self.focus = None;
        }
        index
    }

    fn navigate(&mut self, command: Command, tree: &Tree, app: &str) -> TrailResult<Receipt> {
        let before = self.current(tree);
        let eligible = tree.nodes.iter().enumerate().filter(|(_, node)| node.visible(tree)).map(|(i, _)| i);
        let next = match command {
            Command::First => eligible.into_iter().next(),
            Command::Last => eligible.into_iter().next_back(),
            Command::Next => eligible.into_iter().find(|&i| before.is_none_or(|b| i > b)),
            Command::Previous => eligible.into_iter().rfind(|&i| before.is_none_or(|b| i < b)),
            _ => return Err(unavailable("screen_reader_command")),
        };
        self.land(tree, app, before, next)
    }

    fn land(&mut self, tree: &Tree, app: &str, before: Option<usize>, next: Option<usize>) -> TrailResult<Receipt> {
        let mark = self.history.mark();
        let cursor = if let Some(index) = next.or(before) {
            let node = &tree.nodes[index];
            let cursor = node.cursor(tree, index, app)?;
            if next.is_some() {
                self.focus = Some(Anchor::new(tree, index));
                self.history.record(node.phrase(), SystemTime::now(), None);
            }
            Some(cursor)
        } else {
            None
        };
        let utterances = self.history.speech(Some(mark)).utterances;
        let effect = Effect::observed(next.is_some() && next != before, false, !utterances.is_empty());
        Ok(Receipt { path: Path::ReaderCommand, cursor, utterances, effect: Some(effect) })
    }

    async fn activate(&mut self, inner: &Arc<Inner>, tree: Tree) -> TrailResult<Receipt> {
        let index = self.current(&tree).ok_or_else(changed)?;
        let node = &tree.nodes[index];
        if !node.can_activate() || self.focus.as_ref().is_none_or(|a| !a.identified()) {
            return Err(changed());
        }
        let (x, y) = node.center();
        // Re-read the identified leaf after a short quiet interval. The hit projection
        // excludes containers, so compare the actual hit, never two projection indices.
        tokio::time::sleep(Duration::from_millis(60)).await;
        let fresh = inner.reader_tree().await?;
        if !fresh.stationary()
            || self.current(&fresh) != Some(index)
            || fresh.revision != tree.revision
            || fresh.geometry != tree.geometry
            || &fresh.nodes[index] != node
        {
            return Err(changed());
        }
        let args = json!({"revision":tree.revision,"x":x,"y":y});
        let hit = inner.exchange("hit_test", "", args.clone()).await?.value;
        if hit["hit"]["kind"] != "exact" {
            return Err(changed());
        }
        let index = hit["hit"]["index"].as_u64().and_then(|i| usize::try_from(i).ok()).ok_or_else(changed)?;
        let checked = surface::observation(hit)?;
        if !checked.stationary()
            || checked.revision != tree.revision
            || checked.geometry != tree.geometry
            || checked.nodes.get(index) != Some(node)
        {
            return Err(changed());
        }
        inner.mutate("touch", args).await?;
        // Delivery is all that the touch ticket establishes. The next observation
        // resolves focus on the new screen and supplies any application posts.
        Ok(Receipt { path: Path::Gesture, cursor: None, utterances: vec![], effect: None })
    }
}

impl Inner {
    async fn reader_tree(&self) -> TrailResult<Tree> {
        Ok(self.inspection(None).await?.0)
    }
}

#[async_trait]
impl Reader for Control {
    async fn enabled(&self) -> TrailResult<bool> {
        Ok(self.run.reader.lock().await.enabled)
    }
    async fn set_enabled(&self, enabled: bool) -> TrailResult<bool> {
        let mut state = self.run.reader.lock().await;
        state.enabled = enabled;
        if !enabled {
            state.focus = None;
            state.history.clear();
        }
        Ok(enabled)
    }
    async fn cursor(&self) -> TrailResult<Option<Cursor>> {
        let inner = self.run.current.read().await;
        let mut state = self.run.reader.lock().await;
        state.synchronize(&inner);
        if !state.enabled || state.focus.is_none() {
            return Ok(None);
        }
        let tree = inner.reader_tree().await?;
        if !tree.stationary() {
            return Ok(None);
        }
        state.current(&tree).map(|i| tree.nodes[i].cursor(&tree, i, &inner.app)).transpose()
    }
    async fn move_focus(&self, target: &Target) -> TrailResult<Receipt> {
        let inner = self.run.current.read().await;
        let mut state = self.run.reader.lock().await;
        state.synchronize(&inner);
        require_enabled(state.enabled)?;
        let point = match target {
            Target::Element { .. } => None,
            Target::Point(point) => Some(*point),
        };
        let (tree, hit) = inner.inspection(point).await?;
        let next = tree.focus_target(target, hit)?;
        let before = state.current(&tree);
        state.land(&tree, &inner.app, before, Some(next))
    }

    async fn command(&self, action: Command) -> TrailResult<Receipt> {
        let inner = self.run.current.read().await;
        let mut state = self.run.reader.lock().await;
        state.synchronize(&inner);
        require_enabled(state.enabled)?;
        let tree = inner.reader_tree().await?;
        if !tree.stationary() {
            return Err(changed());
        }
        if action == Command::Activate {
            state.activate(&inner, tree).await
        } else {
            state.navigate(action, &tree, &inner.app)
        }
    }
    async fn speech(&self, since: Option<ScreenReaderSpeechMark>) -> TrailResult<ScreenReaderSpeechProviderPayload> {
        let inner = self.run.current.read().await;
        let mut state = self.run.reader.lock().await;
        state.synchronize(&inner);
        if state.enabled && inner.supports("announcements") {
            state.read_posts(&inner).await?;
        }
        Ok(state.history.speech(since))
    }
    async fn announcements(
        &self,
        since: Option<ScreenReaderSpeechMark>,
    ) -> TrailResult<ApplicationAnnouncementsProviderPayload> {
        let inner = self.run.current.read().await;
        let mut state = self.run.reader.lock().await;
        state.synchronize(&inner);
        state.read_posts(&inner).await?;
        Ok(state.history.announcements(since, &inner.app))
    }
}
