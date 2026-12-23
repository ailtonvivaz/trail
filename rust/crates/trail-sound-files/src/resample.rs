//! One channel from any rate to 48 kHz, with a windowed sinc.

use std::f64::consts::PI;

pub(crate) const RATE: u32 = 48_000;
/// Zero crossings of the filter on each side of a sample.
const LOBES: usize = 16;

fn greatest_common_divisor(a: u32, b: u32) -> u32 {
    if b == 0 { a } else { greatest_common_divisor(b, a % b) }
}

/// `samples` at 48 kHz, as long as the original.
pub(crate) fn to_microphone_rate(samples: Vec<f32>, rate: u32) -> Vec<f32> {
    if rate == RATE || rate == 0 {
        return samples;
    }
    let divisor = greatest_common_divisor(RATE, rate);
    // Output sample `n` is at `n * step / phases` input samples.
    let (phases, step) = ((RATE / divisor) as usize, (rate / divisor) as usize);
    // Going down, what the lower rate cannot carry is filtered out.
    let cutoff = (f64::from(RATE) / f64::from(rate)).min(1.0);
    let reach = (LOBES as f64 / cutoff).ceil() as usize;
    let filters: Vec<Vec<f32>> = (0..phases).map(|phase| filter(phase as f64 / phases as f64, reach, cutoff)).collect();
    let length = samples.len() * phases / step;
    (0..length)
        .map(|index| {
            let (whole, phase) = (index * step / phases, index * step % phases);
            // The filter covers `whole + 1 - reach ..= whole + reach`; outside the sound is silence.
            let sum = filters[phase].iter().enumerate().filter_map(|(tap, weight)| {
                let at = (whole + 1 + tap).checked_sub(reach)?;
                Some(samples.get(at)? * weight)
            });
            sum.sum()
        })
        .collect()
}

/// The weights of the input samples around a point `fraction` past one of them.
fn filter(fraction: f64, reach: usize, cutoff: f64) -> Vec<f32> {
    let weights: Vec<f64> = (0..2 * reach)
        .map(|tap| {
            let distance = tap as f64 + 1.0 - reach as f64 - fraction;
            let angle = PI * distance * cutoff;
            let sinc = if angle.abs() < 1e-9 { 1.0 } else { angle.sin() / angle };
            let window = PI * distance / reach as f64;
            sinc * (0.42 + 0.5 * window.cos() + 0.08 * (2.0 * window).cos())
        })
        .collect();
    // Every phase has the same gain, so a steady sound stays steady.
    let gain: f64 = weights.iter().sum();
    weights.into_iter().map(|weight| (weight / gain) as f32).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(frequency: f64, rate: u32) -> Vec<f32> {
        (0..rate / 2).map(|n| (2.0 * PI * frequency * f64::from(n) / f64::from(rate)).sin() as f32).collect()
    }

    #[test]
    fn a_tone_keeps_its_pitch_level_and_length_from_any_rate() {
        for rate in [8_000, 11_025, 22_050, 44_100, 96_000] {
            let expected = tone(1_000.0, RATE);
            let actual = to_microphone_rate(tone(1_000.0, rate), rate);
            assert!(actual.len().abs_diff(expected.len()) <= 10, "{rate}: {}", actual.len());
            let middle = 1_000..20_000;
            let worst = middle.map(|n| (actual[n] - expected[n]).abs()).fold(0.0, f32::max);
            assert!(worst < 0.01, "{rate}: {worst}");
        }
    }

    #[test]
    fn what_the_lower_rate_cannot_carry_is_left_out() {
        let heard = to_microphone_rate(tone(40_000.0, 96_000), 96_000);
        assert!(heard[1_000..20_000].iter().all(|sample| sample.abs() < 0.01));
    }
}
