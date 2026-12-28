//! The application label and launcher bitmap in the admitted APK. Read only the two
//! referenced resources. Names from the archive are never interpreted as host paths.
use super::{
    AndroidAPKPackageIdentifier, AndroidAPKReadError::MalformedManifest, ReadResult, pool_string, u16_at, u32_at,
};

const STRING: u8 = 3;
const REFERENCE: u8 = 1;
const TABLE_LIMIT: usize = 32 * 1024 * 1024;
const ICON_LIMIT: usize = 4 * 1024 * 1024;

#[derive(Default)]
struct Launcher {
    literal: Option<String>,
    label: Option<u32>,
    icon: Option<u32>,
}

mod drawable;

use trail_logging::{Area, LogValue, Logger};
static LOG: Logger = Logger::new(Area::Android, "apk");

impl AndroidAPKPackageIdentifier {
    /// Read only Android runtime declarations from the same binary manifest as the
    /// package identity. A custom app permission is never a platform command argument.
    pub fn requested_permissions(manifest: &[u8]) -> ReadResult<Vec<String>> {
        let mut strings = None;
        let mut nodes = contents(manifest)?;
        let mut names = std::collections::BTreeSet::new();
        while let Some((kind, chunk)) = next(&mut nodes)? {
            match kind {
                1 => strings = Some(chunk),
                0x0102 => {
                    let element = resource_string(strings, u32_at(chunk, 20)?)?;
                    if element == "application" {
                        break;
                    }
                    if !matches!(
                        element.as_str(),
                        "uses-permission" | "uses-permission-sdk-23" | "uses-permission-sdk-m"
                    ) {
                        continue;
                    }
                    for attribute in attributes(chunk)? {
                        if attribute[15] == STRING && resource_string(strings, u32_at(attribute, 4)?)? == "name" {
                            let value = resource_string(strings, u32_at(attribute, 16)?)?;
                            if let Some(short) = value.strip_prefix("android.permission.")
                                && !short.is_empty()
                                && short.len() <= 128
                                && short.bytes().all(|c| c.is_ascii_uppercase() || c == b'_' || c.is_ascii_digit())
                            {
                                names.insert(value);
                                if names.len() > 512 {
                                    return Err(MalformedManifest);
                                }
                            }
                        }
                    }
                }
                _ => {}
            }
        }
        Ok(names.into_iter().collect())
    }

    /// An unsupported launcher asset is not a reason to lose the app's label.
    pub fn presentation(archive: &[u8], manifest: &[u8]) -> ReadResult<(Option<String>, Option<Vec<u8>>)> {
        let app = application(manifest)?;
        if app.label.is_none() && app.icon.is_none() {
            return Ok((app.literal, None));
        }
        let table = match Self::entry(archive, "resources.arsc", TABLE_LIMIT) {
            Ok(bytes) => bytes,
            Err(error) if app.literal.is_some() => {
                LOG.debug("APK resource table unavailable", &[("error.type", LogValue::error_type(&error))]);
                return Ok((app.literal, None));
            }
            Err(error) => return Err(error),
        };
        let name = match app.label {
            Some(id) => lookup(&table, id, true)?.or(app.literal),
            None => app.literal,
        };
        let icon = match app.icon {
            Some(id) => match launcher_icon(archive, &table, id) {
                Ok(bitmap) => bitmap,
                Err(error) => {
                    LOG.debug("APK launcher artwork unavailable", &[("error.type", LogValue::error_type(&error))]);
                    None
                }
            },
            None => None,
        };
        Ok((name, icon))
    }
}

fn launcher_icon(archive: &[u8], table: &[u8], id: u32) -> ReadResult<Option<Vec<u8>>> {
    let Some(path) = lookup(table, id, false)? else { return Ok(None) };
    let data = AndroidAPKPackageIdentifier::entry(archive, &path, ICON_LIMIT)?;
    if path.ends_with(".xml") { drawable::render(archive, table, &data) } else { Ok(Some(data)) }
}

