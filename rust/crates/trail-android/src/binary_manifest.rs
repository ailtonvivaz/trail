//! What Trail reads from an APK's compiled `AndroidManifest.xml` (Android binary XML). `dumpsys`
//! prints `DEBUGGABLE` but never `<profileable>`, so a profile build is only told by its manifest.
//! The file comes from an installed app and is untrusted: every read is bounds-checked and a
//! malformed file answers `None`, never panics.

use std::collections::HashMap;

/// What the manifest says about the build.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AndroidBinaryManifestFacts {
    /// `<profileable android:shell="true">` (Android 10+): a profiler may attach from the shell.
    /// `enabled="false"` turns it off.
    pub profileable_by_shell: bool,
    /// `<manifest android:compileSdkVersion>` (AGP 3.x+), else `platformBuildVersionCode`.
    pub compile_sdk_version: Option<i64>,
}

pub struct AndroidBinaryManifest;

impl AndroidBinaryManifest {
    /// `None` when the manifest cannot be read.
    pub fn facts(data: &[u8]) -> Option<AndroidBinaryManifestFacts> {
        let elements = elements(data)?;
        let compile_sdk_version = elements.iter().find(|element| element.name == "manifest").and_then(|manifest| {
            manifest
                .integers
                .get("compileSdkVersion")
                .or_else(|| manifest.integers.get("platformBuildVersionCode"))
                .copied()
        });
        let profileable_by_shell =
            elements.iter().find(|element| element.name == "profileable").is_some_and(|element| {
                element.booleans.get("enabled") != Some(&false) && element.booleans.get("shell") == Some(&true)
            });
        Some(AndroidBinaryManifestFacts { profileable_by_shell, compile_sdk_version })
    }

    pub fn is_profileable_by_shell(data: &[u8]) -> Option<bool> {
        Self::facts(data).map(|facts| facts.profileable_by_shell)
    }
}

/// A start element with its boolean and integer attributes.
struct Element {
    name: String,
    booleans: HashMap<String, bool>,
    integers: HashMap<String, i64>,
}

const XML_CHUNK: u16 = 0x0003;
const STRING_POOL_CHUNK: u16 = 0x0001;
const START_ELEMENT_CHUNK: u16 = 0x0102;
const BOOLEAN_TYPE: u8 = 0x12;
const DECIMAL_TYPE: u8 = 0x10;
const HEXADECIMAL_TYPE: u8 = 0x11;
const MAXIMUM_CHUNKS: usize = 100_000;
const MAXIMUM_ATTRIBUTES: usize = 256;

fn elements(data: &[u8]) -> Option<Vec<Element>> {
    let bytes = Bytes::new(data, data.len());
    if bytes.u16(0)? != XML_CHUNK {
        return None;
    }
    let header_size = bytes.u16(2)?;
    let file_size = bytes.u32(4)? as usize;
    if file_size > data.len() {
        return None;
    }
    let mut pool: Option<StringPool<'_>> = None;
    let mut elements = Vec::new();
    let mut offset = usize::from(header_size);
    let mut chunks = 0;
    while offset < file_size && chunks < MAXIMUM_CHUNKS {
        chunks += 1;
        let kind = bytes.u16(offset)?;
        let chunk_header_size = usize::from(bytes.u16(offset + 2)?);
        let chunk_size = bytes.u32(offset + 4)? as usize;
        if chunk_size < 8 || chunk_header_size > chunk_size || !bytes.contains(offset, chunk_size) {
            return None;
        }
        match kind {
            STRING_POOL_CHUNK => {
                // One pool per document; a second one is malformed.
                if pool.is_some() {
                    return None;
                }
                pool = Some(StringPool::new(bytes, offset, chunk_header_size, chunk_size, data.len())?);
            }
            START_ELEMENT_CHUNK => {
                let pool = pool.as_mut()?;
                if let Some(element) = element(bytes, offset, chunk_header_size, chunk_size, pool) {
                    elements.push(element);
                }
            }
            _ => {}
        }
        offset = offset.checked_add(chunk_size)?;
    }
    Some(elements)
}

fn element(
    bytes: Bytes<'_>,
    chunk: usize,
    header_size: usize,
    size: usize,
    pool: &mut StringPool<'_>,
) -> Option<Element> {
    let body = chunk + header_size;
    let end = chunk + size;
    let name_index = bytes.u32(body + 4)? as usize;
    let name = pool.string(name_index)?;
    let attribute_start = usize::from(bytes.u16(body + 8)?);
    let attribute_size = usize::from(bytes.u16(body + 10)?);
    if attribute_size < 20 {
        return None;
    }
    let attribute_count = usize::from(bytes.u16(body + 12)?);
    if attribute_count > MAXIMUM_ATTRIBUTES {
        return None;
    }
    let mut booleans = HashMap::new();
    let mut integers = HashMap::new();
    for index in 0..attribute_count {
        let attribute = body + attribute_start + index * attribute_size;
        // Attributes live inside their element's chunk.
        if attribute + 20 > end {
            return None;
        }
        let attribute_name = bytes.u32(attribute + 4)? as usize;
        let data_type = bytes.u8(attribute + 15)?;
        let value = bytes.u32(attribute + 16)?;
        match data_type {
            BOOLEAN_TYPE => {
                if let Some(key) = pool.string(attribute_name) {
                    booleans.insert(key, value != 0);
                }
            }
            DECIMAL_TYPE | HEXADECIMAL_TYPE => {
                if let Some(key) = pool.string(attribute_name) {
                    integers.insert(key, i64::from(value.cast_signed()));
                }
            }
            _ => {}
        }
    }
    Some(Element { name, booleans, integers })
}

