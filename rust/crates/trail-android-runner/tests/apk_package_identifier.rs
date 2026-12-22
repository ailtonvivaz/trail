use std::io::Write;

use trail_android_runner::{AndroidAPKPackageIdentifier, AndroidAPKReadError};

#[test]
fn reads_the_package_from_a_stored_and_from_a_deflated_manifest() {
    for compress in [false, true] {
        let directory = tempfile::tempdir().unwrap();
        let manifest = axml("com.example.app", false);
        let data = if compress {
            let mut encoder = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::default());
            encoder.write_all(&manifest).unwrap();
            zip("AndroidManifest.xml", &encoder.finish().unwrap(), 8, manifest.len())
        } else {
            zip("AndroidManifest.xml", &manifest, 0, manifest.len())
        };
        let apk = directory.path().join("app.apk");
        std::fs::write(&apk, data).unwrap();
        assert_eq!(AndroidAPKPackageIdentifier::read(&apk).unwrap(), "com.example.app");
    }
}

#[test]
fn rejects_a_file_that_is_not_a_zip_and_a_zip_without_a_manifest() {
    let directory = tempfile::tempdir().unwrap();
    let junk = directory.path().join("junk.apk");
    std::fs::write(&junk, b"not a zip").unwrap();
    assert_eq!(AndroidAPKPackageIdentifier::read(&junk), Err(AndroidAPKReadError::NotAZip));
    let empty = zip("other.txt", b"x", 0, 1);
    assert_eq!(AndroidAPKPackageIdentifier::manifest_data(&empty), Err(AndroidAPKReadError::ManifestMissing));
}

#[test]
fn a_manifest_truncated_at_any_offset_fails_instead_of_panicking() {
    for utf8 in [false, true] {
        let manifest = axml("com.example.app", utf8);
        assert_eq!(AndroidAPKPackageIdentifier::package_name(&manifest).unwrap(), "com.example.app");
        for length in 0..manifest.len() {
            assert!(AndroidAPKPackageIdentifier::package_name(&manifest[..length]).is_err(), "{length}");
        }
    }
}

#[test]
fn a_corrupted_manifest_or_archive_never_panics_whatever_byte_is_damaged() {
    for utf8 in [false, true] {
        let manifest = axml("com.example.app", utf8);
        for index in 0..manifest.len() {
            for value in [0x00, 0x7F, 0x80, 0xFF] {
                let mut damaged = manifest.clone();
                damaged[index] = value;
                let _ = AndroidAPKPackageIdentifier::package_name(&damaged);
            }
        }
    }
    let manifest = axml("com.example.app", false);
    let archive = zip("AndroidManifest.xml", &manifest, 0, manifest.len());
    for length in 0..archive.len() {
        assert!(AndroidAPKPackageIdentifier::manifest_data(&archive[..length]).is_err(), "{length}");
    }
    for index in 0..archive.len() {
        let mut damaged = archive.clone();
        damaged[index] = 0xFF;
        let _ = AndroidAPKPackageIdentifier::manifest_data(&damaged);
    }
}

fn le16(data: &mut Vec<u8>, value: u16) {
    data.extend_from_slice(&value.to_le_bytes());
}

fn le32(data: &mut Vec<u8>, value: u32) {
    data.extend_from_slice(&value.to_le_bytes());
}

fn zip(entry: &str, payload: &[u8], method: u16, uncompressed: usize) -> Vec<u8> {
    let name = entry.as_bytes();
    let mut local = Vec::new();
    le32(&mut local, 0x0403_4b50);
    for value in [20, 0, method, 0, 0] {
        le16(&mut local, value);
    }
    for value in [0, payload.len() as u32, uncompressed as u32] {
        le32(&mut local, value);
    }
    le16(&mut local, name.len() as u16);
    le16(&mut local, 0);
    local.extend_from_slice(name);
    local.extend_from_slice(payload);
    let mut central = Vec::new();
    le32(&mut central, 0x0201_4b50);
    for value in [20, 20, 0, method, 0, 0] {
        le16(&mut central, value);
    }
    for value in [0, payload.len() as u32, uncompressed as u32] {
        le32(&mut central, value);
    }
    for value in [name.len() as u16, 0, 0, 0, 0] {
        le16(&mut central, value);
    }
    le32(&mut central, 0);
    le32(&mut central, 0);
    central.extend_from_slice(name);
    let mut end = Vec::new();
    le32(&mut end, 0x0605_4b50);
    for value in [0, 0, 1, 1] {
        le16(&mut end, value);
    }
    le32(&mut end, central.len() as u32);
    le32(&mut end, local.len() as u32);
    le16(&mut end, 0);
    [local, central, end].concat()
}

/// Binary XML: a string pool and a root `<manifest package="...">` element.
fn axml(package: &str, utf8: bool) -> Vec<u8> {
    let strings = ["manifest", "package", package];
    let mut pool = Vec::new();
    let mut offsets = Vec::new();
    for string in strings {
        offsets.push(pool.len() as u32);
        if utf8 {
            pool.push(string.len() as u8);
            pool.push(string.len() as u8);
            pool.extend_from_slice(string.as_bytes());
            pool.push(0);
        } else {
            le16(&mut pool, string.encode_utf16().count() as u16);
            for unit in string.encode_utf16() {
                le16(&mut pool, unit);
            }
            le16(&mut pool, 0);
        }
    }
    while pool.len() % 4 != 0 {
        pool.push(0);
    }
    let strings_start = 28 + strings.len() * 4;
    let mut chunk = Vec::new();
    le16(&mut chunk, 0x0001);
    le16(&mut chunk, 28);
    for value in [
        (strings_start + pool.len()) as u32,
        strings.len() as u32,
        0,
        if utf8 { 0x100 } else { 0 },
        strings_start as u32,
        0,
    ] {
        le32(&mut chunk, value);
    }
    for offset in offsets {
        le32(&mut chunk, offset);
    }
    chunk.extend_from_slice(&pool);
    let mut element = Vec::new();
    le16(&mut element, 0x0102);
    le16(&mut element, 16);
    for value in [56, 1, 0xFFFF_FFFF, 0xFFFF_FFFF, 0] {
        le32(&mut element, value);
    }
    for value in [20, 20, 1, 0, 0, 0] {
        le16(&mut element, value);
    }
    for value in [0xFFFF_FFFF, 1, 2] {
        le32(&mut element, value);
    }
    le16(&mut element, 8);
    element.push(0);
    element.push(3);
    le32(&mut element, 2);
    let mut file = Vec::new();
    le16(&mut file, 0x0003);
    le16(&mut file, 8);
    le32(&mut file, (8 + chunk.len() + element.len()) as u32);
    [file, chunk, element].concat()
}
