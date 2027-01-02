//! Reads the package name out of an APK's binary `AndroidManifest.xml`, on the host, with no
//! build-tools: `adb install` reports no package, and aapt2/apkanalyzer are not a Trail
//! requirement. The APK is a ZIP; the manifest is Android binary XML (AXML) whose root
//! `<manifest package="...">` attribute is the application identifier.

mod presentation;

use std::io::Read;
use std::path::Path;

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum AndroidAPKReadError {
    #[error("The file is not a ZIP archive.")]
    NotAZip,
    #[error("The archive has no AndroidManifest.xml.")]
    ManifestMissing,
    #[error("The manifest uses an unsupported compression method ({0}).")]
    UnsupportedCompression(u16),
    #[error("The manifest could not be inflated.")]
    InflateFailed,
    #[error("The manifest is malformed.")]
    MalformedManifest,
    #[error("The file could not be read: {0}.")]
    Unreadable(std::io::ErrorKind),
}

type ReadResult<T> = Result<T, AndroidAPKReadError>;

const MANIFEST_ENTRY_NAME: &str = "AndroidManifest.xml";
const MANIFEST_SIZE_LIMIT: usize = 16 * 1024 * 1024;

pub struct AndroidAPKPackageIdentifier;

impl AndroidAPKPackageIdentifier {
    /// Reads the whole archive, so call it from a blocking context.
    pub fn read(apk: &Path) -> ReadResult<String> {
        let archive = std::fs::read(apk).map_err(|error| AndroidAPKReadError::Unreadable(error.kind()))?;
        Self::package_name(&Self::manifest_data(&archive)?)
    }

    // ZIP

    pub fn manifest_data(archive: &[u8]) -> ReadResult<Vec<u8>> {
        Self::entry(archive, MANIFEST_ENTRY_NAME, MANIFEST_SIZE_LIMIT)
    }

    fn entry(archive: &[u8], entry: &str, limit: usize) -> ReadResult<Vec<u8>> {
        let end_record = end_of_central_directory(archive).ok_or(AndroidAPKReadError::NotAZip)?;
        let mut cursor = u32_at(archive, end_record + 16)? as usize;
        let directory_end = end_record;
        while cursor + 46 <= directory_end && u32_at(archive, cursor)? == 0x0201_4b50 {
            let method = u16_at(archive, cursor + 10)?;
            let compressed_size = u32_at(archive, cursor + 20)? as usize;
            let uncompressed_size = u32_at(archive, cursor + 24)? as usize;
            let name_length = usize::from(u16_at(archive, cursor + 28)?);
            let extra_length = usize::from(u16_at(archive, cursor + 30)?);
            let comment_length = usize::from(u16_at(archive, cursor + 32)?);
            let local_header = u32_at(archive, cursor + 42)? as usize;
            let name = archive.get(cursor + 46..cursor + 46 + name_length).ok_or(AndroidAPKReadError::NotAZip)?;
            if name == entry.as_bytes() {
                if uncompressed_size > limit || compressed_size > limit + 65_536 {
                    return Err(AndroidAPKReadError::MalformedManifest);
                }
                if u32_at(archive, local_header)? != 0x0403_4b50 {
                    return Err(AndroidAPKReadError::NotAZip);
                }
                let data_start = local_header
                    + 30
                    + usize::from(u16_at(archive, local_header + 26)?)
                    + usize::from(u16_at(archive, local_header + 28)?);
                let payload =
                    archive.get(data_start..data_start + compressed_size).ok_or(AndroidAPKReadError::NotAZip)?;
                return match method {
                    0 if compressed_size == uncompressed_size => Ok(payload.to_vec()),
                    0 => Err(AndroidAPKReadError::NotAZip),
                    8 => inflate(payload, uncompressed_size),
                    other => Err(AndroidAPKReadError::UnsupportedCompression(other)),
                };
            }
            cursor += 46 + name_length + extra_length + comment_length;
        }
        Err(AndroidAPKReadError::ManifestMissing)
    }

    // AXML

    pub fn package_name(manifest: &[u8]) -> ReadResult<String> {
        use AndroidAPKReadError::MalformedManifest;
        if manifest.len() < 8 || u16_at(manifest, 0)? != 0x0003 {
            return Err(MalformedManifest);
        }
        let mut strings: Vec<String> = Vec::new();
        let mut cursor = usize::from(u16_at(manifest, 2)?);
        while cursor + 8 <= manifest.len() {
            let kind = u16_at(manifest, cursor)?;
            let size = u32_at(manifest, cursor + 4)? as usize;
            if size < 8 || cursor + size > manifest.len() {
                return Err(MalformedManifest);
            }
            match kind {
                0x0001 => strings = string_pool(manifest, cursor, size)?,
                0x0102 => {
                    // The first element is the root `<manifest>`; its `package` attribute is the
                    // answer.
                    let name_index = u32_at(manifest, cursor + 20)? as usize;
                    if strings.get(name_index).is_none_or(|name| name != "manifest") {
                        return Err(MalformedManifest);
                    }
                    let attribute_start = usize::from(u16_at(manifest, cursor + 24)?);
                    let attribute_size = usize::from(u16_at(manifest, cursor + 26)?);
                    let attribute_count = usize::from(u16_at(manifest, cursor + 28)?);
                    if attribute_size < 20 {
                        return Err(MalformedManifest);
                    }
                    for index in 0..attribute_count {
                        let attribute = cursor + 16 + attribute_start + index * attribute_size;
                        if attribute + 20 > manifest.len() {
                            return Err(MalformedManifest);
                        }
                        let attribute_name = u32_at(manifest, attribute + 4)? as usize;
                        if strings.get(attribute_name).is_none_or(|name| name != "package") {
                            continue;
                        }
                        let raw = u32_at(manifest, attribute + 8)?;
                        let value_index =
                            if raw != 0xFFFF_FFFF { raw as usize } else { u32_at(manifest, attribute + 16)? as usize };
                        return strings
                            .get(value_index)
                            .filter(|value| !value.is_empty())
                            .cloned()
                            .ok_or(MalformedManifest);
                    }
                    return Err(MalformedManifest);
                }
                _ => {}
            }
            cursor += size;
        }
        Err(MalformedManifest)
    }
}