/// A full-density launcher bitmap is preferred to adaptive XML. Resolving a layer
/// only looks up the resources named by the adaptive icon, never an entire tree.
fn lookup(table: &[u8], target: u32, label: bool) -> ReadResult<Option<String>> {
    let mut strings = None;
    let mut result = None;
    let mut best = 0;
    let mut children = contents(table)?;
    while let Some((kind, chunk)) = next(&mut children)? {
        if kind == 1 {
            strings = Some(chunk);
        } else if kind == 0x0200 {
            let package = u32_at(chunk, 8)?;
            if package != target >> 24 {
                continue;
            }
            let offset = if u16_at(chunk, 2)? >= 288 { u32_at(chunk, 284)? } else { 0 };
            let mut types = contents(chunk)?;
            while let Some((kind, ty)) = next(&mut types)? {
                if kind != 0x0201 {
                    continue;
                }
                let id =
                    u32::from(*ty.get(8).ok_or(MalformedManifest)?).checked_add(offset).ok_or(MalformedManifest)?;
                if id > 255 {
                    continue;
                }
                let prefix = (package << 24) | (id << 16);
                let Some(index) = entry(ty, prefix, Some(target))? else { continue };
                if label {
                    let text = resource_string(strings, index)?;
                    if text.is_empty() {
                        continue;
                    }
                    if u32_at(ty, 28)? == 0 {
                        return Ok(Some(text));
                    }
                    if result.is_none() {
                        result = Some(text);
                    }
                } else {
                    let path = resource_string(strings, index)?;
                    if !path.starts_with("res/") {
                        continue;
                    }
                    let density = u16_at(ty, 34)?;
                    let rank = if [".png", ".webp", ".jpg", ".jpeg"].iter().any(|ext| path.ends_with(ext)) {
                        if density > 640 { 2 } else { density + 2 }
                    } else if path.ends_with(".xml") {
                        1
                    } else {
                        continue;
                    };
                    if rank > best {
                        result = Some(path);
                        best = rank;
                    }
                }
            }
        }
    }
    Ok(result)
}

fn attributes(chunk: &[u8]) -> ReadResult<impl Iterator<Item = &[u8]>> {
    let start = usize::from(u16_at(chunk, 24)?) + 16;
    let width = usize::from(u16_at(chunk, 26)?);
    let count = usize::from(u16_at(chunk, 28)?);
    if start < 36 || width < 20 || start + width * count > chunk.len() {
        return Err(MalformedManifest);
    }
    Ok(chunk[start..].chunks_exact(width).take(count))
}

fn application(manifest: &[u8]) -> ReadResult<Launcher> {
    let mut strings = None;
    let mut nodes = contents(manifest)?;
    while let Some((kind, chunk)) = next(&mut nodes)? {
        match kind {
            1 => strings = Some(chunk),
            0x0102 if resource_string(strings, u32_at(chunk, 20)?)? == "application" => {
                let mut app = Launcher::default();
                for attribute in attributes(chunk)? {
                    let key = resource_string(strings, u32_at(attribute, 4)?)?;
                    let value = u32_at(attribute, 16)?;
                    match (key.as_str(), attribute[15]) {
                        ("label", STRING) => app.literal = Some(resource_string(strings, value)?),
                        ("label", REFERENCE) => app.label = Some(value),
                        ("icon", REFERENCE) => app.icon = Some(value),
                        ("roundIcon", REFERENCE) if app.icon.is_none() => app.icon = Some(value),
                        _ => {}
                    }
                }
                return Ok(app);
            }
            _ => {}
        }
    }
    Ok(Launcher::default())
}

fn resource_string(strings: Option<&[u8]>, index: u32) -> ReadResult<String> {
    let data = strings.ok_or(MalformedManifest)?;
    let result = pool_string(data, 0, data.len(), index as usize)?;
    if result.len() > 4096 {
        return Err(MalformedManifest);
    }
    Ok(result)
}

fn contents(data: &[u8]) -> ReadResult<&[u8]> {
    let header = usize::from(u16_at(data, 2)?);
    if header < 8 {
        return Err(MalformedManifest);
    }
    data.get(header..u32_at(data, 4)? as usize).ok_or(MalformedManifest)
}

fn next<'a>(data: &mut &'a [u8]) -> ReadResult<Option<(u16, &'a [u8])>> {
    if data.is_empty() {
        return Ok(None);
    }
    let kind = u16_at(data, 0)?;
    let size = u32_at(data, 4)? as usize;
    let header = usize::from(u16_at(data, 2)?);
    if header < 8 || size < header || size > data.len() {
        return Err(MalformedManifest);
    }
    let (item, rest) = data.split_at(size);
    *data = rest;
    Ok(Some((kind, item)))
}

