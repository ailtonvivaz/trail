//! What SpringBoard's FrontBoard log says about which applications show and run.

use std::collections::{BTreeSet, HashMap};
use std::sync::LazyLock;

use regex::Regex;
use trail_runtime::{ApplicationRunState, ApplicationSurface};

/// The apps FrontBoard has seen run and end. Measured on iOS 27.2: an app's end logs
/// `task state to: Not Running` and nothing after it; a suspended app keeps logging workspace
/// states (`XX-None`), so every other event of an app means its process exists.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct FrontBoardRunningApplications {
    running: BTreeSet<String>,
    ended: BTreeSet<String>,
    /// The record covers the boot: an app never seen does not run.
    pub complete: bool,
}

impl FrontBoardRunningApplications {
    /// `None` until a history read has seeded the record: before it, the live events alone know
    /// too little to tell an app that ended from one never seen.
    pub fn state(&self) -> Option<ApplicationRunState> {
        (self.complete || !self.running.is_empty() || !self.ended.is_empty())
            .then(|| ApplicationRunState::new(self.running.clone(), self.ended.clone(), self.complete))
    }

    pub fn apply(&mut self, event: &FrontBoardEvent) {
        match event {
            FrontBoardEvent::Terminated(identifier) => {
                self.running.remove(identifier);
                self.ended.insert(identifier.clone());
            }
            FrontBoardEvent::Foreground(identifier)
            | FrontBoardEvent::Background(identifier)
            | FrontBoardEvent::OnScreen(identifier, _)
            | FrontBoardEvent::OffScreen(identifier) => {
                self.running.insert(identifier.clone());
                self.ended.remove(identifier);
            }
            FrontBoardEvent::Home | FrontBoardEvent::Focus(_) => {}
        }
    }

    /// This record with every app `newer` saw taken from it.
    #[must_use]
    pub fn overridden(&self, newer: &Self) -> Self {
        let mut merged = self.clone();
        merged.running = &(&self.running - &newer.ended) | &newer.running;
        merged.ended = &(&self.ended - &newer.running) | &newer.ended;
        merged
    }

    pub fn replay<S: AsRef<str>>(lines: &[S], complete: bool) -> Self {
        let mut record = Self::default();
        for event in lines.iter().filter_map(|line| FrontBoardLineParser::event(line.as_ref())) {
            record.apply(&event);
        }
        record.complete = complete;
        record
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum FrontBoardEvent {
    Foreground(String),
    Background(String),
    Terminated(String),
    /// A Home-only surface came forward: no app is in front.
    Home,
    /// The app's workspace is on screen (`FV-`), with its focal priority: on a split screen
    /// both apps are `FV-Focal`, the one with focus at the higher priority (101 against 100).
    OnScreen(String, i64),
    /// The app's workspace left the screen but still runs in front (`FG-`), on its way out.
    OffScreen(String),
    /// The keyboard focus moved to this scene: on a split screen, the side last touched.
    Focus(String),
}

/// The app with focus and its process, for a Tool that samples it (Performance).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct FrontBoardForegroundProcess {
    pub application_id: String,
    pub process_id: i64,
}

fn pattern(source: &str) -> Regex {
    // Every pattern is written here and compiled by the tests.
    Regex::new(source).expect("a fixed pattern")
}

/// "appSceneTokenWithFocus <old scene> -> <new scene>", scenes named
/// `…sceneID%3A<bundle id>-<suffix>`; the suffix is a UUID for one app and `default` for
/// another, so the scene is matched against the apps on screen, not parsed. Measured on iOS
/// 27.2 (iPhone Duo): logged on each touch on the other side of a split screen, while
/// FrontBoard logs nothing.
static FOCUS: LazyLock<Regex> = LazyLock::new(|| pattern(r"appSceneTokenWithFocus .* -> \S*sceneID%3A(\S+)"));

/// A cold launch logs `Foreground` while the process is still pending, with pid `-1`.
static PROCESS: LazyLock<Regex> = LazyLock::new(|| {
    pattern(r"\[app<([A-Za-z0-9.\-_]+)>:(-?[0-9]+)\] Setting process (visibility|task state) to: (.+?)\s*$")
});

/// "Workspace state did change: FV-Focal[100] --> XX-None[0]": the new state's kind and
/// priority. `FV-` is on screen, `FG-` in front but off screen, `BG-` and `XX-` off it.
static WORKSPACE: LazyLock<Regex> = LazyLock::new(|| {
    pattern(r"\[app<([A-Za-z0-9.\-_]+)>:(-?[0-9]+)\] Workspace state did change: \S+ --> (FV|FG|BG|XX)-\w+\[([0-9]+)\]")
});

/// SpringBoard surfaces that only show over the Home Screen: in front, no app is.
const HOME_SURFACES: [&str; 1] = [
    // App Library (iOS 27.2, iPhone Duo).
    "com.apple.DocumentManager.DockFolderViewService",
];

/// System processes whose workspace shows on screen without being an app beside the user's:
/// the keyboard, drag-and-drop, Spotlight, widgets.
const SYSTEM_SURFACES: [&str; 3] = ["com.apple.InputUI", "com.apple.DragUI.druid", "com.apple.Spotlight"];

pub struct FrontBoardLineParser;

impl FrontBoardLineParser {
    /// Log predicate for authoritative foreground transitions. Since iOS 27, `InputUI` runs its
    /// own FrontBoard workspace and logs `Background` for apps SpringBoard still shows in the
    /// foreground, so only SpringBoard's scene host may drive the foreground surface. Its
    /// workspace states come too: SpringBoard sometimes drops an app from the screen without
    /// logging `Background`, and the workspace state is the only trace left.
    /// SpringBoard's keyboard focus comes too: on a split screen it is the only trace of which
    /// side the person last touched.
    pub const LOG_PREDICATE: &'static str = "process == \"SpringBoard\" AND ((subsystem == \"com.apple.FrontBoard\" AND (category == \"Process\" OR category == \"ProcessWorkspace\")) OR (subsystem == \"com.apple.SpringBoard\" AND category == \"KeyboardFocus\"))";