const UTF8_FLAG: u32 = 1 << 8;
const MAXIMUM_STRINGS: usize = 65_536;

/// An Android binary XML string pool, decoded lazily: only the strings an element names, each one
/// once, and never more bytes in total than the file holds (many offsets may point at one huge
/// string; decoding them all would multiply it).
struct StringPool<'a> {
    bytes: Bytes<'a>,
    offsets_start: usize,
    count: usize,
    strings_start: usize,
    end: usize,
    utf8: bool,
    cache: HashMap<usize, String>,
    decode_budget: usize,
}

impl<'a> StringPool<'a> {
    fn new(bytes: Bytes<'a>, chunk: usize, header_size: usize, size: usize, decode_budget: usize) -> Option<Self> {
        if header_size < 28 {
            return None;
        }
        let count = bytes.u32(chunk + 8)? as usize;
        if count > MAXIMUM_STRINGS {
            return None;
        }
        let flags = bytes.u32(chunk + 16)?;
        let strings_start = bytes.u32(chunk + 20)? as usize;
        let offsets_start = chunk + header_size;
        let end = chunk + size;
        // The offset table and the string data both live inside this chunk.
        if offsets_start + count * 4 > end || chunk + strings_start > end {
            return None;
        }
        Some(Self {
            bytes,
            offsets_start,
            count,
            strings_start: chunk + strings_start,
            end,
            utf8: flags & UTF8_FLAG != 0,
            cache: HashMap::new(),
            decode_budget,
        })
    }

    fn string(&mut self, index: usize) -> Option<String> {
        if index >= self.count {
            return None;
        }
        if let Some(cached) = self.cache.get(&index) {
            return Some(cached.clone());
        }
        let relative = self.bytes.u32(self.offsets_start + index * 4)? as usize;
        let start = self.strings_start + relative;
        if start >= self.end {
            return None;
        }
        let window = Bytes::new(self.bytes.data, self.end);
        let decoded = if self.utf8 { window.utf8_string(start) } else { window.utf16_string(start) }?;
        self.decode_budget = self.decode_budget.checked_sub(decoded.len())?;
        self.cache.insert(index, decoded.clone());
        Some(decoded)
    }
}

/// Bounds-checked little-endian reads; any read outside the data answers `None`.
#[derive(Clone, Copy)]
struct Bytes<'a> {
    data: &'a [u8],
    /// Reads never pass this offset (the end of a chunk, or of the file).
    limit: usize,
}

impl<'a> Bytes<'a> {
    fn new(data: &'a [u8], limit: usize) -> Self {
        Self { data, limit: limit.min(data.len()) }
    }

    fn contains(self, offset: usize, length: usize) -> bool {
        offset.checked_add(length).is_some_and(|end| end <= self.limit)
    }

    fn slice(self, offset: usize, count: usize) -> Option<&'a [u8]> {
        if !self.contains(offset, count) {
            return None;
        }
        self.data.get(offset..offset + count)
    }

    fn u8(self, offset: usize) -> Option<u8> {
        self.slice(offset, 1)?.first().copied()
    }

    fn u16(self, offset: usize) -> Option<u16> {
        Some(u16::from_le_bytes(self.slice(offset, 2)?.try_into().ok()?))
    }

    fn u32(self, offset: usize) -> Option<u32> {
        Some(u32::from_le_bytes(self.slice(offset, 4)?.try_into().ok()?))
    }

    /// UTF-16: a length in code units (one u16, or two when the high bit is set), then the units.
    fn utf16_string(self, offset: usize) -> Option<String> {
        let mut length = usize::from(self.u16(offset)?);
        let mut start = offset + 2;
        if length & 0x8000 != 0 {
            let low = self.u16(offset + 2)?;
            length = ((length & 0x7FFF) << 16) | usize::from(low);
            start += 2;
        }
        let raw = self.slice(start, length * 2)?;
        let units = raw.chunks_exact(2).map(|pair| u16::from_le_bytes([pair[0], pair[1]]));
        Some(char::decode_utf16(units).map(|unit| unit.unwrap_or(char::REPLACEMENT_CHARACTER)).collect())
    }

    /// UTF-8: the UTF-16 length, then the byte length (each one byte, or two with the high bit).
    fn utf8_string(self, offset: usize) -> Option<String> {
        let mut cursor = offset;
        let mut length = || {
            let first = usize::from(self.u8(cursor)?);
            cursor += 1;
            if first & 0x80 == 0 {
                return Some(first);
            }
            let second = usize::from(self.u8(cursor)?);
            cursor += 1;
            Some(((first & 0x7F) << 8) | second)
        };
        length()?;
        let count = length()?;
        Some(String::from_utf8_lossy(self.slice(cursor, count)?).into_owned())
    }
}
