//! Which `traild` build a process is, so a client only ever talks to the daemon from its own build.
//!
//! The identity is the executable's own plus that of the `TrailKit` library it loads from next to it,
//! joined as `<executable>|<library>`; without a library it is the executable's alone.

use std::path::{Path, PathBuf};

use trail_host::identity;

use super::channel::resolve_links;

/// Candidate paths of the library an executable loads, in the order of its rpaths: beside it, the app
/// bundle's `Contents/Frameworks`, then the CLI-only layout's `lib`. Missing one the loader finds makes
/// the client expect another identity than the daemon registers, and replace it in a loop.
pub fn library_beside(executable: &Path) -> Option<PathBuf> {
    let resolved = resolve_links(executable);
    let directory = resolved.parent()?;
    let parent = directory.parent().unwrap_or(directory);
    [
        directory.join("libTrailKit.dylib"),
        parent.join("Frameworks/TrailKit.framework/Versions/A/TrailKit"),
        parent.join("Frameworks/TrailKit.framework/TrailKit"),
        parent.join("lib/libTrailKit.dylib"),
    ]
    .into_iter()
    .find(|candidate| candidate.exists())
}

/// The identity of the build whose executable is at `executable`; `None` when it cannot be read.
pub fn build_identity_of(executable: &Path) -> Option<String> {
    let own = identity::build_identity_of(executable)?;
    match library_beside(executable).and_then(|library| identity::build_identity_of(&library)) {
        Some(library) => Some(format!("{own}|{library}")),
        None => Some(own),
    }
}

/// Where a Trail executable finds its resource bundles: `Contents/Resources` inside an app bundle,
/// the executable's own folder anywhere else.
pub fn resources_directory(executable: &Path) -> Option<PathBuf> {
    let resolved = resolve_links(executable);
    let directory = resolved.parent()?;
    if let Some(contents) = directory.parent()
        && directory.file_name().is_some_and(|name| name == "MacOS")
        && contents.file_name().is_some_and(|name| name == "Contents")
        && contents.parent().and_then(Path::extension).is_some_and(|extension| extension.eq_ignore_ascii_case("app"))
    {
        return Some(contents.join("Resources"));
    }
    Some(directory.to_path_buf())
}