fn end_of_central_directory(bytes: &[u8]) -> Option<usize> {
    let last = bytes.len().checked_sub(22)?;
    let lowest = last.saturating_sub(65_535);
    (lowest..=last).rev().find(|&index| u32_at(bytes, index) == Ok(0x0605_4b50))
}

/// Raw deflate. Exactly `expected_size` bytes, or a failure.
fn inflate(payload: &[u8], expected_size: usize) -> ReadResult<Vec<u8>> {
    if expected_size == 0 {
        return Err(AndroidAPKReadError::InflateFailed);
    }
    let mut output = vec![0; expected_size];
    flate2::read::DeflateDecoder::new(payload)
        .read_exact(&mut output)
        .map_err(|_| AndroidAPKReadError::InflateFailed)?;
    Ok(output)
}

fn string_pool(bytes: &[u8], chunk: usize, size: usize) -> ReadResult<Vec<String>> {
    use AndroidAPKReadError::MalformedManifest;
    let count = u32_at(bytes, chunk + 8)? as usize;
    if count >= 1_000_000 || count * 4 > size {
        return Err(MalformedManifest);
    }
    let mut remaining = MANIFEST_SIZE_LIMIT * 2;
    (0..count)
        .map(|index| {
            let text = pool_string(bytes, chunk, size, index)?;
            remaining = remaining.checked_sub(text.len()).ok_or(MalformedManifest)?;
            Ok(text)
        })
        .collect()
}

/// A resource table can contain hundreds of thousands of strings. Look up only those
/// referenced by the application tag, without materializing the pool.
fn pool_string(bytes: &[u8], chunk: usize, size: usize, index: usize) -> ReadResult<String> {
    use AndroidAPKReadError::MalformedManifest;
    let count = u32_at(bytes, chunk + 8)? as usize;
    let flags = u32_at(bytes, chunk + 16)?;
    let strings_start = u32_at(bytes, chunk + 20)? as usize;
    let header_size = usize::from(u16_at(bytes, chunk + 2)?);
    let is_utf8 = flags & 0x100 != 0;
    if index >= count || header_size + count * 4 > size || strings_start < header_size + count * 4 {
        return Err(MalformedManifest);
    }
    let chunk_end = chunk + size;
    let offset = u32_at(bytes, chunk + header_size + index * 4)? as usize;
    let mut cursor = chunk + strings_start + offset;
    if cursor >= chunk_end {
        return Err(MalformedManifest);
    }
    if is_utf8 {
        // characters (1-2 bytes), then bytes (1-2 bytes), then the UTF-8 payload.
        let characters = byte_at(bytes, cursor, chunk_end)?;
        cursor += if characters & 0x80 != 0 { 2 } else { 1 };
        let mut byte_length = usize::from(byte_at(bytes, cursor, chunk_end)?);
        if byte_length & 0x80 != 0 {
            byte_length = ((byte_length & 0x7F) << 8) | usize::from(byte_at(bytes, cursor + 1, chunk_end)?);
            cursor += 2;
        } else {
            cursor += 1;
        }
        if cursor + byte_length > chunk_end {
            return Err(MalformedManifest);
        }
        let text = bytes.get(cursor..cursor + byte_length).ok_or(MalformedManifest)?;
        Ok(String::from_utf8_lossy(text).into_owned())
    } else {
        let mut length = usize::from(u16_at(bytes, cursor)?);
        cursor += 2;
        if length & 0x8000 != 0 {
            length = ((length & 0x7FFF) << 16) | usize::from(u16_at(bytes, cursor)?);
            cursor += 2;
        }
        if length > 1_048_576 || cursor + length * 2 > chunk_end {
            return Err(MalformedManifest);
        }
        let mut units = Vec::with_capacity(length);
        for unit in 0..length {
            units.push(u16_at(bytes, cursor + unit * 2)?);
        }
        Ok(String::from_utf16_lossy(&units))
    }
}

// Little-endian reads

/// One byte, refused when it lies outside the buffer or past `limit` (a chunk's end): the manifest
/// is untrusted input and a panic would take the daemon down.
fn byte_at(bytes: &[u8], offset: usize, limit: usize) -> ReadResult<u8> {
    bytes.get(offset).copied().filter(|_| offset < limit).ok_or(AndroidAPKReadError::MalformedManifest)
}

fn array_at<const N: usize>(bytes: &[u8], offset: usize) -> ReadResult<[u8; N]> {
    offset
        .checked_add(N)
        .and_then(|end| bytes.get(offset..end))
        .and_then(|slice| slice.try_into().ok())
        .ok_or(AndroidAPKReadError::NotAZip)
}

fn u16_at(bytes: &[u8], offset: usize) -> ReadResult<u16> {
    array_at(bytes, offset).map(u16::from_le_bytes)
}

fn u32_at(bytes: &[u8], offset: usize) -> ReadResult<u32> {
    array_at(bytes, offset).map(u32::from_le_bytes)
}
