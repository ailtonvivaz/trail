//! Finds the still stretches of a video from its files, for one recorded without them (an older
//! recording, one brought from elsewhere): decodes the pictures small and compares each with the
//! last one that changed on its panel, measures the sound, and decides with the same rule as a
//! recording (`ScreenVideoStillness`).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock};

use trail_base::{OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::CaptureStillnessSegment;
use trail_runtime::{ScreenVideoSound, ScreenVideoStillness, ScreenVideoStretch};

use crate::native::{self, Picture, SoundChunk};

/// The writer rounds a picture's time to 1/600 s: a picture this close before a segment's start is
/// its first real one.
const ROUNDING: u64 = 1_666_667;

/// One video is read at a time.
static READING: LazyLock<Arc<tokio::sync::Mutex<()>>> = LazyLock::new(Arc::default);

pub struct VideoFileStillness;

impl VideoFileStillness {
    /// `sound` is the sound file and where its first sample lands on the video's clock; `report` is
    /// the video's sound as recorded, whose losses count as sound. A segment's
    /// `start_nanoseconds` is where its first real picture lands; the file opens on a placeholder
    /// before it. Dropping the future stops the read.
    pub async fn stretches(
        segments: Vec<CaptureStillnessSegment>,
        sound: Option<(PathBuf, u64)>,
        report: ScreenVideoSound,
        duration_nanoseconds: u64,
    ) -> TrailResult<Vec<ScreenVideoStretch>> {
        let turn = READING.clone().lock_owned().await;
        let cancelled = Arc::new(AtomicBool::new(false));
        let _cancel = {
            let cancelled = cancelled.clone();
            OnDrop::new(move || cancelled.store(true, Ordering::Relaxed))
        };
        // The readers hold the calling thread.
        tokio::task::spawn_blocking(move || {
            let _turn = turn;
            read(segments, sound, &report, duration_nanoseconds, &cancelled)
        })
        .await
        .map_err(|_| TrailError::new(TrailErrorCode::Internal, "A video segment cannot be read."))?
    }
}

fn read(
    mut segments: Vec<CaptureStillnessSegment>,
    sound: Option<(PathBuf, u64)>,
    report: &ScreenVideoSound,
    duration_nanoseconds: u64,
    cancelled: &AtomicBool,
) -> TrailResult<Vec<ScreenVideoStretch>> {
    let stillness = ScreenVideoStillness::new();
    let mut anchors: HashMap<String, Picture> = HashMap::new();
    segments.sort_by_key(|segment| segment.start_nanoseconds);
    for segment in &segments {
        check(cancelled)?;
        read_pictures(segment, &stillness, &mut anchors, cancelled)?;
    }
    if let Some((file, start_nanoseconds)) = sound {
        read_sound(&file, start_nanoseconds, &stillness, cancelled)?;
    }
    Ok(stillness.stretches(duration_nanoseconds, report))
}

fn check(cancelled: &AtomicBool) -> TrailResult<()> {
    match cancelled.load(Ordering::Relaxed) {
        true => Err(TrailError::new(TrailErrorCode::Cancelled, "The video read was cancelled.")),
        false => Ok(()),
    }
}

fn read_pictures(
    segment: &CaptureStillnessSegment,
    stillness: &ScreenVideoStillness,
    anchors: &mut HashMap<String, Picture>,
    cancelled: &AtomicBool,
) -> TrailResult<()> {
    native::read_pictures(&segment.file, |at, picture| {
        check(cancelled)?;
        if at.saturating_add(ROUNDING) < segment.start_nanoseconds {
            return Ok(());
        }
        let time = at.max(segment.start_nanoseconds);
        let Some(picture) = picture else {
            stillness.picture_changed(time);
            return Ok(());
        };
        if anchors.get(&segment.panel).is_some_and(|previous| previous.same(&picture)) {
            return Ok(());
        }
        anchors.insert(segment.panel.clone(), picture);
        stillness.picture_changed(time);
        Ok(())
    })
}

fn read_sound(
    file: &Path,
    start_nanoseconds: u64,
    stillness: &ScreenVideoStillness,
    cancelled: &AtomicBool,
) -> TrailResult<()> {
    native::read_sound(file, |chunk: SoundChunk| {
        check(cancelled)?;
        let start = start_nanoseconds.saturating_add(chunk.at_nanoseconds);
        match chunk.samples {
            Some(samples) => stillness.measure_sound(&samples, chunk.channels, chunk.sample_rate, start),
            // Sound that could not be read is sound nobody can prove silent.
            None => {
                let length = chunk.frames as u64 * 1_000_000_000 / u64::from(chunk.sample_rate.max(1));
                stillness.sound_unknown(start..start.saturating_add(length));
            }
        }
        Ok(())
    })
}
