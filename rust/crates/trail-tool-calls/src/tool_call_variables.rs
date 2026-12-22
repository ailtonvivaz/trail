//! `${NAME}` rules shared by the batch and the Scenario file.

use std::collections::BTreeSet;

use crate::{ToolCallObject, ToolCallValue};

pub struct ToolCallVariables;

impl ToolCallVariables {
    /// The keys an element query takes, in a batch step and in `assert_element` alike, in order.
    pub const QUERY_KEYS: [&'static str; 6] =
        ["accessibilityIdentifier", "elementId", "index", "label", "role", "value"];

    /// `UPPER_SNAKE_CASE`, starting with a letter.
    pub fn is_name(name: &str) -> bool {
        name.starts_with(|first: char| first.is_ascii_uppercase())
            && name.bytes().all(|byte| byte.is_ascii_uppercase() || byte.is_ascii_digit() || byte == b'_')
    }

    /// The names a text uses, in order.
    pub fn names_in_text(text: &str) -> Vec<&str> {
        let mut names = Vec::new();
        let mut rest = text;
        while let Some((name, after)) = rest.split_once("${").and_then(|(_, opened)| opened.split_once('}')) {
            if Self::is_name(name) {
                names.push(name);
            }
            rest = after;
        }
        names
    }

    /// The names every string of `value` uses, in order.
    pub(crate) fn names_in_value(value: &ToolCallValue) -> Vec<&str> {
        let mut names = Vec::new();
        value.visit_strings(&mut |text| names.extend(Self::names_in_text(text)));
        names
    }

    /// The names a step uses, tool and step keys included, in order, once each.
    pub fn names_in_step(step: &ToolCallObject) -> Vec<&str> {
        let mut seen = BTreeSet::new();
        step.values().flat_map(Self::names_in_value).filter(|name| seen.insert(*name)).collect()
    }

    /// `@e23`: the reference a snapshot printed for an element.
    pub fn is_element_reference(text: &str) -> bool {
        text.strip_prefix("@e")
            .is_some_and(|digits| !digits.is_empty() && digits.bytes().all(|byte| byte.is_ascii_digit()))
    }
}
