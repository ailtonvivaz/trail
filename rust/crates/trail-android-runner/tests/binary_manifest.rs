use trail_android_runner::{AndroidBinaryManifest, AndroidBinaryManifestFacts};

#[test]
fn a_compiled_manifest_tells_a_profileable_build_and_malformed_bytes_answer_none() {
    let profileable = |data: &[u8]| AndroidBinaryManifest::is_profileable_by_shell(data);
    assert_eq!(profileable(&manifest(true, true, None)), Some(true));
    assert_eq!(profileable(&manifest(false, true, None)), Some(false));
    assert_eq!(profileable(&manifest(true, false, None)), Some(false));
    assert_eq!(profileable(&[]), None);
    assert_eq!(profileable(&[0x03, 0x00, 0x08, 0x00, 0xFF, 0xFF, 0xFF, 0x7F]), None);
    let truncated = manifest(true, true, None);
    assert_eq!(profileable(&truncated[..truncated.len() - 10]), None);
    // Two string pools: malformed.
    let mut two_pools = manifest(true, true, None);
    let size = usize::from(u16::from_le_bytes([two_pools[12], two_pools[13]]));
    let pool = two_pools[8..8 + size].to_vec();
    let at = 8 + pool.len();
    two_pools.splice(at..at, pool);
    let length = (two_pools.len() as u32).to_le_bytes();
    two_pools[4..8].copy_from_slice(&length);
    assert_eq!(profileable(&two_pools), None);
}

#[test]
fn the_compile_sdk_version_is_read_as_an_integer_attribute() {
    let facts = AndroidBinaryManifest::facts(&manifest(false, true, Some(35)));
    assert_eq!(facts, Some(AndroidBinaryManifestFacts { profileable_by_shell: false, compile_sdk_version: Some(35) }));
    let without = AndroidBinaryManifest::facts(&manifest(true, true, None)).unwrap();
    assert_eq!(without.compile_sdk_version, None);
}

/// A minimal Android binary XML: string pool (UTF-16) + `<manifest>` + optional `<profileable>`.
fn manifest(profileable: bool, enabled: bool, compile_sdk: Option<u32>) -> Vec<u8> {
    let strings = ["manifest", "profileable", "shell", "enabled", "compileSdkVersion"];
    let mut pool = Vec::new();
    let mut offsets = Vec::new();
    for string in strings {
        offsets.extend(u32_bytes(pool.len() as u32));
        pool.extend(u16_bytes(string.len() as u16));
        for unit in string.encode_utf16() {
            pool.extend(u16_bytes(unit));
        }
        pool.extend(u16_bytes(0));
    }
    while pool.len() % 4 != 0 {
        pool.push(0);
    }
    let header: u32 = 28;
    let mut chunk = [u16_bytes(0x0001), u16_bytes(header as u16)].concat();
    let strings_start = header + offsets.len() as u32;
    for value in [strings_start + pool.len() as u32, strings.len() as u32, 0, 0, strings_start, 0] {
        chunk.extend(u32_bytes(value));
    }
    chunk.extend(offsets);
    chunk.extend(pool);

    let attributes: Vec<_> = compile_sdk.map(|sdk| (4, 0x10, sdk)).into_iter().collect();
    let mut body = element(0, &attributes);
    if profileable {
        body.extend(element(1, &[(2, 0x12, u32::MAX), (3, 0x12, if enabled { u32::MAX } else { 0 })]));
    }
    let mut file = [u16_bytes(0x0003), u16_bytes(8)].concat();
    file.extend(u32_bytes((8 + chunk.len() + body.len()) as u32));
    file.extend(chunk);
    file.extend(body);
    file
}

fn element(name: u32, attributes: &[(u32, u8, u32)]) -> Vec<u8> {
    let mut chunk = [u16_bytes(0x0102), u16_bytes(16)].concat();
    for value in [(16 + 20 + attributes.len() * 20) as u32, 1, u32::MAX, u32::MAX, name] {
        chunk.extend(u32_bytes(value));
    }
    for value in [20, 20, attributes.len() as u16, 0, 0, 0] {
        chunk.extend(u16_bytes(value));
    }
    for &(attribute_name, kind, value) in attributes {
        chunk.extend(u32_bytes(u32::MAX));
        chunk.extend(u32_bytes(attribute_name));
        chunk.extend(u32_bytes(u32::MAX));
        chunk.extend(u16_bytes(8));
        chunk.push(0);
        chunk.push(kind);
        chunk.extend(u32_bytes(value));
    }
    chunk
}

fn u16_bytes(value: u16) -> Vec<u8> {
    value.to_le_bytes().to_vec()
}

fn u32_bytes(value: u32) -> Vec<u8> {
    value.to_le_bytes().to_vec()
}
