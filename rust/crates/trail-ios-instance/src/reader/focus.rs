use crate::surface::{Node, Tree};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_tools::{
    NormalizedRect, ScreenReaderCursor as Cursor, ScreenReaderCursorMatch, ScreenReaderCursorTarget as Target,
    accessibility_limits,
};

pub(super) enum Anchor {
    Unique { id: String, role: String },
    Current { identity: String, index: usize },
}

impl Tree {
    pub(super) fn stationary(&self) -> bool {
        !self.partial && !self.scrolling && !self.transitioning && !self.nodes.iter().any(|n| n.scrolling)
    }

    pub(super) fn focus_target(&self, target: &Target, hit: Option<usize>) -> TrailResult<usize> {
        let absent = || {
            TrailError::new(TrailErrorCode::TargetNotActionable, "Choose a single visible item on a stationary screen.")
                .detail("reason", "reader_focus_changed")
        };
        if !self.stationary() {
            return Err(absent());
        }
        let index = match target {
            Target::Point(_) => hit.ok_or_else(absent)?,
            Target::Element { id } => {
                // Include the same root and containers as the accessibility inspector.
                let projection = std::iter::once((0, None))
                    .chain(self.nodes.iter().enumerate().map(|(i, n)| (i + 1, n.id.as_deref())))
                    .take(accessibility_limits::MAXIMUM_NODE_COUNT);
                let position = ScreenReaderCursorMatch::element_position(id, projection)?;
                let index = position.checked_sub(1).ok_or_else(absent)?;
                if *id != format!("e{position}") && self.unique(id) != Some(index) {
                    return Err(absent());
                }
                index
            }
        };
        self.nodes.get(index).filter(|node| node.visible(self)).map(|_| index).ok_or_else(absent)
    }

    fn unique(&self, id: &str) -> Option<usize> {
        let mut matches = self.nodes.iter().enumerate().filter(|(_, n)| n.id.as_deref() == Some(id));
        let (index, _) = matches.next()?;
        matches.next().is_none().then_some(index)
    }
}

impl Anchor {
    pub(super) fn new(tree: &Tree, index: usize) -> Self {
        let node = &tree.nodes[index];
        if !node.secure
            && let Some(id) = node.id.as_ref().filter(|id| !id.is_empty())
            && tree.unique(id) == Some(index)
        {
            return Self::Unique { id: id.clone(), role: node.role.clone() };
        }
        Self::Current { identity: tree.identity.clone(), index }
    }

    pub(super) fn identified(&self) -> bool {
        matches!(self, Self::Unique { .. })
    }

    pub(super) fn resolve(&self, tree: &Tree) -> Option<usize> {
        let index = match self {
            Self::Unique { id, role } => {
                let index = tree.unique(id)?;
                let node = tree.nodes.get(index)?;
                if node.secure || node.role != *role {
                    return None;
                }
                index
            }
            Self::Current { identity, index } if *identity == tree.identity => *index,
            Self::Current { .. } => return None,
        };
        tree.nodes.get(index)?.visible(tree).then_some(index)
    }
}

impl Node {
    pub(super) fn center(&self) -> (f64, f64) {
        let [x, y, w, h] = self.frame;
        (x + w / 2., y + h / 2.)
    }

    pub(super) fn visible(&self, tree: &Tree) -> bool {
        let (x, y) = self.center();
        let viewport = tree.geometry.viewport_in_screen_points;
        !self.offscreen
            && !self.covered
            && self.role != "container"
            && self.frame[2] > 0.
            && self.frame[3] > 0.
            && (0.0..viewport.width).contains(&x)
            && (0.0..viewport.height).contains(&y)
    }

    pub(super) fn can_activate(&self) -> bool {
        !self.secure
            && !self.disabled
            && matches!(self.role.as_str(), "button" | "switch" | "link" | "textField" | "searchField")
    }

    pub(super) fn phrase(&self) -> String {
        if self.secure {
            return "secure text field".into();
        }
        let mut words = vec![];
        for part in [self.label.as_deref(), self.value.as_deref()].into_iter().flatten() {
            if !part.trim().is_empty() && !words.contains(&part) {
                words.push(part);
            }
        }
        if self.role != "text" || words.is_empty() {
            words.push(self.role.as_str());
        }
        if self.selected == Some(true) {
            words.push("selected");
        }
        if self.disabled {
            words.push("disabled");
        }
        words.join(", ")
    }

