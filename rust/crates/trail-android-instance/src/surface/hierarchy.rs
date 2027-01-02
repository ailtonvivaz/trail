//! Join the accessibility walk to the selector by node id and order. Only the selector
//! supplies text. Keep a filtered node's children under their closest retained ancestor.
use trail_base::TrailResult;
use trail_instance::invalid_reply;

use super::stale_observation;

pub(super) struct Hierarchy<'a> {
    records: std::str::SplitTerminator<'a, char>,
    parents: Vec<usize>,
}

pub(super) struct Entry<'a> {
    pub parent: usize,
    pub flags: &'a str,
    pub id: &'a str,
    pub bounds: [i32; 4],
}

impl<'a> Hierarchy<'a> {
    pub fn new(reply: &'a str) -> Self {
        Self { records: reply.split_terminator('\u{1e}'), parents: Vec::new() }
    }

    fn visible(&mut self) -> TrailResult<Option<Entry<'a>>> {
        let bad = || invalid_reply("android_accessibility_structure");
        for row in &mut self.records {
            // depth, class, resource name, flags, bounds, text, description, hint, node id
            let mut fields = row.split('\t');
            let depth: usize = fields.next().ok_or_else(bad)?.parse().map_err(|_| bad())?;
            if depth > self.parents.len() || depth > 512 {
                return Err(bad());
            }
            let flags = fields.nth(2).ok_or_else(bad)?;
            self.parents.truncate(depth);
            let parent = self.parents.last().copied().unwrap_or(0);
            self.parents.push(parent);
            if !flags.contains('v') {
                continue;
            }
            let mut coordinates = fields.next().ok_or_else(bad)?.split(',');
            let mut bounds = [0; 4];
            for value in &mut bounds {
                *value = coordinates.next().ok_or_else(bad)?.parse().map_err(|_| bad())?;
            }
            let id = fields.nth(3).filter(|s| !s.is_empty()).ok_or_else(bad)?;
            if coordinates.next().is_some() || fields.next().is_some() {
                return Err(bad());
            }
            return Ok(Some(Entry { parent, flags, id, bounds }));
        }
        Ok(None)
    }

    pub fn take(&mut self, id: &str, bounds: [i32; 4]) -> TrailResult<Entry<'a>> {
        self.visible()?.filter(|row| row.id == id && row.bounds == bounds).ok_or_else(stale_observation)
    }

    pub fn retain(&mut self, index: usize) {
        if let Some(current) = self.parents.last_mut() {
            *current = index;
        }
    }

    pub fn finish(mut self) -> TrailResult<()> {
        if self.visible()?.is_some() { Err(stale_observation()) } else { Ok(()) }
    }
}
