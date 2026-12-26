//! A WASAPI stream of one endpoint, whichever way its sound goes.
#![allow(unsafe_code)]

use trail_sound_output::SAMPLE_RATE;
use windows::Win32::Media::Audio::{
    AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM, AUDCLNT_STREAMFLAGS_EVENTCALLBACK,
    AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY, IAudioClient, IMMDevice, WAVE_FORMAT_PCM, WAVEFORMATEX,
};
use windows::Win32::System::Com::CLSCTX_ALL;
use windows::core::Result;

use crate::event::Event;

/// A stream of signed 16-bit PCM at [`SAMPLE_RATE`] that keeps `frames`, not started. It is in shared
/// mode, where Windows converts between that and what the device has. `wake` outlives the stream.
pub(crate) fn open(device: &IMMDevice, channels: u16, frames: usize, wake: &Event) -> Result<IAudioClient> {
    let frame = channels * 2;
    let format = WAVEFORMATEX {
        wFormatTag: WAVE_FORMAT_PCM as u16,
        nChannels: channels,
        nSamplesPerSec: SAMPLE_RATE,
        nAvgBytesPerSec: SAMPLE_RATE * u32::from(frame),
        nBlockAlign: frame,
        wBitsPerSample: 16,
        cbSize: 0,
    };
    let flags = AUDCLNT_STREAMFLAGS_EVENTCALLBACK
        | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
        | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
    // In 100 ns.
    let lag = frames as i64 * 10_000_000 / i64::from(SAMPLE_RATE);
    // SAFETY: live objects; the format lives through the call, and the caller keeps the event as long
    // as the stream.
    unsafe {
        let client: IAudioClient = device.Activate(CLSCTX_ALL, None)?;
        client.Initialize(AUDCLNT_SHAREMODE_SHARED, flags, lag, 0, &format, None)?;
        client.SetEventHandle(wake.handle())?;
        Ok(client)
    }
}