    pub(super) fn cursor(&self, tree: &Tree, index: usize, app: &str) -> TrailResult<Cursor> {
        let bounds = tree.geometry.viewport_in_screen_points;
        let [x, y, w, h] = self.frame;
        let l = (x / bounds.width).clamp(0., 1.);
        let t = (y / bounds.height).clamp(0., 1.);
        let r = ((x + w) / bounds.width).clamp(0., 1.);
        let b = ((y + h) / bounds.height).clamp(0., 1.);
        let frame = NormalizedRect::new(l, t, r - l, b - t)?;
        let element_id = (index + 1 < accessibility_limits::MAXIMUM_NODE_COUNT).then(|| format!("e{}", index + 1));
        let label = if self.secure { Some(self.phrase()) } else { self.label.clone().or_else(|| Some(self.phrase())) };
        Ok(Cursor { element_id, frame: Some(frame), label, application_id: Some(app.to_owned()), rotor: None })
    }
}

#[cfg(test)]
mod instance_tests {
    use super::super::{Command, Effect, State};
    use super::*;
    use crate::surface::observation;
    use serde_json::{Value, json};

    fn read(nodes: Value, revision: &str) -> Tree {
        observation(json!({
            "partial":false, "nodes":nodes, "revision":revision.repeat(64),
            "geometry":{"width":100.,"height":220.,"scale":2.,"orientation":1,"revision":1}
        }))
        .unwrap()
    }

    #[test]
    fn the_same_id_must_still_be_unique_visible_and_have_the_same_role() {
        let item = json!({"role":"button","id":"one","frame":[5,7,18,30]});
        let anchor = Anchor::new(&read(json!([item]), "a"), 0);
        assert_eq!(anchor.resolve(&read(json!([{"role":"text","frame":[0,0,3,3]},item]), "b")), Some(1));
        assert_eq!(anchor.resolve(&read(json!([item, item]), "a")), None);
        for (key, value) in
            [("role", json!("switch")), ("covered", json!(true)), ("offscreen", json!(true)), ("secure", json!(true))]
        {
            let mut other = item.clone();
            other[key] = value;
            assert_eq!(anchor.resolve(&read(json!([other]), "a")), None);
        }
    }

    #[test]
    fn focus_uses_the_inspector_projection_and_rejects_hidden_or_ambiguous_targets() {
        let mut tree = read(
            json!([
                {"id":"group","role":"container","frame":[0,0,100,200]},
                {"id":"same","role":"text","frame":[0,0,20,10]},
                {"id":"same","role":"text","frame":[0,10,20,10]},
                {"id":"move","role":"button","frame":[0,40,60,10]},
                {"id":"hidden","role":"button","frame":[0,90,60,10],"covered":true}
            ]),
            "a",
        );
        let by_id = |name: &str| Target::Element { id: name.to_owned() };
        for name in ["e0", "group", "same", "hidden", "absent"] {
            assert!(tree.focus_target(&by_id(name), None).is_err());
        }
        let point = Target::Point(trail_runtime::NormalizedPoint::new(0.3, 0.2).unwrap());
        assert!(tree.focus_target(&point, None).is_err());
        assert!(tree.focus_target(&point, Some(15)).is_err());
        assert_eq!(tree.focus_target(&point, Some(3)).unwrap(), 3);
        assert_eq!(tree.focus_target(&by_id("move"), None).unwrap(), 3);
        let index = tree.focus_target(&by_id("e4"), None).unwrap();
        let mut state = State::default();
        let first = state.land(&tree, "com.example.app", None, Some(index)).unwrap();
        assert_eq!(first.cursor.unwrap().element_id.as_deref(), Some("e4"));
        assert_eq!(state.current(&tree), Some(3));
        let same = state.land(&tree, "com.example.app", Some(index), Some(index)).unwrap();
        assert_eq!(same.utterances.len(), 1);
        tree.transitioning = true;
        assert!(tree.focus_target(&by_id("e4"), None).is_err());
    }

    #[test]
    fn simulated_focus_never_promotes_a_duplicate_or_reads_a_secret() {
        let nodes = json!([
            {"id":"same","role":"container","frame":[0,0,100,200]},
            {"id":"same","role":"button","frame":[0,0,10,10],"disabled":true},
            {"role":"textField","frame":[0,40,60,10],"label":"hidden","value":"secret","secure":true},
            {"role":"text","frame":[0,350,90,10]}
        ]);
        let tree = read(nodes.clone(), "a");
        let anchor = Anchor::new(&tree, 1);
        assert!(!anchor.identified());
        assert_eq!(anchor.resolve(&read(nodes, "b")), None);
        assert!(!tree.nodes[1].can_activate());
        let mut state = State::default();
        let first = state.navigate(Command::First, &tree, "com.example.app").unwrap();
        assert!(first.utterances[0].text.contains("disabled"));
        let next = state.navigate(Command::Next, &tree, "com.example.app").unwrap();
        assert_eq!(next.utterances[0].text, "secure text field");
        assert_eq!(next.cursor.unwrap().label.as_deref(), Some("secure text field"));
        let last = state.navigate(Command::Next, &tree, "com.example.app").unwrap();
        assert_eq!(last.effect, Some(Effect::None));
        assert!(last.utterances.is_empty());
    }
}
