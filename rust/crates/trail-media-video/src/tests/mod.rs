#[cfg(target_os = "macos")]
mod camera_video;
#[cfg(target_os = "macos")]
mod caption_track;
mod capture_codec;
#[cfg(target_os = "macos")]
mod composition;
mod export_queue;
mod plain_export;
mod time_map_editing;
mod timeline_reading;

#[cfg(target_os = "macos")]
use std::path::Path;

/// A 16-bit PCM WAV file of `frames` samples per channel.
#[cfg(target_os = "macos")]
fn write_wav(file: &Path, rate: u32, channels: u16, samples: &[i16]) {
    let data = samples.len() as u32 * 2;
    let block = channels * 2;
    let mut bytes = Vec::new();
    bytes.extend_from_slice(b"RIFF");
    bytes.extend_from_slice(&(36 + data).to_le_bytes());
    bytes.extend_from_slice(b"WAVEfmt ");
    bytes.extend_from_slice(&16u32.to_le_bytes());
    bytes.extend_from_slice(&1u16.to_le_bytes());
    bytes.extend_from_slice(&channels.to_le_bytes());
    bytes.extend_from_slice(&rate.to_le_bytes());
    bytes.extend_from_slice(&(rate * u32::from(block)).to_le_bytes());
    bytes.extend_from_slice(&block.to_le_bytes());
    bytes.extend_from_slice(&16u16.to_le_bytes());
    bytes.extend_from_slice(b"data");
    bytes.extend_from_slice(&data.to_le_bytes());
    bytes.extend(samples.iter().flat_map(|sample| sample.to_le_bytes()));
    std::fs::write(file, bytes).unwrap();
}
