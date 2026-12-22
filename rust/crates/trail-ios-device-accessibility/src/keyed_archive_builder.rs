//! The object table of a keyed archive being written. Slot 0 is `$null`.

use std::collections::HashMap;

use trail_base::shortest_decimal;

use crate::binary_plist::{BinaryPlist, BinaryPlistEntry, BinaryPlistValue};
use crate::keyed_archive::KeyedArchiveValue;

pub struct KeyedArchiveBuilder {
    objects: Vec<BinaryPlistValue>,
    classes: HashMap<&'static str, u64>,
}

impl Default for KeyedArchiveBuilder {
    fn default() -> Self {
        Self::new()
    }
}

impl KeyedArchiveBuilder {
    pub fn new() -> Self {
        Self { objects: vec![BinaryPlistValue::String("$null".to_owned())], classes: HashMap::new() }
    }

    /// Reserves a slot to fill once the object's own references exist (the root of a request).
    pub fn reserve(&mut self) -> usize {
        self.add_plist(BinaryPlistValue::Null)
    }

    pub fn set(&mut self, slot: usize, value: BinaryPlistValue) {
        if let Some(object) = self.objects.get_mut(slot) {
            *object = value;
        }
    }

    pub fn add_plist(&mut self, value: BinaryPlistValue) -> usize {
        self.objects.push(value);
        self.objects.len() - 1
    }

    pub fn class_reference(&mut self, name: &'static str) -> BinaryPlistValue {
        if let Some(existing) = self.classes.get(name) {
            return BinaryPlistValue::Uid(*existing);
        }
        let names = vec![BinaryPlistValue::String(name.to_owned()), BinaryPlistValue::String("NSObject".to_owned())];
        let slot = self.add_plist(BinaryPlistValue::Dictionary(vec![
            BinaryPlistEntry::new("$classname", BinaryPlistValue::String(name.to_owned())),
            BinaryPlistEntry::new("$classes", BinaryPlistValue::Array(names)),
        ])) as u64;
        self.classes.insert(name, slot);
        BinaryPlistValue::Uid(slot)
    }

    fn add_reference(&mut self, value: &KeyedArchiveValue) -> BinaryPlistValue {
        BinaryPlistValue::Uid(self.add(value) as u64)
    }

    /// Adds an archivable value and returns its slot.
    pub fn add(&mut self, value: &KeyedArchiveValue) -> usize {
        match value {
            KeyedArchiveValue::Null => 0,
            KeyedArchiveValue::Bool(flag) => self.add_plist(BinaryPlistValue::Bool(*flag)),
            KeyedArchiveValue::Integer(number) => self.add_plist(BinaryPlistValue::Integer(*number)),
            KeyedArchiveValue::Real(number) => self.add_plist(BinaryPlistValue::Real(*number)),
            KeyedArchiveValue::String(text) => self.add_plist(BinaryPlistValue::String(text.clone())),
            KeyedArchiveValue::Data(data) => self.add_plist(BinaryPlistValue::Data(data.clone())),
            KeyedArchiveValue::Array(items) => {
                let references = items.iter().map(|item| self.add_reference(item)).collect();
                let class = self.class_reference("NSArray");
                self.add_plist(BinaryPlistValue::Dictionary(vec![
                    BinaryPlistEntry::new("NS.objects", BinaryPlistValue::Array(references)),
                    BinaryPlistEntry::new("$class", class),
                ]))
            }
            KeyedArchiveValue::Dictionary(entries) => {
                let mut keys = Vec::with_capacity(entries.len());
                let mut values = Vec::with_capacity(entries.len());
                for entry in entries {
                    keys.push(self.add_reference(&entry.key));
                    values.push(self.add_reference(&entry.value));
                }
                let class = self.class_reference("NSDictionary");
                self.add_plist(BinaryPlistValue::Dictionary(vec![
                    BinaryPlistEntry::new("NS.keys", BinaryPlistValue::Array(keys)),
                    BinaryPlistEntry::new("NS.objects", BinaryPlistValue::Array(values)),
                    BinaryPlistEntry::new("$class", class),
                ]))
            }
            KeyedArchiveValue::Point { x, y } => {
                let text = format!("{{{}, {}}}", format_number(*x), format_number(*y));
                self.add_ns_value("NS.pointval", text, 1)
            }
            KeyedArchiveValue::Rect { x, y, width, height } => {
                let text = format!(
                    "{{{{{}, {}}}, {{{}, {}}}}}",
                    format_number(*x),
                    format_number(*y),
                    format_number(*width),
                    format_number(*height)
                );
                self.add_ns_value("NS.rectval", text, 4)
            }
            // The host never sends these; requests build their translation object by hand.
            KeyedArchiveValue::Object(_) | KeyedArchiveValue::Response(_) | KeyedArchiveValue::Other { .. } => 0,
        }
    }

    fn add_ns_value(&mut self, key: &'static str, text: String, special: i64) -> usize {
        let text = self.add_plist(BinaryPlistValue::String(text)) as u64;
        let class = self.class_reference("NSValue");
        self.add_plist(BinaryPlistValue::Dictionary(vec![
            BinaryPlistEntry::new(key, BinaryPlistValue::Uid(text)),
            BinaryPlistEntry::new("NS.special", BinaryPlistValue::Integer(special)),
            BinaryPlistEntry::new("$class", class),
        ]))
    }

    pub fn finish(self, root: usize) -> Vec<u8> {
        let top = vec![BinaryPlistEntry::new("root", BinaryPlistValue::Uid(root as u64))];
        BinaryPlist::encode(&BinaryPlistValue::Dictionary(vec![
            BinaryPlistEntry::new("$archiver", BinaryPlistValue::String("NSKeyedArchiver".to_owned())),
            BinaryPlistEntry::new("$version", BinaryPlistValue::Integer(100_000)),
            BinaryPlistEntry::new("$top", BinaryPlistValue::Dictionary(top)),
            BinaryPlistEntry::new("$objects", BinaryPlistValue::Array(self.objects)),
        ]))
    }
}

fn format_number(number: f64) -> String {
    if number == number.round() && number.abs() < 1e15 { (number as i64).to_string() } else { shortest_decimal(number) }
}
