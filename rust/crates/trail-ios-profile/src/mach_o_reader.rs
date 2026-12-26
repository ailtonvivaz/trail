/// Reads a 64-bit Mach-O file, thin or universal (the arm64 slice first): one section's bytes and
/// the libraries it links. The file belongs to an installed app, so it is untrusted: every read is
/// bounds-checked, every offset sum is overflow-checked, and a malformed file only answers `None`
/// or nothing.
pub struct MachOReader;

const MAXIMUM_SLICES: usize = 16;
const MAXIMUM_LOAD_COMMANDS: usize = 4096;
const MH_MAGIC_64: u32 = 0xFEED_FACF;
const FAT_MAGIC: u32 = 0xCAFE_BABE;
const FAT_MAGIC_64: u32 = 0xCAFE_BABF;
const CPU_TYPE_ARM64: u32 = 0x0100_000C;
const LC_SEGMENT_64: u32 = 0x19;
/// LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LAZY_LOAD_DYLIB
const LOAD_DYLIB_COMMANDS: [u32; 4] = [0xC, 0x8000_0018, 0x8000_001F, 0x20];
const MACH_HEADER_64_SIZE: usize = 32;
const SEGMENT_COMMAND_64_SIZE: usize = 72;
const SECTION_64_SIZE: usize = 80;

impl MachOReader {
    pub fn is_mach_o(data: &[u8]) -> bool {
        !images(data).is_empty()
    }

    pub fn section<'a>(segment: &str, section: &str, data: &'a [u8]) -> Option<&'a [u8]> {
        images(data).into_iter().find_map(|image| thin_section(segment, section, image))
    }

    /// The install names of the libraries the first image links (`LC_LOAD_DYLIB` and kin).
    pub fn linked_libraries(data: &[u8]) -> Vec<String> {
        let Some(image) = images(data).into_iter().next() else { return Vec::new() };
        commands(image)
            .filter(|(command, ..)| LOAD_DYLIB_COMMANDS.contains(command))
            .filter_map(|(_, offset, size)| {
                let name_offset = image.little_u32(offset + 8)? as usize;
                if name_offset >= size {
                    return None;
                }
                image.fixed_string(offset + name_offset, size - name_offset)
            })
            .collect()
    }
}

/// Each thin 64-bit image of the file, arm64 first.
fn images(data: &[u8]) -> Vec<ByteReader<'_>> {
    let bytes = ByteReader(data);
    let Some(magic) = bytes.big_u32(0) else { return Vec::new() };
    if magic != FAT_MAGIC && magic != FAT_MAGIC_64 {
        return if bytes.little_u32(0) == Some(MH_MAGIC_64) { vec![bytes] } else { Vec::new() };
    }
    let Some(count) = bytes.big_u32(4) else { return Vec::new() };
    let entry_size = if magic == FAT_MAGIC_64 { 32 } else { 20 };
    let mut slices = Vec::new();
    for index in 0..(count as usize).min(MAXIMUM_SLICES) {
        let base = 8 + index * entry_size;
        let Some(cpu) = bytes.big_u32(base) else { break };
        let (offset, size) = if magic == FAT_MAGIC_64 {
            (bytes.big_u64(base + 8), bytes.big_u64(base + 16))
        } else {
            (bytes.big_u32(base + 8).map(u64::from), bytes.big_u32(base + 12).map(u64::from))
        };
        let image = offset
            .zip(size)
            .and_then(|(offset, size)| bytes.slice(usize::try_from(offset).ok()?, usize::try_from(size).ok()?));
        let Some(image) = image.map(ByteReader) else { continue };
        if image.little_u32(0) == Some(MH_MAGIC_64) {
            slices.push((cpu, image));
        }
    }
    slices.sort_by_key(|(cpu, _)| *cpu != CPU_TYPE_ARM64);
    slices.into_iter().map(|(_, image)| image).collect()
}

/// Each load command with its offset and size; stops at the first malformed one.
fn commands(image: ByteReader<'_>) -> impl Iterator<Item = (u32, usize, usize)> + '_ {
    let count = image.little_u32(16).map_or(0, |count| (count as usize).min(MAXIMUM_LOAD_COMMANDS));
    let mut offset = MACH_HEADER_64_SIZE;
    (0..count).map_while(move |_| {
        let command = image.little_u32(offset)?;
        let size = image.little_u32(offset + 4)? as usize;
        if size < 8 {
            return None;
        }
        image.slice(offset, size)?;
        let current = (command, offset, size);
        offset = offset.checked_add(size)?;
        Some(current)
    })
}

fn thin_section<'a>(segment: &str, section: &str, image: ByteReader<'a>) -> Option<&'a [u8]> {
    for (command, offset, command_size) in commands(image) {
        if command != LC_SEGMENT_64
            || command_size < SEGMENT_COMMAND_64_SIZE
            || image.fixed_string(offset + 8, 16).as_deref() != Some(segment)
        {
            continue;
        }
        let Some(section_count) = image.little_u32(offset + 64) else { continue };
        let section_count = section_count as usize;
        // The sections live inside this command; a count that does not fit is malformed.
        if section_count > (command_size - SEGMENT_COMMAND_64_SIZE) / SECTION_64_SIZE {
            return None;
        }
        for index in 0..section_count {
            let base = offset + SEGMENT_COMMAND_64_SIZE + index * SECTION_64_SIZE;
            if image.fixed_string(base, 16).as_deref() != Some(section) {
                continue;
            }
            let size = usize::try_from(image.little_u64(base + 40)?).ok()?;
            let file_offset = image.little_u32(base + 48)? as usize;
            return image.slice(file_offset, size);
        }
    }
    None
}

/// Bounds-checked reads inside one range of a file; any read outside answers `None`.
#[derive(Clone, Copy)]
struct ByteReader<'a>(&'a [u8]);

impl<'a> ByteReader<'a> {
    fn slice(self, offset: usize, length: usize) -> Option<&'a [u8]> {
        self.0.get(offset..offset.checked_add(length)?)
    }

    fn array<const N: usize>(self, offset: usize) -> Option<[u8; N]> {
        self.slice(offset, N)?.try_into().ok()
    }

    fn little_u32(self, offset: usize) -> Option<u32> {
        self.array(offset).map(u32::from_le_bytes)
    }

    fn little_u64(self, offset: usize) -> Option<u64> {
        self.array(offset).map(u64::from_le_bytes)
    }

    fn big_u32(self, offset: usize) -> Option<u32> {
        self.array(offset).map(u32::from_be_bytes)
    }

    fn big_u64(self, offset: usize) -> Option<u64> {
        self.array(offset).map(u64::from_be_bytes)
    }

    fn fixed_string(self, offset: usize, length: usize) -> Option<String> {
        let field = self.slice(offset, length)?;
        Some(String::from_utf8_lossy(field.split(|byte| *byte == 0).next().unwrap_or_default()).into_owned())
    }
}
