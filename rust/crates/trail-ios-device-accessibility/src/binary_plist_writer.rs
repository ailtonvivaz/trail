//! The writing half of [`BinaryPlist`](crate::BinaryPlist).

use crate::binary_plist::BinaryPlistValue;

/// Objects are numbered in pre-order. Two passes: flatten into an ordered list (so the reference
/// width is known), then write each object. The root is always object 0.
pub(crate) fn encode(root: &BinaryPlistValue) -> Vec<u8> {
    let mut flat = Vec::new();
    let mut references = Vec::new();
    flatten(Flat::Value(root), &mut flat, &mut references);
    let reference_size = if flat.len() < 256 {
        1
    } else if flat.len() < 65_536 {
        2
    } else {
        4
    };
    let mut body = b"bplist00".to_vec();
    let mut offsets = Vec::with_capacity(flat.len());
    for (item, children) in flat.iter().zip(&references) {
        offsets.push(body.len());
        write(&mut body, item, children, reference_size);
    }
    let table_offset = body.len();
    let offset_size = if table_offset < 256 {
        1
    } else if table_offset < 65_536 {
        2
    } else if (table_offset as u64) < 1 << 32 {
        4
    } else {
        8
    };
    for offset in &offsets {
        append_big_endian(&mut body, *offset as u64, offset_size);
    }
    body.extend_from_slice(&[0; 6]);
    body.push(offset_size as u8);
    body.push(reference_size as u8);
    append_big_endian(&mut body, offsets.len() as u64, 8);
    append_big_endian(&mut body, 0, 8);
    append_big_endian(&mut body, table_offset as u64, 8);
    body
}

#[derive(Clone, Copy)]
enum Flat<'a> {
    Value(&'a BinaryPlistValue),
    Key(&'a str),
}

fn flatten<'a>(item: Flat<'a>, flat: &mut Vec<Flat<'a>>, references: &mut Vec<Vec<usize>>) {
    let index = flat.len();
    flat.push(item);
    references.push(Vec::new());
    match item {
        Flat::Value(BinaryPlistValue::Array(items)) => {
            let mut children = Vec::with_capacity(items.len());
            for child in items {
                children.push(flat.len());
                flatten(Flat::Value(child), flat, references);
            }
            references[index] = children;
        }
        Flat::Value(BinaryPlistValue::Dictionary(entries)) => {
            let mut keys = Vec::with_capacity(entries.len());
            let mut values = Vec::with_capacity(entries.len());
            for entry in entries {
                keys.push(flat.len());
                flatten(Flat::Key(&entry.key), flat, references);
                values.push(flat.len());
                flatten(Flat::Value(&entry.value), flat, references);
            }
            keys.append(&mut values);
            references[index] = keys;
        }
        _ => {}
    }
}

fn write(body: &mut Vec<u8>, item: &Flat<'_>, references: &[usize], reference_size: usize) {
    match *item {
        Flat::Key(text) => write_string(body, text),
        Flat::Value(value) => match value {
            BinaryPlistValue::Null => body.push(0x00),
            BinaryPlistValue::Bool(flag) => body.push(if *flag { 0x09 } else { 0x08 }),
            BinaryPlistValue::Integer(number) => write_integer(body, *number),
            BinaryPlistValue::Real(number) => {
                body.push(0x23);
                append_big_endian(body, number.to_bits(), 8);
            }
            BinaryPlistValue::String(text) => write_string(body, text),
            BinaryPlistValue::Data(data) => {
                write_marker(body, 0x40, data.len());
                body.extend_from_slice(data);
            }
            BinaryPlistValue::Uid(number) => {
                let size = match *number {
                    0..0x100 => 1,
                    0x100..0x1_0000 => 2,
                    0x1_0000..0x1_0000_0000 => 4,
                    _ => 8,
                };
                body.push(0x80 | (size - 1) as u8);
                append_big_endian(body, *number, size);
            }
            BinaryPlistValue::Array(items) => {
                write_marker(body, 0xA0, items.len());
                for reference in references {
                    append_big_endian(body, *reference as u64, reference_size);
                }
            }
            BinaryPlistValue::Dictionary(entries) => {
                write_marker(body, 0xD0, entries.len());
                for reference in references {
                    append_big_endian(body, *reference as u64, reference_size);
                }
            }
        },
    }
}

fn write_string(body: &mut Vec<u8>, text: &str) {
    if text.is_ascii() {
        write_marker(body, 0x50, text.len());
        body.extend_from_slice(text.as_bytes());
    } else {
        let units: Vec<u16> = text.encode_utf16().collect();
        write_marker(body, 0x60, units.len());
        for unit in units {
            append_big_endian(body, u64::from(unit), 2);
        }
    }
}

fn write_integer(body: &mut Vec<u8>, number: i64) {
    let (marker, size) = match number {
        0..0x100 => (0x10, 1),
        0x100..0x1_0000 => (0x11, 2),
        0x1_0000..0x1_0000_0000 => (0x12, 4),
        _ => (0x13, 8),
    };
    body.push(marker);
    append_big_endian(body, number as u64, size);
}

fn write_marker(body: &mut Vec<u8>, base: u8, length: usize) {
    if length < 15 {
        body.push(base | length as u8);
    } else {
        body.push(base | 0x0F);
        write_integer(body, length as i64);
    }
}

fn append_big_endian(body: &mut Vec<u8>, value: u64, size: usize) {
    body.extend_from_slice(&value.to_be_bytes()[8 - size..]);
}
