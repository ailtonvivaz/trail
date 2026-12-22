//! Embeds the agent guides of `skills/` at the repository root: every `SKILL.md` and
//! `references/*.md` of the `trail` and `trail-*` packages.

use std::fmt::Write as _;
use std::path::{Path, PathBuf};
use std::{env, fs, io};

fn main() -> io::Result<()> {
    let manifest = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").ok_or(io::ErrorKind::NotFound)?);
    let root = manifest.join("../../../skills");
    println!("cargo:rerun-if-changed={}", root.display());

    let mut files: Vec<(String, String, PathBuf)> = Vec::new();
    for entry in fs::read_dir(&root)? {
        let entry = entry?;
        let package = entry.file_name().to_string_lossy().into_owned();
        if package != "trail" && !package.starts_with("trail-") {
            continue;
        }
        let directory = entry.path();
        files.push((
            package.clone(),
            "SKILL.md".to_owned(),
            directory.join("SKILL.md"),
        ));
        let references = directory.join("references");
        println!("cargo:rerun-if-changed={}", references.display());
        for reference in fs::read_dir(&references)? {
            let path = reference?.path();
            if path.extension().is_some_and(|extension| extension == "md")
                && let Some(name) = path.file_name()
            {
                files.push((
                    package.clone(),
                    format!("references/{}", name.to_string_lossy()),
                    path.clone(),
                ));
            }
        }
    }
    files.sort();

    let mut source = String::from("&[\n");
    for (package, path, file) in &files {
        println!("cargo:rerun-if-changed={}", file.display());
        let absolute = absolute(file)?;
        writeln!(
            source,
            "    ({package:?}, {path:?}, include_str!({absolute:?})),"
        )
        .map_err(io::Error::other)?;
    }
    source.push_str("]\n");
    let out = PathBuf::from(env::var_os("OUT_DIR").ok_or(io::ErrorKind::NotFound)?);
    fs::write(out.join("skill_sources.rs"), source)
}

fn absolute(path: &Path) -> io::Result<String> {
    Ok(std::path::absolute(path)?.to_string_lossy().into_owned())
}
