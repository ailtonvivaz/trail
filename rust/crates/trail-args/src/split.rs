//! The command line cut into options, values and the terminator, keeping where each came from so
//! that several commands can consume the same line.

use crate::spec::Name;

#[derive(Clone, Debug, PartialEq)]
pub(crate) enum Element {
    Option { name: Name, value: Option<String> },
    Value(String),
    Terminator,
}

/// The position of an element: which argument, and which letter of a `-abc` group.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) struct Index {
    pub input: usize,
    /// `None` is the whole argument and sorts before its letters.
    pub sub: Option<usize>,
}

impl Index {
    pub fn complete(input: usize) -> Self {
        Index { input, sub: None }
    }
}

#[derive(Clone, Debug)]
pub(crate) struct Split {
    pub elements: Vec<(Index, Element)>,
    pub original: Vec<String>,
}

/// An argument that cannot be read at all, such as `---x`.
#[derive(Debug, PartialEq)]
pub(crate) struct InvalidOption(pub String);

fn parse_one(argument: &str, input: usize) -> Result<Vec<(Index, Element)>, InvalidOption> {
    let index = Index::complete(input);
    let remainder = argument.trim_start_matches('-');
    let dashes = argument.len() - remainder.len();
    if remainder.is_empty() {
        return match dashes {
            0 | 1 => Ok(vec![(index, Element::Value(argument.to_owned()))]),
            2 => Ok(vec![(index, Element::Terminator)]),
            _ => Err(InvalidOption(argument.to_owned())),
        };
    }
    match dashes {
        0 => Ok(vec![(index, Element::Value(argument.to_owned()))]),
        1 => {
            let single = |name: &str| {
                let mut letters = name.chars();
                match (letters.next(), letters.next()) {
                    (Some(letter), None) => Name::Short(letter),
                    _ => Name::LongSingleDash(name.to_owned()),
                }
            };
            let (name, value) = match remainder.split_once('=') {
                Some(("", _)) => return Err(InvalidOption(single(remainder).synopsis())),
                Some((name, value)) => (single(name), Some(value.to_owned())),
                None => (single(remainder), None),
            };
            let letters: Vec<char> = match (&name, &value) {
                (Name::LongSingleDash(base), None) => base.chars().collect(),
                _ => Vec::new(),
            };
            match letters.len() {
                0 => Ok(vec![(index, Element::Option { name, value })]),
                1 => {
                    let name = Name::Short(letters[0]);
                    Ok(vec![(index, Element::Option { name, value: None })])
                }
                _ => {
                    let mut result = vec![(index, Element::Option { name, value })];
                    for (sub, letter) in letters.into_iter().enumerate() {
                        let option = Element::Option { name: Name::Short(letter), value: None };
                        result.push((Index { input, sub: Some(sub) }, option));
                    }
                    Ok(result)
                }
            }
        }
        2 => {
            // An empty value after `=` reads as no value at all.
            let (base, value) = argument.split_once('=').unwrap_or((argument, ""));
            let name = match base.strip_prefix("--") {
                Some(long) => Name::Long(long.to_owned()),
                None => Name::LongSingleDash(base.trim_start_matches('-').to_owned()),
            };
            let value = (!value.is_empty()).then(|| value.to_owned());
            Ok(vec![(index, Element::Option { name, value })])
        }
        _ => Err(InvalidOption(argument.to_owned())),
    }
}

impl Split {
    pub fn new(arguments: &[String]) -> Result<Self, InvalidOption> {
        let mut elements = Vec::new();
        let mut terminated = false;
        for (position, argument) in arguments.iter().enumerate() {
            if terminated {
                elements.push((Index::complete(position), Element::Value(argument.clone())));
                continue;
            }
            let parsed = parse_one(argument, position)?;
            terminated = matches!(parsed.first(), Some((_, Element::Terminator)));
            elements.extend(parsed);
        }
        Ok(Split { elements, original: arguments.to_vec() })
    }

    /// Removes a whole argument, or one letter of a group together with the group itself.
    pub fn remove(&mut self, index: Index) {
        match index.sub {
            None => self.elements.retain(|(i, _)| i.input != index.input),
            Some(_) => self
                .elements
                .retain(|(i, _)| !(i.input == index.input && (i.sub.is_none() || *i == index))),
        }
    }

    pub fn pop_front(&mut self) -> Option<(Index, Element)> {
        (!self.elements.is_empty()).then(|| self.elements.remove(0))
    }

    fn position_after(&self, origin: Index) -> Option<usize> {
        self.elements.iter().position(|(i, _)| *i > origin)
    }

    fn terminator_between(&self, origin: Index, target: Index) -> bool {
        self.elements.iter().any(|(i, e)| {
            matches!(e, Element::Terminator) && i.input > origin.input && i.input < target.input
        })
    }

    /// The first whole argument after `origin`, with no terminator in between.
    fn next_complete(&self, origin: Index) -> Option<usize> {
        let start = self.position_after(origin)?;
        let at = start + self.elements[start..].iter().position(|(i, _)| i.sub.is_none())?;
        (!self.terminator_between(origin, self.elements[at].0)).then_some(at)
    }

    /// `-n5`: the text after the letter, when the option is the group's first one.
    pub fn joined_value(&self, origin: Index) -> Option<(Index, String)> {
        if origin.sub != Some(0) {
            return None;
        }
        let value = self.original[origin.input].chars().skip(2).collect();
        Some((Index::complete(origin.input), value))
    }

    pub fn pop_value_after(&mut self, origin: Index) -> Option<(Index, String)> {
        let at = self.next_complete(origin)?;
        let Element::Value(value) = &self.elements[at].1 else { return None };
        let found = (self.elements[at].0, value.clone());
        self.remove(found.0);
        Some(found)
    }

    pub fn pop_any_after(&mut self, origin: Index) -> Option<(Index, String)> {
        let at = self.next_complete(origin)?;
        let index = self.elements[at].0;
        self.remove(index);
        Some((index, self.original[index.input].clone()))
    }

    pub fn pop_front_value(&mut self) -> Option<(Index, String)> {
        let Some((_, Element::Value(_))) = self.elements.first() else { return None };
        match self.elements.remove(0) {
            (index, Element::Value(value)) => Some((index, value)),
            _ => None,
        }
    }

    pub fn contains_name(&self, name: &Name) -> bool {
        self.elements.iter().any(|(_, e)| matches!(e, Element::Option { name: n, .. } if n == name))
    }

    /// Whether anything but a lone terminator is left.
    pub fn has_leftovers(&self) -> bool {
        match self.elements.as_slice() {
            [] => false,
            [(_, only)] => !matches!(only, Element::Terminator),
            _ => true,
        }
    }

    /// The leftovers as the user typed them, a letter of a group only when the group itself is gone.
    pub fn extra_values(&self) -> Vec<String> {
        let complete: Vec<usize> =
            self.elements.iter().filter(|(i, _)| i.sub.is_none()).map(|(i, _)| i.input).collect();
        self.elements
            .iter()
            .filter(|(i, e)| {
                !matches!(e, Element::Terminator)
                    && (i.sub.is_none() || !complete.contains(&i.input))
            })
            .map(|(i, e)| match (i.sub, e) {
                (Some(_), Element::Option { name, value: None }) => name.synopsis(),
                (Some(_), Element::Option { name, value: Some(value) }) => {
                    format!("{}={value}", name.synopsis())
                }
                _ => self.original[i.input].clone(),
            })
            .collect()
    }
}
