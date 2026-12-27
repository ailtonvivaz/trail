//! Compile Trail's SVG drawings at build time. Only the generated assets travel with a client.
mod apple;
mod drawing;
mod flat;
mod geometry;
mod output;

use drawing::Drawing;
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

type Result<T> = std::result::Result<T, String>;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Format {
    Apple,
    Android,
    Web,
    All,
}

/// Avoid negative zero and insignificant digits in the path and motion data.
fn number(value: f64, digits: usize) -> String {
    let mut s = format!("{value:.digits$}");
    if digits > 0 {
        s.truncate(s.trim_end_matches('0').trim_end_matches('.').len());
    }
    if s == "-0" {
        s.remove(0);
    }
    s
}

fn files(dir: &Path) -> Result<Vec<std::path::PathBuf>> {
    let entries = fs::read_dir(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let mut paths = Vec::new();
    for entry in entries {
        paths.push(entry.map_err(|e| format!("{}: {e}", dir.display()))?.path());
    }
    paths.sort();
    Ok(paths)
}

fn drawings(source: &Path) -> Result<Vec<Drawing>> {
    let mut drawings = BTreeMap::new();
    for path in files(source)? {
        if path.extension().is_none_or(|ext| ext != "svg") {
            continue;
        }
        let name = path.file_stem().and_then(|n| n.to_str()).unwrap_or_default();
        // The same name is a CSS identifier, a file name and part of an XML comment.
        if !name.starts_with(|c: char| c.is_ascii_lowercase())
            || !name
                .split('-')
                .all(|word| !word.is_empty() && word.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit()))
        {
            return Err(format!("{}: use lowercase words separated by hyphens", path.display()));
        }
        let svg = fs::read_to_string(&path).map_err(|e| format!("{}: {e}", path.display()))?;
        let drawing = drawing::read(name, &svg).map_err(|e| format!("{}: {e}", path.display()))?;
        drawings.insert(name.to_owned(), drawing);
    }
    if drawings.is_empty() {
        return Err(format!("{}: no SVG drawings found", source.display()));
    }
    for (name, drawing) in &drawings {
        if let Some(base) = &drawing.base
            && !drawings.contains_key(base)
        {
            return Err(format!("{name}.svg: missing base drawing {base}.svg"));
        }
        if drawing.disc {
            for suffix in ["disc", "outline", "screen"] {
                if drawings.contains_key(&format!("{name}-{suffix}")) {
                    return Err(format!("{name}-{suffix}.svg conflicts with a generated variant of {name}.svg"));
                }
            }
        }
    }
    Ok(drawings.into_values().collect())
}

/// A Cargo build script can embed the sprite directly and watch the source
/// directory with `cargo:rerun-if-changed`.
pub fn web_sprite(source: &Path) -> Result<String> {
    output::sprite(&drawings(source)?)
}

/// Write one format into its build directory, or all three in Apple, Android and Web subdirectories.
pub fn generate(format: Format, source: &Path, destination: &Path) -> Result<()> {
    let drawings = drawings(source)?;
    match format {
        Format::Apple => output::apple(&drawings, destination),
        Format::Android => output::android(&drawings, destination),
        Format::Web => output::web(&drawings, destination),
        Format::All => {
            output::apple(&drawings, &destination.join("Apple"))?;
            output::android(&drawings, &destination.join("Android"))?;
            output::web(&drawings, &destination.join("Web"))
        }
    }
}

#[cfg(test)]
mod tests;
