//! The VERSIONINFO resource of a Windows program: what Explorer shows under Properties > Details.
//!
//! A build script calls [`link`] once per program. It writes a `.res` file by itself, with no resource compiler
//! (`rc.exe` is not always installed) and no manifest, icon or other resource, and hands it to the linker for that
//! program alone. Other targets get nothing.

#![forbid(unsafe_code)]

use std::path::PathBuf;

/// The product's name, the same in every file of a build.
pub const PRODUCT_NAME: &str = "Trail";
/// `NOTICE` holds the same line.
pub const COPYRIGHT: &str = "Copyright 2026 Ailton Vieira Pinto Filho";

const LANGUAGE: u16 = 0x0409;
const CODE_PAGE: u16 = 0x04B0;
const RT_VERSION: u16 = 16;

/// What one program says about itself; the product and its version come from the crate being built.
pub struct Program<'a> {
    /// The cargo target the resource is linked into (`trail`, `traild`, `trail-launcher`).
    pub target: &'a str,
    /// A short phrase for the file's description.
    pub description: &'a str,
    /// The file's name, with `.exe`.
    pub original_filename: &'a str,
}

/// Links the resource of `program` into its target when building for Windows with the MSVC linker.
///
/// Call it from `build.rs`; it reads the version from `CARGO_PKG_VERSION`.
pub fn link(program: &Program) {
    println!("cargo:rerun-if-changed=build.rs");
    let var = |name| std::env::var(name).unwrap_or_default();
    if var("CARGO_CFG_TARGET_OS") != "windows" || var("CARGO_CFG_TARGET_ENV") != "msvc" {
        return;
    }
    let version = var("CARGO_PKG_VERSION");
    let out_dir = PathBuf::from(var("OUT_DIR"));
    let path = out_dir.join(format!("{}-version.res", program.target));
    let resource = resource(&version, program).unwrap_or_else(|error| panic!("{}: {error}", program.target));
    std::fs::write(&path, resource).unwrap_or_else(|error| panic!("{}: {error}", path.display()));
    println!("cargo:rustc-link-arg-bin={}={}", program.target, path.display());
}

/// The contents of a `.res` file holding the VERSIONINFO of `program` at `version` (`major.minor.patch`, with
/// an optional `-prerelease` or `+build`).
pub fn resource(version: &str, program: &Program) -> Result<Vec<u8>, String> {
    let numbers = numbers(version)?;
    let strings = [
        ("FileDescription", program.description),
        ("FileVersion", version),
        ("InternalName", program.target),
        ("LegalCopyright", COPYRIGHT),
        ("OriginalFilename", program.original_filename),
        ("ProductName", PRODUCT_NAME),
        ("ProductVersion", version),
    ];
    let data = version_info(numbers, &strings);
    let mut file = Vec::new();
    // Every .res file starts with an entry that holds nothing.
    entry(&mut file, 0, 0, 0, &[]);
    entry(&mut file, RT_VERSION, 1, LANGUAGE, &data);
    Ok(file)
}

fn numbers(version: &str) -> Result<[u16; 4], String> {
    let core = version.split(['-', '+']).next().unwrap_or_default();
    let mut numbers = [0u16; 4];
    let mut parts = core.split('.');
    for number in numbers.iter_mut().take(3) {
        *number = parts
            .next()
            .and_then(|part| part.parse().ok())
            .ok_or_else(|| format!("{version:?} is not major.minor.patch"))?;
    }
    if parts.next().is_some() {
        return Err(format!("{version:?} is not major.minor.patch"));
    }
    Ok(numbers)
}

/// One resource of a `.res` file, its data padded to four bytes.
fn entry(file: &mut Vec<u8>, kind: u16, name: u16, language: u16, data: &[u8]) {
    let id = |file: &mut Vec<u8>, value: u16| {
        file.extend([0xFF, 0xFF]);
        file.extend(value.to_le_bytes());
    };
    file.extend((data.len() as u32).to_le_bytes());
    file.extend(32u32.to_le_bytes());
    id(file, kind);
    id(file, name);
    file.extend(0u32.to_le_bytes()); // data version
    file.extend(if data.is_empty() { 0u16 } else { 0x0030 }.to_le_bytes()); // movable, pure
    file.extend(language.to_le_bytes());
    file.extend(0u32.to_le_bytes()); // version
    file.extend(0u32.to_le_bytes()); // characteristics
    file.extend(data);
    align(file);
}

fn align(bytes: &mut Vec<u8>) {
    while !bytes.len().is_multiple_of(4) {
        bytes.push(0);
    }
}

fn wide(bytes: &mut Vec<u8>, text: &str) {
    for unit in text.encode_utf16().chain([0]) {
        bytes.extend(unit.to_le_bytes());
    }
}

/// A node of the VERSIONINFO tree: length, value length, type, key, then the value and the children, each
/// starting on a four-byte boundary. The length counts everything up to the end of the last child.
fn node(key: &str, text: bool, value_length: u16, value: &[u8], children: &[Vec<u8>]) -> Vec<u8> {
    let mut bytes = vec![0, 0];
    bytes.extend(value_length.to_le_bytes());
    bytes.extend(u16::from(text).to_le_bytes());
    wide(&mut bytes, key);
    align(&mut bytes);
    bytes.extend(value);
    for child in children {
        align(&mut bytes);
        bytes.extend(child);
    }
    let length = u16::try_from(bytes.len()).expect("a version resource is small");
    bytes[..2].copy_from_slice(&length.to_le_bytes());
    bytes
}

fn version_info(numbers: [u16; 4], strings: &[(&str, &str)]) -> Vec<u8> {
    let [major, minor, patch, build] = numbers;
    let (high, low) = (u32::from(major) << 16 | u32::from(minor), u32::from(patch) << 16 | u32::from(build));
    let mut fixed = Vec::new();
    for word in [
        0xFEEF_04BD, // signature
        0x0001_0000, // structure version
        high,        // file version
        low,
        high, // product version
        low,
        0x3F,        // flags that mean something
        0,           // none set
        0x0004_0004, // Windows NT, 32 bits
        1,           // an application
        0,
        0,
        0,
    ] {
        fixed.extend(u32::to_le_bytes(word));
    }
    let table_key = format!("{LANGUAGE:04X}{CODE_PAGE:04X}");
    let strings: Vec<Vec<u8>> = strings
        .iter()
        .map(|(key, value)| {
            let mut text = Vec::new();
            wide(&mut text, value);
            let words = u16::try_from(text.len() / 2).expect("a value is short");
            node(key, true, words, &text, &[])
        })
        .collect();
    let table = node(&table_key, true, 0, &[], &strings);
    let string_info = node("StringFileInfo", true, 0, &[], &[table]);
    let translation = u32::from(CODE_PAGE) << 16 | u32::from(LANGUAGE);
    let variable = node("Translation", false, 4, &translation.to_le_bytes(), &[]);
    let variables = node("VarFileInfo", true, 0, &[], &[variable]);
    node("VS_VERSION_INFO", false, 52, &fixed, &[string_info, variables])
}

#[cfg(test)]
mod tests;