/// Resolve one simple ResTable_entry, respecting sparse, 16-bit and compact encodings.
fn entry(data: &[u8], prefix: u32, target: Option<u32>) -> ReadResult<Option<u32>> {
    let Some(resource_id) = target.filter(|id| id & 0xffff_0000 == prefix) else { return Ok(None) };
    let index = (resource_id & 0xffff) as usize;
    let flags = *data.get(9).ok_or(MalformedManifest)?;
    let count = u32_at(data, 12)? as usize;
    let start = u32_at(data, 16)? as usize;
    let offsets = data.get(usize::from(u16_at(data, 2)?)..start).ok_or(MalformedManifest)?;
    let offset = if flags & 1 != 0 {
        let sparse = offsets.get(..count * 4).ok_or(MalformedManifest)?;
        let Some(pair) =
            sparse.chunks_exact(4).find(|pair| usize::from(u16::from_le_bytes([pair[0], pair[1]])) == index)
        else {
            return Ok(None);
        };
        usize::from(u16_at(pair, 2)?) * 4
    } else if index >= count {
        return Ok(None);
    } else if flags & 2 != 0 {
        let offset = u16_at(offsets, index * 2)?;
        if offset == u16::MAX {
            return Ok(None);
        }
        usize::from(offset) * 4
    } else {
        let offset = u32_at(offsets, index * 4)?;
        if offset == u32::MAX {
            return Ok(None);
        }
        offset as usize
    };
    let value = data.get(start + offset..).ok_or(MalformedManifest)?;
    let entry_flags = u16_at(value, 2)?;
    if entry_flags & 1 != 0 {
        return Ok(None);
    }
    if entry_flags & 8 != 0 {
        return Ok(((entry_flags >> 8) as u8 == STRING).then_some(u32_at(value, 4)?));
    }
    let simple = value.get(usize::from(u16_at(value, 0)?)..).ok_or(MalformedManifest)?;
    Ok((simple.get(3) == Some(&STRING)).then_some(u32_at(simple, 4)?))
}

#[cfg(test)]
mod tests {
    use super::*;

    const PREFIX: u32 = 0x7f01_0000;

    fn type_chunk(flags: u8, compact: bool) -> Vec<u8> {
        let mut data = vec![0; 40];
        data[2] = 36;
        data[9] = flags;
        data[12] = 1;
        data[16] = 40;
        if flags == 1 {
            data[36] = 9;
        }
        if compact {
            data.extend_from_slice(&[0, 0, 8, STRING, 42, 0, 0, 0]);
        } else {
            data.extend_from_slice(&[8, 0, 0, 0, 0, 0, 0, 0, 8, 0, 0, STRING, 42, 0, 0, 0]);
        }
        data
    }

    #[test]
    fn instance_presentation_understands_compact_sparse_and_half_width_offsets() {
        for flags in 0..=2 {
            for compact in [false, true] {
                let chunk = type_chunk(flags, compact);
                let target = if flags == 1 { PREFIX + 9 } else { PREFIX };
                assert_eq!(entry(&chunk, PREFIX, Some(target)).unwrap(), Some(42));
                assert_eq!(entry(&chunk, PREFIX, Some(target + 1)).unwrap(), None);
                assert_eq!(entry(&chunk, PREFIX, Some(target + 0x10000)).unwrap(), None);
                assert!(entry(&chunk[..chunk.len() - 1], PREFIX, Some(target)).is_err());
            }
        }
    }

    #[test]
    fn instance_presentation_rejects_invalid_offsets_and_nonadvancing_chunks() {
        let mut chunk = type_chunk(0, false);
        chunk[36..40].copy_from_slice(&(u32::MAX - 1).to_le_bytes());
        assert!(entry(&chunk, PREFIX, Some(PREFIX)).is_err());
        chunk[36..40].copy_from_slice(&u32::MAX.to_le_bytes());
        assert_eq!(entry(&chunk, PREFIX, Some(PREFIX)).unwrap(), None);
        assert!(next(&mut chunk.as_slice()).is_err());
        assert!(contents(&chunk).is_err());
    }
}
