use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

/// What an app's own Mach-O says about it, read straight from the file: the entitlements a
/// Simulator build embeds in `__TEXT,__entitlements` (it is not code signed, so `codesign` sees
/// none), and the frameworks it links.
///
/// Thin or universal 64-bit; a universal binary is read from its arm64 slice (the first
/// otherwise).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SimulatorAppBinary {
    pub entitlements_xml: Option<String>,
    pub linked_libraries: Vec<String>,
}

const HEADER_READ_LIMIT: u64 = 4 * 1024 * 1024;
const MAGIC_64: u32 = 0xFEED_FACF;
/// The big-endian magic of a universal file, read little-endian.
const SWAPPED_FAT_MAGIC: u32 = 0xBEBA_FECA;
const CPU_TYPE_ARM64: u32 = 0x0100_000C;

impl SimulatorAppBinary {
    pub fn read(path: &Path) -> Option<Self> {
        match Self::try_read(path) {
            Ok(binary) => binary,
            Err(error) => {
                LOG.debug(
                    "Could not read an app binary",
                    &[("path", LogValue::private(path.display())), ("cause", LogValue::error(&error))],
                );
                None
            }
        }
    }

    fn try_read(path: &Path) -> std::io::Result<Option<Self>> {
        let mut file = File::open(path)?;
        let head = read_up_to(&mut file, 4096)?;
        if head.len() < 32 {
            return Ok(None);
        }
        let slice_offset = match little(&head, 0) {
            MAGIC_64 => 0,
            SWAPPED_FAT_MAGIC => {
                let count = big(&head, 4) as usize;
                let mut chosen = None;
                for index in 0..count.min(16) {
                    let base = 8 + index * 20;
                    if base + 20 > head.len() {
                        break;
                    }
                    let offset = u64::from(big(&head, base + 8));
                    chosen.get_or_insert(offset);
                    if big(&head, base) == CPU_TYPE_ARM64 {
                        chosen = Some(offset);
                        break;
                    }
                }
                let Some(chosen) = chosen else { return Ok(None) };
                chosen
            }
            _ => return Ok(None),
        };

        file.seek(SeekFrom::Start(slice_offset))?;
        let header = read_up_to(&mut file, HEADER_READ_LIMIT)?;
        if header.len() < 32 || little(&header, 0) != MAGIC_64 {
            return Ok(None);
        }

        let command_count = little(&header, 16);
        let mut cursor = 32usize;
        let mut linked_libraries = Vec::new();
        let mut entitlements_range = None;
        for _ in 0..command_count {
            if cursor + 8 > header.len() {
                break;
            }
            let command = little(&header, cursor);
            let size = little(&header, cursor + 4) as usize;
            if size < 8 || cursor + size > header.len() {
                break;
            }
            match command {
                // LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LOAD_UPWARD_DYLIB
                0xC | 0x8000_0018 | 0x8000_001F | 0x8000_0023 => {
                    let name_offset = little(&header, cursor + 8) as usize;
                    if name_offset < size
                        && let Some(name) = c_string(&header, cursor + name_offset, cursor + size)
                    {
                        linked_libraries.push(name);
                    }
                }
                // LC_SEGMENT_64
                0x19 if fixed_string(&header, cursor + 8, 16) == "__TEXT" => {
                    for index in 0..little(&header, cursor + 64) as usize {
                        let base = cursor + 72 + index * 80;
                        if base + 80 > cursor + size {
                            break;
                        }
                        if fixed_string(&header, base, 16) != "__entitlements" {
                            continue;
                        }
                        let section_size =
                            u64::from(little(&header, base + 40)) | u64::from(little(&header, base + 44)) << 32;
                        entitlements_range = Some((u64::from(little(&header, base + 48)), section_size));
                    }
                }
                _ => {}
            }
            cursor += size;
        }

        let mut entitlements_xml = None;
        if let Some((offset, size)) = entitlements_range
            && size > 0
            && size <= 1024 * 1024
        {
            let section = file
                .seek(SeekFrom::Start(slice_offset + offset))
                .and_then(|_| read_up_to(&mut file, size));
            match section {
                Ok(data) if !data.is_empty() => entitlements_xml = String::from_utf8(data).ok(),
                Ok(_) => {}
                Err(error) => LOG.debug(
                    "Could not read the entitlements section of an app binary",
                    &[("cause", LogValue::error(&error))],
                ),
            }
        }
        Ok(Some(Self { entitlements_xml, linked_libraries }))
    }
}

fn read_up_to(file: &mut File, limit: u64) -> std::io::Result<Vec<u8>> {
    let mut data = Vec::new();
    file.take(limit).read_to_end(&mut data)?;
    Ok(data)
}

fn word(data: &[u8], offset: usize) -> [u8; 4] {
    data.get(offset..offset + 4).and_then(|bytes| bytes.try_into().ok()).unwrap_or_default()
}

/// Zero past the end.
fn little(data: &[u8], offset: usize) -> u32 {
    u32::from_le_bytes(word(data, offset))
}

fn big(data: &[u8], offset: usize) -> u32 {
    u32::from_be_bytes(word(data, offset))
}

fn until_nul(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes.split(|byte| *byte == 0).next().unwrap_or_default()).into_owned()
}

fn fixed_string(data: &[u8], offset: usize, length: usize) -> String {
    data.get(offset..offset + length).map(until_nul).unwrap_or_default()
}

fn c_string(data: &[u8], from: usize, limit: usize) -> Option<String> {
    let end = limit.min(data.len());
    (from < end).then(|| until_nul(&data[from..end]))
}
