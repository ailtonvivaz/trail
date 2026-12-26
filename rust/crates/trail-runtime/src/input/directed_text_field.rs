//! A field is identified before the first write. Text, tree positions and screen coordinates can
//! all change during editing, and a different field can inherit any of them.

use trail_base::{DeviceId, TrailError, TrailErrorCode};

use super::*;
use crate::perception::{PerceptionElement, PerceptionProjection, PerceptionRole, PerceptionSnapshot};
use crate::text::non_blank;

#[derive(Debug, Clone, PartialEq, Eq)]
struct Container {
    role: PerceptionRole,
    identifier: Option<String>,
    owner: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DirectedTextField {
    device_id: DeviceId,
    session_id: String,
    generation: u64,
    application_id: String,
    identifier: String,
    role: PerceptionRole,
    containers: Vec<Container>,
}

impl DirectedTextField {
    pub fn new(target: &ElementTarget, snapshot: &PerceptionSnapshot) -> Option<Self> {
        let identifier = target.accessibility_identifier.as_deref()?;
        non_blank(identifier)?;
        if target.ordinal.is_some() {
            return None;
        }
        let role = target.role.filter(|&r| is_text_entry(r))?;
        let (_, containers) = unique(identifier, role, snapshot)?;
        Some(Self {
            device_id: snapshot.device_id.clone(),
            session_id: snapshot.session_id.clone(),
            generation: snapshot.generation,
            application_id: snapshot.application_id.clone(),
            identifier: identifier.to_owned(),
            role,
            containers,
        })
    }

    pub fn locate<'a>(&self, snapshot: &'a PerceptionSnapshot) -> Option<&'a PerceptionElement> {
        if !(snapshot.device_id == self.device_id
            && snapshot.session_id == self.session_id
            && snapshot.application_id == self.application_id
            && snapshot.generation == self.generation)
        {
            return None;
        }
        let (element, containers) = unique(&self.identifier, self.role, snapshot)?;
        (containers == self.containers).then_some(element)
    }
}

fn unique<'a>(
    identifier: &str,
    role: PerceptionRole,
    snapshot: &'a PerceptionSnapshot,
) -> Option<(&'a PerceptionElement, Vec<Container>)> {
    if !(snapshot.projection == PerceptionProjection::Canonical
        && !snapshot.truncated
        && snapshot.omitted_element_count == 0)
    {
        return None;
    }
    let carries =
        |e: &PerceptionElement| e.accessibility_identifier.as_deref().is_some_and(|i| crate::text::same(i, identifier));
    let index = snapshot.elements.iter().position(carries)?;
    if snapshot.elements[index + 1..].iter().any(carries) {
        return None;
    }
    let field = &snapshot.elements[index];
    if !(field.role == role
        && field.enabled
        && !field.frame_in_screen_points.is_empty()
        && field.clipped_fields.as_ref().is_none_or(Vec::is_empty)
        && ElementQueryResolver::is_on_screen(field, &snapshot.geometry))
    {
        return None;
    }
    let mut parent = field.parent_element_id.as_deref();
    let mut containers = Vec::new();
    for ancestor in snapshot.elements[..index].iter().rev() {
        if Some(ancestor.element_id.as_str()) != parent {
            continue;
        }
        // List views can reuse both the editor and the row identifier for another item.
        if matches!(ancestor.role, PerceptionRole::ListItem | PerceptionRole::List)
            || (ancestor.role != PerceptionRole::Application && ancestor.frame_in_screen_points.is_empty())
        {
            return None;
        }
        containers.push(Container {
            role: ancestor.role,
            identifier: ancestor.accessibility_identifier.clone(),
            owner: ancestor.system_owner.clone(),
        });
        parent = ancestor.parent_element_id.as_deref();
    }
    parent.is_none().then_some((field, containers))
}

fn unidentified_editor() -> TrailError {
    TrailError::new(
        TrailErrorCode::TargetNotActionable,
        "Trail couldn’t identify a single text field. Check the field and its focus before typing.",
    )
    .detail("reason", "text_field_unidentified")
}

impl ElementQueryResolver {
    /// Only a structural child can receive text on behalf of a wrapper. Tap forwarding can also use
    /// overlapping siblings, which does not establish a keyboard destination.
    pub fn resolve_editor(
        query: &ElementQuery,
        snapshot: &PerceptionSnapshot,
    ) -> Result<ResolvedElementQuery, TrailError> {
        let resolved = Self::resolve(query, snapshot)?;
        let Selection::Found { position, candidate_count, matched_by: ElementMatchKind::Exact } =
            Self::select(query, snapshot)
        else {
            return Err(unidentified_editor());
        };
        if !(candidate_count == 1 || query.index.is_some()) {
            return Err(unidentified_editor());
        }
        let selected = &snapshot.elements[position];
        let editor = if is_text_entry(selected.role) {
            if *selected != resolved.element {
                return Err(unidentified_editor());
            }
            resolved
        } else {
            if selected.role != PerceptionRole::Other {
                return Err(unidentified_editor());
            }
            let fields: Vec<&PerceptionElement> = snapshot.elements[position + 1..]
                .iter()
                .take_while(|e| e.depth > selected.depth)
                .filter(|e| is_text_entry(e.role))
                .collect();
            let [child] = fields.as_slice() else {
                return Err(unidentified_editor());
            };
            let identifier = child
                .accessibility_identifier
                .clone()
                .filter(|_| resolved.element == *selected || resolved.element == **child)
                .ok_or_else(unidentified_editor)?;
            let query = ElementQuery::new(ElementQueryFields {
                accessibility_identifier: Some(identifier),
                role: Some(child.role),
                ..ElementQueryFields::default()
            })?;
            let editor = Self::resolve(&query, snapshot)?;
            if editor.element != **child {
                return Err(unidentified_editor());
            }
            editor
        };
        if DirectedTextField::new(&editor.native_target, snapshot).is_none() {
            let error = unidentified_editor();
            return Err(if snapshot.truncated { error.detail("cause", "tree_truncated") } else { error });
        }
        Ok(editor)
    }
}
