//! The target platform of a Mach-O executable, from its first bytes (`LC_BUILD_VERSION`), to
//! refuse an iOS Simulator build before uploading it to a device. Thin or fat, little-endian 64-bit
//! (the only arm64 shape).

const MAGIC_64: u32 = 0xFEED_FACF;
/// Big-endian on disk.
const FAT_MAGIC: u32 = 0xCAFE_BABE;
const LC_BUILD_VERSION: u32 = 0x32;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum MachOPlatformKind {
    MacOs = 1,
    Ios = 2,
    TvOs = 3,
    WatchOs = 4,
    BridgeOs = 5,
    MacCatalyst = 6,
    IosSimulator = 7,
    TvOsSimulator = 8,
    WatchOsSimulator = 9,
    VisionOs = 11,
    VisionOsSimulator = 12,
}

impl MachOPlatformKind {
    pub fn from_raw(raw: u32) -> Option<Self> {
        [
            Self::MacOs,
            Self::Ios,
            Self::TvOs,
            Self::WatchOs,
            Self::BridgeOs,
            Self::MacCatalyst,
            Self::IosSimulator,
            Self::TvOsSimulator,
            Self::WatchOsSimulator,
            Self::VisionOs,
            Self::VisionOsSimulator,
        ]
        .into_iter()
        .find(|platform| *platform as u32 == raw)
    }

    pub fn is_simulator(self) -> bool {
        matches!(self, Self::IosSimulator | Self::TvOsSimulator | Self::WatchOsSimulator | Self::VisionOsSimulator)
    }
}

pub struct MachOPlatform;

impl MachOPlatform {
    /// Every platform the slices declare (a fat file can hold several). Empty when `header` is not
    /// a Mach-O this reader understands or no slice has `LC_BUILD_VERSION`.
    pub fn platforms(header: &[u8]) -> Vec<u32> {
        if header.len() < 8 {
            return Vec::new();
        }
        if big_endian_32(header, 0) != Some(FAT_MAGIC) {
            return slice_platforms(header, 0);
        }
        let count = big_endian_32(header, 4).unwrap_or(0) as usize;
        if count == 0 || count >= 16 {
            return Vec::new();
        }
        let mut result = Vec::new();
        for index in 0..count {
            let entry = 8 + index * 20;
            if header.len() < entry + 20 {
                break;
            }
            let Some(offset) = big_endian_32(header, entry + 8) else { break };
            let offset = offset as usize;
            if offset < header.len() {
                result.extend(slice_platforms(header, offset));
            }
        }
        result
    }

    /// True when every slice that declares a platform is a simulator one.
    pub fn is_simulator_only(header: &[u8]) -> bool {
        let found: Vec<MachOPlatformKind> =
            Self::platforms(header).into_iter().filter_map(MachOPlatformKind::from_raw).collect();
        !found.is_empty() && found.into_iter().all(MachOPlatformKind::is_simulator)
    }
}

fn slice_platforms(data: &[u8], base: usize) -> Vec<u32> {
    if data.len() < base + 32 || little_endian_32(data, base) != Some(MAGIC_64) {
        return Vec::new();
    }
    let command_count = little_endian_32(data, base + 16).unwrap_or(0);
    let mut cursor = base + 32;
    let mut result = Vec::new();
    for _ in 0..command_count.min(512) {
        let (Some(command), Some(size)) = (little_endian_32(data, cursor), little_endian_32(data, cursor + 4)) else {
            break;
        };
        let size = size as usize;
        if size < 8 {
            break;
        }
        if command == LC_BUILD_VERSION
            && let Some(platform) = little_endian_32(data, cursor + 8)
        {
            result.push(platform);
        }
        cursor += size;
    }
    result
}

fn word(data: &[u8], offset: usize) -> Option<[u8; 4]> {
    data.get(offset..offset.checked_add(4)?)?.try_into().ok()
}

fn little_endian_32(data: &[u8], offset: usize) -> Option<u32> {
    word(data, offset).map(u32::from_le_bytes)
}

fn big_endian_32(data: &[u8], offset: usize) -> Option<u32> {
    word(data, offset).map(u32::from_be_bytes)
}
