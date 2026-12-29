use super::*;
use std::path::Path;

const PROGRAM: Program = Program { target: "trail", description: "Trail command line", original_filename: "trail.exe" };

fn word(bytes: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([bytes[at], bytes[at + 1]])
}

fn double_word(bytes: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(bytes[at..at + 4].try_into().unwrap())
}

/// A node as Windows reads it: its key, its value and its children, checking that every length fits in its parent.
struct Node {
    key: String,
    value_length: usize,
    value: Vec<u8>,
    children: Vec<Node>,
}

fn read(bytes: &[u8]) -> (Node, usize) {
    let length = word(bytes, 0) as usize;
    assert!(length <= bytes.len(), "a node is longer than what holds it");
    let value_length = word(bytes, 2) as usize;
    let text = word(bytes, 4) == 1;
    let mut at = 6;
    let mut key = Vec::new();
    while word(bytes, at) != 0 {
        key.push(word(bytes, at));
        at += 2;
    }
    at = (at + 2).next_multiple_of(4);
    let size = if text { value_length * 2 } else { value_length };
    let value = bytes[at..at + size].to_vec();
    at = (at + size).next_multiple_of(4);
    let mut children = Vec::new();
    while at < length {
        let (child, used) = read(&bytes[at..length]);
        children.push(child);
        at = (at + used).next_multiple_of(4);
    }
    (Node { key: String::from_utf16(&key).unwrap(), value_length, value, children }, length)
}

fn version_info(file: &[u8]) -> Node {
    // The empty entry that starts every .res file.
    assert_eq!(
        &file[..32],
        [0, 0, 0, 0, 32, 0, 0, 0, 0xFF, 0xFF, 0, 0, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    );
    let header = &file[32..];
    let size = double_word(header, 0) as usize;
    assert_eq!(double_word(header, 4), 32);
    assert_eq!((word(header, 8), word(header, 10)), (0xFFFF, RT_VERSION));
    assert_eq!((word(header, 12), word(header, 14)), (0xFFFF, 1));
    assert_eq!(word(header, 22), LANGUAGE);
    assert_eq!(file.len(), 32 + 32 + size.next_multiple_of(4), "nothing else is in the file");
    read(&header[32..32 + size]).0
}

fn strings(root: &Node) -> Vec<(String, String)> {
    let table = &root.children[0].children[0];
    assert_eq!(table.key, "040904B0");
    table
        .children
        .iter()
        .map(|string| {
            let units: Vec<u16> = string.value.chunks(2).map(|pair| word(pair, 0)).collect();
            assert_eq!(string.value_length, units.len(), "the length counts the ending zero");
            (string.key.clone(), String::from_utf16(&units[..units.len() - 1]).unwrap())
        })
        .collect()
}

#[test]
fn the_file_details_name_the_product_the_version_and_the_program() {
    let root = version_info(&resource("1.22.333", &PROGRAM).unwrap());
    assert_eq!(root.key, "VS_VERSION_INFO");
    assert_eq!(
        strings(&root),
        [
            ("FileDescription", "Trail command line"),
            ("FileVersion", "1.22.333"),
            ("InternalName", "trail"),
            ("LegalCopyright", COPYRIGHT),
            ("OriginalFilename", "trail.exe"),
            ("ProductName", "Trail"),
            ("ProductVersion", "1.22.333"),
        ]
        .map(|(key, value)| (key.to_owned(), value.to_owned()))
    );
}

#[test]
fn the_fixed_numbers_repeat_the_version() {
    let root = version_info(&resource("1.22.333-beta.1+7", &PROGRAM).unwrap());
    let fixed = &root.value;
    assert_eq!(fixed.len(), 52);
    assert_eq!(double_word(fixed, 0), 0xFEEF_04BD);
    for at in [8, 16] {
        assert_eq!((double_word(fixed, at), double_word(fixed, at + 4)), (1 << 16 | 22, 333 << 16));
    }
    let language = &root.children[1].children[0];
    assert_eq!((language.key.as_str(), double_word(&language.value, 0)), ("Translation", 0x04B0_0409));
}

#[test]
fn a_version_that_is_not_three_numbers_is_refused() {
    for version in ["", "1", "1.2", "1.2.3.4", "1.2.x", "70000.0.0"] {
        assert!(resource(version, &PROGRAM).is_err(), "{version}");
    }
}

#[test]
fn programs_of_one_crate_get_their_own_file_name() {
    let launcher =
        Program { target: "trail-launcher", description: "Trail launcher", original_filename: "trail-launcher.exe" };
    let first = strings(&version_info(&resource("0.6.0", &PROGRAM).unwrap()));
    let second = strings(&version_info(&resource("0.6.0", &launcher).unwrap()));
    assert_ne!(first, second);
    assert!(second.contains(&("OriginalFilename".to_owned(), "trail-launcher.exe".to_owned())));
}

#[test]
fn the_copyright_is_the_one_of_the_notice() {
    let notice = std::fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../NOTICE")).unwrap();
    assert!(notice.lines().any(|line| line == COPYRIGHT));
}