    pub fn event(line: &str) -> Option<FrontBoardEvent> {
        if let Some(found) = FOCUS.captures(line) {
            return Some(FrontBoardEvent::Focus(found[1].to_owned()));
        }
        if let Some(found) = WORKSPACE.captures(line) {
            let bundle_id = &found[1];
            if HOME_SURFACES.contains(&bundle_id)
                || SYSTEM_SURFACES.contains(&bundle_id)
                || bundle_id.starts_with("com.apple.chrono.")
            {
                return None;
            }
            let bundle_id = bundle_id.to_owned();
            return match &found[3] {
                "FV" => found[4].parse().ok().map(|priority| FrontBoardEvent::OnScreen(bundle_id, priority)),
                "FG" => Some(FrontBoardEvent::OffScreen(bundle_id)),
                _ => Some(FrontBoardEvent::Background(bundle_id)),
            };
        }
        let found = PROCESS.captures(line)?;
        let bundle_id = &found[1];
        if bundle_id.starts_with("com.apple.chrono.") || bundle_id.to_lowercase().contains("widgetrenderer") {
            return None;
        }
        let (field, value) = (&found[3], &found[4]);
        if HOME_SURFACES.contains(&bundle_id) {
            return (field == "visibility" && value == "Foreground").then_some(FrontBoardEvent::Home);
        }
        match (field, value) {
            ("visibility", "Foreground") => Some(FrontBoardEvent::Foreground(bundle_id.to_owned())),
            ("visibility", "Background") => Some(FrontBoardEvent::Background(bundle_id.to_owned())),
            ("task state", "Not Running") => Some(FrontBoardEvent::Terminated(bundle_id.to_owned())),
            _ => None,
        }
    }

    /// The app with focus in `lines`, the same one the application context reports, with its
    /// last known process; `None` when no app is in front or its process never ran.
    pub fn foreground_process<S: AsRef<str>>(lines: &[S]) -> Option<FrontBoardForegroundProcess> {
        let application_id = Self::replay_visible(lines)?.top()?;
        let process_id = Self::process_id(&application_id, lines)?;
        Some(FrontBoardForegroundProcess { application_id, process_id })
    }

    /// The app's last positive pid in the log; a cold launch logs `-1` until the process exists.
    pub fn process_id<S: AsRef<str>>(bundle_id: &str, lines: &[S]) -> Option<i64> {
        let tag = format!("[app<{bundle_id}>:");
        lines
            .iter()
            .filter_map(|line| {
                let line = line.as_ref();
                let rest = &line[line.find(&tag)? + tag.len()..];
                rest[..rest.find(']')?].parse::<i64>().ok().filter(|value| *value > 0)
            })
            .last()
    }

