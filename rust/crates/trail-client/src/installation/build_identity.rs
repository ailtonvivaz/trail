//! Which `traild` build a process is, so a client only ever talks to the daemon from its own build.
//!
//! The identity is the executable's own plus that of the `TrailKit` library it loads from next to it,
//! joined as `<executable>|<library>`; without a library it is the executable's alone.

use std::path::{Path, PathBuf};

/// The identity of the build whose executable is at a path; `None` when it cannot be read. The daemon
/// registers itself with the same function: another answer here would replace it at every command.
pub use trail_host::identity::build_identity_of;

use super::channel::resolve_links;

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
