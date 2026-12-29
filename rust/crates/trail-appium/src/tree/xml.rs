//! A page source as plain elements and attributes.

use std::collections::HashMap;

use quick_xml::Reader;
use quick_xml::events::{BytesStart, Event};
use trail_base::TrailResult;

use crate::geometry::unreadable;

/// Deeper than any screen; it bounds the walks over a hostile source.
const MAXIMUM_DEPTH: usize = 400;

#[derive(Debug, Default)]
pub(crate) struct XmlElement {
    pub(crate) name: String,
    pub(crate) attributes: HashMap<String, String>,
    pub(crate) children: Vec<XmlElement>,
}

impl XmlElement {
    /// The root element of `source`.
    pub(crate) fn parse(source: &str) -> TrailResult<Self> {
        let mut reader = Reader::from_str(source);
        let mut open: Vec<XmlElement> = vec![XmlElement::default()];
        loop {
            match reader.read_event().map_err(|_| unreadable())? {
                Event::Start(start) => {
                    if open.len() > MAXIMUM_DEPTH {
                        return Err(unreadable());
                    }
                    open.push(element(&start)?);
                }
                Event::Empty(start) => {
                    let child = element(&start)?;
                    open.last_mut().ok_or_else(unreadable)?.children.push(child);
                }
                Event::End(_) => {
                    let closed = open.pop().ok_or_else(unreadable)?;
                    open.last_mut().ok_or_else(unreadable)?.children.push(closed);
                }
                Event::Eof => break,
                _ => {}
            }
        }
        if open.len() != 1 {
            return Err(unreadable());
        }
        open.pop().and_then(|document| document.children.into_iter().next()).ok_or_else(unreadable)
    }

    pub(crate) fn attribute(&self, name: &str) -> Option<&str> {
        self.attributes.get(name).map(String::as_str)
    }

    pub(crate) fn flag(&self, name: &str) -> Option<bool> {
        self.attribute(name).map(|value| value == "true")
    }

    pub(crate) fn number(&self, name: &str) -> Option<f64> {
        self.attribute(name).and_then(|value| value.parse().ok())
    }

    pub(crate) fn any(&self, matches: &dyn Fn(&XmlElement) -> bool) -> bool {
        matches(self) || self.children.iter().any(|child| child.any(matches))
    }
}

fn element(start: &BytesStart<'_>) -> TrailResult<XmlElement> {
    let mut element =
        XmlElement { name: String::from_utf8_lossy(start.name().as_ref()).into_owned(), ..XmlElement::default() };
    for attribute in start.attributes() {
        let attribute = attribute.map_err(|_| unreadable())?;
        let value = attribute.unescape_value().map_err(|_| unreadable())?;
        element.attributes.insert(String::from_utf8_lossy(attribute.key.as_ref()).into_owned(), value.into_owned());
    }
    Ok(element)
}