    pub fn replay<S: AsRef<str>>(lines: &[S]) -> ApplicationSurface {
        Self::surface(Self::replay_visible(lines).as_ref())
    }

    /// `None` when no transition was logged: unknown, not Home.
    pub fn replay_visible<S: AsRef<str>>(lines: &[S]) -> Option<FrontBoardVisibleApplications> {
        let mut visible = FrontBoardVisibleApplications::default();
        let mut saw_transition = false;
        for event in lines.iter().filter_map(|line| Self::event(line.as_ref())) {
            saw_transition = true;
            visible.apply(&event);
        }
        saw_transition.then_some(visible)
    }

    pub fn surface(visible: Option<&FrontBoardVisibleApplications>) -> ApplicationSurface {
        match visible {
            None => ApplicationSurface::Unknown,
            Some(visible) => visible.top().map_or(ApplicationSurface::Home, ApplicationSurface::Application),
        }
    }
}

/// Apps SpringBoard shows, oldest first. A system prompt (the Contacts limited-access sheet, for
/// one) runs as its own app on top of the one that asked; when it goes away the asking app is
/// still in front without logging `Foreground` again, so the surface falls back to it, not Home.
///
/// The workspace states tell which apps are on screen: `FV-`, the one brought forward last at the
/// higher priority (101 against 100 on a split screen). A touch on the other side changes no
/// workspace state; only SpringBoard's keyboard focus follows it, so focus is the app that last
/// took the keyboard focus while on screen, else the highest priority.
#[derive(Debug, Clone, Default)]
pub struct FrontBoardVisibleApplications {
    stack: Vec<String>,
    /// On-screen apps by workspace priority, with the order their state last changed.
    screen: HashMap<String, (i64, u64)>,
    order: u64,
    /// The app that last took SpringBoard's keyboard focus.
    focused: Option<String>,
}

impl FrontBoardVisibleApplications {
    /// The app with focus.
    pub fn top(&self) -> Option<String> {
        self.on_screen().into_iter().next().or_else(|| self.stack.last().cloned())
    }

    /// Every app on screen, the focused one first; the top of the stack when no workspace state
    /// was seen for it.
    pub fn on_screen(&self) -> Vec<String> {
        let mut entries: Vec<_> = self.screen.iter().collect();
        entries.sort_by(|left, right| right.1.cmp(left.1));
        let mut ranked: Vec<String> = entries.into_iter().map(|(identifier, _)| identifier.clone()).collect();
        if let Some(index) = ranked.iter().position(|identifier| Some(identifier) == self.focused.as_ref()) {
            let focused = ranked.remove(index);
            ranked.insert(0, focused);
        }
        if ranked.is_empty() {
            return self.stack.last().cloned().into_iter().collect();
        }
        ranked
    }

    pub fn apply(&mut self, event: &FrontBoardEvent) {
        match event {
            FrontBoardEvent::Foreground(identifier) => {
                self.stack.retain(|other| other != identifier);
                self.stack.push(identifier.clone());
            }
            FrontBoardEvent::Background(identifier) | FrontBoardEvent::Terminated(identifier) => {
                self.stack.retain(|other| other != identifier);
                self.leave_screen(identifier);
            }
            FrontBoardEvent::OnScreen(identifier, priority) => {
                self.order = self.order.wrapping_add(1);
                self.screen.insert(identifier.clone(), (*priority, self.order));
            }
            FrontBoardEvent::OffScreen(identifier) => self.leave_screen(identifier),
            FrontBoardEvent::Focus(scene) => {
                // The scene of an app on screen; another scene (Home, a system surface) leaves
                // the focus where it was.
                let owner = self
                    .screen
                    .keys()
                    .filter(|identifier| {
                        scene.strip_prefix(identifier.as_str()).is_some_and(|rest| rest.starts_with('-'))
                    })
                    .max_by_key(|identifier| identifier.len());
                if let Some(owner) = owner {
                    self.focused = Some(owner.clone());
                }
            }
            FrontBoardEvent::Home => {
                self.stack.clear();
                self.screen.clear();
                self.focused = None;
            }
        }
    }

    fn leave_screen(&mut self, identifier: &str) {
        self.screen.remove(identifier);
        if self.focused.as_deref() == Some(identifier) {
            self.focused = None;
        }
    }
}
