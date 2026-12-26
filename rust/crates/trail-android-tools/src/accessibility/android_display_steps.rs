//! The text and display sizes Android Settings offers, computed as Android computes them.

/// Android Settings > Display size and text > Font size (`entryvalues_font_size`, API 34+).
pub const FONT_SCALE_STEPS: [f64; 7] = [0.85, 1.0, 1.15, 1.3, 1.5, 1.8, 2.0];

/// `font_scale` is a Java float: 1.15 reads back as 1.15000004.
const FONT_SCALE_TOLERANCE: f64 = 0.0005;

/// `wm density` of the default display: the physical density and the override, when one is set.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidDisplayDensity {
    pub physical: i64,
    pub override_density: Option<i64>,
}

impl AndroidDisplayDensity {
    pub fn effective(&self) -> i64 {
        self.override_density.unwrap_or(self.physical)
    }
}

/// A number as C's `%g` prints it: six significant digits, no trailing zeros.
fn general_number(value: f64) -> String {
    let scientific = format!("{value:.5e}");
    let Some((mantissa, exponent)) = scientific.split_once('e') else { return scientific };
    let exponent: i32 = exponent.parse().unwrap_or(0);
    if (-4..6).contains(&exponent) {
        // Rust prints the shortest decimal of the rounded value, never with an exponent.
        return scientific.parse::<f64>().map_or(scientific.clone(), |rounded| rounded.to_string());
    }
    let mantissa = if mantissa.contains('.') { mantissa.trim_end_matches('0').trim_end_matches('.') } else { mantissa };
    format!("{mantissa}e{}{:02}", if exponent < 0 { '-' } else { '+' }, exponent.abs())
}

fn positive_number(text: &str) -> Option<f64> {
    text.parse::<f64>().ok().filter(|value| value.is_finite() && *value > 0.0)
}

fn font_scale_step(ratio: f64) -> Option<f64> {
    FONT_SCALE_STEPS.into_iter().find(|step| (step - ratio).abs() < FONT_SCALE_TOLERANCE)
}

/// The Settings step a raw `font_scale` lands on, written as Android shows it (`1.15x`); a value
/// between steps keeps its own ratio (`1.6x`). Null is the platform default, `1x`.
pub fn text_size(raw_font_scale: &str) -> Option<String> {
    let raw = raw_font_scale.trim();
    if raw.is_empty() || raw == "null" {
        return Some(font_scale_label(1.0));
    }
    positive_number(raw).map(font_scale_label)
}

pub fn font_scale_label(ratio: f64) -> String {
    format!("{}x", general_number(font_scale_step(ratio).unwrap_or(ratio)))
}

/// The `font_scale` a text-size value writes.
pub fn font_scale(value: &str) -> Option<String> {
    positive_number(value.strip_suffix('x')?).map(general_number)
}

/// The text sizes Android Settings offers, with a ratio between steps kept in order.
pub fn text_sizes(current: Option<&str>) -> Vec<String> {
    let mut ratios = FONT_SCALE_STEPS.to_vec();
    let between = current.and_then(font_scale).and_then(|raw| raw.parse::<f64>().ok());
    if let Some(ratio) = between.filter(|ratio| font_scale_step(*ratio).is_none()) {
        ratios.push(ratio);
        ratios.sort_by(f64::total_cmp);
    }
    ratios.into_iter().map(font_scale_label).collect()
}

/// The densities Android Settings > Display size offers for a display, in increasing order.
///
/// Mirrors SettingsLib `DisplayDensityUtils` in single precision, as Java computes it: one smaller
/// step at 0.85x, the physical default, and up to three larger steps bounded by 1.5x and by a
/// minimum width of 320dp. Each density is truncated to an even integer.
pub fn display_density_steps(default_density: i64, minimum_dimension_pixels: i64) -> Vec<i64> {
    const MIN_SCALE: f32 = 0.85;
    const MAX_SCALE: f32 = 1.5;
    const MIN_SCALE_INTERVAL: f32 = 0.09;
    if default_density <= 0 || minimum_dimension_pixels <= 0 {
        return Vec::new();
    }
    let density = default_density as f32;
    let max_density = minimum_dimension_pixels.saturating_mul(160) / 320;
    let max_scale = MAX_SCALE.min(max_density as f32 / density);
    let larger = ((max_scale - 1.0) / MIN_SCALE_INTERVAL).clamp(0.0, 3.0) as i64;
    let smaller = ((1.0 - MIN_SCALE) / MIN_SCALE_INTERVAL).clamp(0.0, 1.0) as i64;
    let even = |value: f32| (value as i64) & !1;
    let mut values = Vec::new();
    if smaller > 0 {
        let interval = (1.0 - MIN_SCALE) / smaller as f32;
        values.extend((0..smaller).rev().map(|index| even(density * (1.0 - (index + 1) as f32 * interval))));
    }
    values.push(default_density);
    if larger > 0 {
        let interval = (max_scale - 1.0) / larger as f32;
        values.extend((0..larger).map(|index| even(density * (1.0 + (index + 1) as f32 * interval))));
    }
    values
}

/// The display sizes the device offers, with an override between steps kept in order; `None` when
/// the density or the physical size cannot be read.
pub fn display_sizes(
    density: Option<AndroidDisplayDensity>,
    minimum_dimension_pixels: Option<i64>,
) -> Option<Vec<String>> {
    let density = density?;
    let mut steps = display_density_steps(density.physical, minimum_dimension_pixels?);
    if steps.is_empty() {
        return None;
    }
    if !steps.contains(&density.effective()) {
        steps.push(density.effective());
        steps.sort_unstable();
    }
    Some(steps.iter().map(i64::to_string).collect())
}

/// `label: value` lines, with the label in lowercase.
fn labelled_lines(output: &str) -> impl Iterator<Item = (String, &str)> {
    output
        .split('\n')
        .filter_map(|line| line.split_once(':'))
        .map(|(label, value)| (label.trim().to_lowercase(), value.trim()))
}

/// Parses `wm density`: `Physical density: 420` and, when set, `Override density: 480`.
pub fn parse_display_density(output: Option<&str>) -> Option<AndroidDisplayDensity> {
    let (mut physical, mut override_density) = (None, None);
    for (label, value) in labelled_lines(output?) {
        match label.as_str() {
            "physical density" => physical = value.parse().ok(),
            "override density" => override_density = value.parse().ok(),
            _ => {}
        }
    }
    let physical = physical.filter(|density: &i64| *density > 0)?;
    Some(AndroidDisplayDensity { physical, override_density: override_density.filter(|density: &i64| *density > 0) })
}

/// The smaller side of `wm size`'s `Physical size: 1080x2400`.
pub fn parse_physical_minimum_dimension(output: Option<&str>) -> Option<i64> {
    let (_, size) = labelled_lines(output?).find(|(label, _)| label == "physical size")?;
    let sides: Vec<i64> = size.split('x').filter_map(|side| side.parse().ok()).collect();
    match sides[..] {
        [width, height] if width > 0 && height > 0 => Some(width.min(height)),
        _ => None,
    }
}
